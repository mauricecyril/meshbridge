// radios.cpp: the bridge as a Bluetooth central, connected to both radios.
//
// Two slots, "mt" and "mc" (RadioId). In the default mode the "mc" slot is a
// MeshCoreLink; in Meshtastic-to-Meshtastic mode it is a second
// MeshtasticLink (radio B). The mode is read once at start; changing it
// restarts the bridge (see the "mode" command), so a link never changes kind.
//
// Each radio has a RadioLink that walks through these states:
//
//   OFF ──(address set)──► WAITING ──(backoff over)──► SEARCHING (scan for its address)
//    ▲                        ▲                             │ found
//    │                        │ any failure,                ▼
//    │                        │ link loss,             CONNECTING
//    │                        │ radio power cycle           │ connected
//    │                        │                             ▼
//    │                        └──────────────────────── SECURING (pair with PIN, or
//    │                                                      │      reuse the bond)
//    │                                                      ▼
//    └──(address cleared)                                 SETUP (find characteristics,
//                                                           │    protocol handshake)
//                                                           ▼
//                                                         READY
//
// Backoff after a failure: 2 s, 4 s, 8 s ... 60 s, plus up to 2 s of jitter,
// reset after a successful connection. So the bridge reconnects by itself
// after the radio reboots, is switched off for a while, or goes out of range.
//
// Pairing: the radios use "passkey entry" pairing, where the radio shows
// (or has fixed) a 6-digit PIN and the other side types it in. While one of
// our links is pairing we announce "keyboard only" so the radio picks that
// method, and we answer with the stored PIN. If no PIN is stored we ask on
// the console and in the app ("pin-needed mt") and wait up to 30 s for it.
// A PIN typed that way is used once and not stored: radios that show a PIN
// make a new one for every pairing.
// The rest of the time we announce "display only", so a phone pairing with
// our control service has to type the passkey we hold (see control.cpp).

#include <NimBLEDevice.h>
#include "bridge.h"
#include "config.h"
#include "platform.h"

// Meshtastic BLE API (https://meshtastic.org/docs/development/device/client-api/)
static const char *MT_SERVICE    = "6ba1b218-15a8-461f-9fa8-5dcae273eafd";
static const char *MT_TO_RADIO   = "f75c76d2-129e-4dad-a1dd-7866124401e7";
static const char *MT_FROM_RADIO = "2c55e69e-4993-11ed-b878-0242ac120002";
static const char *MT_FROM_NUM   = "ed9da18c-a800-4f66-a670-aa7547e34453";
// MeshCore BLE companion = Nordic UART Service
static const char *MC_SERVICE    = "6e400001-b5a3-f393-e0a9-e50e24dcca9e";
static const char *MC_RX         = "6e400002-b5a3-f393-e0a9-e50e24dcca9e";  // we write
static const char *MC_TX         = "6e400003-b5a3-f393-e0a9-e50e24dcca9e";  // radio notifies

enum LinkState : uint8_t { LINK_OFF, LINK_WAITING, LINK_SEARCHING, LINK_CONNECTING, LINK_SECURING, LINK_SETUP, LINK_READY };
static const char *stateName(LinkState s) {
  static const char *names[] = {"off", "waiting", "searching", "connecting", "pairing", "setup", "ready"};
  return names[s];
}

static const uint32_t SEARCH_MS      = 6000;    // one scan for the radio's address
static const uint32_t CONNECT_MS     = 15000;
static const uint32_t SECURE_MS      = 45000;   // includes up to 30 s waiting for a typed PIN
static const uint32_t SETUP_MS       = 60000;   // a big Meshtastic node list takes a while
static const uint32_t MAX_BACKOFF_MS = 60000;

// Pairing method switch (see top of file). Only one link pairs at a time.
static class RadioLink *s_pairingOwner = nullptr;

// ---------------------------------------------------------------------------
// Scanner: one shared scan, used both to find configured radios and for the
// user's "scan" command.
// ---------------------------------------------------------------------------
static char s_targets[2][18];          // addresses being searched for (copied under hwLock)
static volatile bool s_userScan = false;

