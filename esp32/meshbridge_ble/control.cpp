// control.cpp: how a person sets up and watches the bridge at runtime.
//
// Two ways in, one command language (see docs/esp32-ble.md for the list):
//
//   USB serial console    type commands in any serial monitor at 115200 baud
//   Phone app             the MeshBridge app's "ESP32 bridge" screen, over a
//                         Bluetooth LE service on this board
//
// Security of the phone link:
//   - Both characteristics require an encrypted, MITM-authenticated link
//     (Bluetooth "passkey entry" pairing, LE Secure Connections). The phone
//     must type the six-digit control passkey to pair; the passkey itself is
//     never sent over Bluetooth, only shown on the USB console and on the
//     bridge's own screen, if it has one, while pairing is open.
//   - New phones can only pair while the pairing window is open (after
//     power-on, a press of the BOOT button, or the "pairing" command). At
//     other times a random, unknown passkey is used, so pairing fails.
//   - A phone that types a wrong passkey learns a few bits of it (that is
//     how passkey entry works), so failed pairings are counted, across
//     restarts: after PAIRING_MAX_FAILURES a random passkey is replaced by a
//     new one (shown on the USB console and screen), and a passkey fixed in config.h
//     stops accepting new phones until the pair button is held or
//     "pairing" is typed on the console.
//   - A phone that pairs without the passkey ("Just Works", for phones
//     with no keyboard) is disconnected and its pairing deleted at once.
//   - One phone at a time. Pairing a new phone replaces the previous one.
//   - Radio PINs are write-only: no command ever prints them.
//   - Every command is also checked against the link's security state.

#include <NimBLEDevice.h>
#include "bridge.h"
#include "config.h"
#include "ota.h"
#include "platform.h"

#if ENABLE_BLE_CONTROL
static const char *CONTROL_SERVICE = "6f6e7be0-4df4-4e8f-93a3-510a85320351";
static const char *CONTROL_COMMAND = "6f6e7be1-4df4-4e8f-93a3-510a85320351";  // phone writes a command line
static const char *CONTROL_OUTPUT  = "6f6e7be2-4df4-4e8f-93a3-510a85320351";  // bridge notifies reply lines
static const char *CONTROL_OTA     = "6f6e7be3-4df4-4e8f-93a3-510a85320351";  // phone writes firmware chunks

static NimBLEServer *s_server = nullptr;
static NimBLECharacteristic *s_output = nullptr;

// Phone connection state. Written by Bluetooth callbacks only through
// events; read by the loop task.
static uint16_t s_phoneHandle = BLE_HS_CONN_HANDLE_NONE;
static bool s_phoneTrusted = false;  // encrypted + authenticated
static uint32_t s_phoneSince = 0;     // when the phone connected
// For the screen's "Phone app" page. Written by the Bluetooth task only.
static volatile uint16_t s_phoneLinks = 0, s_lastDrop = 0;
#endif

// Pairing window and failed pairings since the last good one. Read by the
// Bluetooth task in onPassKeyDisplay(); the count is also kept in flash.
static volatile uint32_t s_pairingUntil = 0;
static volatile uint8_t s_pairingFailures = 0;
static uint8_t s_savedFailures = 0;  // loop task: the value last written to flash
static bool s_lockAnnounced = false;
static uint32_t s_pairAttempts = 0;  // phones that started pairing since the start (loop task)
static const bool PASSKEY_IS_RANDOM = CONTROL_PASSKEY < 0;

#if ENABLE_BLE_CONTROL
static const uint32_t NOTIFY_WAIT_MS = 500;   // longest wait to hand a line to the Bluetooth stack
static const uint32_t ADV_RESTART_MS = 3000;  // not advertising this long with no phone: start again
#endif

static bool pairingOpen() { return s_pairingUntil && (int32_t)(s_pairingUntil - millis()) > 0; }

// A phone is connected (the bridge then never reboots itself for recovery).
bool phoneConnected() {
#if ENABLE_BLE_CONTROL
  return s_phoneHandle != BLE_HS_CONN_HANDLE_NONE;
#else
  return false;
#endif
}

void phoneView(PhoneView &v) {
#if ENABLE_BLE_CONTROL
  v.connected = s_phoneTrusted && phoneConnected();
  v.links = s_phoneLinks;
  v.lastDrop = s_lastDrop;
#else
  v.connected = false;
#endif
  const bool open = pairingOpen();
  v.pairingLeft = open ? (uint16_t)((s_pairingUntil - millis()) / 1000 + 1) : 0;
  v.passkey = open ? g_settings.controlPasskey : NO_PIN;
  v.attempts = s_pairAttempts;
}

