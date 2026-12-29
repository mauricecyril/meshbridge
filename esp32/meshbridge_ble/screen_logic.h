// screen_logic.h: what the bridge's screen shows and what its button does.
// Plain C++ (no Arduino, no display library), so it is unit tested on the
// host (esp32/tests/test_screen_logic.cpp). screen.cpp feeds it the bridge's
// state and the button, draws the page it returns and carries out its actions.
//
// One button does everything, because many boards (the M5Stick) have just one:
//
//   short press   next screen / next menu line / next value / "no"
//   hold 1 s      status screens: let a new phone pair (same as on boards
//                 without a screen); settings: open, choose, save, "yes"
//
//   Status -> Messages -> Channels -> Phone app -> About -> Settings -> Status
//                                                              | hold
//                      Pair a phone, Relay settings, Screen, Reconnect radios,
//                      Send test message, Restart bridge, Exit
//
// Every page is a title and up to five lines of 21 characters, which fits a
// 128x64 screen with a 6x8 font. Message text is never shown, only counts.
#pragma once
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "settings.h"

static const uint8_t SCREEN_COLS = 21;
static const uint8_t SCREEN_LINES = 5;

// ---------------------------------------------------------------------------
// Button
// ---------------------------------------------------------------------------
enum ButtonEvent : uint8_t { BUTTON_NONE, BUTTON_PRESS, BUTTON_HOLD };

// Turns the pin's level into presses and holds. A hold is reported while the
// button is still down, once; a press when it is released before that.
class ButtonWatch {
 public:
  static const uint32_t DEBOUNCE_MS = 30, HOLD_MS = 1000;

  ButtonEvent update(bool down, uint32_t now) {
    if (down != m_raw) { m_raw = down; m_changed = now; }
    if (now - m_changed >= DEBOUNCE_MS && m_raw != m_down) {
      m_down = m_raw;
      if (m_down) { m_since = m_changed; m_held = false; }
      else if (!m_held) return BUTTON_PRESS;
    }
    if (m_down && m_raw && !m_held && now - m_since >= HOLD_MS) { m_held = true; return BUTTON_HOLD; }
    return BUTTON_NONE;
  }

 private:
  bool m_raw = false, m_down = false, m_held = false;
  uint32_t m_changed = 0, m_since = 0;
};

// ---------------------------------------------------------------------------
// The bridge's state, as the pages need it
// ---------------------------------------------------------------------------
struct RadioView {
  bool chosen;           // an address is set
  bool ready;
  bool pinWaiting;       // the radio waits for its pairing PIN
  const char *state;     // LinkState word: off, waiting, searching, ...
  const char *lastFail;  // code of the last failure ("" = none since it was last ready)
};

struct PhoneView {
  bool connected;         // and paired
  uint16_t pairingLeft;   // seconds the pairing window stays open (0 = closed)
  uint32_t passkey;       // NO_PIN = don't show it
  uint32_t attempts;      // phones that started pairing since the start
  uint16_t links;         // phone connections since the start, whether they got through or not
  uint16_t lastDrop;      // why the last one ended (NimBLE code), 0 = none ended yet
};

struct BridgeView {
  uint8_t mode;             // BridgeMode the radios were started in
  RadioView radio[2];       // indexed by RadioId
  uint32_t sent[2];         // messages sent into each radio's mesh
  uint32_t lastSent[2];     // millis() of the last one (meaningless while sent is 0)
  uint8_t queued[2];        // messages waiting for each radio
  uint32_t dropped;
  PhoneView phone;
  int otaPercent;           // firmware update being received: 0-100, else -1
  uint32_t trialLeft;       // new firmware not confirmed yet: seconds until it is undone, else 0
  const char *deviceName, *version, *board, *bootReason;
  uint32_t freeHeap, uptime;  // bytes, seconds
};

struct ScreenPage {
  char title[SCREEN_COLS + 1];
  char line[SCREEN_LINES][SCREEN_COLS + 1];
  int8_t selected;  // highlighted line, -1 = none
  void clear() { memset(this, 0, sizeof(*this)); selected = -1; }
  bool operator==(const ScreenPage &o) const { return memcmp(this, &o, sizeof(o)) == 0; }
};

