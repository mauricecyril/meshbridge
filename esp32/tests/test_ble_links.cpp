// Host test of the radio links (radios.cpp) and the phone control service
// (control.cpp) against a fake Bluetooth stack (shim_ble/): pairing with a
// PIN shown on the radio's screen, "pair" at awkward moments, and advertising
// that stopped. The real stack and real radios are not covered.
//
// Build and run: see the "links" step in .github/workflows/ci.yml.
#define ESP_PLATFORM 1
#include <deque>
#include <stdarg.h>
#include "../meshbridge_ble/radios.cpp"
#include "../meshbridge_ble/control.cpp"

static int s_checks = 0;
#define CHECK(x) do { s_checks++; if (!(x)) { printf("FAILED %s:%d: %s\n", __FILE__, __LINE__, #x); exit(1); } } while (0)

// ---- the rest of the firmware, reduced to what the two files need ---------
uint32_t g_fakeMillis = 1000;
FakeSerial Serial;
Settings g_settings;
char g_deviceName[20] = "MeshBridge-TEST";
const char *g_bootReason = "power_on";
Stats g_stats;
static std::deque<Event> s_queue;
static std::string s_out;
static int s_saves = 0;

bool postEvent(EventKind kind, uint8_t radio, uint32_t seq, const void *data, size_t len) {
  Event e = {};
  e.kind = kind; e.radio = radio; e.seq = seq; e.len = (uint16_t)len;
  if (len) memcpy(e.data, data, len);
  s_queue.push_back(e);
  return true;
}
void out(uint8_t, const char *fmt, ...) {
  char b[300];
  va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
  s_out += b; s_out += "\n";
}
void saveSettings() { s_saves++; }
void factoryReset() {}
void bridgeReboot(const char *) {}
void relaySettingsChanged() {}
void relaySettingDefaults(Settings &s) { s = g_settings; }
void relayFromMeshCore(const McChannelMsg &, const char *) {}
void relayFromMeshtastic(RadioId, const MtEvent &, const char *) {}
void passthroughFromRadio(RadioId, const MtEvent &) {}
void passthroughStatusLine(uint8_t) {}
void passthroughReplan() {}
bool passthroughSkipsText(int, uint8_t) { return false; }
void otaData(const Event &) {}
void otaCommand(int, char **, uint8_t) {}
void otaPhoneGone() {}
void otaStatusLine(uint8_t) {}
void otaOwnerPresent() {}
void screenCommand(int, char **, uint8_t) {}
void screenStatusLine(uint8_t) {}
const char *otaMode() { return "none"; }
bool otaSigned() { return false; }
const char *otaBoard() { return "test"; }
const char *hwChipName() { return "test"; }
uint32_t hwRandom() { static uint32_t r = 1; return r = r * 1103515245u + 12345u; }
uint32_t hwFreeHeap() { return 100000; }
uint8_t hwLoadPairFailures() { return 0; }
void hwSavePairFailures(uint8_t) {}
void hwLock() {}
void hwUnlock() {}
void hwButtonBegin(int) {}
bool hwButtonPressed(int) { return false; }

// ---- helpers ---------------------------------------------------------------
static const char *MT = "aa:bb:cc:dd:ee:01", *MC = "aa:bb:cc:dd:ee:02";
static NimBLEClient *client(int r) { return NimBLEDevice::clients[(size_t)r]; }
static void run(uint32_t ms) {
  for (uint32_t end = g_fakeMillis + ms; (int32_t)(end - g_fakeMillis) > 0; g_fakeMillis += 10) {
    while (!s_queue.empty()) {
      Event e = s_queue.front(); s_queue.pop_front();
      if (e.kind >= EV_PHONE_LINE) controlHandle(e); else radiosHandle(e);
    }
    radiosPoll(g_fakeMillis);
    controlPoll(g_fakeMillis);
  }
}
static void cmd(const char *s) { char b[200]; strlcpy(b, s, sizeof(b)); handleCommand(b, TO_SERIAL); }
static bool said(const char *s) { return s_out.find(s) != std::string::npos; }
static void seen(const char *addr) {
  NimBLEAdvertisedDevice d;
  d.addr = NimBLEAddress(addr, BLE_ADDR_PUBLIC);
  d.name = "Meshtastic_ab12";
  NimBLEDevice::scan.cb->onResult(&d);
}
// Waits until link r is trying to connect.
static bool reachConnecting(int r, const char *addr) {
  for (int i = 0; i < 1000 && client(r)->st != NimBLEClient::CONNECTING; i++) {
    if (NimBLEDevice::scan.on) seen(addr);
    run(100);
  }
  return client(r)->st == NimBLEClient::CONNECTING;
}
static void linkUp(int r) { client(r)->st = NimBLEClient::CONNECTED; client(r)->cb->onConnect(client(r)); run(50); }
static void askPin(int r) { NimBLEConnInfo i; client(r)->cb->onPassKeyEntry(i); run(50); }
static void secured(int r, bool auth) {
  NimBLEConnInfo i; i.enc = true; i.auth = auth; i.bonded = true;
  client(r)->cb->onAuthenticationComplete(i); run(50);
}

