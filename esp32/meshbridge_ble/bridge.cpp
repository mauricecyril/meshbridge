// bridge.cpp: settings storage, the relay rules, and the main loop.

#include <NimBLEDevice.h>
#include <stdarg.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include "bridge.h"
#include "config.h"
#include "ota.h"
#include "platform.h"

Settings g_settings;
char g_deviceName[20];
Stats g_stats;

// ---------------------------------------------------------------------------
// Event queue (Bluetooth task -> loop task). Fixed size: no allocation after
// setup, and a burst can at worst drop events, never exhaust memory.
// ---------------------------------------------------------------------------
static QueueHandle_t s_events;
static const UBaseType_t EVENT_QUEUE_DEPTH = 24;  // ~6 KB

// Radio data, scan results and firmware-update chunks may come in bursts;
// they are dropped first, so there is always room for connect, disconnect
// and pairing events. (A dropped update chunk is safe: the bridge answers
// the gap with "ota nak" and the app sends it again.)
static const UBaseType_t EVENT_QUEUE_RESERVED = 6;

static bool droppable(EventKind kind) {
  return kind == EV_RADIO_DATA || kind == EV_SCAN_RESULT || kind == EV_OTA_DATA;
}

bool postEvent(EventKind kind, uint8_t radio, uint32_t seq, const void *data, size_t len) {
  if (droppable(kind) && uxQueueSpacesAvailable(s_events) <= EVENT_QUEUE_RESERVED) {
    g_stats.eventsLost++;
    return false;
  }
  Event e;
  e.kind = kind;
  e.radio = radio;
  e.seq = seq;
  e.len = (uint16_t)(len > EVENT_DATA ? EVENT_DATA : len);
  if (e.len) memcpy(e.data, data, e.len);
  if (xQueueSend(s_events, &e, 0) == pdTRUE) return true;
  g_stats.eventsLost++;
  return false;
}

// ---------------------------------------------------------------------------
// Output
// ---------------------------------------------------------------------------
void out(uint8_t sinks, const char *fmt, ...) {
  char line[200];  // fits one notification at the MTU iOS and Android negotiate
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(line, sizeof(line), fmt, ap);
  va_end(ap);
  if (n < 0) return;
  size_t len = (size_t)n < sizeof(line) ? (size_t)n : sizeof(line) - 1;
  len = utf8Cut(line, len, len);
  if (sinks & TO_SERIAL) Serial.println(line);
  if (sinks & TO_PHONE) controlNotify(line, len);
}

// ---------------------------------------------------------------------------
// Settings in flash (NVS on ESP32, the core's flash record store on nRF52840)
// ---------------------------------------------------------------------------
static Settings s_defaults;

void saveSettings() {
  hwSaveSettings(&g_settings, sizeof(g_settings));
}

static void loadSettings() {
  const char *why = nullptr;
  if (!settingsFromDefaults(s_defaults, MT_ADDRESS, MT_PIN, MC_ADDRESS, MC_PIN, DEFAULT_CHANNEL_PAIRS,
                            sizeof(DEFAULT_CHANNEL_PAIRS) / sizeof(DEFAULT_CHANNEL_PAIRS[0]), CONTROL_PASSKEY, &why,
                            BRIDGE_MODE))
    out(TO_SERIAL, "config.h problem: %s (that value is ignored)", why);

  Settings saved;
  size_t n = hwLoadSettings(&saved, sizeof(saved)) ? sizeof(saved) : 0;
  if (n == 0) {
    // Saved by firmware with the older layout (before the bridge mode was
    // added)? Convert it, so an update keeps radios, PINs and pairs.
    SettingsV1 old;
    if (hwLoadSettings(&old, sizeof(old)) && settingsFromV1(old, saved)) {
      n = sizeof(saved);
      hwSaveSettings(&saved, sizeof(saved));
      out(TO_SERIAL, "Converted saved settings from the previous firmware");
    }
  }
  if (n == sizeof(saved) && settingsValid(saved) && saved.compiledHash == s_defaults.compiledHash) {
    g_settings = saved;
    out(TO_SERIAL, "Using saved settings");
    return;
  }
  // Nothing saved yet, saved data unreadable, or config.h changed since.
  // Keep a previously generated control passkey if config.h does not set one.
  uint32_t keepPasskey = (n == sizeof(saved) && settingsValid(saved)) ? saved.controlPasskey : NO_PIN;
  g_settings = s_defaults;
  if (g_settings.controlPasskey == NO_PIN) g_settings.controlPasskey = keepPasskey;
  out(TO_SERIAL, "Using config.h settings");
  // Without a passkey yet, controlEnsurePasskey() picks and saves one once
  // Bluetooth runs (the ESP32's hardware random generator is only truly
  // random while the radio is on).
  if (g_settings.controlPasskey != NO_PIN) saveSettings();
}