// ---------------------------------------------------------------------------
// Words
// ---------------------------------------------------------------------------
// At most 10 characters: they stand next to the radio's name.
static inline const char *radioWord(const RadioView &r) {
  if (!r.chosen) return "not set";
  if (r.ready) return "ready";
  if (r.pinWaiting) return "needs PIN";
  static const char *const FAILS[][2] = {
    {"not_found", "not found"}, {"connect_failed", "no answer"}, {"pair_failed", "pair error"},
    {"wrong_pin", "wrong PIN"}, {"not_secure", "not secure"},    {"pin_timeout", "no PIN"},
    {"wrong_firmware", "wrong type"}, {"timeout", "timed out"},  {"link_lost", "link lost"},
    {"rebooted", "restarted"},  {"silent", "silent"},
  };
  if (!strcmp(r.state, "waiting")) {  // between two tries: say why the last one failed
    for (const auto &f : FAILS)
      if (!strcmp(r.lastFail, f[0])) return f[1];
    return "waiting";
  }
  if (!strcmp(r.state, "searching")) return "searching";
  if (!strcmp(r.state, "connecting")) return "connecting";
  if (!strcmp(r.state, "pairing")) return "pairing";
  if (!strcmp(r.state, "setup")) return "starting";
  return "off";
}

// Names short enough to leave room for the state.
static inline const char *radioShortName(uint8_t r, uint8_t mode) {
  if (mode == MODE_MT_MT) return r == RADIO_MT ? "Radio A" : "Radio B";
  return radioName((RadioId)r, MODE_MC_MT);
}

// "45s", "12m", "3h 5m", "12d 4h"
static inline void durationText(char *out, size_t cap, uint32_t s) {
  if (s < 60) snprintf(out, cap, "%us", (unsigned)s);
  else if (s < 3600) snprintf(out, cap, "%um", (unsigned)(s / 60));
  else if (s < 86400) snprintf(out, cap, "%uh %um", (unsigned)(s / 3600), (unsigned)(s / 60 % 60));
  else snprintf(out, cap, "%ud %uh", (unsigned)(s / 86400), (unsigned)(s / 3600 % 24));
}

// ---------------------------------------------------------------------------
// Settings that can be changed with the button
// ---------------------------------------------------------------------------
// The values a button press steps through (all inside the allowed range;
// other values can be set with the app or the console).
struct TunableSteps {
  const char *label;
  uint8_t n;
  uint16_t v[8];
};
static const TunableSteps TUNABLE_STEPS[TUN_COUNT] = {
  {"Msgs/min/person", 8, {2, 4, 6, 10, 20, 40, 60, 0}},
  {"Encrypted/min", 7, {5, 10, 20, 30, 40, 80, 120}},
  {"Skip repeats min", 7, {1, 5, 10, 30, 60, 1440, 0}},
  {"MT send gap s", 8, {1, 2, 3, 5, 10, 20, 30, 60}},
  {"MC send gap s", 8, {1, 2, 3, 5, 10, 20, 30, 60}},
  {"MT text bytes", 6, {40, 80, 120, 160, 200, 228}},
  {"MC text bytes", 5, {40, 80, 100, 130, 160}},
  {"Name bytes", 7, {4, 8, 12, 16, 20, 24, 40}},
  {"MT hop limit", 7, {1, 2, 3, 4, 5, 6, 7}},
  {"Stuck reboot min", 7, {10, 30, 60, 120, 360, 1440, 0}},
};

// The step after `cur`. A value set elsewhere that is not a step goes to the
// next larger one.
static inline uint16_t nextStep(TunableId id, uint16_t cur) {
  const TunableSteps &t = TUNABLE_STEPS[id];
  for (uint8_t i = 0; i < t.n; i++)
    if (t.v[i] == cur) return t.v[(i + 1) % t.n];
  for (uint8_t i = 0; i < t.n; i++)
    if (t.v[i] > cur) return t.v[i];
  return t.v[0];
}

static inline bool tunableUsed(TunableId id, uint8_t mode) {
  if (mode == MODE_MT_MT) return id != TUN_GAP_MC && id != TUN_BYTES_MC;
  return id != TUN_PT_LIMIT;
}

static inline void tunableText(char *out, size_t cap, uint16_t v) {
  if (v == 0) snprintf(out, cap, "off");  // only offered where 0 means off
  else snprintf(out, cap, "%u", (unsigned)v);
}

