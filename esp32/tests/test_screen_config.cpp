// Host test of the description of a wired screen (screen_config.h): what is
// accepted, what is refused and why, and that the text a bridge reports can
// be given back to it.
//
// Build and run: see the "screen" step in .github/workflows/ci.yml.
#include <stdlib.h>
#include "../meshbridge_ble/screen_config.h"
#include "../meshbridge_ble/settings.h"

static int s_checks = 0;
#define CHECK(x) do { s_checks++; if (!(x)) { printf("FAILED %s:%d: %s (%s)\n", __FILE__, __LINE__, #x, s_err); exit(1); } } while (0)

static char s_err[90];
static ScreenConfig s_c;

static ChipPins board(ChipPins c, int button, uint64_t console) {
  c.ownButton = (int8_t)button;
  c.console = console;
  return c;
}
static const ChipPins ESP32 = board(PINS_ESP32, 0, pinBit(1) | pinBit(3));
static const ChipPins S3 = board(PINS_ESP32S3, 0, pinBit(43) | pinBit(44));
static const ChipPins C3 = board(PINS_ESP32C3, 9, pinBit(20) | pinBit(21));
static const ChipPins C6 = board(PINS_ESP32C6, 9, pinBit(16) | pinBit(17));

static bool parse(const char *text, const ChipPins &chip = ESP32) {
  char b[256];
  snprintf(b, sizeof(b), "%s", text);
  s_err[0] = 0;
  return screenConfigParse(s_c, b, chip, s_err, sizeof(s_err));
}
static bool refused(const char *text, const char *why, const ChipPins &chip = ESP32) {
  return !parse(text, chip) && strstr(s_err, why);
}

static void testAccepted() {
  CHECK(parse("ssd1306 sda=21 scl=22"));
  CHECK(s_c.i2c() && s_c.addr == 0 && s_c.w == 128 && s_c.h == 64 && s_c.rst == -1 && s_c.btn == -1 && s_c.mosi == -1);
  CHECK(parse("ssd1306 sda=21 scl=22 addr=0x3d") && s_c.addr == 0x3D);
  CHECK(parse("sh1106 sda=8 scl=9", S3) && s_c.ox == 2);
  CHECK(parse("sh1107 sda=6 scl=7 w=64 rot=1", C6) && s_c.ox == 32);
  CHECK(parse("ssd1306 mosi=23 clk=18 cs=5 dc=16 rst=17") && !s_c.i2c());
  CHECK(parse("st7789 mosi=19 clk=18 cs=5 dc=16 rst=23 bl=4 w=135 h=240 btn=35"));
  CHECK(s_c.ox == 52 && s_c.oy == 40 && s_c.rot == 1 && s_c.inv == 1 && s_c.mhz == 20);
  CHECK(parse("st7789 mosi=19 clk=18 dc=16 w=135 h=240 ox=53 oy=40") && s_c.ox == 53);
  CHECK(parse("st7735 mosi=4 clk=5 dc=6 w=80 h=160", C3) && s_c.ox == 26 && s_c.oy == 1);
  CHECK(parse("ili9341 mosi=13 clk=14 cs=15 dc=2 bl=21"));
  CHECK(parse("st7796 mosi=11 clk=12 cs=10 dc=13", S3));
  // The defaults in config.h.
  CHECK(parse("ssd1306 sda=17 scl=18 rst=21 pwr=36", S3));
  CHECK(parse("ssd1306 sda=4 scl=15 rst=16 pwr=21"));
  CHECK(parse("ssd1306 sda=18 scl=17", S3));
}

