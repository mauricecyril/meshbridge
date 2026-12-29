// screen.cpp: the bridge's button and, on boards that have one, its screen.
//
// What is shown and what a press does is decided in screen_logic.h; this file
// reads the button, collects the bridge's state, draws the page when it
// changed and carries out what was chosen. Everything runs on the loop task.
// Changes go through handleCommand(), so the button obeys the same checks as
// the app and the console, and both of those see the change.

#include "bridge.h"
#include "config.h"
#include "ota.h"
#include "platform.h"

#if PLATFORM_ESP32 && SCREEN_TYPE != SCREEN_NONE
#define HAS_SCREEN 1
#else
#define HAS_SCREEN 0
#endif

// ---------------------------------------------------------------------------
// Buttons: the board's own, and one that was wired together with a screen
// ---------------------------------------------------------------------------
struct Press {
  ButtonEvent event;
  bool own;  // on the board's own button
};

static ButtonWatch s_button, s_extraButton;
static int s_extraPin = -1;
static bool s_extraReleased = false;  // seen up: a wrongly wired pin that is always low presses nothing

static Press readButtons(uint32_t now) {
#if PAIR_BUTTON_PIN >= 0
  const ButtonEvent own = s_button.update(hwButtonPressed(PAIR_BUTTON_PIN), now);
  if (own != BUTTON_NONE) return {own, true};
#endif
  if (s_extraPin >= 0) {
    const bool down = hwButtonPressed(s_extraPin);
    s_extraReleased |= !down;
    if (s_extraReleased) return {s_extraButton.update(down, now), false};
  }
  return {BUTTON_NONE, false};
}

static void beginButton() {
#if POWER_HOLD_PIN >= 0
  pinMode(POWER_HOLD_PIN, OUTPUT);
  digitalWrite(POWER_HOLD_PIN, HIGH);
#endif
#if PAIR_BUTTON_PIN >= 0
  hwButtonBegin(PAIR_BUTTON_PIN);
#endif
}

// Opens the pairing window. The board's own button also proves that somebody
// is at the board, which allows an update the bridge can't verify (see
// OTA_OWNER_MINUTES in config.h). A wired button doesn't: its pin is set from
// the phone app, so a phone could make it look pressed.
static void pairByButton(bool own) {
  openPairingWindow(PAIRING_WINDOW_SECONDS, true);
  if (own) otaOwnerPresent();
}

// Keeps firmware that is still on trial after an update. True if it is kept.
static bool keepFirmware() {
  char cmd[] = "ota confirm";
  handleCommand(cmd, TO_SERIAL);
  return otaTrialSeconds() == 0;
}

// ---------------------------------------------------------------------------
// Without a (working) screen: hold = let a phone pair, and keep new firmware
// ---------------------------------------------------------------------------
// The board's light, if it has one: blinks while new firmware waits to be
// kept, stays on for 2 s once it is, and is left alone otherwise.
static void trialLight(uint32_t now) {
#if PLATFORM_ESP32 && defined(LED_BUILTIN)
  enum : uint8_t { IDLE, BLINKING, KEPT };
  static uint8_t state = IDLE;
  static bool lit = false;
  static uint32_t since = 0;
  const bool trial = otaTrialSeconds() > 0;
  if (state == IDLE) {
    if (!trial) return;
    pinMode(LED_BUILTIN, OUTPUT);
    state = BLINKING;
  }
  if (state == BLINKING && !trial) {
    state = KEPT;
    since = now;
    digitalWrite(LED_BUILTIN, HIGH);
  } else if (state == BLINKING && now - since >= 500) {
    since = now;
    lit = !lit;
    digitalWrite(LED_BUILTIN, lit ? HIGH : LOW);
  } else if (state == KEPT && now - since >= 2000) {
    digitalWrite(LED_BUILTIN, LOW);
    pinMode(LED_BUILTIN, INPUT);  // off, also where LOW lights it
    state = IDLE;
  }
#else
  (void)now;
#endif
}

static void pollWithoutScreen(uint32_t now) {
  const Press p = readButtons(now);
  if (p.event == BUTTON_HOLD) {
    if (otaTrialSeconds()) keepFirmware();
    pairByButton(p.own);
  }
  trialLight(now);
}