void openPairingWindow(uint32_t seconds, bool byOwner) {
  // Someone with the console, the button or the paired phone may lift a
  // lockout of a fixed passkey. A random passkey is instead replaced after
  // too many failures (controlPoll), so the count is kept for it.
  if (byOwner && !PASSKEY_IS_RANDOM && s_pairingFailures) {
    s_pairingFailures = 0;
    s_lockAnnounced = false;
    out(TO_SERIAL, "phone pairing unlocked; consider a new passkey (passkey <6 digits>)");
  }
  s_pairingUntil = (millis() + seconds * 1000) | 1;
  out(TO_ALL, "log phone pairing open for %us", (unsigned)seconds);
}

// Picks and saves a new random control passkey and forgets past failures.
static void newRandomPasskey(const char *why) {
  g_settings.controlPasskey = randomPasskey(hwRandom);
  saveSettings();
  s_pairingFailures = 0;
  s_lockAnnounced = false;
  out(TO_ALL, "log %s: the phone passkey was changed (see the USB console)", why);
  out(TO_SERIAL, "New control passkey for the phone app: %06u", (unsigned)g_settings.controlPasskey);
}

// Called once Bluetooth runs (the ESP32's random generator is only truly
// random then): picks the first passkey if none was chosen yet.
void controlEnsurePasskey() {
  if (g_settings.controlPasskey <= 999999) return;
  g_settings.controlPasskey = randomPasskey(hwRandom);
  saveSettings();
}

void controlNotify(const char *line, size_t len) {
#if ENABLE_BLE_CONTROL
  if (!s_output || !s_phoneTrusted || s_phoneHandle == BLE_HS_CONN_HANDLE_NONE) return;
  // The stack holds only about a dozen unsent notifications and refuses more.
  // The status is longer than that, so wait for room instead of losing its
  // end. Called on the loop task only (never from a Bluetooth callback, which
  // could not wait). If nothing moves, the link is as good as gone: don't
  // hold up the bridge for every following line as well.
  static uint32_t stuckAt = 0;
  static bool stuck = false;
  if (stuck && millis() - stuckAt > NOTIFY_WAIT_MS * 4) stuck = false;
  const uint32_t start = millis();
  while (!s_output->notify((const uint8_t *)line, len, s_phoneHandle)) {
    if (stuck) return;
    if (millis() - start >= NOTIFY_WAIT_MS) { stuck = true; stuckAt = millis(); return; }
    delay(5);
  }
  stuck = false;
#else
  (void)line; (void)len;
#endif
}

#if ENABLE_BLE_CONTROL
// ---------------------------------------------------------------------------
// Bluetooth callbacks (Bluetooth task: post events, touch nothing else
// except the pairing window and the bond store)
// ---------------------------------------------------------------------------
// Deletes every bond that is not a configured radio's (and not `keep`).
static void forgetPhones(const NimBLEAddress *keep) {
  for (int i = NimBLEDevice::getNumBonds() - 1; i >= 0; i--) {
    NimBLEAddress a = NimBLEDevice::getBondedAddress(i);
    if ((keep && a == *keep) || isRadioAddress(a.toString().c_str())) continue;
    NimBLEDevice::deleteBond(a);
  }
}

class ServerCallbacks : public NimBLEServerCallbacks {
  void onConnect(NimBLEServer *, NimBLEConnInfo &info) override {
    s_phoneLinks = s_phoneLinks + 1;
    postEvent(EV_PHONE_CONNECTED, 0, info.getConnHandle());
  }
  void onDisconnect(NimBLEServer *, NimBLEConnInfo &info, int reason) override {
    s_lastDrop = (uint16_t)reason;
    postEvent(EV_PHONE_DISCONNECTED, 0, info.getConnHandle());
  }
  // A phone is pairing and must type the passkey we "display".
  uint32_t onPassKeyDisplay() override {
    // Closed window or too many failures: an unknown random passkey, so the
    // pairing fails and reveals nothing about the real one.
    if (!pairingOpen() || s_pairingFailures >= PAIRING_MAX_FAILURES) return randomPasskey(hwRandom);
    s_pairingFailures = s_pairingFailures + 1;  // reset when a pairing succeeds
    postEvent(EV_PHONE_PAIR_ATTEMPT);            // loop() saves the count
    // The bond store holds 3 entries (2 radios + 1 phone). If it is full,
    // make room now by dropping the previous phone; otherwise the stack
    // would drop the oldest bond, which could be a radio's.
    if (NimBLEDevice::getNumBonds() >= CONFIG_BT_NIMBLE_MAX_BONDS) forgetPhones(nullptr);
    return g_settings.controlPasskey;
  }
  // Only happens if we are "keyboard only" because a radio is pairing at
  // that moment: the phone shows a number for us to type, which we can't.
  // Answer with a random number so this pairing fails; the phone can retry.
  void onPassKeyEntry(NimBLEConnInfo &info) override { NimBLEDevice::injectPassKey(info, randomPasskey(hwRandom)); }
  // We never accept numeric comparison: it would let any phone pair by
  // tapping "OK" without knowing the passkey.
  void onConfirmPassKey(NimBLEConnInfo &info, uint32_t) override { NimBLEDevice::injectConfirmPasskey(info, false); }
  void onAuthenticationComplete(NimBLEConnInfo &info) override {
    bool trusted = info.isEncrypted() && info.isAuthenticated() && info.isBonded();
    if (trusted) {
      s_pairingFailures = 0;
      NimBLEAddress me = info.getIdAddress();
      forgetPhones(&me);  // one phone at a time
    } else if (info.isBonded() && !isRadioAddress(info.getIdAddress().toString().c_str())) {
      // Paired without the passkey ("Just Works"): don't keep that bond, or
      // repeated attempts would fill the bond store and push out a radio's.
      NimBLEDevice::deleteBond(info.getIdAddress());
    }
    postEvent(EV_PHONE_SECURED, 0, trusted ? 1 : 0);
  }
};

