// Host test of the bridge's screen and button (screen_logic.h): what each
// press does, what the pages say, and that every line fits the screen.
//
// Build and run: see the "screen" step in .github/workflows/ci.yml.
#include <stdlib.h>
#include "../meshbridge_ble/screen_logic.h"

static int s_checks = 0;
#define CHECK(x) do { s_checks++; if (!(x)) { printf("FAILED %s:%d: %s\n", __FILE__, __LINE__, #x); exit(1); } } while (0)

struct Bench {
  Settings s;
  BridgeView v = {};
  ScreenUi ui;
  uint32_t now = 1000;
  ScreenPage p;

  Bench() {
    const ChannelPair pairs[] = {{0, 0, DIR_BOTH}};
    const char *why;
    CHECK(settingsFromDefaults(s, "", -1, "", -1, pairs, 1, -1, &why));
    for (auto &r : v.radio) r = {true, true, false, "ready", ""};
    v.otaPercent = -1;
    v.deviceName = "MeshBridge-A1B2";
    v.version = "0.2.0+g1a2b3c4";
    v.board = "M5STICK";
    v.bootReason = "power_on";
    v.freeHeap = 123456;
    v.phone.passkey = NO_PIN;
    ui.begin(now);
  }
  ScreenAction step(ButtonEvent b, uint32_t ms = 200) {
    now += ms;
    ScreenAction a = ui.update(b, v, s, now);
    ui.page(p, v, s, now);
    return a;
  }
  ScreenAction press() { return step(BUTTON_PRESS); }
  ScreenAction hold() { return step(BUTTON_HOLD); }
  void press(int n) { while (n--) press(); }
  void openMenu() { press(5); hold(); CHECK(title("Settings") && p.selected == 0); }
  bool title(const char *t) const { return strncmp(p.title, t, strlen(t)) == 0; }
  bool shows(const char *t) const {
    for (const auto &l : p.line) if (strstr(l, t)) return true;
    return false;
  }
  const char *current() const { return p.line[p.selected]; }
  // Presses until the highlighted line starts with `t`.
  void select(const char *t) {
    for (int i = 0; i < 20; i++) {
      if (strncmp(current(), t, strlen(t)) == 0) return;
      press();
    }
    printf("no menu line %s\n", t);
    CHECK(false);
  }
};

static void testButton() {
  ButtonWatch b;
  uint32_t t = 5000;
  auto run = [&](bool down, uint32_t ms, int &presses, int &holds) {
    for (uint32_t end = t + ms; t < end; t += 5) {
      ButtonEvent e = b.update(down, t);
      presses += e == BUTTON_PRESS;
      holds += e == BUTTON_HOLD;
    }
  };
  int p = 0, h = 0;
  run(true, 200, p, h); CHECK(p == 0);           // reported on release
  run(false, 200, p, h); CHECK(p == 1 && h == 0);
  run(true, 10, p, h); run(false, 200, p, h);    // a 10 ms glitch is ignored
  CHECK(p == 1 && h == 0);
  run(true, 990, p, h); CHECK(h == 0);
  run(true, 3000, p, h); CHECK(h == 1);          // once, while still down
  run(false, 200, p, h); CHECK(p == 1 && h == 1);  // letting go is not a press
  // Contact bounce around one press is one press.
  for (int i = 0; i < 5; i++) { run(true, 5, p, h); run(false, 5, p, h); }
  run(true, 100, p, h);
  for (int i = 0; i < 5; i++) { run(false, 5, p, h); run(true, 5, p, h); }
  run(false, 100, p, h);
  CHECK(p == 2 && h == 1);
}