#if !HAS_SCREEN
void screenBegin() { beginButton(); }
void screenPoll(uint32_t now) { pollWithoutScreen(now); }
void screenEnd() {}
void screenCommand(int, char **, uint8_t replyTo) { out(replyTo, "err screen this firmware has no screen support"); }
void screenStatusLine(uint8_t) {}

#else
// ===========================================================================
// The screen
// ===========================================================================
#define LGFX_USE_V1
#if SCREEN_TYPE == SCREEN_M5_COLOR
// Only look for the screens of the board we are built for.
#if defined(ARDUINO_M5STACK_ATOMS3)
#define LGFX_M5ATOMS3
#elif defined(ARDUINO_M5STACK_CORE)
#define LGFX_M5STACK
#else
#define LGFX_M5STICK_C
#endif
#endif
#include <LovyanGFX.hpp>
#if SCREEN_TYPE == SCREEN_M5_COLOR
#include <LGFX_AUTODETECT.hpp>
#endif
#include "screen_config.h"
#include "screen_draw.h"

static lgfx::LGFX_Device *s_lcd = nullptr;  // the screen in use, nullptr = none
static uint8_t s_rotation = 0;              // that makes it upright

// ---------------------------------------------------------------------------
// Screens that are part of the board
// ---------------------------------------------------------------------------
#if SCREEN_TYPE == SCREEN_M5STICK
// 64x128 SH1107 on SPI. Start-up commands as in U8g2's SH1107_64X128 driver,
// which M5Stack's own M5Stick examples use; LovyanGFX's are for other modules
// (they would show the picture shifted).
struct PanelM5Stick : public lgfx::Panel_SH110x {
  const uint8_t *getInitCommands(uint8_t listno) const override {
    static constexpr uint8_t list[] = {
      0xAE,        // off
      0xDC, 0x00,  // start line
      0x81, 0x2F,  // contrast
      0x20,        // page addressing
      0xA0, 0xC0,  // scan directions
      0xA8, 0x7F,  // 128 lines
      0xD3, 0x60,  // display offset
      0xD5, 0x51,  // clock
      0xD9, 0x22,  // pre-charge
      0xDB, 0x35,  // VCOM level
      0xDA, 0x12,  // COM pins
      0xA4,        // show the memory
      0xAF,        // on
      0xFF, 0xFF,  // end of list
    };
    return listno == 0 ? list : nullptr;
  }
};

class Screen : public lgfx::LGFX_Device {
 public:
  Screen() {
    auto b = m_bus.config();
    b.spi_host = SPI2_HOST;
    b.spi_mode = 0;
    b.freq_write = 8000000;
    b.spi_3wire = true;
    b.dma_channel = SPI_DMA_CH_AUTO;
    b.pin_sclk = 18;
    b.pin_mosi = 23;
    b.pin_miso = -1;
    b.pin_dc = 27;
    m_bus.config(b);
    m_panel.setBus(&m_bus);
    auto p = m_panel.config();
    p.pin_cs = 14;
    p.pin_rst = 33;
    p.panel_width = 64;
    p.panel_height = 128;
    p.memory_width = 64;
    p.memory_height = 128;
    p.readable = false;
    p.bus_shared = false;
    m_panel.config(p);
    setPanel(&m_panel);
  }
  static const uint8_t ROTATION = 3;  // landscape, as in M5Stack's examples

 private:
  lgfx::Bus_SPI m_bus;
  PanelM5Stick m_panel;
};

#elif SCREEN_TYPE == SCREEN_M5_COLOR
class Screen : public LGFX {
 public:
#if defined(ARDUINO_M5STACK_ATOMS3)
  static const uint8_t ROTATION = 0;  // square
#else
  static const uint8_t ROTATION = 1;  // Core, and sticks: landscape
#endif
};
#endif

#if SCREEN_TYPE != SCREEN_WIRED
static bool startBuiltIn() {
  static Screen screen;
  if (!screen.init()) return false;
  s_lcd = &screen;
  s_rotation = Screen::ROTATION;
  return true;
}
#endif

