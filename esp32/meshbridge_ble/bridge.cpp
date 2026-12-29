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

void relaySettingDefaults(Settings &out) { out = s_defaults; }

static void loadSettings() {
  const char *why = nullptr;
  long tunDefaults[TUN_COUNT];
  tunDefaults[TUN_SENDER_LIMIT] = SENDER_LIMIT_PER_MIN;
  tunDefaults[TUN_PT_LIMIT] = PASSTHROUGH_LIMIT_PER_MIN;
  tunDefaults[TUN_DEDUPE_MIN] = DEDUPE_MINUTES;
  tunDefaults[TUN_GAP_MT] = SEND_GAP_MESHTASTIC_S;
  tunDefaults[TUN_GAP_MC] = SEND_GAP_MESHCORE_S;
  tunDefaults[TUN_BYTES_MT] = MAX_BYTES_MESHTASTIC;
  tunDefaults[TUN_BYTES_MC] = MAX_BYTES_MESHCORE;
  tunDefaults[TUN_NAME_BYTES] = MAX_NAME_BYTES;
  tunDefaults[TUN_HOP_LIMIT] = MESHTASTIC_HOP_LIMIT;
  tunDefaults[TUN_STUCK_REBOOT] = STUCK_REBOOT_MINUTES;
  const char *const tagDefaults[TAG_COUNT] = {TAG_FROM_MESHCORE, TAG_FROM_MESHTASTIC, TAG_FROM_MESHTASTIC_A,
                                              TAG_FROM_MESHTASTIC_B};
  if (!settingsFromDefaults(s_defaults, MT_ADDRESS, MT_PIN, MC_ADDRESS, MC_PIN, DEFAULT_CHANNEL_PAIRS,
                            sizeof(DEFAULT_CHANNEL_PAIRS) / sizeof(DEFAULT_CHANNEL_PAIRS[0]), CONTROL_PASSKEY, &why,
                            BRIDGE_MODE, PASSTHROUGH, tunDefaults, tagDefaults))
    out(TO_SERIAL, "config.h problem: %s (that value is ignored)", why);

  Settings saved;
  size_t n = hwLoadSettings(&saved, sizeof(saved)) ? sizeof(saved) : 0;
  if (n == 0) {
    // Saved by firmware with an older layout (before the bridge mode, or
    // before the relay settings)? Convert it, so an update keeps radios,
    // PINs and pairs. The layouts differ in size.
    SettingsV2 v2;
    SettingsV1 v1;
    if ((hwLoadSettings(&v2, sizeof(v2)) && settingsFromV2(v2, s_defaults, saved)) ||
        (hwLoadSettings(&v1, sizeof(v1)) && settingsFromV1(v1, s_defaults, saved))) {
      n = sizeof(saved);
      hwSaveSettings(&saved, sizeof(saved));
      out(TO_SERIAL, "Converted saved settings from the previous firmware");
    }
  }
  if (n == sizeof(saved) && settingsValid(saved) && saved.compiledHash == s_defaults.compiledHash) {
    if (saved.tunCount < TUN_COUNT) {  // saved by firmware with fewer relay settings
      settingsAddNewTunables(saved, s_defaults);
      hwSaveSettings(&saved, sizeof(saved));
    }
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
  screenEnd();
  delay(300);  // let the line reach the console and the phone
  hwRestart(why);  // the reason survives the restart (see platform.cpp)
}

static RecoveryWatch s_recovery;

void relaySettingsChanged() {
  s_recovery.stuckMs = relayValue(TUN_STUCK_REBOOT) * 60000UL;
  // Everything else is read where it is used.
}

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
          (unsigned)relayValue(TUN_STUCK_REBOOT));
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
//   - the same sender + text is relayed once per "dedupe_min" minutes;
//   - one sender gets at most "sender_limit" messages a minute relayed;
//   - names and text are cleaned of control and bidi characters;
//   - message text is never logged or sent to the app, only its size.
// ---------------------------------------------------------------------------
static Deduper s_dedupe;
static SenderLimiter s_senders;
static Outbox s_toMt, s_toMc;

// Every meshbridge tag counts in both modes, ours and the standard ones:
// text that already crossed any bridge is never relayed again.
static bool carriesTag(const char *body) {
  for (uint8_t i = 0; i < TAG_COUNT; i++)
    if (strstr(body, relayTag((TagId)i)) || strstr(body, TAG_DEFAULTS[i])) return true;
  return false;
}

