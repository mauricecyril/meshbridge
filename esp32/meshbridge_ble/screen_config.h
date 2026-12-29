// screen_config.h: the description of a screen (and an extra button) that
// somebody wired to the board: which display chip, which GPIO pins, what size.
// It can be set while the bridge runs, from the phone app or the console:
//
//   screen set ssd1306 sda=21 scl=22
//   screen set st7789 mosi=19 clk=18 cs=5 dc=16 rst=23 bl=4 w=135 h=240 btn=35
//
// Plain C++ (no Arduino, no display library), so it is unit tested on the
// host (esp32/tests/test_screen_config.cpp). screen.cpp starts the display.
//
// To add a display chip: a line in SCREEN_MODELS, the driver in screen.cpp's
// makePanel(), and the same line in the phone app
// (mobile/lib/src/core/wired_screen.dart).
#pragma once
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------------------
// Display chips
// ---------------------------------------------------------------------------
enum ScreenModel : uint8_t {
  SCR_NONE, SCR_SSD1306, SCR_SH1106, SCR_SH1107, SCR_ST7735, SCR_ST7789, SCR_ILI9341, SCR_ST7796, SCR_MODEL_COUNT
};

struct ScreenModelInfo {
  const char *name;
  bool oled;          // black and white, may be on I2C; the others are color on SPI
  int16_t w, h;       // most common size, upright (the chip's own rotation 0)
  int16_t memW, memH; // the largest panel the chip can drive
  int8_t rot, inv;    // usual rotation and color inversion
  int8_t mhz;         // SPI clock that also works over loose wires
};
static const ScreenModelInfo SCREEN_MODELS[SCR_MODEL_COUNT] = {
  {"none", false, 0, 0, 0, 0, 0, 0, 0},
  {"ssd1306", true, 128, 64, 128, 64, 0, 0, 8},   // also SSD1309, SSD1315
  {"sh1106", true, 128, 64, 132, 64, 0, 0, 4},
  {"sh1107", true, 128, 128, 128, 128, 0, 0, 4},
  {"st7735", false, 128, 160, 132, 162, 1, 0, 15},
  {"st7789", false, 240, 320, 240, 320, 1, 1, 20},
  {"ili9341", false, 240, 320, 240, 320, 1, 0, 20},
  {"st7796", false, 320, 480, 320, 480, 1, 0, 20},
};

// ---------------------------------------------------------------------------
// The description
// ---------------------------------------------------------------------------
// Saved in flash as it is: when the layout changes, raise SCREEN_CONFIG_VERSION.
static const uint8_t SCREEN_CONFIG_VERSION = 1;

struct ScreenConfig {
  uint8_t version, model;             // model: a ScreenModel
  int16_t sda, scl, addr;             // I2C; addr 0 = look at 0x3C and 0x3D
  int16_t mosi, clk, cs, dc, mhz;     // SPI
  int16_t rst;                        // display reset
  int16_t bl, bllow;                  // backlight; bllow 1 = lit when the pin is low
  int16_t pwr, pwrhigh;               // power switch of the display; on when low, or high if pwrhigh is 1
  int16_t btn;                        // extra button to GND
  int16_t w, h, ox, oy;               // size, and where it starts in the chip's memory
  int16_t rot, inv;                   // quarter turns; 1 = invert the colors
  // Every pin is a GPIO number, -1 = not connected.

  bool i2c() const { return sda >= 0; }
};