// ---------------------------------------------------------------------------
// Screens somebody wired to the board (screen_config.h)
// ---------------------------------------------------------------------------
#if SCREEN_TYPE == SCREEN_WIRED || SCREEN_TYPE == SCREEN_M5_COLOR
#define WIRED_SCREEN 1

#if CONFIG_IDF_TARGET_ESP32
static constexpr ChipPins CHIP = PINS_ESP32;
#elif CONFIG_IDF_TARGET_ESP32S3
static constexpr ChipPins CHIP = PINS_ESP32S3;
#elif CONFIG_IDF_TARGET_ESP32C3
static constexpr ChipPins CHIP = PINS_ESP32C3;
#elif CONFIG_IDF_TARGET_ESP32C6
static constexpr ChipPins CHIP = PINS_ESP32C6;
#else
#error "Add this chip's pins to screen_config.h, or set SCREEN_TYPE to SCREEN_NONE in config.h."
#endif
static_assert((CHIP.all & ~(uint64_t)SOC_GPIO_VALID_GPIO_MASK) == 0, "screen_config.h lists pins this chip does not have");
static_assert((CHIP.all & ~CHIP.inputOnly & ~(uint64_t)SOC_GPIO_VALID_OUTPUT_GPIO_MASK) == 0,
              "screen_config.h lists input-only pins as outputs");

static ChipPins boardPins() {
  ChipPins c = CHIP;
#if !(defined(ARDUINO_USB_CDC_ON_BOOT) && ARDUINO_USB_CDC_ON_BOOT)
  c.console = pinBit(TX) | pinBit(RX);
#endif
  c.ownButton = PAIR_BUTTON_PIN;
  return c;
}

static ScreenConfig s_wired;           // what is set; model SCR_NONE = nothing
static const char *s_wiredState = "none";  // ok, not_found, no_memory, crashed

// A wrong pin can crash or hang the chip while the screen starts. This note
// survives the restart that follows (not a power loss), and the screen is then
// left out once, so that the bridge comes up and the pins can be corrected.
static const uint32_t STARTING = 0x5343524E;  // "SCRN"
RTC_NOINIT_ATTR static uint32_t s_starting;

// Start-up commands as in U8g2's driver for SH1106 128x64 modules.
struct PanelSH1106 : public lgfx::Panel_SH110x {
  const uint8_t *getInitCommands(uint8_t listno) const override {
    static constexpr uint8_t list[] = {
      0xAE,        // off
      0xD5, 0x80,  // clock
      0xA8, 0x3F,  // 64 lines
      0xD3, 0x00,  // display offset
      0x40,        // start line
      0xA1, 0xC8,  // scan directions
      0xDA, 0x12,  // COM pins
      0x81, 0xCF,  // contrast
      0xD9, 0xF1,  // pre-charge
      0xDB, 0x40,  // VCOM level
      0xA4,        // show the memory
      0xAF,        // on
      0xFF, 0xFF,  // end of list
    };
    return listno == 0 ? list : nullptr;
  }
};

static lgfx::Panel_Device *makePanel(uint8_t model) {
  switch (model) {
    case SCR_SSD1306: return new lgfx::Panel_SSD1306();
    case SCR_SH1106: return new PanelSH1106();
    case SCR_SH1107: return new lgfx::Panel_SH110x();
    case SCR_ST7735: return new lgfx::Panel_ST7735S();
    case SCR_ST7789: return new lgfx::Panel_ST7789();
    case SCR_ILI9341: return new lgfx::Panel_ILI9341();
    case SCR_ST7796: return new lgfx::Panel_ST7796();
    default: return nullptr;
  }
}