class ScanCallbacks : public NimBLEScanCallbacks {
  // Runs on the Bluetooth task: only copy and post.
  void onResult(const NimBLEAdvertisedDevice *d) override {
    ScanInfo info = {};
    strlcpy(info.addr, d->getAddress().toString().c_str(), sizeof(info.addr));
    info.addrType = d->getAddress().getType();
    info.rssi = (int8_t)d->getRSSI();
    std::string name = d->haveName() ? d->getName() : std::string();
    sanitizeText((const uint8_t *)name.data(), name.size(), info.name, sizeof(info.name));
    tokenSafe(info.name);
    bool mt = d->isAdvertisingService(NimBLEUUID(MT_SERVICE)) || strncmp(info.name, "Meshtastic", 10) == 0;
    bool mc = d->isAdvertisingService(NimBLEUUID(MC_SERVICE)) || strncmp(info.name, "MeshCore", 8) == 0;
    strlcpy(info.kind, mt ? "mt" : mc ? "mc" : "?", sizeof(info.kind));

    bool target;
    hwLock();
    target = (s_targets[0][0] && strcasecmp(info.addr, s_targets[0]) == 0) ||
             (s_targets[1][0] && strcasecmp(info.addr, s_targets[1]) == 0);
    hwUnlock();
    if (target || (s_userScan && (mt || mc))) postEvent(EV_SCAN_RESULT, 0, 0, &info, sizeof(info));
  }
  void onScanEnd(const NimBLEScanResults &, int) override { postEvent(EV_SCAN_END); }
};
static ScanCallbacks s_scanCallbacks;
static uint32_t s_scanUntil = 0;  // millis() when the current scan ends; 0 = idle

static bool scanning() { return NimBLEDevice::getScan()->isScanning(); }

static void startScan(uint32_t ms) {
  NimBLEScan *scan = NimBLEDevice::getScan();
  if (scan->isScanning()) return;
  if (scan->start(ms, false, true)) s_scanUntil = millis() + ms;
}

void startUserScan(uint32_t seconds) {
  s_userScan = true;
  NimBLEDevice::getScan()->stop();  // restart so every radio is reported again
  startScan(seconds * 1000);
  out(TO_ALL, "scan started %us", (unsigned)seconds);
}

// ---------------------------------------------------------------------------
// RadioLink: connection management shared by both radios
// ---------------------------------------------------------------------------
class RadioLink : public NimBLEClientCallbacks {
 public:
  RadioLink(RadioId id, const char *service) : m_id(id), m_service(service) {}
  virtual ~RadioLink() = default;

  void begin() {
    // One client per radio, created once and reused for every reconnect, so
    // reconnecting never allocates a new client.
    m_client = NimBLEDevice::createClient();
    m_client->setClientCallbacks(this, false);
    m_client->setConnectTimeout(CONNECT_MS / 2);
    // 30-50 ms connection interval; the link counts as lost after 4 s of
    // silence (supervision timeout), so a radio that loses power or reboots
    // is noticed within seconds and the reconnect starts at once.
    // While connecting, listen 60 ms out of every 100 ms (default: always), so
    // the phone can still reach us meanwhile.
    m_client->setConnectionParams(24, 40, 0, 400, 160, 96);
    restart();
  }

  // Re-reads the radio's settings and starts over (also after a change).
  void restart() {
    // Can be called in any state, also half-way through connecting or pairing
    // ("pair" again, a new PIN): stop that attempt and give up the pairing
    // turn, or neither radio could ever start connecting again.
    if (m_state == LINK_CONNECTING) m_client->cancelConnect();
    releasePairing();
    disconnect();
    resetProtocol();
    m_failures = 0;
    m_refusals = 0;
    m_lastFail = "";
    const char *addr = g_settings.radio[m_id].addr;
    hwLock();
    strlcpy(s_targets[m_id], addr, sizeof(s_targets[m_id]));
    hwUnlock();
    m_peerName[0] = 0;
    setState(addr[0] ? LINK_WAITING : LINK_OFF);
    m_nextAttempt = millis();
  }

  bool ready() const { return m_state == LINK_READY; }
  bool hasAddress() const { return g_settings.radio[m_id].addr[0] != 0; }

  // Answers the radio's request for its PIN. False if it is not asking.
  bool providePin(uint32_t pin) {
    if (!m_pinWaiting) return false;
    m_pinWaiting = false;
    m_pinTyped = true;
    // Same as NimBLEDevice::injectPassKey(), which needs a connection-info
    // object we cannot keep; the connection handle is enough.
    ble_sm_io io = {};
    io.action = BLE_SM_IOACT_INPUT;
    io.passkey = pin;
    ble_sm_inject_io(m_pendingHandle, &io);
    out(TO_ALL, "log %s: PIN entered", radioName(m_id, g_settings.mode));
    return true;
  }

  void statusLine(uint8_t sinks) {
    const RadioSettings &r = g_settings.radio[m_id];
    out(sinks, "radio %s %s addr=%s pin=%s name=%s pin_wait=%d",
        radioTag(m_id), stateName(m_state), r.addr[0] ? r.addr : "-",
        r.pin == NO_PIN ? "none" : "set", m_peerName[0] ? m_peerName : "-", m_pinWaiting ? 1 : 0);
  }