// Returns true if the message should be relayed (and remembers it). Rules
// in the order of docs/relay-rules.md: a message dropped by the per-sender
// limit is not remembered, so it can be sent again once the minute is over.
static bool accept(const char *side, const char *senderKey, const char *body) {
  if (!body[0]) return false;
  if (carriesTag(body)) return false;  // a relay, not a person
  uint32_t k = fnvAdd(FNV_START, side, strlen(side));
  k = fnvAdd(k, senderKey, strlen(senderKey));
  uint32_t h = fnvAdd(k, "|", 1);
  h = fnvAdd(h, body, strlen(body));
  const uint32_t now = millis();
  if (s_dedupe.contains(h, now, relayValue(TUN_DEDUPE_MIN) * 60000UL)) return false;
  if (!s_senders.allows(k, now, (uint8_t)relayValue(TUN_SENDER_LIMIT))) return false;
  s_dedupe.remember(h, now);
  return true;
}

void relayFromMeshCore(const McChannelMsg &m, const char *selfName) {
  if (m.textType != 0) return;  // signed / CLI data, not chat
  int mt = g_settings.pairs.mtFor(m.channel);
  if (mt < 0) return;           // channel not bridged MeshCore -> Meshtastic
  size_t senderLen, bodyStart;
  char sender[TUN_MAX_NAME_BYTES * 2 + 1] = "?", body[200];
  if (mcSplitSender(m.text, m.textLen, senderLen, bodyStart)) {
    sanitizeText(m.text, senderLen, sender, sizeof(sender));
    sanitizeText(m.text + bodyStart, m.textLen - bodyStart, body, sizeof(body));
  } else {
    sanitizeText(m.text, m.textLen, body, sizeof(body));
  }
  if (selfName[0] && strcmp(sender, selfName) == 0) return;  // our own transmission
  sender[utf8Cut(sender, strlen(sender), relayValue(TUN_NAME_BYTES))] = 0;
  if (!accept("mc", sender, body)) { g_stats.dropped++; return; }
  char text[Outbox::SLOT_BYTES];
  size_t n = formatRelay(text, sizeof(text), relayTag(TAG_MC), sender, body, relayValue(TUN_BYTES_MT));
  if (!s_toMt.push(text, (uint8_t)mt)) { g_stats.dropped++; out(TO_ALL, "log Meshtastic queue full, dropped"); return; }
  out(TO_ALL, "log MC ch%u -> MT ch%d (%u bytes)", m.channel, mt, (unsigned)n);
}