// The screen's own settings. 0 = what a new bridge starts with, so settings
// saved by firmware without a screen keep working.
struct ScreenOption { const char *label; uint16_t value; };
static const uint8_t SCREEN_OFF_COUNT = 5, SCREEN_BRIGHT_COUNT = 3;
static const ScreenOption SCREEN_OFF[SCREEN_OFF_COUNT] = {   // seconds, 0 = never
  {"5 min", 300}, {"15 min", 900}, {"never", 0}, {"30 s", 30}, {"1 min", 60}};
static const ScreenOption SCREEN_BRIGHT[SCREEN_BRIGHT_COUNT] = {{"medium", 100}, {"high", 255}, {"low", 20}};
static inline uint8_t optionIndex(uint8_t saved, uint8_t count) { return saved < count ? saved : 0; }
static inline uint32_t screenOffSeconds(const Settings &s) {
  return SCREEN_OFF[optionIndex(s.screenOff, SCREEN_OFF_COUNT)].value;
}
static inline uint8_t screenBrightness(const Settings &s) {
  return (uint8_t)SCREEN_BRIGHT[optionIndex(s.screenBright, SCREEN_BRIGHT_COUNT)].value;
}

// ---------------------------------------------------------------------------
// Pages, menus and what the button does on them
// ---------------------------------------------------------------------------
enum ScreenActionKind : uint8_t {
  ACT_NONE,
  ACT_PAIR_PHONE,      // open the pairing window
  ACT_RECONNECT,       // both radios
  ACT_TEST,            // test message into both meshes
  ACT_RESTART,
  ACT_SET_TUNABLE,     // id, value
  ACT_KEEP_FIRMWARE,   // confirm the new firmware
  ACT_SCREEN_OPTIONS,  // options holds the new screen settings: save and apply
};
struct ScreenOptions { uint8_t off, bright, flip; };
struct ScreenAction {
  ScreenActionKind kind;
  TunableId id;
  uint16_t value;
  ScreenOptions options;
};

class ScreenUi {
 public:
  static const uint32_t MENU_TIMEOUT_MS = 30000;  // back to Status, unsaved changes dropped
  static const uint32_t TOAST_MS = 2500;

  bool awake() const { return m_awake; }

  void begin(uint32_t now) { m_lastUse = now; }

  // A short message over whatever is showing.
  void toast(const char *a, const char *b, uint32_t now) {
    snprintf(m_toast[0], sizeof(m_toast[0]), "%s", a);
    snprintf(m_toast[1], sizeof(m_toast[1]), "%s", b);
    m_toastAt = now;
    m_toastOn = true;
    m_lastUse = now;
  }

  // Call often, before page(). Returns what the bridge should do.
  ScreenAction update(ButtonEvent b, const BridgeView &v, const Settings &s, uint32_t now) {
    ScreenAction act = {};
    if (m_toastOn && now - m_toastAt >= TOAST_MS) m_toastOn = false;

    // Things worth switching the screen on for.
    const bool pin = v.radio[0].pinWaiting || v.radio[1].pinWaiting;
    if (pin && !m_pin) { m_pinHidden = false; wake(now); }
    m_pin = pin;
    if (v.phone.attempts != m_attempts) {  // a phone is pairing: its passkey is on this page
      m_attempts = v.phone.attempts;
      show(PAGE_PHONE);
      m_trialHidden = true;
      wake(now);
    }
    m_trial = v.trialLeft > 0;
    if (pin || m_trial || v.otaPercent >= 0) wake(now);

    if (b != BUTTON_NONE) {
      const bool wasAwake = m_awake;
      wake(now);
      if (!wasAwake) {
        // The first press only switches the screen on. Holding still opens
        // pairing, so "hold 1 s" works without looking.
        show(PAGE_STATUS);
        if (b == BUTTON_HOLD) startPairing(act);
      } else if (v.otaPercent >= 0) {
        // Nothing to press while firmware is being received.
      } else if (pinShown() && b == BUTTON_PRESS) {
        m_pinHidden = true;
      } else if (trialShown()) {
        if (b == BUTTON_HOLD) act.kind = ACT_KEEP_FIRMWARE;
        else m_trialHidden = true;
      } else if (m_toastOn && b == BUTTON_PRESS) {
        m_toastOn = false;
      } else {
        m_toastOn = false;
        if (b == BUTTON_PRESS) press(v); else hold(act, v, s);
      }
    }

    if (m_view >= VIEW_MENU && now - m_lastUse >= MENU_TIMEOUT_MS) show(PAGE_STATUS);
    const uint32_t off = screenOffSeconds(s);
    if (m_awake && off && now - m_lastUse >= off * 1000) { m_awake = false; show(PAGE_STATUS); }
    return act;
  }