  void view(RadioView &v) const {
    v.chosen = hasAddress();
    v.ready = ready();
    v.pinWaiting = m_pinWaiting;
    v.state = stateName(m_state);
    v.lastFail = m_lastFail;
  }

  // ---- called by loop() -------------------------------------------------
  void poll(uint32_t now) {
    switch (m_state) {
      case LINK_OFF:
      case LINK_READY:
        break;
      case LINK_WAITING:
        // One link pairs at a time (pairing method switch); scans are shared.
        if ((int32_t)(now - m_nextAttempt) >= 0 && s_pairingOwner == nullptr) {
          m_found = false;
          setState(LINK_SEARCHING);
          m_deadline = now + SEARCH_MS + 2000;
          startScan(SEARCH_MS);
        }
        break;
      case LINK_SEARCHING:
        if (m_found) {
          if (s_pairingOwner == nullptr) {
            NimBLEDevice::getScan()->stop();  // connecting while scanning is not allowed
            connectNow(now);
          } else {
            m_deadline = now + SEARCH_MS;  // found; wait for the other radio to finish pairing
          }
        } else if (!scanning() && (int32_t)(now - m_deadline) >= 0) {
          fail("not_found", "not found (switched off, Bluetooth off, or connected to another phone?)");
        } else if (!scanning() && !m_found) {
          startScan(SEARCH_MS);  // a user scan ended early; keep looking until the deadline
        }
        break;
      case LINK_CONNECTING:
      case LINK_SECURING:
      case LINK_SETUP:
        if ((int32_t)(now - m_deadline) >= 0) {
          if (m_state != LINK_SECURING) fail("timeout", "timed out");
          else if (m_pinWaiting) fail("pin_timeout", "no PIN entered in time");
          else fail("wrong_pin", "pairing failed (wrong PIN?)");
          break;
        }
        if (m_state == LINK_SETUP) tick(now);
        break;
    }
    if (m_state == LINK_READY) tick(now);
  }

  void handle(const Event &e) {
    switch (e.kind) {
      case EV_SCAN_RESULT: {
        const ScanInfo *info = (const ScanInfo *)e.data;
        if (m_state == LINK_SEARCHING && strcasecmp(info->addr, g_settings.radio[m_id].addr) == 0) {
          m_peer = NimBLEAddress(std::string(info->addr), info->addrType);
          strlcpy(m_peerName, info->name, sizeof(m_peerName));
          m_found = true;
        }
        break;
      }
      case EV_RADIO_CONNECTED:
        if (m_state != LINK_CONNECTING) {
          // We gave up on this attempt just as it succeeded: don't keep a link
          // nobody uses (the radio would be busy, and we could not reconnect).
          if (m_state < LINK_CONNECTING) disconnect();
          break;
        }
        m_seq = e.seq;
        setState(LINK_SECURING);
        m_deadline = millis() + SECURE_MS;
        // Encrypt with the stored bond, or pair (the radio asks for its PIN).
        if (!m_client->secureConnection(true)) fail("pair_failed", "could not start pairing");
        break;
      case EV_RADIO_CONNECT_FAIL:
        if (m_state == LINK_CONNECTING) fail("connect_failed", "connection failed");
        break;
      case EV_RADIO_SECURED:
        if (m_state != LINK_SECURING || e.seq != m_seq) break;
        // If the radio has a PIN, the link must be authenticated with it. A
        // device that pairs "Just Works" instead (no PIN) at the radio's
        // address is not the radio we paired with: don't talk to it, and
        // don't keep its keys.
        if ((m_pinTyped || pinRequired(g_settings, m_id)) && !(e.len && e.data[0])) {
          NimBLEDevice::deleteBond(m_peer);
          fail("not_secure", "paired without the PIN; refused (if the radio is set to No PIN, clear the PIN: pin "
                             "<mt|mc> none)");
          break;
        }
        if (m_pinTyped && !pinTyped(g_settings, m_id)) {
          setPinTyped(g_settings, m_id, true);
          saveSettings();
        }
        releasePairing();
        setState(LINK_SETUP);
        m_deadline = millis() + SETUP_MS;
        resetProtocol();
        if (!setupProtocol()) fail("wrong_firmware", "not the expected firmware, or setup failed");
        break;
      case EV_RADIO_PIN_NEEDED:
        if (m_state != LINK_SECURING) break;
        out(TO_ALL, "pin-needed %s", radioTag(m_id));
        out(TO_SERIAL, "%s radio asks for its pairing PIN: type  pin %s 123456  (the PIN on its screen)",
            radioName(m_id, g_settings.mode), radioTag(m_id));
        break;
      case EV_RADIO_DISCONNECTED:
        if (e.seq != m_seq || m_state < LINK_SECURING) break;
        // A radio that drops the link while pairing has refused it: wrong
        // PIN, or it still holds an old pairing with us.
        if (m_pinWaiting) fail("pin_timeout", "no PIN entered in time");
        else if (m_state == LINK_SECURING) fail("wrong_pin", "pairing refused (wrong PIN, or the radio remembers an old pairing)");
        else fail("link_lost", "link lost");
        break;
      case EV_RADIO_DATA:
        if (m_state == LINK_SETUP || m_state == LINK_READY) onData(e.data, e.len);
        break;
      default:
        break;
    }
  }