class WiredScreen : public lgfx::LGFX_Device {
 public:
  // `addr`: the I2C address to use. The panel is made once and never freed.
  bool start(const ScreenConfig &c, uint8_t addr) {
    const ScreenModelInfo &m = SCREEN_MODELS[c.model];
    if (!m_panel) m_panel = makePanel(c.model);
    if (!m_panel) return false;
    if (c.i2c()) {
      auto b = m_i2c.config();
      b.i2c_port = 0;
      b.freq_write = b.freq_read = 400000;
      b.pin_sda = c.sda;
      b.pin_scl = c.scl;
      b.i2c_addr = addr;
      m_i2c.config(b);
      m_panel->setBus(&m_i2c);
    } else {
      auto b = m_spi.config();
      b.spi_host = SPI2_HOST;
      b.spi_mode = c.model == SCR_ST7789 && c.cs < 0 ? 3 : 0;  // modules without CS need mode 3
      b.freq_write = (uint32_t)c.mhz * 1000000;
      b.spi_3wire = true;
      b.dma_channel = SPI_DMA_CH_AUTO;
      b.pin_sclk = c.clk;
      b.pin_mosi = c.mosi;
      b.pin_miso = -1;
      b.pin_dc = c.dc;
      m_spi.config(b);
      m_panel->setBus(&m_spi);
    }
    auto p = m_panel->config();
    p.pin_cs = c.cs;
    p.pin_rst = c.rst;
    p.memory_width = m.memW;
    p.memory_height = m.memH;
    p.panel_width = c.w;
    p.panel_height = c.h;
    p.offset_x = c.ox;
    p.offset_y = c.oy;
    p.offset_rotation = c.model == SCR_SSD1306 ? 2 : 0;  // LovyanGFX starts these the other way up
    p.invert = c.inv != 0;
    p.readable = false;
    p.bus_shared = false;
    m_panel->config(p);
    if (c.bl >= 0) {
      auto l = m_light.config();
      l.pin_bl = c.bl;
      l.invert = c.bllow != 0;
      m_light.config(l);
      m_panel->light(&m_light);
    }
    setPanel(m_panel);
    return init();
  }

 private:
  lgfx::Panel_Device *m_panel = nullptr;
  lgfx::Bus_I2C m_i2c;
  lgfx::Bus_SPI m_spi;
  lgfx::Light_PWM m_light;
};

static void loadWired() {
  char err[80];
  const ChipPins pins = boardPins();
  if (hwLoadScreen(&s_wired, sizeof(s_wired)) && screenConfigValid(s_wired, pins, err, sizeof(err))) return;
  char text[] = SCREEN_WIRED_DEFAULT;
  screenConfigClear(s_wired);
  if (text[0] && !screenConfigParse(s_wired, text, pins, err, sizeof(err))) {
    out(TO_SERIAL, "SCREEN_WIRED_DEFAULT in config.h: %s", err);
    screenConfigClear(s_wired);
  }
}

static void startWired() {
  loadWired();
  if (s_wired.model == SCR_NONE) return;
  if (s_wired.btn >= 0) {
    s_extraPin = s_wired.btn;
    hwButtonBegin(s_extraPin);
  }
  if (s_starting == STARTING) {
    s_starting = 0;
    s_wiredState = "crashed";
    out(TO_SERIAL, "the bridge restarted while its screen was starting: left out this time, check its pins (screen)");
    return;
  }
  s_starting = STARTING;
  if (s_wired.pwr >= 0) {
    pinMode(s_wired.pwr, OUTPUT);
    digitalWrite(s_wired.pwr, s_wired.pwrhigh ? HIGH : LOW);
    delay(20);
  }
  static WiredScreen screen;
  bool found;
  if (!s_wired.i2c()) found = screen.start(s_wired, 0);  // SPI screens don't answer: can't be checked
  else if (s_wired.addr) found = screen.start(s_wired, (uint8_t)s_wired.addr);
  else found = screen.start(s_wired, 0x3C) || screen.start(s_wired, 0x3D);
  if (found) {
    s_lcd = &screen;
    s_rotation = (uint8_t)s_wired.rot;
    s_wiredState = "ok";
  } else {
    s_starting = 0;
    s_wiredState = "not_found";
  }
}
#else
#define WIRED_SCREEN 0
#endif

// ---------------------------------------------------------------------------
// Showing the pages
// ---------------------------------------------------------------------------
static LGFX_Sprite s_canvas;
static ScreenUi s_ui;
static ScreenPage s_shown;   // what is on the screen now
static bool s_lit = false, s_redraw = true;

