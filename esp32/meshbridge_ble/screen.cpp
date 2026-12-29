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

static ButtonWatch s_button;

static ButtonEvent readButton(uint32_t now) {
#if PAIR_BUTTON_PIN >= 0
  return s_button.update(hwButtonPressed(PAIR_BUTTON_PIN), now);
#else
  (void)now;
  return BUTTON_NONE;
#endif
}

static void beginButton() {
#if PAIR_BUTTON_PIN >= 0
  hwButtonBegin(PAIR_BUTTON_PIN);
#endif
}

// A hand on the board: opens the pairing window, and allows an update the
// bridge can't verify (see OTA_OWNER_MINUTES in config.h).
static void pairByButton() {
  openPairingWindow(PAIRING_WINDOW_SECONDS, true);
  otaOwnerPresent();
}

#if SCREEN_TYPE == SCREEN_NONE || !PLATFORM_ESP32
// ===========================================================================
// No screen: holding the button opens the pairing window, nothing else.
// ===========================================================================
void screenBegin() { beginButton(); }
void screenPoll(uint32_t now) {
  if (readButton(now) == BUTTON_HOLD) pairByButton();
}
void screenEnd() {}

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
#include "screen_draw.h"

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

#elif SCREEN_TYPE == SCREEN_SSD1306
class Screen : public lgfx::LGFX_Device {
 public:
  Screen() {
    auto b = m_bus.config();
    b.i2c_port = 0;
    b.freq_write = 400000;
    b.freq_read = 400000;
    b.pin_sda = SCREEN_SDA;
    b.pin_scl = SCREEN_SCL;
    b.i2c_addr = 0x3C;
    m_bus.config(b);
    m_panel.setBus(&m_bus);
    auto p = m_panel.config();
    p.pin_rst = SCREEN_RST;
    p.readable = false;
    p.bus_shared = false;
    m_panel.config(p);
    setPanel(&m_panel);
  }
  static const uint8_t ROTATION = SCREEN_ROTATION;

 private:
  lgfx::Bus_I2C m_bus;
  lgfx::Panel_SSD1306 m_panel;
};

#else
class Screen : public LGFX {
 public:
#if defined(ARDUINO_M5STACK_CORE)
  static const uint8_t ROTATION = 1;
#elif defined(ARDUINO_M5STACK_ATOMS3)
  static const uint8_t ROTATION = 0;  // square
#else
  static const uint8_t ROTATION = 1;  // sticks: landscape
#endif
};
#endif

static Screen s_lcd;
static LGFX_Sprite s_canvas(&s_lcd);
static ScreenUi s_ui;
static ScreenPage s_shown;   // what is on the screen now
static bool s_present = false, s_lit = false, s_redraw = true;

static void applyOptions() {
  s_lcd.setBrightness(screenBrightness(g_settings));
  s_lcd.setRotation((uint8_t)((Screen::ROTATION + (g_settings.screenFlip ? 2 : 0)) & 3));
  s_redraw = true;
}

static void light(bool on) {
  if (on == s_lit) return;
  s_lit = on;
  if (on) {
    s_lcd.wakeup();
    applyOptions();
  } else {
    s_lcd.setBrightness(0);
    s_lcd.sleep();
  }
}

void screenBegin() {
  beginButton();
#if SCREEN_TYPE == SCREEN_SSD1306
  if (SCREEN_POWER_PIN >= 0) {
    pinMode(SCREEN_POWER_PIN, OUTPUT);
    digitalWrite(SCREEN_POWER_PIN, LOW);
    delay(20);
  }
#endif
  if (!s_lcd.init()) { out(TO_SERIAL, "no screen found"); return; }
  applyOptions();
  s_canvas.setColorDepth(1);
  if (!s_canvas.createSprite(s_lcd.width(), s_lcd.height())) { out(TO_SERIAL, "not enough memory for the screen"); return; }
  s_present = s_lit = true;
  s_ui.begin(millis());
}

void screenEnd() {
  if (s_present) light(false);
}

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

static void act(const ScreenAction &a, uint32_t now) {
  char cmd[40];
  switch (a.kind) {
    case ACT_NONE:
      break;
    case ACT_PAIR_PHONE:
      pairByButton();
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
      if (otaTrialSeconds()) {
        snprintf(cmd, sizeof(cmd), "ota confirm");
        handleCommand(cmd, TO_SERIAL);
      }
      bridgeReboot("restart");
      break;
    case ACT_SET_TUNABLE:
      snprintf(cmd, sizeof(cmd), "set %s %u", TUNABLES[a.id].key, (unsigned)a.value);
      handleCommand(cmd, TO_SERIAL);
      s_ui.toast("Saved", "", now);
      break;
    case ACT_KEEP_FIRMWARE:
      snprintf(cmd, sizeof(cmd), "ota confirm");
      handleCommand(cmd, TO_SERIAL);
      if (otaTrialSeconds()) s_ui.toast("Could not keep it;", "try the phone app", now);
      else s_ui.toast("New firmware kept", "", now);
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
  const ButtonEvent b = readButton(now);
  if (!s_present) {  // e.g. an AtomS3 Lite: like a board without a screen
    if (b == BUTTON_HOLD) pairByButton();
    return;
  }
  static uint32_t last = 0;
  if (b == BUTTON_NONE && now - last < 200) return;
  last = now;

  BridgeView v;
  collect(v);
  const ScreenAction a = s_ui.update(b, v, g_settings, now);
  if (a.kind != ACT_NONE) {
    act(a, now);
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
  s_canvas.pushSprite(0, 0);
  s_lcd.display();
}
#endif