 protected:
  // Find characteristics, subscribe, start the handshake. False = wrong device.
  virtual bool setupProtocol() = 0;
  virtual void resetProtocol() = 0;
  virtual void onData(const uint8_t *data, size_t len) = 0;
  virtual void tick(uint32_t now) = 0;

  void markReady() {
    if (m_state == LINK_READY) return;
    m_failures = 0;
    m_refusals = 0;
    m_lastFail = "";
    setState(LINK_READY);
  }

  // Gives up on the current attempt and schedules a retry. `code` is a
  // fixed word the app turns into plain-language help (see docs/esp32-ble.md):
  // not_found, connect_failed, pair_failed, wrong_pin, not_secure, pin_timeout,
  // wrong_firmware, timeout, link_lost, rebooted, silent.
  void fail(const char *code, const char *why) {
    out(TO_ALL, "fail %s %s %s", radioTag(m_id), code, why);
    m_lastFail = code;  // always a string constant
    // Refused pairings while we hold a bond usually mean the radio was
    // reset and forgot us. Drop our old keys so the next try pairs from
    // scratch with the stored PIN (or asks for it), without user action.
    // Only after several refusals in a row: a single one can also be a
    // device pretending to be the radio, trying to make us forget it.
    if (!strcmp(code, "wrong_pin")) {
      if (m_refusals < 255) m_refusals++;
    } else if (strcmp(code, "not_found") != 0) {
      m_refusals = 0;
    }
    if (m_refusals >= 3 && NimBLEDevice::isBonded(m_peer)) {
      m_refusals = 0;
      NimBLEDevice::deleteBond(m_peer);
      out(TO_ALL, "log %s: the radio seems to have forgotten the pairing; pairing again from scratch",
          radioName(m_id, g_settings.mode));
    }
    if (m_state == LINK_CONNECTING) m_client->cancelConnect();  // stop a pending attempt
    releasePairing();
    disconnect();
    resetProtocol();
    // Exponential backoff with jitter.
    uint32_t backoff = 2000u << (m_failures < 5 ? m_failures : 5);
    if (backoff > MAX_BACKOFF_MS) backoff = MAX_BACKOFF_MS;
    if (m_failures < 255) m_failures++;
    m_nextAttempt = millis() + backoff + (hwRandom() % 2000);
    setState(g_settings.radio[m_id].addr[0] ? LINK_WAITING : LINK_OFF);
  }

  // Post an event that belongs to this link.
  void post(EventKind k, uint32_t seq = 0, const void *d = nullptr, size_t n = 0) { postEvent(k, m_id, seq, d, n); }

  NimBLERemoteCharacteristic *characteristic(const char *uuid) {
    NimBLERemoteService *svc = m_client->getService(m_service);
    return svc ? svc->getCharacteristic(uuid) : nullptr;
  }

  const RadioId m_id;
  const char *m_service;
  NimBLEClient *m_client = nullptr;
  LinkState m_state = LINK_OFF;
  char m_peerName[24] = {};

 private:
  void setState(LinkState s) {
    if (s == m_state) return;
    m_state = s;
    statusLine(TO_ALL);  // the app and console follow state changes live
  }

  void connectNow(uint32_t now) {
    // Pairing method switch: we type the radio's PIN (see top of file).
    s_pairingOwner = this;
    m_pinTyped = false;
    NimBLEDevice::setSecurityIOCap(BLE_HS_IO_KEYBOARD_ONLY);
    setState(LINK_CONNECTING);
    m_deadline = now + CONNECT_MS;
    m_seq = 0;
    if (!m_client->connect(m_peer, true, true, true)) fail("connect_failed", "could not start connecting");
  }

  void releasePairing() {
    m_pinWaiting = false;
    if (s_pairingOwner == this) {
      s_pairingOwner = nullptr;
      NimBLEDevice::setSecurityIOCap(BLE_HS_IO_DISPLAY_ONLY);
    }
  }