// Meshtastic-to-Meshtastic mode ("mt-mt"): radio A sits in the "mt" slot and
// radio B in the "mc" slot. A packet heard by A goes to B with the
// tag_from_mta tag, and one heard by B goes to A with tag_from_mtb.
void relayFromMeshtastic(RadioId heardBy, const MtEvent &ev, const char *senderName) {
  if (ev.to != MT_BROADCAST) return;  // direct message: never relayed, not even logged
  const bool mtmt = radiosMode() == MODE_MT_MT;
  if (heardBy == RADIO_MC && !mtmt) return;
  const bool fromB = heardBy == RADIO_MC;
  int dest = -1;
  if (ev.channel <= MT_MAX_SLOT)
    dest = fromB ? g_settings.pairs.mtFor((uint8_t)ev.channel) : g_settings.pairs.mcFor((uint8_t)ev.channel);
  if (dest < 0) return;  // channel not bridged in this direction
  if (mtmt && ev.viaMqtt) return;  // came via MQTT: another bridge's passthrough (or ours), or a gateway
  if (mtmt && ev.channel <= MT_MAX_SLOT && passthroughSkipsText(fromB ? 1 : 0, (uint8_t)ev.channel))
    return;  // this channel crosses as the original encrypted packets
  // Our own transmissions: in mt-mt mode either of our radios' node numbers,
  // so radio A's relays heard by radio B (or by a node that repeats them
  // into the other mesh) are never copied back.
  if (ev.from == 0 || isOwnMeshtasticNode(ev.from)) return;
  // Stored while nobody was connected? (needs a clock: MeshCore's)
  uint32_t now = meshcoreClock();
  if (now && ev.rxTime > 1600000000u && now > ev.rxTime + 120) return;
  char sender[TUN_MAX_NAME_BYTES * 2 + 1], body[240], key[12];
  sanitizeText((const uint8_t *)senderName, strlen(senderName), sender, sizeof(sender));
  sender[utf8Cut(sender, strlen(sender), relayValue(TUN_NAME_BYTES))] = 0;
  sanitizeText(ev.text, ev.textLen, body, sizeof(body));
  snprintf(key, sizeof(key), "%08x", (unsigned)ev.from);
  // Same "mt" key for both Meshtastic radios: one node heard on both meshes
  // (where they overlap) is relayed once, not echoed back.
  if (!accept("mt", key, body)) { g_stats.dropped++; return; }
  char text[Outbox::SLOT_BYTES];
  size_t n;
  if (!mtmt) {
    // MeshCore puts "OurName: " in front and cuts the whole thing at about
    // 160 bytes; the recommended bytes_mc (130) leaves room for that.
    n = formatRelay(text, sizeof(text), relayTag(TAG_MT), sender, body, relayValue(TUN_BYTES_MC));
    if (!s_toMc.push(text, (uint8_t)dest)) { g_stats.dropped++; out(TO_ALL, "log MeshCore queue full, dropped"); return; }
    out(TO_ALL, "log MT ch%u -> MC ch%d (%u bytes)", (unsigned)ev.channel, dest, (unsigned)n);
  } else if (!fromB) {
    n = formatRelay(text, sizeof(text), relayTag(TAG_MTA), sender, body, relayValue(TUN_BYTES_MT));
    if (!s_toMc.push(text, (uint8_t)dest)) { g_stats.dropped++; out(TO_ALL, "log Meshtastic B queue full, dropped"); return; }
    out(TO_ALL, "log MT-A ch%u -> MT-B ch%d (%u bytes)", (unsigned)ev.channel, dest, (unsigned)n);
  } else {
    n = formatRelay(text, sizeof(text), relayTag(TAG_MTB), sender, body, relayValue(TUN_BYTES_MT));
    if (!s_toMt.push(text, (uint8_t)dest)) { g_stats.dropped++; out(TO_ALL, "log Meshtastic A queue full, dropped"); return; }
    out(TO_ALL, "log MT-B ch%u -> MT-A ch%d (%u bytes)", (unsigned)ev.channel, dest, (unsigned)n);
  }
}

// ---------------------------------------------------------------------------
// Encrypted passthrough (Meshtastic-to-Meshtastic; rules in bridge_logic.h)
// ---------------------------------------------------------------------------
// Turned on with "passthrough channels|all". Once both radios are ready (and
// again after every reconnect) the bridge compares their channels: each
// channel pair whose two slots hold the same channel passes through. If a
// radio lacks a setting passthrough needs, the bridge writes it once (the
// radio restarts). If the radio still lacks it after that, the bridge gives
// up and keeps relaying text until the next "passthrough" command or bridge
// restart, so a radio that refuses never ends up in a restart loop.
static PtPlan s_ptPlan;            // empty = nothing passes, every pair is text
static PtFilter s_ptFilter;
static uint32_t s_ptGen[2];        // config downloads the plan was made from (0 = none yet)
static bool s_ptWrote[2];          // settings written to this radio since the last request
static uint32_t s_ptSetupAt;       // when settings were written (0 = not waiting for a restart)
static const char *s_ptState = "off";
static const char *s_ptDetail = "-";

// Raw ToRadio messages waiting for a radio: the envelopes going through.
struct RawOutbox {
  static const uint8_t SLOTS = 4;
  static const size_t SLOT_BYTES = 520;
  uint8_t buf[SLOTS][SLOT_BYTES];
  uint16_t len[SLOTS];
  uint8_t head, count;
  void clear() { head = count = 0; }
  bool push(const uint8_t *d, size_t n) {
    if (count == SLOTS || n == 0 || n > SLOT_BYTES) return false;
    uint8_t i = (uint8_t)((head + count) % SLOTS);
    memcpy(buf[i], d, n);
    len[i] = (uint16_t)n;
    count++;
    return true;
  }
  void pop() { if (count) { head = (uint8_t)((head + 1) % SLOTS); count--; } }
};
static RawOutbox s_rawToMt, s_rawToMc;
static uint8_t s_ptBuf[RawOutbox::SLOT_BYTES];  // work buffers (loop task only)
static uint8_t s_ptAdmin[400];