  // Fills in the page to show now.
  void page(ScreenPage &p, const BridgeView &v, const Settings &s, uint32_t now) const {
    p.clear();
    if (v.otaPercent >= 0) {
      set(p.title, "Firmware update");
      set(p.line[1], "Receiving: %d%%", v.otaPercent);
      set(p.line[3], "Keep the power on.");
      return;
    }
    if (pinShown()) {
      const uint8_t r = v.radio[RADIO_MT].pinWaiting ? RADIO_MT : RADIO_MC;
      set(p.title, "PIN needed");
      set(p.line[0], "%s shows a", radioShortName(r, v.mode));
      set(p.line[1], "PIN on its screen.");
      set(p.line[2], "Type it in the");
      set(p.line[3], "MeshBridge app now.");
      return;
    }
    if (trialShown()) {
      set(p.title, "New firmware");
      set(p.line[0], "Open the phone app to");
      set(p.line[1], "keep it, or hold the");
      set(p.line[2], "button. Otherwise the");
      set(p.line[3], "old one returns");
      if (v.trialLeft < 60) set(p.line[4], "in less than 1 min.");
      else set(p.line[4], "in %u min.", (unsigned)(v.trialLeft / 60));
      return;
    }
    if (m_toastOn) {
      set(p.title, "MeshBridge");
      set(p.line[1], "%s", m_toast[0]);
      set(p.line[2], "%s", m_toast[1]);
      return;
    }
    switch (m_view) {
      case PAGE_STATUS: pageStatus(p, v); break;
      case PAGE_MESSAGES: pageMessages(p, v, now); break;
      case PAGE_CHANNELS: pageChannels(p, v, s, now); break;
      case PAGE_PHONE: pagePhone(p, v); break;
      case PAGE_ABOUT: pageAbout(p, v); break;
      case PAGE_SETTINGS:
        title(p, "Settings");
        set(p.line[1], "Hold the button to");
        set(p.line[2], "change settings.");
        set(p.line[4], "Press: next screen");
        break;
      case VIEW_MENU:
      case VIEW_RELAY:
      case VIEW_SCREEN: pageMenu(p, v, s); break;
      case VIEW_EDIT: pageEdit(p); break;
      case VIEW_CONFIRM:
        set(p.title, "Are you sure?");
        set(p.line[0], m_confirm == ACT_TEST ? "Send a test message" : "Restart the bridge?");
        if (m_confirm == ACT_TEST) set(p.line[1], "into both meshes?");
        set(p.line[3], "Hold: yes");
        set(p.line[4], "Press: no");
        break;
      default: break;
    }
  }

 private:
  enum View : uint8_t {
    PAGE_STATUS, PAGE_MESSAGES, PAGE_CHANNELS, PAGE_PHONE, PAGE_ABOUT, PAGE_SETTINGS, PAGE_COUNT,
    VIEW_MENU = PAGE_COUNT, VIEW_RELAY, VIEW_SCREEN, VIEW_EDIT, VIEW_CONFIRM,
  };
  enum MenuItem : uint8_t { M_PAIR, M_RELAY, M_SCREEN, M_RECONNECT, M_TEST, M_RESTART, M_EXIT, M_COUNT };
  enum ScreenItem : uint8_t { S_OFF, S_BRIGHT, S_FLIP, S_BACK, S_COUNT };