enum ScreenFieldKind : uint8_t { SF_OUT, SF_IN, SF_NUMBER };  // a pin we drive, a pin we read, not a pin
struct ScreenField {
  const char *key;
  int16_t ScreenConfig::*at;
  ScreenFieldKind kind;
  int16_t lo, hi;  // numbers only
};
static const ScreenField SCREEN_FIELDS[] = {
  {"sda", &ScreenConfig::sda, SF_OUT, 0, 0},        {"scl", &ScreenConfig::scl, SF_OUT, 0, 0},
  {"addr", &ScreenConfig::addr, SF_NUMBER, 0, 0x77}, {"mosi", &ScreenConfig::mosi, SF_OUT, 0, 0},
  {"clk", &ScreenConfig::clk, SF_OUT, 0, 0},        {"cs", &ScreenConfig::cs, SF_OUT, 0, 0},
  {"dc", &ScreenConfig::dc, SF_OUT, 0, 0},          {"mhz", &ScreenConfig::mhz, SF_NUMBER, 1, 80},
  {"rst", &ScreenConfig::rst, SF_OUT, 0, 0},        {"bl", &ScreenConfig::bl, SF_OUT, 0, 0},
  {"bllow", &ScreenConfig::bllow, SF_NUMBER, 0, 1}, {"pwr", &ScreenConfig::pwr, SF_OUT, 0, 0},
  {"pwrhigh", &ScreenConfig::pwrhigh, SF_NUMBER, 0, 1}, {"btn", &ScreenConfig::btn, SF_IN, 0, 0},
  {"w", &ScreenConfig::w, SF_NUMBER, 64, 480},      {"h", &ScreenConfig::h, SF_NUMBER, 64, 480},
  {"ox", &ScreenConfig::ox, SF_NUMBER, 0, 480},     {"oy", &ScreenConfig::oy, SF_NUMBER, 0, 480},
  {"rot", &ScreenConfig::rot, SF_NUMBER, 0, 3},     {"inv", &ScreenConfig::inv, SF_NUMBER, 0, 1},
};

// ---------------------------------------------------------------------------
// Which pins may be used
// ---------------------------------------------------------------------------
static constexpr uint64_t pinBit(int pin) { return pin >= 0 && pin < 64 ? 1ULL << pin : 0; }
static constexpr uint64_t pinRange(int a, int b) { return a > b ? 0 : pinBit(a) | pinRange(a + 1, b); }

struct ChipPins {
  uint64_t all;        // GPIO numbers that exist
  uint64_t inputOnly;  // can't drive anything, and have no pull-up resistor
  uint64_t flash;      // the flash memory with this firmware hangs on these
  uint64_t usb;
  uint64_t strapping;  // decides at power-on how the chip starts: a display that holds it high can stop it
  uint64_t console;    // serial console, if it is not on the USB pins
  int8_t ownButton;    // the board's button (PAIR_BUTTON_PIN), -1 = none
};
// From the datasheets' pin tables. screen.cpp fills in console and ownButton.
static constexpr ChipPins PINS_ESP32 = {
  pinRange(0, 19) | pinRange(21, 23) | pinRange(25, 27) | pinRange(32, 39), pinRange(34, 39), pinRange(6, 11), 0,
  pinBit(12), 0, -1};
static constexpr ChipPins PINS_ESP32S3 = {
  pinRange(0, 21) | pinRange(26, 48), 0, pinRange(26, 32), pinRange(19, 20), pinRange(45, 46), 0, -1};
static constexpr ChipPins PINS_ESP32C3 = {pinRange(0, 21), 0, pinRange(11, 17), pinRange(18, 19), 0, 0, -1};
static constexpr ChipPins PINS_ESP32C6 = {pinRange(0, 30), 0, pinRange(24, 30), pinRange(12, 13), 0, 0, -1};

// Why `pin` can't be used, or nullptr if it can. The own button is off limits
// because pressing it proves that somebody is at the board (see
// otaOwnerPresent): a display on that pin could press it from the inside.
static inline const char *pinProblem(const ChipPins &c, int pin, bool output) {
  const uint64_t b = pinBit(pin);
  if (!(c.all & b)) return "is not a pin of this chip";
  if (c.flash & b) return "is used by the flash memory";
  if (c.usb & b) return "is used by USB";
  if (c.console & b) return "is used by the serial console";
  if (pin == c.ownButton) return "is the board's own button";
  if (output && (c.inputOnly & b)) return "is input only";
  return nullptr;
}