  void disconnect() {
    m_seq = 0;  // events from the old connection are ignored from now on
    if (m_client && m_client->isConnected()) m_client->disconnect();
  }

  // ---- NimBLE callbacks (Bluetooth task: post only) ---------------------
  void onConnect(NimBLEClient *) override {
    m_connCounter = m_connCounter + 1;
    post(EV_RADIO_CONNECTED, m_connCounter);
  }
  void onConnectFail(NimBLEClient *, int) override { post(EV_RADIO_CONNECT_FAIL); }
  void onDisconnect(NimBLEClient *, int) override { post(EV_RADIO_DISCONNECTED, m_connCounter); }
  void onAuthenticationComplete(NimBLEConnInfo &info) override {
    const uint8_t authenticated = info.isAuthenticated() ? 1 : 0;
    if (info.isEncrypted()) post(EV_RADIO_SECURED, m_connCounter, &authenticated, 1);
  }
  void onPassKeyEntry(NimBLEConnInfo &info) override {
    uint32_t pin = g_settings.radio[m_id].pin;  // 32-bit read: atomic on ESP32
    if (pin != NO_PIN) {
      NimBLEDevice::injectPassKey(info, pin);
    } else {
      m_pendingHandle = info.getConnHandle();  // loop() answers when the user types the PIN
      m_pinWaiting = true;
      post(EV_RADIO_PIN_NEEDED);
    }
  }
  // Numeric comparison: we announce "keyboard only" while pairing with a
  // radio, so a real radio never asks for it. We cannot see a screen to
  // compare, so refuse rather than accept blindly.
  void onConfirmPasskey(NimBLEConnInfo &info, uint32_t) override { NimBLEDevice::injectConfirmPasskey(info, false); }

  NimBLEAddress m_peer;
  volatile uint16_t m_pendingHandle = 0;
  volatile bool m_pinWaiting = false;
  bool m_pinTyped = false;  // this attempt used a PIN someone typed when asked
  volatile uint32_t m_connCounter = 0;
  uint32_t m_seq = 0;
  bool m_found = false;
  uint8_t m_failures = 0;
  const char *m_lastFail = "";  // code of the last failure, "" once ready
  uint8_t m_refusals = 0;  // "wrong_pin" failures in a row
  uint32_t m_nextAttempt = 0, m_deadline = 0;
};

// ---------------------------------------------------------------------------
// Meshtastic
// ---------------------------------------------------------------------------
// After connecting: write ToRadio{want_config_id}, then read FromRadio until
// it is empty; the radio sends our node info, the node list, config, and
// finally config_complete_id. After that, every FromNum notification means
// "more FromRadio waiting".
class MeshtasticLink : public RadioLink {
 public:
  explicit MeshtasticLink(RadioId id) : RadioLink(id, MT_SERVICE) {}

  uint32_t myNum() const { return m_myNum; }
  // Encrypted passthrough: what the radio told us in its last config download.
  const MtRadioCfg &config() const { return m_cfg; }
  uint32_t configGen() const { return m_cfgGen; }  // counts completed config downloads
  PtNodeTable &nodes() { return m_nodes; }

  bool send(uint8_t channel, const char *text) {
    uint8_t buf[300];
    size_t n = mtEncodeText(buf, sizeof(buf), text, strlen(text), channel, hwRandom() | 1, (uint8_t)relayValue(TUN_HOP_LIMIT));
    return sendRaw(buf, n);
  }

  // Writes one ready-made ToRadio message.
  bool sendRaw(const uint8_t *buf, size_t n) {
    if (!n || !m_toRadio) return false;
    if (!m_toRadio->writeValue(buf, n, true)) { fail("link_lost", "write failed"); return false; }
    return true;
  }

  // Sends an AdminMessage to the radio itself (settings, add_contact).
  bool sendAdmin(const uint8_t *admin, size_t n) {
    if (!n || !m_myNum) return false;
    uint8_t buf[480];
    return sendRaw(buf, mtEncodeAdmin(buf, sizeof(buf), m_myNum, hwRandom() | 1, admin, n));
  }