  static void set(char (&out)[SCREEN_COLS + 1], const char *fmt, ...) __attribute__((format(printf, 2, 3))) {
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(out, sizeof(out), fmt, ap);  // cut at the screen's width
    va_end(ap);
  }
  // "left          right"; the left side is cut if both don't fit.
  static void pair(char (&out)[SCREEN_COLS + 1], const char *left, const char *right) {
    const int r = (int)strlen(right), room = r < SCREEN_COLS ? SCREEN_COLS - 1 - r : 0;
    set(out, "%-*.*s %s", room, room, left, right);
  }
  void title(ScreenPage &p, const char *name) const {
    char pos[8];
    snprintf(pos, sizeof(pos), "%u/%u", (unsigned)(m_view + 1), (unsigned)PAGE_COUNT);
    pair(p.title, name, pos);
  }

  void wake(uint32_t now) { m_awake = true; m_lastUse = now; }
  void show(View v) { m_view = v; m_cursor = 0; }
  bool pinShown() const { return m_pin && !m_pinHidden; }
  bool trialShown() const { return m_trial && !m_trialHidden && !pinShown(); }
  void startPairing(ScreenAction &act) { act.kind = ACT_PAIR_PHONE; show(PAGE_PHONE); }

  // ---- menus ---------------------------------------------------------------
  // The n-th relay setting used in this mode, or TUN_COUNT for "Back".
  static TunableId relayItem(uint8_t n, uint8_t mode) {
    for (uint8_t i = 0; i < TUN_COUNT; i++)
      if (tunableUsed((TunableId)i, mode) && n-- == 0) return (TunableId)i;
    return TUN_COUNT;
  }
  uint8_t itemCount(uint8_t mode) const {
    if (m_view == VIEW_MENU) return M_COUNT;
    if (m_view == VIEW_SCREEN) return S_COUNT;
    uint8_t n = 1;  // Back
    for (uint8_t i = 0; i < TUN_COUNT; i++) n = (uint8_t)(n + tunableUsed((TunableId)i, mode));
    return n;
  }
  void itemText(char (&out)[SCREEN_COLS + 1], uint8_t i, const BridgeView &v, const Settings &s) const {
    static const char *const MENU[M_COUNT] = {"Pair a phone", "Relay settings", "Screen", "Reconnect radios",
                                              "Send test message", "Restart bridge", "Exit"};
    if (m_view == VIEW_MENU) {
      set(out, "%s", MENU[i]);
    } else if (m_view == VIEW_SCREEN) {
      if (i == S_OFF) pair(out, "Turn off", SCREEN_OFF[optionIndex(s.screenOff, SCREEN_OFF_COUNT)].label);
      else if (i == S_BRIGHT) pair(out, "Brightness", SCREEN_BRIGHT[optionIndex(s.screenBright, SCREEN_BRIGHT_COUNT)].label);
      else if (i == S_FLIP) pair(out, "Upside down", s.screenFlip ? "yes" : "no");
      else set(out, "Back");
    } else {
      const TunableId id = relayItem(i, v.mode);
      if (id == TUN_COUNT) { set(out, "Back"); return; }
      char value[8];
      tunableText(value, sizeof(value), s.tun[id]);
      pair(out, TUNABLE_STEPS[id].label, value);
    }
  }

  void press(const BridgeView &v) {
    if (m_view < PAGE_COUNT) show((View)((m_view + 1) % PAGE_COUNT));
    else if (m_view == VIEW_EDIT) m_value = nextStep(m_id, m_value);
    else if (m_view == VIEW_CONFIRM) backTo(VIEW_MENU, m_confirm == ACT_TEST ? M_TEST : M_RESTART);
    else m_cursor = (uint8_t)((m_cursor + 1) % itemCount(v.mode));
  }

  void hold(ScreenAction &act, const BridgeView &v, const Settings &s) {
    switch (m_view) {
      case PAGE_SETTINGS: show(VIEW_MENU); break;
      case VIEW_MENU: chooseMenu(act); break;
      case VIEW_RELAY: {
        const TunableId id = relayItem(m_cursor, v.mode);
        if (id == TUN_COUNT) { backTo(VIEW_MENU, M_RELAY); break; }
        m_id = id;
        m_value = s.tun[id];
        m_view = VIEW_EDIT;  // the cursor stays, for the way back
        break;
      }
      case VIEW_SCREEN: {
        act.options = {optionIndex(s.screenOff, SCREEN_OFF_COUNT), optionIndex(s.screenBright, SCREEN_BRIGHT_COUNT),
                       (uint8_t)(s.screenFlip ? 1 : 0)};
        if (m_cursor == S_BACK) { backTo(VIEW_MENU, M_SCREEN); break; }
        if (m_cursor == S_OFF) act.options.off = (uint8_t)((act.options.off + 1) % SCREEN_OFF_COUNT);
        else if (m_cursor == S_BRIGHT) act.options.bright = (uint8_t)((act.options.bright + 1) % SCREEN_BRIGHT_COUNT);
        else act.options.flip ^= 1;
        act.kind = ACT_SCREEN_OPTIONS;
        break;
      }
      case VIEW_EDIT:
        act.kind = ACT_SET_TUNABLE;
        act.id = m_id;
        act.value = m_value;
        m_view = VIEW_RELAY;
        break;
      case VIEW_CONFIRM:
        act.kind = m_confirm;
        show(PAGE_STATUS);
        break;
      default: startPairing(act); break;  // every status page
    }
  }