class CommandCallbacks : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic *c, NimBLEConnInfo &info) override {
    // The stack already refuses unauthenticated writes; check again anyway.
    if (!info.isEncrypted() || !info.isAuthenticated()) return;
    NimBLEAttValue v = c->getValue();
    postEvent(EV_PHONE_LINE, 0, info.getConnHandle(), v.data(), v.size());
  }
};

// Firmware update chunks: [offset u32 LE][data]. Same link checks as
// commands; ota.cpp checks offsets, sizes and contents.
class OtaDataCallbacks : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic *c, NimBLEConnInfo &info) override {
    if (!info.isEncrypted() || !info.isAuthenticated()) return;
    NimBLEAttValue v = c->getValue();
    if (v.size() > EVENT_DATA) return;  // never more than one chunk
    postEvent(EV_OTA_DATA, 0, info.getConnHandle(), v.data(), v.size());
  }
};

static ServerCallbacks s_serverCallbacks;
static CommandCallbacks s_commandCallbacks;
static OtaDataCallbacks s_otaCallbacks;
#endif  // ENABLE_BLE_CONTROL

void controlBegin() {
#if ENABLE_BLE_CONTROL
  s_server = NimBLEDevice::createServer();
  s_server->setCallbacks(&s_serverCallbacks, false);
  s_server->advertiseOnDisconnect(true);
  NimBLEService *svc = s_server->createService(CONTROL_SERVICE);
  NimBLECharacteristic *cmd = svc->createCharacteristic(
      CONTROL_COMMAND, NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_ENC | NIMBLE_PROPERTY::WRITE_AUTHEN, 200);
  cmd->setCallbacks(&s_commandCallbacks);
  NimBLECharacteristic *ota = svc->createCharacteristic(
      CONTROL_OTA, NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_ENC | NIMBLE_PROPERTY::WRITE_AUTHEN, EVENT_DATA);
  ota->setCallbacks(&s_otaCallbacks);
  s_output = svc->createCharacteristic(
      CONTROL_OUTPUT, NIMBLE_PROPERTY::NOTIFY | NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::READ_ENC |
                          NIMBLE_PROPERTY::READ_AUTHEN, 200);
  s_output->setValue("meshbridge");
  s_server->start();  // registers the service with the stack
  s_pairingFailures = s_savedFailures = hwLoadPairFailures();
  NimBLEAdvertising *adv = NimBLEDevice::getAdvertising();
  adv->addServiceUUID(CONTROL_SERVICE);
  adv->enableScanResponse(true);
  adv->setName(g_deviceName);  // name goes in the scan response
  adv->start();
  openPairingWindow(PAIRING_WINDOW_SECONDS, false);  // at every start; does not lift a lockout
#endif
#if ENABLE_SERIAL_CONSOLE
  out(TO_SERIAL, "Control passkey for the phone app: %06u (shown only here)", (unsigned)g_settings.controlPasskey);
#endif
}

#if ENABLE_BLE_CONTROL
// True if the phone we think is connected still is. A disconnect event can
// be lost when the event queue is full; without this check the one phone
// slot would then stay taken until a reboot.
static bool phoneStillConnected() {
  if (s_phoneHandle == BLE_HS_CONN_HANDLE_NONE) return false;
  for (uint16_t h : s_server->getPeerDevices())
    if (h == s_phoneHandle) return true;
  return false;
}

static void forgetPhoneConnection() {
  s_phoneHandle = BLE_HS_CONN_HANDLE_NONE;
  s_phoneTrusted = false;
}
#endif