static void applyOptions() {
  s_lcd->setBrightness(screenBrightness(g_settings));
  s_lcd->setRotation((uint8_t)((s_rotation + (g_settings.screenFlip ? 2 : 0)) & 3));
  s_redraw = true;
}

static void light(bool on) {
  if (on == s_lit) return;
  s_lit = on;
  if (on) {
    s_lcd->wakeup();
    applyOptions();
  } else {
    s_lcd->setBrightness(0);
    s_lcd->sleep();
  }
}

void screenBegin() {
  beginButton();
#if SCREEN_TYPE != SCREEN_WIRED
  startBuiltIn();
#endif
#if WIRED_SCREEN
  if (!s_lcd) startWired();
#endif
  if (!s_lcd) { out(TO_SERIAL, "no screen"); return; }
  applyOptions();
  s_canvas.setColorDepth(1);
  if (!s_canvas.createSprite(s_lcd->width(), s_lcd->height())) {
    out(TO_SERIAL, "not enough memory for the screen");
    s_lcd = nullptr;
#if WIRED_SCREEN
    s_starting = 0;
    s_wiredState = "no_memory";
#endif
    return;
  }
  s_lit = true;
  s_ui.begin(millis());
}

void screenEnd() {
  if (s_lcd) light(false);
}

// ---------------------------------------------------------------------------
// "screen ..." commands
// ---------------------------------------------------------------------------
// "screen builtin", "screen none", or
// "screen <display> state=<ok|not_found|no_memory|crashed> sda=.. scl=.. ..."
void screenStatusLine(uint8_t to) {
#if WIRED_SCREEN
  if (!s_lcd || !strcmp(s_wiredState, "ok")) {
    char text[180];
    screenConfigText(text, sizeof(text), s_wired);
    if (s_wired.model == SCR_NONE) { out(to, "screen none"); return; }
    const char *pins = strchr(text, ' ');
    out(to, "screen %s state=%s%s", SCREEN_MODELS[s_wired.model].name, s_wiredState, pins ? pins : "");
    return;
  }
#endif
  out(to, "screen builtin");
}

#if WIRED_SCREEN
static void restartWithScreen(uint8_t replyTo) {
  s_starting = 0;  // a fresh try
  out(replyTo, "ok screen (restarting)");
  bridgeReboot("restart");
}
#endif

void screenCommand(int argc, char **argv, uint8_t replyTo) {
  if (argc < 2) { screenStatusLine(replyTo); out(replyTo, "ok screen"); return; }
#if WIRED_SCREEN
  if (s_lcd && strcmp(s_wiredState, "ok") != 0) {
    out(replyTo, "err screen this board uses its own screen");
    return;
  }
  // The new screen starts with a restart, and that would undo such firmware.
  if (otaTrialSeconds()) { out(replyTo, "err screen the new firmware is not confirmed yet (ota confirm first)"); return; }
  if (!strcmp(argv[1], "set") && argc > 2) {
    // The words were split by handleCommand, the last ones left together.
    char text[200] = "";
    for (int i = 2; i < argc; i++) {
      strlcat(text, argv[i], sizeof(text));
      strlcat(text, " ", sizeof(text));
    }
    ScreenConfig c;
    char err[90];
    const ChipPins pins = boardPins();
    if (!screenConfigParse(c, text, pins, err, sizeof(err))) { out(replyTo, "err screen %s", err); return; }
    if (const char *w = screenConfigWarning(c, pins)) out(replyTo, "log warning: %s", w);
    hwSaveScreen(&c, sizeof(c));
    restartWithScreen(replyTo);
    return;
  }
  if (!strcmp(argv[1], "off")) {
    ScreenConfig c;
    screenConfigClear(c);
    hwSaveScreen(&c, sizeof(c));
    restartWithScreen(replyTo);
    return;
  }
  if (!strcmp(argv[1], "default")) {
    hwEraseScreen();
    restartWithScreen(replyTo);
    return;
  }
  out(replyTo, "err screen usage: screen | screen set <display> <pin>=<gpio>... | screen off | screen default");
#else
  out(replyTo, "err screen this board uses its own screen");
#endif
}