// ---------------------------------------------------------------------------
// Reading and checking a description
// ---------------------------------------------------------------------------
static const int16_t SCREEN_MIN_ACROSS = 126, SCREEN_MIN_DOWN = 64;  // room for the text (screen_draw.h)

static inline void screenConfigClear(ScreenConfig &c) {
  memset(&c, 0, sizeof(c));
  c.version = SCREEN_CONFIG_VERSION;
  for (const auto &f : SCREEN_FIELDS) c.*f.at = f.kind == SF_NUMBER ? 0 : -1;
}

// Where the common smaller panels start in their chip's memory.
static inline void screenOffsets(uint8_t model, int16_t w, int16_t h, int16_t &ox, int16_t &oy) {
  ox = oy = 0;
  if (model == SCR_SH1106 && w == 128) ox = 2;
  else if (model == SCR_SH1107 && w == 64) ox = 32;
  else if (model == SCR_ST7735 && w == 80 && h == 160) { ox = 26; oy = 1; }
  else if (model == SCR_ST7789 && w == 135 && h == 240) { ox = 52; oy = 40; }
  else if (model == SCR_ST7789 && w == 170 && h == 320) ox = 35;
}

// True if the bridge can use this. Otherwise `err` says why not.
static inline bool screenConfigValid(const ScreenConfig &c, const ChipPins &chip, char *err, size_t cap) {
  if (c.version != SCREEN_CONFIG_VERSION || c.model >= SCR_MODEL_COUNT) { snprintf(err, cap, "unknown screen"); return false; }
  if (c.model == SCR_NONE) return true;
  const ScreenModelInfo &m = SCREEN_MODELS[c.model];
  const bool spi = c.mosi >= 0 || c.clk >= 0 || c.cs >= 0 || c.dc >= 0;
  if (c.sda >= 0 || c.scl >= 0) {
    if (!m.oled) { snprintf(err, cap, "%s needs SPI pins: mosi, clk, dc", m.name); return false; }
    if (spi) { snprintf(err, cap, "give either sda and scl, or mosi, clk and dc"); return false; }
    if (c.sda < 0 || c.scl < 0) { snprintf(err, cap, "needs both sda and scl"); return false; }
  } else if (c.mosi < 0 || c.clk < 0 || c.dc < 0) {
    snprintf(err, cap, m.oled ? "needs sda and scl (I2C), or mosi, clk and dc (SPI)" : "needs mosi, clk and dc");
    return false;
  }
  uint64_t used = 0;
  for (const auto &f : SCREEN_FIELDS) {
    const int16_t v = c.*f.at;
    if (f.kind == SF_NUMBER) {
      if (v < f.lo || v > f.hi) { snprintf(err, cap, "%s must be %d-%d", f.key, f.lo, f.hi); return false; }
      continue;
    }
    if (v == -1) continue;
    if (const char *why = pinProblem(chip, v, f.kind == SF_OUT)) {
      snprintf(err, cap, "%s: GPIO %d %s", f.key, v, why);
      return false;
    }
    if (used & pinBit(v)) { snprintf(err, cap, "GPIO %d is used twice", v); return false; }
    used |= pinBit(v);
  }
  if (c.addr != 0 && c.addr < 8) { snprintf(err, cap, "addr must be 0x08-0x77, or 0 to look for it"); return false; }
  if (c.w + c.ox > m.memW || c.h + c.oy > m.memH || (m.oled && (c.h % 8 || c.oy % 8 || c.w % 4))) {
    snprintf(err, cap, "%dx%d at %d,%d does not fit a %s", c.w, c.h, c.ox, c.oy, m.name);
    return false;
  }
  const int16_t across = c.rot & 1 ? c.h : c.w, down = c.rot & 1 ? c.w : c.h;
  if (across < SCREEN_MIN_ACROSS || down < SCREEN_MIN_DOWN) {
    snprintf(err, cap, "too small this way round: %dx%d, needs %dx%d", across, down, SCREEN_MIN_ACROSS, SCREEN_MIN_DOWN);
    return false;
  }
  return true;
}