void controlHandle(const Event &e) {
#if ENABLE_BLE_CONTROL
  switch (e.kind) {
    case EV_PHONE_PAIR_ATTEMPT:
      s_pairAttempts++;
      out(TO_SERIAL, "phone pairing attempt (%u of %u allowed before the passkey is %s)",
          (unsigned)s_pairingFailures, (unsigned)PAIRING_MAX_FAILURES, PASSKEY_IS_RANDOM ? "changed" : "locked");
      break;
    case EV_PHONE_CONNECTED:
      if (s_phoneHandle != BLE_HS_CONN_HANDLE_NONE && s_phoneHandle != e.seq && !phoneStillConnected()) {
        forgetPhoneConnection();  // its disconnect event was lost
      }
      if (s_phoneHandle != BLE_HS_CONN_HANDLE_NONE && s_phoneHandle != e.seq) {
        s_server->disconnect((uint16_t)e.seq);  // one phone at a time
        break;
      }
      s_phoneHandle = (uint16_t)e.seq;
      s_phoneTrusted = false;
      s_phoneSince = millis();
      out(TO_SERIAL, "phone connected");
      break;
    case EV_PHONE_SECURED:
      if (s_phoneHandle == BLE_HS_CONN_HANDLE_NONE) break;
      if (!e.seq) {
        out(TO_SERIAL, "phone did not pair with the passkey; disconnecting");
        s_server->disconnect(s_phoneHandle);
        break;
      }
      s_phoneTrusted = true;
      s_pairingFailures = 0;
      out(TO_SERIAL, "phone paired / bonded");
      break;
    case EV_PHONE_DISCONNECTED:
      if (e.seq != s_phoneHandle) break;
      s_phoneHandle = BLE_HS_CONN_HANDLE_NONE;
      s_phoneTrusted = false;
      out(TO_SERIAL, "phone disconnected");
      otaPhoneGone();
      break;
    case EV_PHONE_LINE: {
      if (!s_phoneTrusted || e.seq != s_phoneHandle) break;
      char line[EVENT_DATA + 1];
      memcpy(line, e.data, e.len);
      line[e.len] = 0;
      handleCommand(line, TO_PHONE);
      break;
    }
    case EV_OTA_DATA:
      if (s_phoneTrusted && e.seq == s_phoneHandle) otaData(e);
      break;
    default:
      break;
  }
#else
  (void)e;
#endif
}