void factoryReset() {
  // Forget everything: settings, and every Bluetooth bond (radios and phones).
  hwEraseSettings();
  NimBLEDevice::deleteAllBonds();
  out(TO_ALL, "log factory reset; rebooting");
  bridgeReboot("restart");
}

// ---------------------------------------------------------------------------
// Restarts and why they happened
// ---------------------------------------------------------------------------
const char *g_bootReason = "unknown";

void bridgeReboot(const char *why) {
  out(TO_ALL, "log rebooting (%s)", why);
  delay(300);  // let the line reach the console and the phone
  hwRestart(why);  // the reason survives the restart (see platform.cpp)
}

static RecoveryWatch s_recovery;

// Last-resort self-recovery, checked every few seconds from loop().
static void checkRecovery(uint32_t now) {
  static uint32_t last = 0;
  if (now - last < 5000) return;
  last = now;
  const bool configured[2] = {radioHasAddress(RADIO_MT), radioHasAddress(RADIO_MC)};
  const bool ready[2] = {radioReady(RADIO_MT), radioReady(RADIO_MC)};
  switch (s_recovery.update(now, configured, ready, hwFreeHeap(), phoneConnected())) {
    case RECOVERY_STUCK:
      out(TO_ALL, "log a radio has been unreachable for %u minutes; restarting the bridge's Bluetooth",
          (unsigned)STUCK_REBOOT_MINUTES);
      bridgeReboot("recovery");
      break;
    case RECOVERY_LOW_MEMORY:
      out(TO_ALL, "log free memory low (%u bytes); restarting", (unsigned)hwFreeHeap());
      bridgeReboot("low_memory");
      break;
    case RECOVERY_NONE:
      break;
  }
}

// ---------------------------------------------------------------------------
// Relay rules (same as the Pi/Linux bridge and the phone app):
//   - only channel broadcasts on configured pairs are relayed, in the
//     configured direction; direct messages never are (and are not logged);
//   - our own transmissions and anything already carrying a bridge tag are
//     dropped (loop prevention);
//   - the same sender + text is relayed once per DEDUPE_MS;
//   - names and text are cleaned of control and bidi characters;
//   - message text is never logged or sent to the app, only its size.
// ---------------------------------------------------------------------------
static Deduper s_dedupe;
static Outbox s_toMt, s_toMc;

// Returns true if the message should be relayed (and remembers it).
// Every meshbridge tag counts in both modes: text that already crossed any
// bridge is never relayed again.
static bool accept(const char *side, const char *senderKey, const char *body) {
  if (!body[0]) return false;
  if (hasRelayTag(body, TAG_FROM_MC, TAG_FROM_MT) || hasRelayTag(body, TAG_FROM_MTA, TAG_FROM_MTB))
    return false;  // a relay, not a person
  uint32_t h = fnvAdd(FNV_START, side, strlen(side));
  h = fnvAdd(h, senderKey, strlen(senderKey));
  h = fnvAdd(h, "|", 1);
  h = fnvAdd(h, body, strlen(body));
  return !s_dedupe.seen(h, millis(), DEDUPE_MS);
}