static void testPages() {
  Bench b;
  b.v.sent[RADIO_MT] = 12; b.v.sent[RADIO_MC] = 8;
  b.v.lastSent[RADIO_MT] = 1000;
  b.v.queued[RADIO_MC] = 3;
  b.v.uptime = 11000;
  b.step(BUTTON_NONE);
  CHECK(!strcmp(b.p.title, "MeshBridge-A1B2   1/6"));
  CHECK(!strcmp(b.p.line[0], "Meshtastic      ready"));
  CHECK(!strcmp(b.p.line[1], "MeshCore        ready"));
  CHECK(!strcmp(b.p.line[2], "Relayed            20"));
  CHECK(!strcmp(b.p.line[4], "Running         3h 3m"));
  b.now += 180000; b.v.lastSent[RADIO_MT] = b.now - 180000;
  b.press(); CHECK(b.title("Messages") && b.shows("last 3m ago") && b.shows("3 waiting"));
  b.press(); CHECK(b.title("Channels") && !strcmp(b.p.line[0], "MT ch0 <-> MC ch0"));
  b.press(); CHECK(b.title("Phone app") && b.shows("No phone connected"));
  b.press(); CHECK(b.title("About") && b.shows("FW 0.2.0+g1a2b3c4") && b.shows("M5STICK"));
  b.press(); CHECK(b.title("Settings") && b.p.selected == -1);
  b.press(); CHECK(b.title("MeshBridge-A1B2"));  // round again

  // Every failure code of radios.cpp has a word of its own.
  const char *codes[] = {"not_found", "connect_failed", "pair_failed", "wrong_pin", "not_secure", "pin_timeout",
                         "wrong_firmware", "timeout", "link_lost", "rebooted", "silent"};
  for (const char *c : codes) {
    RadioView r = {true, false, false, "waiting", c};
    CHECK(strcmp(radioWord(r), "waiting") != 0 && strlen(radioWord(r)) <= 10);
  }
  RadioView r = {true, false, false, "searching", "wrong_pin"};
  CHECK(!strcmp(radioWord(r), "searching"));
  r.chosen = false;
  CHECK(!strcmp(radioWord(r), "not set"));

  // Directions and many pairs: they take turns.
  b.s.pairs.n = 0;
  for (uint8_t i = 0; i < 7; i++) CHECK(b.s.pairs.add({i, i, i == 1 ? DIR_MC_TO_MT : i == 2 ? DIR_MT_TO_MC : DIR_BOTH}));
  b.press(2);
  b.ui.page(b.p, b.v, b.s, 800000);
  CHECK(!strcmp(b.p.line[1], "MT ch1 <-- MC ch1") && !strcmp(b.p.line[2], "MT ch2 --> MC ch2"));
  b.ui.page(b.p, b.v, b.s, 804000);
  CHECK(!strcmp(b.p.line[0], "MT ch5 <-> MC ch5") && b.p.line[2][0] == 0);
}

static void testPairing() {
  // Holding the button on any status screen opens pairing and shows the passkey.
  for (int page = 0; page < 5; page++) {
    Bench b;
    b.press(page);
    CHECK(b.hold().kind == ACT_PAIR_PHONE);
    b.v.phone.pairingLeft = 119;
    b.v.phone.passkey = 4821;
    b.step(BUTTON_NONE);
    CHECK(b.title("Phone app") && b.shows("Can pair for 1:59") && b.shows("Passkey: 004821"));
    b.v.phone.passkey = NO_PIN;  // SCREEN_SHOW_PASSKEY 0
    b.step(BUTTON_NONE);
    CHECK(b.shows("see USB"));
  }
  // The status page never shows it.
  Bench b;
  b.v.phone.pairingLeft = 100; b.v.phone.passkey = 123987;
  b.step(BUTTON_NONE);
  CHECK(!b.shows("123987") && b.shows("can pair"));
  // A phone that starts pairing brings the page up, also from a dark screen.
  b.v.phone.pairingLeft = 0;
  b.step(BUTTON_NONE, 400000); CHECK(!b.ui.awake());
  b.v.phone.attempts = 1;
  b.step(BUTTON_NONE); CHECK(b.ui.awake() && b.title("Phone app"));
}

static void testMenu() {
  Bench b;
  b.openMenu();
  b.select("Relay settings"); b.hold(); CHECK(b.title("Relay settings"));
  CHECK(!strcmp(b.current(), "Msgs/min/person     6"));
  b.press(3); CHECK(!strcmp(b.current(), "MC send gap s       3"));
  b.hold(); CHECK(b.title("MC send gap s") && b.shows("New value: 3") && b.shows("Recommended: 3"));
  b.press(); CHECK(b.shows("New value: 5"));
  ScreenAction a = b.hold();
  CHECK(a.kind == ACT_SET_TUNABLE && a.id == TUN_GAP_MC && a.value == 5);
  CHECK(!strncmp(b.current(), "MC send gap s", 13));  // back on the same line
  b.select("Back"); b.hold(); CHECK(b.title("Settings") && !strcmp(b.current(), "Relay settings"));

  // Nothing is saved when it is left alone half-way.
  b.hold(); b.hold(); b.press(); CHECK(b.title("Msgs/min/person"));
  a = b.step(BUTTON_NONE, ScreenUi::MENU_TIMEOUT_MS);
  CHECK(a.kind == ACT_NONE && b.title("MeshBridge-A1B2"));

  // Screen settings change at once.
  b.openMenu(); b.select("Screen"); b.hold();
  CHECK(!strcmp(b.current(), "Turn off        5 min"));
  a = b.hold(); CHECK(a.kind == ACT_SCREEN_OPTIONS && a.options.off == 1 && a.options.bright == 0 && a.options.flip == 0);
  b.s.screenOff = a.options.off; b.step(BUTTON_NONE); CHECK(b.shows("15 min"));
  b.select("Upside down"); a = b.hold(); CHECK(a.options.flip == 1 && a.options.off == 1);
  b.select("Back"); b.hold(); CHECK(b.title("Settings"));

  // Sending on the air and restarting ask first; "no" does nothing.
  b.select("Send test message"); a = b.hold(); CHECK(a.kind == ACT_NONE && b.title("Are you sure?"));
  a = b.press(); CHECK(a.kind == ACT_NONE && !strcmp(b.current(), "Send test message"));
  b.hold(); a = b.hold(); CHECK(a.kind == ACT_TEST);
  b.openMenu(); b.select("Restart bridge"); b.hold(); a = b.hold(); CHECK(a.kind == ACT_RESTART);
  b.openMenu(); b.select("Reconnect radios"); a = b.hold(); CHECK(a.kind == ACT_RECONNECT);
  b.openMenu(); a = b.hold(); CHECK(a.kind == ACT_PAIR_PHONE && b.title("Phone app"));
  b.press(2); b.hold(); b.select("Exit"); a = b.hold(); CHECK(a.kind == ACT_NONE && b.title("MeshBridge-A1B2"));

  // Only the settings this mode uses are listed.
  CHECK(!tunableUsed(TUN_PT_LIMIT, MODE_MC_MT) && tunableUsed(TUN_BYTES_MC, MODE_MC_MT));
  CHECK(tunableUsed(TUN_PT_LIMIT, MODE_MT_MT) && !tunableUsed(TUN_BYTES_MC, MODE_MT_MT));
}