 protected:
  bool setupProtocol() override {
    m_toRadio = characteristic(MT_TO_RADIO);
    m_fromRadio = characteristic(MT_FROM_RADIO);
    NimBLERemoteCharacteristic *fromNum = characteristic(MT_FROM_NUM);
    if (!m_toRadio || !m_fromRadio || !fromNum) return false;
    // A FromNum notification only says "read FromRadio"; post an empty event.
    if (!fromNum->subscribe(true, [this](NimBLERemoteCharacteristic *, uint8_t *, size_t, bool) { post(EV_RADIO_DATA); }))
      return false;
    // Random config id; a few values have special meanings in the firmware
    // (69420 / 69421 ask for a partial download), so avoid them.
    do m_nonce = (hwRandom() % 0x7FFFFFF0u) + 2; while (m_nonce == 69420 || m_nonce == 69421);
    uint8_t buf[8];
    size_t n = mtEncodeWantConfig(buf, sizeof(buf), m_nonce);
    if (!m_toRadio->writeValue(buf, n, true)) return false;
    m_drain = true;
    m_lastHeard = millis();
    m_cfg.clear();  // filled in again by this config download
    return true;
  }

  void resetProtocol() override {
    m_toRadio = m_fromRadio = nullptr;  // owned by the client; invalid after disconnect
    // m_myNum is kept: it still names our node for the own-node check while
    // the link reconnects (the other radio may still hear its last relays).
    m_drain = false;
    m_configDone = false;
  }

  void onData(const uint8_t *, size_t) override { m_drain = true; }

  void tick(uint32_t now) override {
    // Read a few FromRadio messages per loop so the other radio and the
    // console stay responsive during a long node-list download.
    for (int i = 0; m_drain && m_fromRadio && i < 8; i++) {
      NimBLEAttValue v = m_fromRadio->readValue();
      if (v.size() == 0) { m_drain = false; break; }
      m_lastHeard = now;
      MtEvent ev;
      if (!mtDecodeFromRadio(v.data(), v.size(), ev)) continue;  // malformed: skip
      handleFromRadio(ev);
      if (!m_fromRadio) return;  // handleFromRadio failed the link
    }
    // Safety net: poll every 10 s in case a notification was missed, and
    // send a heartbeat every 60 s so a dead link is noticed.
    if (now - m_lastPoll > 10000) { m_lastPoll = now; m_drain = true; }
    if (ready() && now - m_lastBeat > 60000 && m_toRadio) {
      m_lastBeat = now;
      uint8_t buf[4];
      size_t n = mtEncodeHeartbeat(buf, sizeof(buf));
      if (!m_toRadio->writeValue(buf, n, true)) fail("link_lost", "heartbeat failed");
    }
  }

 private:
  void handleFromRadio(const MtEvent &ev) {
    switch (ev.kind) {
      case MT_MY_INFO:
        m_myNum = ev.num;
        break;
      case MT_NODE_INFO:
      case MT_USER:
        m_nodes.update(ev);
        break;
      case MT_CHANNEL:
      case MT_LORA:
      case MT_MQTT:
        m_cfg.onEvent(ev);
        break;
      case MT_MQTT_PROXY:
        if (m_configDone) passthroughFromRadio(m_id, ev);
        break;
      case MT_CONFIG_COMPLETE:
        if (ev.configId == m_nonce) { m_configDone = true; m_cfgGen++; markReady(); }
        break;
      case MT_REBOOTED:
        fail("rebooted", "radio rebooted");
        break;
      case MT_TEXT:
        // Packets that arrive before the config download finished were
        // stored while nobody was connected: stale, so not relayed.
        if (m_configDone) relayFromMeshtastic(m_id, ev, nameFor(ev.from));
        break;
      default:
        break;
    }
  }

  // Node number -> short name (and, for passthrough, public key and where
  // it was heard); fixed table, oldest entry replaced first.
  PtNodeTable m_nodes = {};
  MtRadioCfg m_cfg = {};
  uint32_t m_cfgGen = 0;
  char m_nameBuf[12];

  const char *nameFor(uint32_t num) {
    const PtNode *n = m_nodes.find(num);
    if (n && n->shortName[0]) return n->shortName;
    snprintf(m_nameBuf, sizeof(m_nameBuf), "!%08x", (unsigned)num);
    return m_nameBuf;
  }

  NimBLERemoteCharacteristic *m_toRadio = nullptr, *m_fromRadio = nullptr;
  uint32_t m_nonce = 0, m_myNum = 0;
  bool m_drain = false, m_configDone = false;
  uint32_t m_lastHeard = 0, m_lastPoll = 0, m_lastBeat = 0;
};

// ---------------------------------------------------------------------------
// MeshCore
// ---------------------------------------------------------------------------
// Handshake: DEVICE_QUERY(v3), APP_START -> SELF_INFO (our node name),
// GET_DEVICE_TIME -> CURR_TIME (the clock we stamp messages with).
// Received messages are queued in the radio; a MSG_WAITING push says so, and
// we send SYNC_NEXT_MSG until NO_MORE_MSGS.
class MeshCoreLink : public RadioLink {
 public:
  MeshCoreLink() : RadioLink(RADIO_MC, MC_SERVICE) {}