static void testRefused() {
  CHECK(refused("", "name the display"));
  CHECK(refused("ssd1351 mosi=1", "unknown display"));
  CHECK(refused("none", "unknown display"));
  CHECK(refused("ssd1306 sda=21 scl=22 foo=1", "unknown setting foo"));
  CHECK(refused("ssd1306 sda=21 scl", "unknown setting scl"));
  CHECK(refused("ssd1306 sda= scl=22", "sda needs a number"));
  CHECK(refused("ssd1306 sda=2x scl=22", "sda needs a number"));
  CHECK(refused("ssd1306 sda=99999999999 scl=22", "sda needs a number"));
  CHECK(refused("ssd1306", "needs sda and scl"));
  CHECK(refused("ssd1306 sda=21", "both sda and scl"));
  CHECK(refused("ssd1306 sda=21 scl=22 dc=4", "either"));
  CHECK(refused("st7789 sda=21 scl=22", "needs SPI"));
  CHECK(refused("st7789 mosi=19 clk=18", "needs mosi, clk and dc"));
  CHECK(refused("ssd1306 sda=21 scl=21", "used twice"));
  CHECK(refused("ssd1306 sda=21 scl=22 btn=22", "used twice"));
  // Pins that would stop the bridge, or let a phone fake a hand on the board.
  CHECK(refused("ssd1306 sda=6 scl=22", "flash"));
  CHECK(refused("ssd1306 sda=34 scl=22", "input only"));
  CHECK(refused("ssd1306 sda=24 scl=22", "not a pin"));
  CHECK(refused("ssd1306 sda=99 scl=22", "not a pin"));
  CHECK(refused("ssd1306 sda=1 scl=22", "console"));
  CHECK(refused("ssd1306 sda=0 scl=22", "own button"));
  CHECK(refused("ssd1306 sda=21 scl=22 btn=0", "own button"));
  CHECK(refused("ssd1306 sda=6 scl=7 rst=9", "own button", C3));
  CHECK(refused("ssd1306 sda=19 scl=5", "USB", S3));
  CHECK(refused("ssd1306 sda=30 scl=5", "flash", S3));
  CHECK(refused("ssd1306 sda=12 scl=5", "USB", C6));
  // Sizes.
  CHECK(refused("ssd1306 sda=21 scl=22 h=32", "h must be"));
  CHECK(refused("sh1107 sda=21 scl=22 w=64", "too small this way round"));
  CHECK(refused("st7789 mosi=19 clk=18 dc=16 w=320 h=240", "does not fit"));
  CHECK(refused("st7789 mosi=19 clk=18 dc=16 rot=4", "rot must be"));
  CHECK(refused("st7789 mosi=19 clk=18 dc=16 mhz=0", "mhz must be"));
  CHECK(refused("ssd1306 sda=21 scl=22 addr=3", "addr must be"));
  CHECK(refused("ssd1306 sda=21 scl=22 rot=-1", "rot must be"));
}

static void testWarning() {
  CHECK(parse("ssd1306 sda=21 scl=22") && !screenConfigWarning(s_c, ESP32));
  CHECK(parse("ssd1306 sda=12 scl=22") && screenConfigWarning(s_c, ESP32));
  CHECK(parse("ssd1306 sda=21 scl=22 btn=34") && strstr(screenConfigWarning(s_c, ESP32), "resistor"));
}

// What the bridge reports can be sent back, and fits one line to the phone
// even with every value at its longest.
static void testRoundTrip() {
  const char *texts[] = {"ssd1306 sda=21 scl=22 addr=0x3c btn=35",
                         "st7789 mosi=19 clk=18 cs=5 dc=16 rst=23 bl=4 bllow=1 pwr=27 pwrhigh=1 w=135 h=240 btn=35 rot=3",
                         "st7796 mosi=19 clk=18 dc=16"};
  for (const char *t : texts) {
    CHECK(parse(t));
    const ScreenConfig first = s_c;
    char b[180];
    screenConfigText(b, sizeof(b), s_c);
    CHECK(strlen(b) + strlen("screen state=not_found ") < 199 && strlen(b) < sizeof(b) - 1);
    CHECK(parse(b) && !memcmp(&first, &s_c, sizeof(s_c)));
  }
  // Through the command line, which keeps the words after the fifth together.
  char line[] = "screen set st7789 mosi=19 clk=18 cs=5 dc=16 rst=23 w=135 h=240";
  char *argv[6], joined[200] = "";
  const int argc = tokenize(line, argv, 6);
  for (int i = 2; i < argc; i++) { strcat(joined, argv[i]); strcat(joined, " "); }
  CHECK(parse(joined) && s_c.rst == 23 && s_c.w == 135);
}

// Whatever is in flash or on the command line: no crash, and nothing that
// passes has a pin it must not have.
static void testRandom() {
  srand(1);
  const char *words[] = {"ssd1306", "st7789", "sda=", "scl=", "mosi=", "clk=", "dc=", "w=", "h=", "rot=", "=", "btn=", " ", "0x", "-1"};
  for (int i = 0; i < 200000; i++) {
    char b[200] = "";
    if (i & 1) strcat(b, i & 2 ? "ssd1306" : "st7789");
    if (i % 4 == 3) snprintf(b, sizeof(b), "ssd1306 sda=%d scl=%d", rand() % 45, rand() % 45);  // often valid
    for (int n = rand() % 8; n--;) {
      snprintf(b + strlen(b), sizeof(b) - strlen(b), "%s%s%d", rand() % 4 ? " " : "", words[(size_t)rand() % 15], rand() % 60 - 2);
    }
    if (parse(b)) {
      for (const auto &f : SCREEN_FIELDS)
        if (f.kind != SF_NUMBER && s_c.*f.at != -1) CHECK(!pinProblem(ESP32, s_c.*f.at, f.kind == SF_OUT));
    }
    uint8_t *raw = (uint8_t *)&s_c;
    for (size_t k = 0; k < sizeof(s_c); k++) raw[k] = (uint8_t)rand();
    if (i & 1) { s_c.version = SCREEN_CONFIG_VERSION; s_c.model &= 7; }
    screenConfigValid(s_c, ESP32, s_err, sizeof(s_err));
    screenConfigText(b, sizeof(b), s_c);
  }
}

int main() {
  testAccepted();
  testRefused();
  testWarning();
  testRoundTrip();
  testRandom();
  printf("PASS: %d checks\n", s_checks);
}