static void testSteps() {
  // Every step is a value the bridge accepts, the recommended one is among
  // them, and pressing goes through all of them and round again.
  for (uint8_t i = 0; i < TUN_COUNT; i++) {
    const TunableId id = (TunableId)i;
    const TunableSteps &t = TUNABLE_STEPS[i];
    bool rec = false;
    for (uint8_t k = 0; k < t.n; k++) {
      CHECK(tunableAllowed(id, t.v[k]));
      CHECK(t.v[k] != 0 || TUNABLES[i].zeroOff);
      rec = rec || t.v[k] == TUNABLES[i].rec;
      CHECK(nextStep(id, t.v[k]) == t.v[(k + 1) % t.n]);
    }
    CHECK(rec);
    CHECK(strlen(t.label) + 1 + 4 <= SCREEN_COLS);
  }
  CHECK(nextStep(TUN_SENDER_LIMIT, 7) == 10);   // set elsewhere: on to the next larger
  CHECK(nextStep(TUN_BYTES_MT, 210) == 228);
  CHECK(nextStep(TUN_HOP_LIMIT, 7) == 1);
}

static void testSleepAndAlerts() {
  Bench b;
  b.press(2);
  b.step(BUTTON_NONE, 299000); CHECK(b.ui.awake());
  b.step(BUTTON_NONE, 1000); CHECK(!b.ui.awake());
  ScreenAction a = b.press(); CHECK(a.kind == ACT_NONE && b.ui.awake() && b.title("MeshBridge-A1B2"));  // only wakes
  b.step(BUTTON_NONE, 300000); CHECK(!b.ui.awake());
  a = b.hold(); CHECK(a.kind == ACT_PAIR_PHONE && b.ui.awake());  // holding works in the dark
  b.s.screenOff = 2;  // never
  b.step(BUTTON_NONE, 100000000); CHECK(b.ui.awake());
  b.s.screenOff = 200; CHECK(screenOffSeconds(b.s) == 300);  // out of range: the default
  b.s.screenBright = 200; CHECK(screenBrightness(b.s) == SCREEN_BRIGHT[0].value);
  b.s.screenOff = 0;

  // A radio that wants its PIN wakes the screen and says where to type it.
  b.step(BUTTON_NONE, 300000); CHECK(!b.ui.awake());
  b.v.radio[RADIO_MC].pinWaiting = true;
  b.step(BUTTON_NONE); CHECK(b.ui.awake() && b.title("PIN needed") && b.shows("MeshCore shows a"));
  a = b.press(); CHECK(a.kind == ACT_NONE && !b.title("PIN needed"));  // put aside
  b.step(BUTTON_NONE); CHECK(!b.title("PIN needed"));
  b.v.radio[RADIO_MC].pinWaiting = false; b.step(BUTTON_NONE);
  b.v.radio[RADIO_MT].pinWaiting = true; b.step(BUTTON_NONE);
  CHECK(b.title("PIN needed") && b.shows("Meshtastic shows a"));      // the next request shows again
  b.v.radio[RADIO_MT].pinWaiting = false; b.step(BUTTON_NONE); CHECK(!b.title("PIN needed"));

  // No menu actions while firmware is being received.
  b.v.otaPercent = 45; a = b.hold();
  CHECK(a.kind == ACT_NONE && b.title("Firmware update") && b.shows("45%"));
  b.v.otaPercent = -1;

  b.ui.toast("Saved", "", b.now); b.step(BUTTON_NONE); CHECK(b.shows("Saved"));
  b.step(BUTTON_NONE, ScreenUi::TOAST_MS); CHECK(!b.shows("Saved"));

  // The 49-day wrap of millis().
  Bench w;
  w.now = 0xFFFFFFFFu - 1000; w.ui.begin(w.now);
  w.step(BUTTON_NONE, 5000); CHECK(w.ui.awake());
}