  bool send(uint8_t channel, const char *text) {
    uint8_t buf[8 + TUN_MAX_BYTES_MC];
    size_t n = mcEncodeSendChannel(buf, sizeof(buf), channel, clock(), text, strlen(text));
    return writeOrFail(buf, n);
  }

  uint32_t clock() const { return m_clockBase ? m_clockBase + (millis() - m_clockMillis) / 1000 : 0; }

 protected:
  bool setupProtocol() override {
    m_rx = characteristic(MC_RX);
    NimBLERemoteCharacteristic *tx = characteristic(MC_TX);
    if (!m_rx || !tx) return false;
    // Each notification is one frame; copy it to loop().
    if (!tx->subscribe(true, [this](NimBLERemoteCharacteristic *, uint8_t *d, size_t n, bool) {
          post(EV_RADIO_DATA, 0, d, n);
        }))
      return false;
    m_skippingBacklog = true;  // messages queued while we were away are not replayed
    const uint8_t query[] = {MC_CMD_DEVICE_QUERY, 0x03};
    uint8_t start[32];
    size_t n = mcEncodeAppStart(start, sizeof(start), "meshbridge");
    const uint8_t getTime[] = {MC_CMD_GET_DEVICE_TIME};
    m_lastHeard = millis();
    return write(query, sizeof(query)) && write(start, n) && write(getTime, sizeof(getTime));
  }

  void resetProtocol() override {
    m_rx = nullptr;
    m_syncing = false;
  }

  void onData(const uint8_t *f, size_t len) override {
    if (!len) return;
    m_lastHeard = millis();
    McChannelMsg msg;
    switch (f[0]) {
      case MC_RESP_SELF_INFO:
        mcDecodeSelfName(f, len, m_selfName, sizeof(m_selfName));
        markReady();
        requestNext();  // drain the backlog (skipped, see above)
        break;
      case MC_RESP_CURR_TIME:
        if (len >= 5) { m_clockBase = le32(&f[1]); m_clockMillis = millis(); }
        break;
      case MC_PUSH_MSG_WAITING:
        requestNext();
        break;
      case MC_RESP_CHANNEL_MSG:
      case MC_RESP_CHANNEL_MSG_V3:
        if (mcDecodeChannelMsg(f, len, msg) && !m_skippingBacklog) relayFromMeshCore(msg, m_selfName);
        requestNext();
        break;
      case MC_RESP_CONTACT_MSG:
      case MC_RESP_CONTACT_MSG_V3:  // direct messages are never bridged; keep draining
        requestNext();
        break;
      case MC_RESP_NO_MORE_MSGS:
        m_syncing = false;
        m_skippingBacklog = false;  // backlog gone; relay everything from now on
        break;
      default:
        break;  // OK / ERR / SENT and others need no action
    }
  }

  void tick(uint32_t now) override {
    if (now - m_lastPoll < 30000) return;
    m_lastPoll = now;
    // Every 30 s: poll for messages (covers a missed push). If the radio has
    // said nothing for 3 minutes, assume the link is dead and reconnect.
    if (now - m_lastHeard > 180000) { fail("silent", "radio silent for 3 minutes"); return; }
    if (!m_syncing) requestNext();
    else m_syncing = false;  // a reply was lost; allow the next poll
    const uint8_t getTime[] = {MC_CMD_GET_DEVICE_TIME};
    writeOrFail(getTime, sizeof(getTime));  // also keeps the clock fresh
  }

 private:
  bool write(const uint8_t *d, size_t n) { return m_rx && n && m_rx->writeValue(d, n, true); }
  // For use once the link is up: a failed write means the link is gone.
  bool writeOrFail(const uint8_t *d, size_t n) {
    if (write(d, n)) return true;
    if (m_rx) fail("link_lost", "write failed");
    return false;
  }
  void requestNext() {
    const uint8_t cmd[] = {MC_CMD_SYNC_NEXT_MSG};
    if (writeOrFail(cmd, sizeof(cmd))) m_syncing = true;
  }

  NimBLERemoteCharacteristic *m_rx = nullptr;
  char m_selfName[40] = {};
  uint32_t m_clockBase = 0, m_clockMillis = 0;
  uint32_t m_lastHeard = 0, m_lastPoll = 0;
  bool m_syncing = false, m_skippingBacklog = true;
};