  void chooseMenu(ScreenAction &act) {
    switch (m_cursor) {
      case M_PAIR: startPairing(act); break;
      case M_RELAY: show(VIEW_RELAY); break;
      case M_SCREEN: show(VIEW_SCREEN); break;
      case M_RECONNECT: act.kind = ACT_RECONNECT; show(PAGE_STATUS); break;
      case M_TEST: m_confirm = ACT_TEST; m_view = VIEW_CONFIRM; break;
      case M_RESTART: m_confirm = ACT_RESTART; m_view = VIEW_CONFIRM; break;
      default: show(PAGE_STATUS); break;
    }
  }
  void backTo(View v, uint8_t cursor) { m_view = v; m_cursor = cursor; }

  // ---- pages ---------------------------------------------------------------
  static void phoneLine(char (&out)[SCREEN_COLS + 1], const BridgeView &v) {
    pair(out, "Phone app", v.phone.connected ? "connected" : v.phone.pairingLeft ? "can pair" : "-");
  }

  void pageStatus(ScreenPage &p, const BridgeView &v) const {
    title(p, v.deviceName);
    for (uint8_t r = 0; r < 2; r++) pair(p.line[r], radioShortName(r, v.mode), radioWord(v.radio[r]));
    char n[12], up[16];
    snprintf(n, sizeof(n), "%lu", (unsigned long)(v.sent[0] + v.sent[1]));
    pair(p.line[2], "Relayed", n);
    phoneLine(p.line[3], v);
    // Minutes only: a page that changes every second would redraw all day.
    if (v.uptime < 60) snprintf(up, sizeof(up), "< 1m");
    else durationText(up, sizeof(up), v.uptime);
    pair(p.line[4], "Running", up);
  }

  void pageMessages(ScreenPage &p, const BridgeView &v, uint32_t now) const {
    title(p, "Messages");
    char t[24];
    for (uint8_t r = 0; r < 2; r++) {
      snprintf(t, sizeof(t), "to %s", radioShortName(r, v.mode));
      char n[12];
      snprintf(n, sizeof(n), "%lu", (unsigned long)v.sent[r]);
      pair(p.line[r * 2], t, n);
      if (v.queued[r]) set(p.line[r * 2 + 1], " %u waiting", (unsigned)v.queued[r]);
      else if (v.sent[r]) {
        const uint32_t ago = (now - v.lastSent[r]) / 1000;
        if (ago < 60) set(p.line[r * 2 + 1], " last just now");
        else { durationText(t, sizeof(t), ago); set(p.line[r * 2 + 1], " last %s ago", t); }
      } else set(p.line[r * 2 + 1], " none yet");
    }
    snprintf(t, sizeof(t), "%lu", (unsigned long)v.dropped);
    pair(p.line[4], "Skipped", t);
  }

  void pageChannels(ScreenPage &p, const BridgeView &v, const Settings &s, uint32_t now) const {
    title(p, "Channels");
    const uint8_t n = s.pairs.n;
    if (!n) { set(p.line[1], "No channels bridged."); return; }
    // More than fit: turn the page every 4 seconds.
    const uint8_t pages = (uint8_t)((n + SCREEN_LINES - 1) / SCREEN_LINES);
    const uint8_t first = (uint8_t)(now / 4000 % pages * SCREEN_LINES);
    const bool mtmt = v.mode == MODE_MT_MT;
    for (uint8_t i = 0; i < SCREEN_LINES && first + i < n; i++) {
      const ChannelPair &c = s.pairs.p[first + i];
      const char *arrow = c.dir == DIR_BOTH ? "<->" : c.dir == DIR_MC_TO_MT ? "<--" : "-->";
      set(p.line[i], "%s ch%u %s %s ch%u", mtmt ? "A" : "MT", (unsigned)c.mt, arrow, mtmt ? "B" : "MC", (unsigned)c.mc);
    }
  }