bool passthroughSkipsText(int side, uint8_t slot) { return (s_ptPlan.textSkip[side] >> slot) & 1; }

static void ptSetState(const char *state, const char *detail) {
  if (state == s_ptState && detail == s_ptDetail) return;
  s_ptState = state;
  s_ptDetail = detail;
  passthroughStatusLine(TO_ALL);
}

void passthroughStatusLine(uint8_t sinks) {
  out(sinks, "passthrough %s state=%s why=%s a2b=%u b2a=%u", passthroughName(g_settings.passthrough), s_ptState,
      s_ptDetail, (unsigned)g_stats.ptAtoB, (unsigned)g_stats.ptBtoA);
  if (radiosMode() != MODE_MT_MT) return;
  // Which pairs pass through encrypted ("pt") and which stay text.
  for (uint8_t i = 0; i < g_settings.pairs.n; i++) {
    const ChannelPair &p = g_settings.pairs.p[i];
    out(sinks, "ptchan %u %u %s", p.mc, p.mt, s_ptPlan.pairPasses(p.mt, p.mc) ? "encrypted" : "text");
  }
}

void passthroughReplan() {
  s_ptGen[0] = s_ptGen[1] = 0;  // next poll plans again
  s_ptWrote[0] = s_ptWrote[1] = false;  // a new request: one more try at writing settings
  s_ptSetupAt = 0;
  s_ptPlan.clear();
  s_rawToMt.clear();
  s_rawToMc.clear();
}

// Writes what radio r still lacks, in one settings transaction (the radio
// restarts once at the end).
static bool ptWriteSettings(RadioId r, const MtRadioCfg &c, const PtChanges &x, uint8_t uplink, uint8_t downlink) {
  bool ok = radioSendAdmin(r, s_ptAdmin, ptAdminFlag(s_ptAdmin, sizeof(s_ptAdmin), 64));  // begin_edit_settings
  if (ok && x.mqtt) ok = radioSendAdmin(r, s_ptAdmin, ptAdminSetMqtt(s_ptAdmin, sizeof(s_ptAdmin), c));
  if (ok && x.lora) ok = radioSendAdmin(r, s_ptAdmin, ptAdminSetLora(s_ptAdmin, sizeof(s_ptAdmin), c));
  for (uint8_t s = 0; ok && s <= MT_MAX_SLOT; s++)
    if ((x.channels >> s) & 1)
      ok = radioSendAdmin(r, s_ptAdmin, ptAdminSetChannel(s_ptAdmin, sizeof(s_ptAdmin), c, s, (uplink >> s) & 1,
                                                          (downlink >> s) & 1));
  if (ok) ok = radioSendAdmin(r, s_ptAdmin, ptAdminFlag(s_ptAdmin, sizeof(s_ptAdmin), 65));  // commit_edit_settings
  return ok;
}