// Random presses, states and values: nothing crashes (the
// sanitizers watch), the cursor stays on a line, all text is terminated.
// New firmware on trial: the screen says so until it is confirmed.
static void testTrial() {
  Bench b;
  b.v.trialLeft = 599; b.step(BUTTON_NONE);
  CHECK(b.title("New firmware") && b.shows("in 9 min"));
  b.v.trialLeft = 40; b.step(BUTTON_NONE, 400000);
  CHECK(b.ui.awake() && b.shows("less than 1 min"));        // stays on past the screen timeout
  CHECK(b.hold().kind == ACT_KEEP_FIRMWARE);                 // not the pairing window
  b.v.trialLeft = 0; b.step(BUTTON_NONE); CHECK(b.title("MeshBridge"));
  CHECK(b.hold().kind == ACT_PAIR_PHONE);

  Bench c;  // a press puts it away; a radio's PIN and a phone's passkey go first
  c.v.trialLeft = 500; c.v.radio[RADIO_MT].pinWaiting = true; c.step(BUTTON_NONE);
  CHECK(c.title("PIN needed"));
  c.v.radio[RADIO_MT].pinWaiting = false; c.step(BUTTON_NONE); CHECK(c.title("New firmware"));
  CHECK(c.press().kind == ACT_NONE && c.title("MeshBridge"));
  CHECK(c.hold().kind == ACT_PAIR_PHONE);
  Bench d;
  d.v.trialLeft = 500; d.step(BUTTON_NONE);
  d.v.phone.attempts = 1; d.step(BUTTON_NONE); CHECK(d.title("Phone app"));
  d.v.phone.links = 3; d.v.phone.lastDrop = 531; d.step(BUTTON_NONE); CHECK(d.shows("Tries 3, code 531"));
  d.v.phone.connected = true; d.step(BUTTON_NONE); CHECK(!d.shows("Tries"));
}

static void testRandom(uint8_t mode) {  // the mode never changes without a restart
  srand(1);
  Bench b;
  b.v.mode = mode;
  const char *states[] = {"off", "waiting", "searching", "connecting", "pairing", "setup", "ready"};
  for (int i = 0; i < 150000; i++) {
    if (rand() % 50 == 0) {
      b.v.otaPercent = rand() % 10 ? -1 : rand() % 101;
      b.v.trialLeft = rand() % 10 ? 0 : (uint32_t)(rand() % 601);
      b.v.uptime = (uint32_t)rand();
      b.v.dropped = b.v.sent[0] = 0xFFFFFFFFu;
      b.v.queued[rand() % 2] = (uint8_t)(rand() % 13);
      b.v.bootReason = "software_reset_and_more_words";
      b.v.board = "A_BOARD_NAME_MUCH_LONGER_THAN_THE_SCREEN";
      b.v.phone = {rand() % 2 == 0, (uint16_t)(rand() % 121), (uint32_t)(rand() % 1000000), (uint32_t)(rand() % 3),
                   (uint16_t)rand(), (uint16_t)rand()};
      b.v.radio[rand() % 2] = {rand() % 4 != 0, rand() % 2 == 0, rand() % 8 == 0, states[rand() % 7], "silent"};
      b.s.screenOff = (uint8_t)rand();
    }
    const int k = rand() % 10;
    ScreenAction a = b.step(k < 5 ? BUTTON_PRESS : k < 7 ? BUTTON_HOLD : BUTTON_NONE, (uint32_t)(rand() % 20000));
    if (a.kind == ACT_SET_TUNABLE) {
      CHECK(a.id < TUN_COUNT && tunableAllowed(a.id, a.value));
      b.s.tun[a.id] = a.value;
    }
    CHECK(b.p.selected >= -1 && b.p.selected < SCREEN_LINES - 1);
    if (b.p.selected >= 0) CHECK(b.current()[0] != 0);
    CHECK(strlen(b.p.title) <= SCREEN_COLS);
    for (const auto &l : b.p.line) CHECK(memchr(l, 0, sizeof(l)) != nullptr);
  }
}

int main() {
  testButton();
  testPages();
  testPairing();
  testMenu();
  testSteps();
  testSleepAndAlerts();
  testTrial();
  testRandom(MODE_MC_MT);
  testRandom(MODE_MT_MT);
  printf("screen: %d checks passed\n", s_checks);
}