void controlPoll(uint32_t now) {
#if ENABLE_BLE_CONTROL
  // Failed phone pairings: keep the count in flash, and act on too many.
  const uint8_t failures = s_pairingFailures;
  if (failures != s_savedFailures) {
    hwSavePairFailures(failures);
    s_savedFailures = failures;
  }
  if (failures >= PAIRING_MAX_FAILURES) {
    if (PASSKEY_IS_RANDOM) {
      newRandomPasskey("too many failed phone pairings");
      hwSavePairFailures(0);
      s_savedFailures = 0;
    } else if (!s_lockAnnounced) {
      s_lockAnnounced = true;
      s_pairingUntil = 0;
      out(TO_ALL, "log too many failed phone pairings: new phones are refused until the pair button is held "
                  "or 'pairing' is typed on the USB console");
    }
  }
  // Keep advertising while no phone is connected. The stack stops when a phone
  // starts to connect; if that link breaks before it is fully up it reports
  // neither a connection nor a disconnection, so nothing starts it again and
  // the phone could not find the bridge until a reboot.
  static uint32_t lastAdvOk = 0;
  if (s_phoneHandle != BLE_HS_CONN_HANDLE_NONE || NimBLEDevice::getAdvertising()->isAdvertising()) {
    lastAdvOk = now;
  } else if (now - lastAdvOk > ADV_RESTART_MS) {
    lastAdvOk = now;  // if it fails, try again after the same time
    if (NimBLEDevice::startAdvertising()) out(TO_SERIAL, "Bluetooth advertising had stopped; started again");
  }
  // Catch a phone disconnect whose event was lost (see phoneStillConnected).
  static uint32_t lastPeerCheck = 0;
  if (s_phoneHandle != BLE_HS_CONN_HANDLE_NONE && now - lastPeerCheck > 5000) {
    lastPeerCheck = now;
    if (!phoneStillConnected()) {
      forgetPhoneConnection();
      out(TO_SERIAL, "phone disconnected");
    }
  }
  // A phone that connects but never pairs would block the one phone slot:
  // give it 90 s (time to type the passkey), then disconnect it.
  if (s_phoneHandle != BLE_HS_CONN_HANDLE_NONE && !s_phoneTrusted && now - s_phoneSince > 90000) {
    out(TO_SERIAL, "phone did not pair within 90 s; disconnecting");
    s_server->disconnect(s_phoneHandle);
    s_phoneSince = now;  // don't repeat every loop while the disconnect completes
  }
#endif
#if ENABLE_SERIAL_CONSOLE
  // Line-buffered console input. Characters are not echoed (so a PIN typed
  // in a terminal is not repeated back); most serial monitors show what you
  // type anyway.
  static char buf[200];
  static size_t len = 0;
  static bool overflow = false;
  while (Serial.available()) {
    char c = (char)Serial.read();
    if (c == '\r' || c == '\n') {
      if (len && !overflow) { buf[len] = 0; handleCommand(buf, TO_SERIAL); }
      else if (overflow) out(TO_SERIAL, "err line too long");
      len = 0;
      overflow = false;
    } else if (len < sizeof(buf) - 1) {
      buf[len++] = c;
    } else {
      overflow = true;
    }
  }
#endif
  (void)now;
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------
// Deletes our bond with a radio. The address type (public / random) is not
// stored, so try both.
static void forgetBond(const char *addr) {
  if (!addr[0]) return;
  NimBLEDevice::deleteBond(NimBLEAddress(std::string(addr), BLE_ADDR_PUBLIC));
  NimBLEDevice::deleteBond(NimBLEAddress(std::string(addr), BLE_ADDR_RANDOM));
}

// "setting <name> <value> min=.. max=.. rec=.. off=0|1" for a number,
// "setting <name> <tag> rec=<tag> tag=1" for a tag.
static void settingLine(uint8_t to, TunableId id) {
  const TunableInfo &t = TUNABLES[id];
  out(to, "setting %s %u min=%u max=%u rec=%u off=%d", t.key, (unsigned)relayValue(id), (unsigned)t.lo, (unsigned)t.hi,
      (unsigned)t.rec, t.zeroOff ? 1 : 0);
}
static void tagLine(uint8_t to, TagId id) {
  out(to, "setting %s %s rec=%s tag=1", TAG_KEYS[id], relayTag(id), TAG_DEFAULTS[id]);
}
static void sendSettings(uint8_t to) {
  for (uint8_t i = 0; i < TUN_COUNT; i++) settingLine(to, (TunableId)i);
  for (uint8_t i = 0; i < TAG_COUNT; i++) tagLine(to, (TagId)i);
  out(to, "setting-end %u", (unsigned)(TUN_COUNT + TAG_COUNT));
}

// "set", "set <name> <value|default|config>", "set defaults".
static void setCommand(int argc, char **argv, uint8_t replyTo) {
  if (argc < 2) { sendSettings(replyTo); out(replyTo, "ok set"); return; }
  if (!strcmp(argv[1], "defaults")) {  // every relay setting and tag back to the recommended value
    for (uint8_t i = 0; i < TUN_COUNT; i++) g_settings.tun[i] = TUNABLES[i].rec;
    for (uint8_t i = 0; i < TAG_COUNT; i++) strlcpyTag(g_settings.tags[i], TAG_DEFAULTS[i]);
    saveSettings();
    relaySettingsChanged();
    out(replyTo, "ok set defaults");
    sendSettings(TO_ALL);
    return;
  }
  if (argc < 3) { out(replyTo, "err set usage: set | set <name> <value|default|config> | set defaults"); return; }
  Settings cfg;
  relaySettingDefaults(cfg);
  const char *word = argv[2];
  TunableId id;
  TagId tg;
  if (parseTunableKey(argv[1], id)) {
    const TunableInfo &t = TUNABLES[id];
    uint32_t v;
    if (!strcmp(word, "default")) v = t.rec;
    else if (!strcmp(word, "config")) v = cfg.tun[id];
    else if (t.zeroOff && !strcmp(word, "off")) v = 0;
    else if (!parseSmall(word, 65535, v) || !tunableAllowed(id, v)) {
      out(replyTo, "err set %s must be %u-%u%s", t.key, (unsigned)t.lo, (unsigned)t.hi, t.zeroOff ? " (or 0 = off)" : "");
      return;
    }
    g_settings.tun[id] = (uint16_t)v;
    saveSettings();
    relaySettingsChanged();
    out(replyTo, "ok set %s %u", t.key, (unsigned)v);
    if (const char *w = tunableWarning(id, v)) out(replyTo, "log warning: %s %u: %s", t.key, (unsigned)v, w);
    settingLine(TO_ALL, id);
  } else if (parseTagKey(argv[1], tg)) {
    const char *v = !strcmp(word, "default") ? TAG_DEFAULTS[tg] : !strcmp(word, "config") ? cfg.tags[tg] : word;
    if (!tagValid(v)) { out(replyTo, "err set %s must be 2-8 printable characters without spaces", TAG_KEYS[tg]); return; }
    const TagId other = (TagId)(tg ^ 1);  // MC <-> MT, MTA <-> MTB
    if (!strcmp(v, relayTag(other))) {
      out(replyTo, "err set %s must differ from %s (%s)", TAG_KEYS[tg], TAG_KEYS[other], relayTag(other));
      return;
    }
    strlcpyTag(g_settings.tags[tg], v);
    saveSettings();
    out(replyTo, "ok set %s %s", TAG_KEYS[tg], relayTag(tg));
    if (strcmp(v, TAG_DEFAULTS[tg]) != 0) out(replyTo, "log warning: %s %s: %s", TAG_KEYS[tg], v, TAG_WARNING);
    tagLine(TO_ALL, tg);
  } else {
    out(replyTo, "err set unknown setting %s (type set for the list)", argv[1]);
  }
}

static void sendStatus(uint8_t to) {
  out(to, "hello meshbridge-ble proto=%d fw=%s hw=%s board=%s ota=%s signed=%d mode=%s pt=%s set=1", CONTROL_PROTOCOL,
      FW_VERSION, hwChipName(), otaBoard(), otaMode(), otaSigned() ? 1 : 0, modeName(radiosMode()),
      passthroughName(g_settings.passthrough));
  otaStatusLine(to);  // early: the app confirms a new firmware when it sees this
  radioStatusLine(RADIO_MT, to);
  radioStatusLine(RADIO_MC, to);
  for (uint8_t i = 0; i < g_settings.pairs.n; i++) {
    const ChannelPair &p = g_settings.pairs.p[i];
    out(to, "chan %u %u %s", p.mc, p.mt, directionName(p.dir));
  }
  out(to, "chan-end %u", g_settings.pairs.n);
  passthroughStatusLine(to);
  screenStatusLine(to);
  sendSettings(to);
  out(to, "stats tomt=%u tomc=%u dropped=%u heap=%u up=%u pairing=%d boot=%s", (unsigned)g_stats.toMt,
      (unsigned)g_stats.toMc, (unsigned)g_stats.dropped, (unsigned)hwFreeHeap(), (unsigned)(millis() / 1000),
      pairingOpen() ? 1 : 0, g_bootReason);
}

static void printHelp(uint8_t to) {
  if (radiosMode() == MODE_MT_MT) {
    out(to, "help Meshtastic-to-Meshtastic mode: mt (or a) = Meshtastic radio A, mc (or b) = Meshtastic radio B;");
    out(to, "help   chan add <B slot 0-7> <A slot 0-7> [both|a2b|b2a]");
    out(to, "help passthrough [off|channels|all]  same channel (name and key) on both radios: pass the");
    out(to, "help   original encrypted packets instead of tagged text; all = also direct messages");
  }
  static const char *lines[] = {
      "mode [mc-mt|mt-mt]             show or change what is bridged (MeshCore-Meshtastic or two Meshtastic)",
      "status                         radios, channel pairs, counters",
      "scan [seconds]                 list nearby Meshtastic / MeshCore radios",
      "radio <mt|mc> <address> [pin]  choose a radio (and its pairing PIN)",
      "radio <mt|mc> none             forget a radio",
      "pin <mt|mc> <123456|none>      set (or answer a request for) a radio's PIN",
      "chan add <mc> <mt> [both|mc2mt|mt2mc]   bridge a channel pair",
      "chan del <mc> <mt> | chan clear",
      "pair <mt|mc>                   pair with the radio again from scratch (forgets the old pairing)",
      "reconnect [mt|mc]              drop and redo the radio connections (keeps pairings)",
      "test                           send a test message into both meshes (first channel pair)",
      "pairing                        let a new phone pair (window opens)",
      "passkey [123456]               show (console only) or change the phone passkey",
      "set                            list the relay settings (value, range, recommended)",
      "set <name> <value>             change one, e.g. set sender_limit 10 (see docs/esp32-ble.md)",
      "set <name> default|config      back to the recommended / the config.h value; set defaults = all",
      "ota [status|confirm|abort|key|allow] firmware updates (sent from the phone app; allow = I am at the board)",
      "screen                         show the screen's state and pins",
      "screen set <display> <pins>    use a screen wired to the board, e.g. screen set ssd1306 sda=21 scl=22",
      "screen off|default             no screen / the one this board is sold with",
      "factory-reset                  back to config.h, forget all pairings",
      "reboot",
  };
  for (const char *l : lines) out(to, "help %s", l);
}

// Runs one command line from the console (replyTo = TO_SERIAL) or the
// phone (TO_PHONE). Replies: "ok <cmd>" or "err <cmd> <reason>", plus any
// data lines. State changes are announced to both.
void handleCommand(char *line, uint8_t replyTo) {
  char *argv[6];
  int argc = tokenize(line, argv, 6);
  if (argc == 0) return;
  const char *cmd = argv[0];
  RadioId r;
  uint32_t a, b, pin;
  Direction d;

  if (!strcmp(cmd, "help")) {
    printHelp(replyTo);
  } else if (!strcmp(cmd, "mode")) {
    BridgeMode m;
    if (argc < 2) { out(replyTo, "mode %s", modeName(g_settings.mode)); out(replyTo, "ok mode"); return; }
    if (!parseMode(argv[1], m)) { out(replyTo, "err mode usage: mode <mc-mt|mt-mt>"); return; }
    if (m == g_settings.mode) { out(replyTo, "ok mode %s", modeName(m)); return; }
    // The second radio is a different kind now: forget it (and its pairing),
    // start again with primary channel to primary channel, and restart so
    // the right radio link is set up.
    forgetBond(g_settings.radio[RADIO_MC].addr);
    g_settings.radio[RADIO_MC].addr[0] = 0;
    g_settings.radio[RADIO_MC].pin = NO_PIN;
    g_settings.pairs.n = 0;
    g_settings.pairs.add({0, 0, DIR_BOTH});
    g_settings.mode = m;
    saveSettings();
    out(replyTo, "ok mode %s", modeName(m));
    bridgeReboot("restart");
  } else if (!strcmp(cmd, "passthrough")) {
    Passthrough p;
    if (argc < 2) { passthroughStatusLine(replyTo); out(replyTo, "ok passthrough"); return; }
    if (!parsePassthrough(argv[1], p)) { out(replyTo, "err passthrough usage: passthrough <off|channels|all>"); return; }
    g_settings.passthrough = p;
    saveSettings();
    passthroughReplan();
    out(replyTo, "ok passthrough %s%s", passthroughName(p),
        p != PT_OFF && g_settings.mode != MODE_MT_MT ? " (used in mt-mt mode only)" : "");
  } else if (!strcmp(cmd, "set")) {
    setCommand(argc, argv, replyTo);
  } else if (!strcmp(cmd, "status")) {
    sendStatus(replyTo);
  } else if (!strcmp(cmd, "scan")) {
    uint32_t secs = 10;
    if (argc > 1 && !parseSmall(argv[1], 30, secs)) { out(replyTo, "err scan seconds must be 1-30"); return; }
    startUserScan(secs ? secs : 10);
  } else if (!strcmp(cmd, "radio")) {
    if (argc < 3 || !parseRadio(argv[1], r)) { out(replyTo, "err radio usage: radio <mt|mc> <address|none> [pin]"); return; }
    char addr[18];
    if (!parseAddress(strcmp(argv[2], "none") ? argv[2] : "", addr)) { out(replyTo, "err radio bad address"); return; }
    if (argc > 3 && !parsePin(argv[3], pin)) { out(replyTo, "err radio PIN must be 6 digits"); return; }
    const RadioId other = r == RADIO_MT ? RADIO_MC : RADIO_MT;
    if (addr[0] && !strcmp(addr, g_settings.radio[other].addr)) { out(replyTo, "err radio already used as the other radio"); return; }
    RadioSettings &rs = g_settings.radio[r];
    if (strcmp(rs.addr, addr) != 0) {
      forgetBond(rs.addr);  // the old radio's pairing is no longer needed
      rs.pin = NO_PIN;      // a PIN belongs to one radio
      setPinTyped(g_settings, r, false);
    }
    strlcpy(rs.addr, addr, sizeof(rs.addr));
    if (argc > 3) { rs.pin = pin; setPinTyped(g_settings, r, false); }
    saveSettings();
    radiosRestart(r);
    out(replyTo, "ok radio");
  } else if (!strcmp(cmd, "pin")) {
    if (argc < 3 || !parseRadio(argv[1], r)) { out(replyTo, "err pin usage: pin <mt|mc> <123456|none>"); return; }
    if (!strcmp(argv[2], "none")) {
      g_settings.radio[r].pin = NO_PIN;
      setPinTyped(g_settings, r, false);
    } else if (parsePin(argv[2], pin)) {
      // An answer to the radio's request is used once, not stored (see pinTyped()).
      if (!radiosProvidePin(r, pin)) {
        g_settings.radio[r].pin = pin;
        setPinTyped(g_settings, r, false);
      }
    } else {
      out(replyTo, "err pin must be 6 digits");
      return;
    }
    saveSettings();
    out(replyTo, "ok pin");
    radioStatusLine(r, TO_ALL);
  } else if (!strcmp(cmd, "chan")) {
    // The "mc" slot's radio is a second Meshtastic in mt-mt mode: 8 slots.
    const uint8_t mcMax = slotMaxMc(g_settings.mode);
    if (argc >= 4 && !strcmp(argv[1], "add") && parseSmall(argv[2], mcMax, a) && parseSmall(argv[3], MT_MAX_SLOT, b)) {
      d = DIR_BOTH;
      if (argc > 4 && !parseDirection(argv[4], d)) { out(replyTo, "err chan direction must be both, mc2mt or mt2mc (a2b or b2a)"); return; }
      if (!g_settings.pairs.add({(uint8_t)a, (uint8_t)b, d})) { out(replyTo, "err chan table full (max %u)", MAX_PAIRS); return; }
    } else if (argc >= 4 && !strcmp(argv[1], "del") && parseSmall(argv[2], mcMax, a) && parseSmall(argv[3], MT_MAX_SLOT, b)) {
      if (!g_settings.pairs.remove((uint8_t)a, (uint8_t)b)) { out(replyTo, "err chan no such pair"); return; }
    } else if (argc >= 2 && !strcmp(argv[1], "clear")) {
      g_settings.pairs.n = 0;
    } else {
      if (g_settings.mode == MODE_MT_MT)
        out(replyTo, "err chan usage: chan add <B 0-7> <A 0-7> [both|a2b|b2a] | chan del <B> <A> | chan clear");
      else
        out(replyTo, "err chan usage: chan add <mc 0-39> <mt 0-7> [both|mc2mt|mt2mc] | chan del <mc> <mt> | chan clear");
      return;
    }
    saveSettings();
    passthroughReplan();  // which pairs pass through may have changed
    out(replyTo, "ok chan");
    for (uint8_t i = 0; i < g_settings.pairs.n; i++)
      out(TO_ALL, "chan %u %u %s", g_settings.pairs.p[i].mc, g_settings.pairs.p[i].mt, directionName(g_settings.pairs.p[i].dir));
    out(TO_ALL, "chan-end %u", g_settings.pairs.n);
  } else if (!strcmp(cmd, "pair")) {
    // Start pairing with a chosen radio right now, from scratch: forget our
    // old keys for it, skip any retry wait, and go through search, connect
    // and PIN pairing again. Progress arrives as "radio" / "pin-needed" /
    // "fail" lines.
    if (argc < 2 || !parseRadio(argv[1], r)) { out(replyTo, "err pair usage: pair <mt|mc>"); return; }
    if (!radioHasAddress(r)) { out(replyTo, "err pair choose the radio first (radio %s <address>)", radioTag(r)); return; }
    forgetBond(g_settings.radio[r].addr);
    radiosRestart(r);
    out(replyTo, "ok pair");
  } else if (!strcmp(cmd, "test")) {
    // One tagged test message into each mesh on the first channel pair, so
    // a person can check both apps. Tagged, so no bridge relays it back.
    if (g_settings.pairs.n == 0) { out(replyTo, "err test add a channel pair first"); return; }
    const ChannelPair &p = g_settings.pairs.p[0];
    char text[80];
    const bool mtmt = radiosMode() == MODE_MT_MT;
    formatRelay(text, sizeof(text), relayTag(mtmt ? TAG_MTB : TAG_MC), "meshbridge", "test message from the bridge",
                relayValue(TUN_BYTES_MT));
    bool mt = radioSend(RADIO_MT, p.mt, text);
    formatRelay(text, sizeof(text), relayTag(mtmt ? TAG_MTA : TAG_MT), "meshbridge", "test message from the bridge",
                mtmt ? relayValue(TUN_BYTES_MT) : relayValue(TUN_BYTES_MC));
    bool mc = radioSend(RADIO_MC, p.mc, text);
    out(replyTo, "ok test mt=%s mtch=%u mc=%s mcch=%u", mt ? "sent" : "not_ready", p.mt, mc ? "sent" : "not_ready", p.mc);
  } else if (!strcmp(cmd, "reconnect")) {
    if (argc > 1 && !parseRadio(argv[1], r)) { out(replyTo, "err reconnect usage: reconnect [mt|mc]"); return; }
    radiosRestart(argc > 1 ? (int)r : -1);
    out(replyTo, "ok reconnect");
  } else if (!strcmp(cmd, "pairing")) {
    openPairingWindow(PAIRING_WINDOW_SECONDS, true);
    // Typed on the USB console = someone at the board. Not from the phone:
    // the passkey alone must not allow an update the bridge can't verify.
    if (replyTo == TO_SERIAL) otaOwnerPresent();
    out(replyTo, "ok pairing");
  } else if (!strcmp(cmd, "passkey")) {
    if (argc == 1) {
      // Shown only on the wired console, never over Bluetooth.
      if (replyTo == TO_SERIAL) out(TO_SERIAL, "passkey %06u", (unsigned)g_settings.controlPasskey);
      else out(replyTo, "err passkey is shown only on the USB console");
      return;
    }
    if (!parsePin(argv[1], pin)) { out(replyTo, "err passkey must be 6 digits"); return; }
    if (weakPasskey(pin)) { out(replyTo, "err passkey too easy to guess"); return; }
    g_settings.controlPasskey = pin;
    saveSettings();
    s_pairingFailures = 0;  // a new secret: earlier failed attempts tell nothing about it
    s_lockAnnounced = false;
    out(replyTo, "ok passkey (used for the next phone pairing)");
  } else if (!strcmp(cmd, "ota")) {
    otaCommand(argc, argv, replyTo);
  } else if (!strcmp(cmd, "screen")) {
    screenCommand(argc, argv, replyTo);
  } else if (!strcmp(cmd, "factory-reset")) {
    out(replyTo, "ok factory-reset");
    factoryReset();
  } else if (!strcmp(cmd, "reboot")) {
    out(replyTo, "ok reboot");
    bridgeReboot("restart");
  } else {
    out(replyTo, "err %s unknown command (try help)", cmd);
  }
}