// "ssd1306 sda=21 scl=22 ...", changing `text`. What is left out gets the
// usual value for that display.
static inline bool screenConfigParse(ScreenConfig &c, char *text, const ChipPins &chip, char *err, size_t cap) {
  screenConfigClear(c);
  bool haveOffset = false;
  int words = 0;
  for (char *save = nullptr, *w = strtok_r(text, " \t\r\n", &save); w; w = strtok_r(nullptr, " \t\r\n", &save)) {
    if (words++ == 0) {
      for (uint8_t i = 1; i < SCR_MODEL_COUNT; i++)
        if (!strcmp(w, SCREEN_MODELS[i].name)) c.model = i;
      if (c.model == SCR_NONE) { snprintf(err, cap, "unknown display %.16s", w); return false; }
      const ScreenModelInfo &m = SCREEN_MODELS[c.model];
      c.w = m.w; c.h = m.h; c.rot = m.rot; c.inv = m.inv; c.mhz = m.mhz;
      continue;
    }
    char *eq = strchr(w, '=');
    const ScreenField *field = nullptr;
    if (eq) {
      *eq = 0;
      for (const auto &f : SCREEN_FIELDS)
        if (!strcmp(w, f.key)) field = &f;
    }
    if (!field) { snprintf(err, cap, "unknown setting %.16s", w); return false; }
    char *end;
    const bool hex = eq[1] == '0' && eq[2] == 'x';
    const long v = strtol(eq + 1, &end, hex ? 16 : 10);
    if (end == eq + 1 || *end || v < -1 || v > 999) {
      snprintf(err, cap, "%s needs a number", field->key);
      return false;
    }
    c.*field->at = (int16_t)v;
    if (field->at == &ScreenConfig::ox || field->at == &ScreenConfig::oy) haveOffset = true;
  }
  if (words == 0) { snprintf(err, cap, "name the display"); return false; }
  if (!haveOffset) screenOffsets(c.model, c.w, c.h, c.ox, c.oy);
  return screenConfigValid(c, chip, err, cap);
}

// The same text again, with every value that matters for this display.
static inline void screenConfigText(char *out, size_t cap, const ScreenConfig &c) {
  size_t n = (size_t)snprintf(out, cap, "%s", SCREEN_MODELS[c.model < SCR_MODEL_COUNT ? c.model : 0].name);
  if (c.model == SCR_NONE) return;
  for (const auto &f : SCREEN_FIELDS) {
    const bool i2cOnly = f.at == &ScreenConfig::sda || f.at == &ScreenConfig::scl || f.at == &ScreenConfig::addr;
    const bool spiOnly = f.at == &ScreenConfig::mosi || f.at == &ScreenConfig::clk || f.at == &ScreenConfig::cs ||
                         f.at == &ScreenConfig::dc || f.at == &ScreenConfig::mhz;
    if (c.i2c() ? spiOnly : i2cOnly) continue;
    if (n >= cap) return;
    n += (size_t)snprintf(out + n, cap - n, " %s=%d", f.key, c.*f.at);
  }
}

// Something allowed that often goes wrong, or nullptr.
static inline const char *screenConfigWarning(const ScreenConfig &c, const ChipPins &chip) {
  for (const auto &f : SCREEN_FIELDS)
    if (f.kind == SF_OUT && (chip.strapping & pinBit(c.*f.at)))
      return "if the board no longer starts with the screen connected, use other pins than 12 (ESP32), 45 or 46 (S3)";
  if (chip.inputOnly & pinBit(c.btn)) return "the button's pin has no pull-up: it needs a 10k resistor to 3.3 V";
  return nullptr;
}