// ---------------------------------------------------------------------------
// The loop
// ---------------------------------------------------------------------------
static void collect(BridgeView &v) {
  v = {};
  v.mode = radiosMode();
  for (uint8_t r = 0; r < 2; r++) {
    radioView((RadioId)r, v.radio[r]);
    v.queued[r] = relayQueued((RadioId)r);
  }
  v.sent[RADIO_MT] = g_stats.toMt + g_stats.ptBtoA;
  v.sent[RADIO_MC] = g_stats.toMc + g_stats.ptAtoB;
  v.lastSent[RADIO_MT] = g_stats.lastToMt;
  v.lastSent[RADIO_MC] = g_stats.lastToMc;
  v.dropped = g_stats.dropped;
  phoneView(v.phone);
#if !SCREEN_SHOW_PASSKEY
  v.phone.passkey = NO_PIN;
#endif
  v.otaPercent = otaPercent();
  v.trialLeft = otaTrialSeconds();
  v.deviceName = g_deviceName;
  v.version = FW_VERSION;
  v.board = otaBoard();
  v.bootReason = g_bootReason;
  v.freeHeap = hwFreeHeap();
  v.uptime = millis() / 1000;
}

static void act(const ScreenAction &a, bool ownButton, uint32_t now) {
  char cmd[40];
  switch (a.kind) {
    case ACT_NONE:
      break;
    case ACT_PAIR_PHONE:
      pairByButton(ownButton);
      break;
    case ACT_RECONNECT:
      snprintf(cmd, sizeof(cmd), "reconnect");
      handleCommand(cmd, TO_SERIAL);
      s_ui.toast("Reconnecting to", "both radios", now);
      break;
    case ACT_TEST: {
      const bool mt = radioReady(RADIO_MT), mc = radioReady(RADIO_MC);
      if (!g_settings.pairs.n) { s_ui.toast("Not sent: no", "channels bridged", now); break; }
      snprintf(cmd, sizeof(cmd), "test");
      handleCommand(cmd, TO_SERIAL);
      if (mt && mc) s_ui.toast("Test message sent", "to both radios", now);
      else if (mt || mc) s_ui.toast("Sent to one radio;", "other isn't ready", now);
      else s_ui.toast("Not sent: radios", "aren't ready", now);
      break;
    }
    case ACT_RESTART:
      // Any restart undoes firmware that is still on trial. Someone who got
      // through the menu to here has seen it work: keep it.
      if (otaTrialSeconds()) keepFirmware();
      bridgeReboot("restart");
      break;
    case ACT_SET_TUNABLE:
      snprintf(cmd, sizeof(cmd), "set %s %u", TUNABLES[a.id].key, (unsigned)a.value);
      handleCommand(cmd, TO_SERIAL);
      s_ui.toast("Saved", "", now);
      break;
    case ACT_KEEP_FIRMWARE:
      if (keepFirmware()) s_ui.toast("New firmware kept", "", now);
      else s_ui.toast("Could not keep it;", "try the phone app", now);
      break;
    case ACT_SCREEN_OPTIONS:
      g_settings.screenOff = a.options.off;
      g_settings.screenBright = a.options.bright;
      g_settings.screenFlip = a.options.flip;
      saveSettings();
      applyOptions();
      break;
  }
}

void screenPoll(uint32_t now) {
  if (!s_lcd) { pollWithoutScreen(now); return; }
  const Press press = readButtons(now);
  static uint32_t last = 0;
  if (press.event == BUTTON_NONE && now - last < 200) return;
  last = now;

  BridgeView v;
  collect(v);
  const ScreenAction a = s_ui.update(press.event, v, g_settings, now);
  if (a.kind != ACT_NONE) {
    act(a, press.own, now);
    collect(v);
  }
  light(s_ui.awake());
  if (!s_lit) return;

  ScreenPage p;
  s_ui.page(p, v, g_settings, now);
  if (!s_redraw && p == s_shown) return;
  s_redraw = false;
  s_shown = p;
  drawScreenPage(s_canvas, p);
  s_canvas.pushSprite(s_lcd, 0, 0);
  s_lcd->display();
#if WIRED_SCREEN
  s_starting = 0;  // it works
#endif
}
#endif