static void passthroughPoll(uint32_t now) {
  if (radiosMode() != MODE_MT_MT || g_settings.passthrough == PT_OFF) {
    if (s_ptPlan.active()) passthroughReplan();
    ptSetState("off", "-");
    return;
  }
  uint32_t gen[2];
  const MtRadioCfg *cfg[2] = {radioMtConfig(RADIO_MT, &gen[0]), radioMtConfig(RADIO_MC, &gen[1])};
  if (!cfg[0] || !cfg[1]) {
    // A radio is reconnecting: stop until both are back (envelopes would wait anyway).
    if (s_ptPlan.active()) { s_ptPlan.clear(); s_ptGen[0] = s_ptGen[1] = 0; }
    ptSetState("waiting", "radios_not_ready");
    return;
  }
  if (gen[0] == s_ptGen[0] && gen[1] == s_ptGen[1]) {  // planned for these connections already
    // Settings written but a radio did not restart by itself: reconnect both,
    // which downloads their settings again.
    if (s_ptSetupAt && now - s_ptSetupAt > 45000) {
      s_ptSetupAt = 0;
      radiosRestart(-1);
    }
    return;
  }
  s_ptSetupAt = 0;
  s_ptGen[0] = gen[0];
  s_ptGen[1] = gen[1];
  PtPlan plan;
  ptMakePlan(g_settings.pairs, *cfg[0], *cfg[1], g_settings.passthrough == PT_ALL, plan);
  s_ptPlan.clear();
  if (!plan.active()) { ptSetState("off", "no_matching_channel"); return; }
  PtChanges x[2];
  for (int r = 0; r < 2; r++) {
    x[r] = ptNeeded(*cfg[r], plan.uplink[r], plan.downlink[r]);
    if (x[r].conflict) {
      out(TO_ALL, "log %s: encrypted passthrough not possible (%s); text relay continues",
          radioName((RadioId)r, MODE_MT_MT), x[r].conflict);
      ptSetState("error", x[r].conflict);
      return;
    }
  }
  bool wrote = false;
  for (int r = 0; r < 2; r++) {
    if (!x[r].any()) continue;
    if (s_ptWrote[r]) {
      out(TO_ALL, "log %s: passthrough settings did not stick; text relay continues", radioName((RadioId)r, MODE_MT_MT));
      ptSetState("error", "settings_did_not_stick");
      return;
    }
  }
  for (int r = 0; r < 2; r++) {
    if (!x[r].any()) continue;
    s_ptWrote[r] = true;
    out(TO_ALL, "log %s: turning on what encrypted passthrough needs (%s%s%s); the radio restarts",
        radioName((RadioId)r, MODE_MT_MT), x[r].mqtt ? "mqtt " : "", x[r].lora ? "lora " : "",
        x[r].channels ? "channels" : "");
    if (!ptWriteSettings((RadioId)r, *cfg[r], x[r], plan.uplink[r], plan.downlink[r])) {
      ptSetState("error", "write_failed");
      return;
    }
    wrote = true;
  }
  if (wrote) {  // planned again once they have reconnected
    s_ptSetupAt = now | 1;
    ptSetState("setting_up", "radios_restarting");
    return;
  }
  s_ptPlan = plan;
  ptSetState("on", "-");
}

// Before a direct message goes to radio `to`, that radio must know the
// sender (with its public key): give it the record the other radio has.
static bool ptEnsureContact(RadioId from, RadioId to, uint32_t num) {
  PtNodeTable *dst = radioMtNodes(to), *src = radioMtNodes(from);
  if (!dst || !src) return false;
  const PtNode *known = dst->find(num);
  if (known && known->hasKey) return true;
  const PtNode *rec = src->find(num);
  if (!rec || !rec->hasKey) return false;
  const char *shortName = rec->shortName[0] ? rec->shortName : "?";
  const char *longName = rec->longName[0] ? rec->longName : shortName;
  if (!radioSendAdmin(to, s_ptAdmin, ptAdminAddContact(s_ptAdmin, sizeof(s_ptAdmin), num, shortName, longName, rec->pk)))
    return false;
  dst->markAdded(*rec);
  out(TO_ALL, "log passthrough: gave %s node !%08x (for direct messages)", radioName(to, MODE_MT_MT), (unsigned)num);
  return true;
}

void passthroughFromRadio(RadioId heardBy, const MtEvent &ev) {
  if (radiosMode() != MODE_MT_MT || !s_ptPlan.active()) return;
  MtEnvelope e;
  if (!mtParseEnvelope(ev.topic, ev.topicLen, ev.data, ev.dataLen, e)) return;
  const int side = heardBy == RADIO_MT ? 0 : 1;
  const RadioId dest = heardBy == RADIO_MT ? RADIO_MC : RADIO_MT;
  PtContext ctx = {radioMtNum(RADIO_MT), radioMtNum(RADIO_MC), radioMtNum(heardBy), false, false};
  const bool dm = strcmp(e.channelId, PT_DM_CHANNEL) == 0;
  if (dm) {
    PtNodeTable *here = radioMtNodes(heardBy), *there = radioMtNodes(dest);
    ctx.recipientHere = here && here->local(e.to);
    ctx.recipientThere = there && there->local(e.to);
  }
  // At least 10 minutes even with dedupe_min lower (or off): where the meshes
  // overlap, a packet must cross once only, or it would loop.
  uint32_t dedupeMs = relayValue(TUN_DEDUPE_MIN) * 60000UL;
  if (dedupeMs < 600000UL) dedupeMs = 600000UL;
  const PtVerdict v = ptCheck(s_ptFilter, s_ptPlan, side, e, ctx, millis(), dedupeMs, (uint8_t)relayValue(TUN_SENDER_LIMIT),
                              (uint8_t)relayValue(TUN_PT_LIMIT));
  if (v != PT_PASS) {
    if (v == PT_SENDER_LIMIT || v == PT_LIMIT) g_stats.dropped++;
    return;
  }
  if (dm && !ptEnsureContact(heardBy, dest, e.from)) return;  // sender's key unknown: the radio would refuse it
  size_t n = mtEncodeProxy(s_ptBuf, sizeof(s_ptBuf), ev.proxy, ev.proxyLen);
  RawOutbox &q = dest == RADIO_MT ? s_rawToMt : s_rawToMc;
  if (!n || !q.push(s_ptBuf, n)) { g_stats.dropped++; return; }
  out(TO_ALL, "log PT %s -> %s %s (%u bytes)", side ? "MT-B" : "MT-A", side ? "MT-A" : "MT-B",
      dm ? "DM" : "channel", (unsigned)ev.dataLen);
}