void relayFromMeshCore(const McChannelMsg &m, const char *selfName) {
  if (m.textType != 0) return;  // signed / CLI data, not chat
  int mt = g_settings.pairs.mtFor(m.channel);
  if (mt < 0) return;           // channel not bridged MeshCore -> Meshtastic
  size_t senderLen, bodyStart;
  char sender[MAX_NAME_BYTES * 2 + 1] = "?", body[200];
  if (mcSplitSender(m.text, m.textLen, senderLen, bodyStart)) {
    sanitizeText(m.text, senderLen, sender, sizeof(sender));
    sanitizeText(m.text + bodyStart, m.textLen - bodyStart, body, sizeof(body));
  } else {
    sanitizeText(m.text, m.textLen, body, sizeof(body));
  }
  if (selfName[0] && strcmp(sender, selfName) == 0) return;  // our own transmission
  sender[utf8Cut(sender, strlen(sender), MAX_NAME_BYTES)] = 0;
  if (!accept("mc", sender, body)) { g_stats.dropped++; return; }
  char text[Outbox::SLOT_BYTES];
  size_t n = formatRelay(text, sizeof(text), TAG_FROM_MC, sender, body, MAX_BYTES_MT);
  if (!s_toMt.push(text, (uint8_t)mt)) { g_stats.dropped++; out(TO_ALL, "log Meshtastic queue full, dropped"); return; }
  out(TO_ALL, "log MC ch%u -> MT ch%d (%u bytes)", m.channel, mt, (unsigned)n);
}

// Meshtastic-to-Meshtastic mode ("mt-mt"): radio A sits in the "mt" slot and
// radio B in the "mc" slot. A packet heard by A goes to B with TAG_FROM_MTA,
// and one heard by B goes to A with TAG_FROM_MTB.
void relayFromMeshtastic(RadioId heardBy, const MtEvent &ev, const char *senderName) {
  if (ev.to != MT_BROADCAST) return;  // direct message: never relayed, not even logged
  const bool mtmt = radiosMode() == MODE_MT_MT;
  if (heardBy == RADIO_MC && !mtmt) return;
  const bool fromB = heardBy == RADIO_MC;
  int dest = -1;
  if (ev.channel <= MT_MAX_SLOT)
    dest = fromB ? g_settings.pairs.mtFor((uint8_t)ev.channel) : g_settings.pairs.mcFor((uint8_t)ev.channel);
  if (dest < 0) return;  // channel not bridged in this direction
  // Our own transmissions: in mt-mt mode either of our radios' node numbers,
  // so radio A's relays heard by radio B (or by a node that repeats them
  // into the other mesh) are never copied back.
  if (ev.from == 0 || isOwnMeshtasticNode(ev.from)) return;
  // Stored while nobody was connected? (needs a clock: MeshCore's)
  uint32_t now = meshcoreClock();
  if (now && ev.rxTime > 1600000000u && now > ev.rxTime + 120) return;
  char sender[MAX_NAME_BYTES * 2 + 1], body[240], key[12];
  sanitizeText((const uint8_t *)senderName, strlen(senderName), sender, sizeof(sender));
  sender[utf8Cut(sender, strlen(sender), MAX_NAME_BYTES)] = 0;
  sanitizeText(ev.text, ev.textLen, body, sizeof(body));
  snprintf(key, sizeof(key), "%08x", (unsigned)ev.from);
  // Same "mt" key for both Meshtastic radios: one node heard on both meshes
  // (where they overlap) is relayed once, not echoed back.
  if (!accept("mt", key, body)) { g_stats.dropped++; return; }
  char text[Outbox::SLOT_BYTES];
  size_t n;
  if (!mtmt) {
    // MeshCore puts "OurName: " in front and cuts the whole thing at about
    // 160 bytes; MAX_BYTES_MC leaves room for that.
    n = formatRelay(text, sizeof(text), TAG_FROM_MT, sender, body, MAX_BYTES_MC);
    if (!s_toMc.push(text, (uint8_t)dest)) { g_stats.dropped++; out(TO_ALL, "log MeshCore queue full, dropped"); return; }
    out(TO_ALL, "log MT ch%u -> MC ch%d (%u bytes)", (unsigned)ev.channel, dest, (unsigned)n);
  } else if (!fromB) {
    n = formatRelay(text, sizeof(text), TAG_FROM_MTA, sender, body, MAX_BYTES_MT);
    if (!s_toMc.push(text, (uint8_t)dest)) { g_stats.dropped++; out(TO_ALL, "log Meshtastic B queue full, dropped"); return; }
    out(TO_ALL, "log MT-A ch%u -> MT-B ch%d (%u bytes)", (unsigned)ev.channel, dest, (unsigned)n);
  } else {
    n = formatRelay(text, sizeof(text), TAG_FROM_MTB, sender, body, MAX_BYTES_MT);
    if (!s_toMt.push(text, (uint8_t)dest)) { g_stats.dropped++; out(TO_ALL, "log Meshtastic A queue full, dropped"); return; }
    out(TO_ALL, "log MT-B ch%u -> MT-A ch%d (%u bytes)", (unsigned)ev.channel, dest, (unsigned)n);
  }
}