  void pagePhone(ScreenPage &p, const BridgeView &v) const {
    title(p, "Phone app");
    set(p.line[0], "%s", v.deviceName);
    if (v.phone.connected) set(p.line[1], "Phone connected");
    else if (!v.phone.pairingLeft) set(p.line[1], "No phone connected");
    // For finding out why a phone can't get through.
    if (!v.phone.connected && v.phone.lastDrop)
      set(p.line[2], "Tries %u, code %u", (unsigned)v.phone.links, (unsigned)v.phone.lastDrop);
    if (v.phone.pairingLeft) {
      if (!v.phone.connected)
        set(p.line[1], "Can pair for %u:%02u", (unsigned)(v.phone.pairingLeft / 60), (unsigned)(v.phone.pairingLeft % 60));
      if (v.phone.passkey <= 999999) {
        set(p.line[3], "Passkey: %06lu", (unsigned long)v.phone.passkey);
      } else {
        set(p.line[3], "Passkey: see USB");
      }
    } else {
      set(p.line[3], "Hold the button to");
      set(p.line[4], "pair a new phone.");
    }
  }

  void pageAbout(ScreenPage &p, const BridgeView &v) const {
    title(p, "About");
    set(p.line[0], "FW %s", v.version);
    set(p.line[1], "%s", v.board);
    char t[16];
    if (v.uptime < 60) snprintf(t, sizeof(t), "< 1m");
    else durationText(t, sizeof(t), v.uptime);
    pair(p.line[2], "Running", t);
    pair(p.line[3], "Start", v.bootReason);
    snprintf(t, sizeof(t), "%lu KB", (unsigned long)(v.freeHeap / 10240 * 10));  // steps of 10: fewer redraws
    pair(p.line[4], "Free memory", t);
  }

  void pageMenu(ScreenPage &p, const BridgeView &v, const Settings &s) const {
    static const uint8_t ROWS = SCREEN_LINES - 1;
    const uint8_t n = itemCount(v.mode);
    char pos[8];
    snprintf(pos, sizeof(pos), "%u/%u", (unsigned)(m_cursor + 1), (unsigned)n);
    pair(p.title, m_view == VIEW_MENU ? "Settings" : m_view == VIEW_RELAY ? "Relay settings" : "Screen", pos);
    const uint8_t first = m_cursor < ROWS ? 0 : (uint8_t)(m_cursor - ROWS + 1);
    for (uint8_t i = 0; i < ROWS && first + i < n; i++) itemText(p.line[i], (uint8_t)(first + i), v, s);
    p.selected = (int8_t)(m_cursor - first);
    set(p.line[4], "Press: next  Hold: OK");
  }

  void pageEdit(ScreenPage &p) const {
    set(p.title, "%s", TUNABLE_STEPS[m_id].label);
    char t[8];
    tunableText(t, sizeof(t), m_value);
    set(p.line[0], "New value: %s", t);
    set(p.line[1], "Recommended: %u", (unsigned)TUNABLES[m_id].rec);
    if (tunableWarning(m_id, m_value)) set(p.line[2], "! Risky, see the app");
    set(p.line[4], "Press: next Hold:save");
  }

  View m_view = PAGE_STATUS;
  uint8_t m_cursor = 0;
  TunableId m_id = TUN_SENDER_LIMIT;           // VIEW_EDIT
  uint16_t m_value = 0;
  ScreenActionKind m_confirm = ACT_NONE;       // VIEW_CONFIRM
  bool m_awake = true, m_pin = false, m_pinHidden = false, m_toastOn = false;
  bool m_trial = false, m_trialHidden = false;  // new firmware waits to be confirmed
  uint32_t m_lastUse = 0, m_toastAt = 0, m_attempts = 0;
  char m_toast[2][SCREEN_COLS + 1] = {};
};