// ---------------------------------------------------------------------------
// Module interface
// ---------------------------------------------------------------------------
static MeshtasticLink s_mt(RADIO_MT);
static MeshCoreLink s_mc;
static MeshtasticLink s_mtB(RADIO_MC);  // radio B, Meshtastic-to-Meshtastic mode only
static uint8_t s_mode = MODE_MC_MT;     // fixed at radiosBegin()
static RadioLink *linkFor(RadioId r) {
  if (r == RADIO_MT) return &s_mt;
  return s_mode == MODE_MT_MT ? (RadioLink *)&s_mtB : (RadioLink *)&s_mc;
}

uint8_t radiosMode() { return s_mode; }

bool isOwnMeshtasticNode(uint32_t num) {
  if (num == 0) return false;
  return num == s_mt.myNum() || (s_mode == MODE_MT_MT && num == s_mtB.myNum());
}

void radiosBegin() {
  s_mode = g_settings.mode;
  NimBLEScan *scan = NimBLEDevice::getScan();
  scan->setScanCallbacks(&s_scanCallbacks, false);
  scan->setActiveScan(true);   // ask for scan responses: that is where names usually are
  scan->setMaxResults(0);      // don't keep a result list (memory); callbacks only
  scan->setInterval(100);
  scan->setWindow(60);         // leave airtime for the connected radios and the phone
  // Only the two links of this mode get a Bluetooth client.
  s_mt.begin();
  linkFor(RADIO_MC)->begin();
}

void radiosPoll(uint32_t now) {
  s_mt.poll(now);
  linkFor(RADIO_MC)->poll(now);
  if (s_userScan && !scanning()) {
    s_userScan = false;
    out(TO_ALL, "scan done");
  }
}

void radiosHandle(const Event &e) {
  if (e.kind == EV_SCAN_RESULT) {
    const ScanInfo *i = (const ScanInfo *)e.data;
    if (s_userScan && strcmp(i->kind, "?") != 0)
      out(TO_ALL, "found %s %s %d %s", i->addr, i->kind, i->rssi, i->name[0] ? i->name : "-");
    s_mt.handle(e);
    linkFor(RADIO_MC)->handle(e);
    return;
  }
  if (e.kind == EV_SCAN_END) return;  // radiosPoll notices the scan stopped
  linkFor((RadioId)e.radio)->handle(e);
}

void radiosRestart(int which) {
  if (which != RADIO_MC) s_mt.restart();
  if (which != RADIO_MT) linkFor(RADIO_MC)->restart();
}

bool radiosProvidePin(RadioId r, uint32_t pin) { return linkFor(r)->providePin(pin); }
bool radioReady(RadioId r) { return linkFor(r)->ready(); }
void radioStatusLine(RadioId r, uint8_t sinks) { linkFor(r)->statusLine(sinks); }
void radioView(RadioId r, RadioView &v) { linkFor(r)->view(v); }
uint32_t meshcoreClock() { return s_mc.clock(); }

bool radioSend(RadioId r, uint8_t channel, const char *text) {
  if (!radioReady(r)) return false;
  if (r == RADIO_MT) return s_mt.send(channel, text);
  return s_mode == MODE_MT_MT ? s_mtB.send(channel, text) : s_mc.send(channel, text);
}

bool radioHasAddress(RadioId r) { return linkFor(r)->hasAddress(); }

// Encrypted passthrough (Meshtastic-to-Meshtastic mode only).
static MeshtasticLink *mtLinkFor(RadioId r) {
  if (r == RADIO_MT) return &s_mt;
  return s_mode == MODE_MT_MT ? &s_mtB : nullptr;
}
const MtRadioCfg *radioMtConfig(RadioId r, uint32_t *gen) {
  MeshtasticLink *l = mtLinkFor(r);
  if (!l || !l->ready()) return nullptr;
  if (gen) *gen = l->configGen();
  return &l->config();
}
uint32_t radioMtNum(RadioId r) {
  MeshtasticLink *l = mtLinkFor(r);
  return l ? l->myNum() : 0;
}
PtNodeTable *radioMtNodes(RadioId r) {
  MeshtasticLink *l = mtLinkFor(r);
  return l ? &l->nodes() : nullptr;
}
bool radioSendRaw(RadioId r, const uint8_t *buf, size_t n) {
  MeshtasticLink *l = mtLinkFor(r);
  return l && l->ready() && l->sendRaw(buf, n);
}
bool radioSendAdmin(RadioId r, const uint8_t *admin, size_t n) {
  MeshtasticLink *l = mtLinkFor(r);
  return l && l->ready() && l->sendAdmin(admin, n);
}

bool isRadioAddress(const char *addr) {
  for (const auto &r : g_settings.radio)
    if (r.addr[0] && strcasecmp(r.addr, addr) == 0) return true;
  return false;
}