uint8_t relayQueued(RadioId r) {
  return r == RADIO_MT ? (uint8_t)(s_toMt.count + s_rawToMt.count) : (uint8_t)(s_toMc.count + s_rawToMc.count);
}

// Sends at most one queued message per radio, respecting the send gaps.
// Messages wait in the queue while a radio is reconnecting.
// Passed-through envelopes share the gap with text: both use the mesh's airtime.
static void pumpOutboxes(uint32_t now) {
  const uint32_t gapMt = relayValue(TUN_GAP_MT) * 1000UL;
  if (radioReady(RADIO_MT) && now - s_toMt.lastSend >= gapMt) {
    if (s_toMt.front()) {
      if (radioSend(RADIO_MT, s_toMt.frontChannel(), s_toMt.front())) { g_stats.toMt++; g_stats.lastToMt = now; }
      s_toMt.pop();
      s_toMt.lastSend = now;
    } else if (s_rawToMt.count) {
      if (radioSendRaw(RADIO_MT, s_rawToMt.buf[s_rawToMt.head], s_rawToMt.len[s_rawToMt.head])) {
        g_stats.ptBtoA++;
        g_stats.lastToMt = now;
      }
      s_rawToMt.pop();
      s_toMt.lastSend = now;
    }
  }
  const uint32_t gapMc = radiosMode() == MODE_MT_MT ? gapMt : relayValue(TUN_GAP_MC) * 1000UL;  // the "mc" slot's radio
  if (radioReady(RADIO_MC) && now - s_toMc.lastSend >= gapMc) {
    if (s_toMc.front()) {
      if (radioSend(RADIO_MC, s_toMc.frontChannel(), s_toMc.front())) { g_stats.toMc++; g_stats.lastToMc = now; }
      s_toMc.pop();
      s_toMc.lastSend = now;
    } else if (s_rawToMc.count) {
      if (radioSendRaw(RADIO_MC, s_rawToMc.buf[s_rawToMc.head], s_rawToMc.len[s_rawToMc.head])) {
        g_stats.ptAtoB++;
        g_stats.lastToMc = now;
      }
      s_rawToMc.pop();
      s_toMc.lastSend = now;
    }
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
  s_senders.clear();
  s_toMt.clear();
  s_toMc.clear();
  s_rawToMt.clear();
  s_rawToMc.clear();
  s_ptFilter.clear();
  s_ptPlan.clear();
  hwBegin();  // before Bluetooth starts: random seed (nRF52840), settings storage, boot reason
  g_bootReason = hwBootReason();
  out(TO_SERIAL, "meshbridge_ble %s on %s starting after %s (EXPERIMENTAL, AI-assisted; see README)", FW_VERSION,
      hwChipName(), g_bootReason);
  loadSettings();  // radios, PINs and channel pairs saved in flash: bridging resumes on its own
  otaBegin();      // is this the first start of a firmware update that still needs confirming?

  screenBegin();   // needs the settings (brightness, rotation)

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
  s_recovery.stuckMs = relayValue(TUN_STUCK_REBOOT) * 60000UL;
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
  passthroughPoll(now);
  pumpOutboxes(now);
  checkRecovery(now);
  screenPoll(now);

  // Every 10 minutes log free heap: a steady number over days means no leak.
  static uint32_t lastHeapLog = 0;
  if (now - lastHeapLog > 600000) {
    lastHeapLog = now;
    out(TO_SERIAL, "free heap %u bytes, min ever %u, events lost %u", (unsigned)hwFreeHeap(),
        (unsigned)hwMinFreeHeap(), (unsigned)g_stats.eventsLost);
  }
  delay(2);
}