// Sends at most one queued message per radio, respecting the send gaps.
// Messages wait in the queue while a radio is reconnecting.
static void pumpOutboxes(uint32_t now) {
  if (s_toMt.front() && radioReady(RADIO_MT) && now - s_toMt.lastSend >= GAP_MT_MS) {
    if (radioSend(RADIO_MT, s_toMt.frontChannel(), s_toMt.front())) g_stats.toMt++;
    s_toMt.pop();
    s_toMt.lastSend = now;
  }
  const uint32_t gapMc = radiosMode() == MODE_MT_MT ? GAP_MT_MS : GAP_MC_MS;  // the "mc" slot's radio
  if (s_toMc.front() && radioReady(RADIO_MC) && now - s_toMc.lastSend >= gapMc) {
    if (radioSend(RADIO_MC, s_toMc.frontChannel(), s_toMc.front())) g_stats.toMc++;
    s_toMc.pop();
    s_toMc.lastSend = now;
  }
}

// ---------------------------------------------------------------------------
// Arduino entry points
// ---------------------------------------------------------------------------
void setup() {
  Serial.begin(115200);
  delay(500);
  s_events = xQueueCreate(EVENT_QUEUE_DEPTH, sizeof(Event));
  s_dedupe.clear();
  s_toMt.clear();
  s_toMc.clear();
  hwBegin();  // before Bluetooth starts: random seed (nRF52840), settings storage, boot reason
  g_bootReason = hwBootReason();
  out(TO_SERIAL, "meshbridge_ble %s on %s starting after %s (EXPERIMENTAL, AI-assisted; see README)", FW_VERSION,
      hwChipName(), g_bootReason);
  loadSettings();  // radios, PINs and channel pairs saved in flash: bridging resumes on its own
  otaBegin();      // is this the first start of a firmware update that still needs confirming?

  hwWatchdogBegin(WDT_SECONDS);

  // Name "MeshBridge-xxxx" from the last two bytes of the chip's MAC, so
  // two bridges can be told apart in the app.
  uint8_t id[2];
  hwIdBytes(id);
  snprintf(g_deviceName, sizeof(g_deviceName), "MeshBridge-%02X%02X", id[0], id[1]);
  NimBLEDevice::init(g_deviceName);
  controlEnsurePasskey();
  NimBLEDevice::setPower(HW_TX_POWER_DBM);  // the radios are usually next to the bridge
  NimBLEDevice::setMTU(517);
  // Bonding + MITM protection + LE Secure Connections, for both roles.
  NimBLEDevice::setSecurityAuth(true, true, true);
  NimBLEDevice::setSecurityIOCap(BLE_HS_IO_DISPLAY_ONLY);  // see radios.cpp for why

  controlBegin();
  radiosBegin();
  s_recovery.stuckMs = STUCK_REBOOT_MINUTES * 60000UL;
  s_recovery.lowHeapBytes = LOW_HEAP_REBOOT_BYTES;
  s_recovery.begin(millis());
  out(TO_SERIAL, "Bluetooth name %s. Type 'help' for commands.", g_deviceName);
}

void loop() {
  hwWatchdogFeed();
  // Handle everything the Bluetooth task reported, then advance the state
  // machines. Bounded per pass so the watchdog is always fed.
  Event e;
  for (int i = 0; i < 16 && xQueueReceive(s_events, &e, 0) == pdTRUE; i++) {
    if (e.kind >= EV_PHONE_LINE) controlHandle(e);
    else radiosHandle(e);
  }
  uint32_t now = millis();
  radiosPoll(now);
  controlPoll(now);
  otaPoll(now);
  pumpOutboxes(now);
  checkRecovery(now);

  // Every 10 minutes log free heap: a steady number over days means no leak.
  static uint32_t lastHeapLog = 0;
  if (now - lastHeapLog > 600000) {
    lastHeapLog = now;
    out(TO_SERIAL, "free heap %u bytes, min ever %u, events lost %u", (unsigned)hwFreeHeap(),
        (unsigned)hwMinFreeHeap(), (unsigned)g_stats.eventsLost);
  }
  delay(2);
}