int main() {
  const char *why = nullptr;
  settingsFromDefaults(g_settings, "", -1, "", -1, nullptr, 0, -1, &why);
  g_settings.controlPasskey = 482913;
  controlBegin();
  radiosBegin();

  // PIN on screen: the typed PIN is used but not stored, and asked for again.
  cmd("radio mt aa:bb:cc:dd:ee:01");
  CHECK(reachConnecting(0, MT));
  CHECK(NimBLEDevice::ioCap == BLE_HS_IO_KEYBOARD_ONLY);
  linkUp(0);
  askPin(0);
  CHECK(said("pin-needed mt"));
  cmd("pin mt 111111");
  CHECK(g_injectedPin == 111111);
  CHECK(g_settings.radio[RADIO_MT].pin == NO_PIN);
  client(0)->disconnect();  // the radio refuses it
  run(50);
  CHECK(said("fail mt wrong_pin"));
  s_out.clear(); g_injectedPin = -1;
  CHECK(reachConnecting(0, MT));
  linkUp(0);
  askPin(0);
  CHECK(said("pin-needed mt") && g_injectedPin == -1);  // not the old PIN again
  cmd("pin mt 222222");
  secured(0, true);
  CHECK(said("radio mt setup"));
  CHECK(pinTyped(g_settings, RADIO_MT) && s_saves > 0);
  CHECK(NimBLEDevice::ioCap == BLE_HS_IO_DISPLAY_ONLY);

  // From then on something pairing without a PIN at that address is refused.
  cmd("pair mt");
  s_out.clear();
  CHECK(reachConnecting(0, MT));
  linkUp(0);
  secured(0, false);
  CHECK(said("fail mt not_secure"));
  cmd("pin mt none");
  CHECK(!pinTyped(g_settings, RADIO_MT));

  // Nobody answers and the radio hangs up: that is a timeout, not a wrong PIN.
  s_out.clear();
  CHECK(reachConnecting(0, MT));
  linkUp(0);
  askPin(0);
  client(0)->disconnect();
  run(50);
  CHECK(said("fail mt pin_timeout") && !said("wrong_pin"));

  // A PIN given while the radio is not asking is stored (fixed PIN).
  cmd("pin mt 123456");
  CHECK(g_settings.radio[RADIO_MT].pin == 123456);

  // "pair" while connecting, and while pairing, starts over instead of
  // blocking both radios for good.
  CHECK(reachConnecting(0, MT));
  cmd("pair mt");
  CHECK(reachConnecting(0, MT));
  linkUp(0);
  cmd("pair mt");
  CHECK(NimBLEDevice::ioCap == BLE_HS_IO_DISPLAY_ONLY);
  CHECK(reachConnecting(0, MT));
  cmd("radio mt none");
  run(50);
  cmd("radio mc aa:bb:cc:dd:ee:02");
  CHECK(reachConnecting(1, MC));

  // The link comes up just after we gave up on it: it is dropped.
  cmd("radio mc none");
  run(50);
  linkUp(1);
  CHECK(client(1)->st == NimBLEClient::DISCONNECTED);

  // Advertising that stopped without an event is started again, but not
  // while a phone is connected.
  NimBLEDevice::adv.on = false;
  run(2000);
  CHECK(!NimBLEDevice::adv.on);
  run(2000);
  CHECK(NimBLEDevice::adv.on);
  NimBLEConnInfo phone;
  phone.handle = 7;
  NimBLEDevice::server.peers = {7};
  NimBLEDevice::server.cb->onConnect(&NimBLEDevice::server, phone);
  NimBLEDevice::adv.on = false;
  run(10000);
  CHECK(!NimBLEDevice::adv.on);

  // The status is longer than the stack's queue: no line may get lost.
  phone.enc = phone.auth = phone.bonded = true;
  NimBLEDevice::server.cb->onAuthenticationComplete(phone);
  run(50);
  using Chr = NimBLECharacteristic;
  Chr::room = 12; Chr::msEach = 30; Chr::sent = 0;
  for (int i = 0; i < 40; i++) controlNotify("line", 4);
  CHECK(Chr::sent == 40);
  // Nothing moves any more: the bridge waits once, not for every line.
  Chr::room = 0; Chr::msEach = 0;
  const uint32_t before = g_fakeMillis;
  for (int i = 0; i < 40; i++) controlNotify("line", 4);
  CHECK(g_fakeMillis - before < 1000);
  Chr::room = 1000;
  controlNotify("line", 4);
  CHECK(Chr::sent == 41);

  NimBLEDevice::server.peers.clear();
  NimBLEDevice::server.cb->onDisconnect(&NimBLEDevice::server, phone, 0);
  run(5000);
  CHECK(NimBLEDevice::adv.on);

  for (auto *c : NimBLEDevice::clients) delete c;
  printf("all %d checks passed\n", s_checks);
}
