/*
 * meshbridge_esp32 — standalone MeshCore <-> Meshtastic text bridge on an ESP32
 * ============================================================================
 *
 * EXPERIMENTAL. AI-assisted code: read it before trusting it on the air.
 *
 * Three boards, no computer:
 *
 *   [Heltec V3 #1]                [ESP32 bridge]                [Heltec V3 #2]
 *   Meshtastic firmware           this sketch                   MeshCore "USB Serial
 *   Serial Module = PROTO                                       Companion" firmware
 *   TX pin ---------------------> MT_RX_PIN   MC_TX_PIN ------> GPIO44 (U0RXD)
 *   RX pin <--------------------- MT_TX_PIN   MC_RX_PIN <------ GPIO43 (U0TXD)
 *   GND ------------------------- GND ----------------------- GND
 *
 * Meshtastic side: the stock Serial Module in PROTO mode exposes the normal
 * Meshtastic client API (the same protobufs the phone app uses) on two GPIO
 * pins. Each packet says who sent it, who it is addressed to and on which
 * channel, so direct messages are dropped and only the channel you choose is
 * relayed. A tiny hand-written protobuf reader/writer below handles just the
 * few fields we need (no extra library).
 *
 * MeshCore side: the companion firmware's binary frame protocol, the same one
 * the phone app and the Python library use over USB. Frames we send start
 * with '<', frames we receive start with '>', followed by a little-endian
 * 16-bit length and the payload. Protocol reference:
 * https://docs.meshcore.io/companion_protocol/
 *
 * Rules (same as the Pi/Linux bridge):
 *   - only channel broadcasts on the pairs in CHANNEL_PAIRS are relayed;
 *     direct messages on either mesh are never relayed
 * Limits compared with the Pi/Linux version (see docs/esp32.md):
 *   - long messages are truncated, not split
 *
 * Build: Arduino IDE 2.x or arduino-cli, board package "esp32" by Espressif,
 * any ESP32 board with two spare UARTs (a spare Heltec V3 or an ESP32-S3 DevKit
 * both work; default pins 4-7 are free on both).
 */


#include <Arduino.h>
#include <esp_task_wdt.h>
// bridge_logic.h is the same file as esp32/meshbridge_ble/bridge_logic.h
// (CI checks they match): message formats, text cleaning, duplicate
// detection and the send queue, all on fixed-size buffers. Nothing in this
// sketch allocates memory after setup(), so the heap cannot fragment
// however long it runs.
#include "bridge_logic.h"

// ----------------------------------------------------------------------------
// Configuration: edit these to match your wiring and channels
// ----------------------------------------------------------------------------
static const int  MT_RX_PIN  = 6;      // bridge pin wired to the Meshtastic board's serial TX
static const int  MT_TX_PIN  = 7;      // bridge pin wired to the Meshtastic board's serial RX
static const long MT_BAUD    = 38400;  // must match Meshtastic serial.baud (default 38400)
static const uint8_t MT_HOP_LIMIT = 3; // hop limit for messages we send into Meshtastic

static const int  MC_RX_PIN  = 4;      // bridge pin wired to MeshCore GPIO43 (U0TXD)
static const int  MC_TX_PIN  = 5;      // bridge pin wired to MeshCore GPIO44 (U0RXD)
static const long MC_BAUD    = 115200; // MeshCore companion serial speed

// Which channels are bridged, and how they pair up. One line per pair:
//   { MeshCore slot, Meshtastic slot, direction }
// MeshCore slot 0 = Public; Meshtastic slot 0 = primary channel (e.g. LongFast).
// Direction: BOTH, MC_TO_MT (MeshCore -> Meshtastic only) or MT_TO_MC.
// Channels not listed here are never bridged.
static const Direction BOTH = DIR_BOTH, MC_TO_MT = DIR_MC_TO_MT, MT_TO_MC = DIR_MT_TO_MC;
static const ChannelPair CHANNEL_PAIRS[] = {
  {0, 0, BOTH},
  // {1, 2, MC_TO_MT},   // example: MeshCore slot 1 -> Meshtastic slot 2, one way
};

static const char TAG_FROM_MC[] = "[MC]"; // prefix on messages going INTO Meshtastic
static const char TAG_FROM_MT[] = "[MT]"; // prefix on messages going INTO MeshCore

static const size_t MAX_BYTES_MC = 130;  // MeshCore channel text budget
static const size_t MAX_BYTES_MT = 200;  // Meshtastic text budget
static const size_t MAX_NAME_BYTES = 20; // sender names are cut to this
static const uint32_t GAP_MC_MS  = 3000; // minimum time between MeshCore transmissions
static const uint32_t GAP_MT_MS  = 2000; // minimum time between Meshtastic transmissions
static const uint32_t DEDUPE_MS  = 10UL * 60 * 1000; // same text relayed once per 10 min (0 = off)
// Per-sender flood limit: messages a minute relayed from one sender, 1-60,
// or 0 for no limit. Recommended 6. Above about 20 one person (or a stuck
// node) can take most of the other mesh's airtime; 0 removes the limit.
static const uint8_t SENDER_LIMIT_PER_MIN = 6;
static const uint32_t WDT_SECONDS = 30;  // hardware watchdog: reboot if loop() stalls
static const uint32_t FRAME_GAP_MS = 500; // a frame that stops arriving for this long is dropped

HardwareSerial &MT = Serial1;
HardwareSerial &MC = Serial2;

static_assert(SENDER_LIMIT_PER_MIN <= 60, "SENDER_LIMIT_PER_MIN must be 0-60");
static_assert(Outbox::SLOT_BYTES > MAX_BYTES_MT && Outbox::SLOT_BYTES > MAX_BYTES_MC, "Outbox slots too small");

// ----------------------------------------------------------------------------
// Shared state (all fixed size)
// ----------------------------------------------------------------------------
static PairTable pairs;
static Deduper dedupe;
static SenderLimiter senders;
static Outbox toMC, toMT;

// Returns true if the message should be relayed (and remembers it). A
// message dropped by the per-sender limit is not remembered, so it can be
// sent again once the minute is over (same order as docs/relay-rules.md).
static bool accept(const char *side, const char *senderKey, const char *body) {
  if (!body[0]) return false;
  if (hasRelayTag(body, TAG_FROM_MC, TAG_FROM_MT)) return false;  // a relay, not a person
  uint32_t k = fnvAdd(FNV_START, side, strlen(side));
  k = fnvAdd(k, senderKey, strlen(senderKey));
  uint32_t h = fnvAdd(k, "|", 1);
  h = fnvAdd(h, body, strlen(body));
  const uint32_t now = millis();
  if (dedupe.contains(h, now, DEDUPE_MS)) return false;
  if (!senders.allows(k, now, SENDER_LIMIT_PER_MIN)) return false;
  dedupe.remember(h, now);
  return true;
}

// ----------------------------------------------------------------------------
// MeshCore side: "USB Serial Companion" binary frames
//   to radio:   '<' len_lo len_hi payload
//   from radio: '>' len_lo len_hi payload
// ----------------------------------------------------------------------------
static char     mcSelfName[40];
static uint32_t mcClockBase = 0;      // device unix time at mcClockMillis
static uint32_t mcClockMillis = 0;
static uint32_t mcLastFrameAt = 0;    // last time any frame arrived
static bool     mcSyncing = false;    // currently draining the message queue
static bool     mcSkippingBacklog = true;  // first drain after boot: discard old messages

static void mcSend(const uint8_t *data, uint16_t len) {
  MC.write('<');
  MC.write(len & 0xFF);
  MC.write(len >> 8);
  MC.write(data, len);
}

static void mcHello() {
  mcSkippingBacklog = true;
  const uint8_t query[] = {MC_CMD_DEVICE_QUERY, 0x03};
  mcSend(query, sizeof(query));
  delay(100);
  uint8_t start[32];
  size_t n = mcEncodeAppStart(start, sizeof(start), "meshbridge");
  mcSend(start, (uint16_t)n);
  delay(100);
  const uint8_t getTime[] = {MC_CMD_GET_DEVICE_TIME};
  mcSend(getTime, sizeof(getTime));
}

static void mcRequestNext() {
  const uint8_t cmd[] = {MC_CMD_SYNC_NEXT_MSG};
  mcSend(cmd, sizeof(cmd));
  mcSyncing = true;
}

static uint32_t mcNow() {
  if (mcClockBase == 0) return 0;
  return mcClockBase + (millis() - mcClockMillis) / 1000;
}

static void mcSendChannelText(const char *text, uint8_t channel) {
  uint8_t buf[8 + MAX_BYTES_MC];
  size_t n = mcEncodeSendChannel(buf, sizeof(buf), channel, mcNow(), text, strlen(text));
  if (n) mcSend(buf, (uint16_t)n);
}

static void onMeshCoreChannelMsg(const McChannelMsg &m) {
  if (m.textType != 0) return;  // signed / CLI data, not chat
  int mtChannel = pairs.mtFor(m.channel);
  if (mtChannel < 0) return;    // channel not bridged MeshCore -> Meshtastic
  size_t senderLen, bodyStart;
  char sender[MAX_NAME_BYTES * 2 + 1] = "?", body[200];
  if (mcSplitSender(m.text, m.textLen, senderLen, bodyStart)) {
    sanitizeText(m.text, senderLen, sender, sizeof(sender));
    sanitizeText(m.text + bodyStart, m.textLen - bodyStart, body, sizeof(body));
  } else {
    sanitizeText(m.text, m.textLen, body, sizeof(body));
  }
  if (mcSelfName[0] && strcmp(sender, mcSelfName) == 0) return;  // our own transmission
  if (mcSkippingBacklog) return;  // queued while we were offline: don't replay it
  sender[utf8Cut(sender, strlen(sender), MAX_NAME_BYTES)] = 0;
  if (!accept("mc", sender, body)) return;
  char out[Outbox::SLOT_BYTES];
  size_t n = formatRelay(out, sizeof(out), TAG_FROM_MC, sender, body, MAX_BYTES_MT);
  if (!toMT.push(out, (uint8_t)mtChannel)) Serial.println("MT outbox full, dropped");
  Serial.printf("MC -> MT (%u bytes)\n", (unsigned)n);
}

static void mcHandleFrame(const uint8_t *f, uint16_t len) {
  if (len == 0) return;
  mcLastFrameAt = millis();
  McChannelMsg msg;
  switch (f[0]) {
    case MC_RESP_SELF_INFO:
      if (mcDecodeSelfName(f, len, mcSelfName, sizeof(mcSelfName))) {
        char shown[sizeof(mcSelfName)];
        strlcpy(shown, mcSelfName, sizeof(shown));
        tokenSafe(shown);
        Serial.printf("MeshCore node: %s\n", shown);
      }
      mcRequestNext();  // collect anything queued while we were offline
      break;
    case MC_RESP_CURR_TIME:
      if (len >= 5) {
        mcClockBase = le32(&f[1]);
        mcClockMillis = millis();
      }
      break;
    case MC_PUSH_MSG_WAITING:
      mcRequestNext();
      break;
    case MC_RESP_CHANNEL_MSG:
    case MC_RESP_CHANNEL_MSG_V3:
      if (mcDecodeChannelMsg(f, len, msg)) onMeshCoreChannelMsg(msg);
      mcRequestNext();
      break;
    case MC_RESP_CONTACT_MSG:
    case MC_RESP_CONTACT_MSG_V3:   // direct messages are not bridged; just keep draining
      mcRequestNext();
      break;
    case MC_RESP_NO_MORE_MSGS:
      mcSyncing = false;
      mcSkippingBacklog = false;  // backlog gone; relay everything from now on
      break;
    default:
      break;  // OK / ERR / SENT and others need no action
  }
}

static void mcPoll(uint32_t now) {
  static uint8_t buf[300];
  static uint16_t want = 0, have = 0;
  static uint8_t state = 0;  // 0 = wait '>', 1 = len lo, 2 = len hi, 3 = payload
  static uint32_t lastByte = 0;
  // A frame cut off mid-way (radio reset, loose wire) is dropped, so the
  // next frame's bytes are not taken as its payload.
  if (state != 0 && now - lastByte > FRAME_GAP_MS) state = 0;
  while (MC.available()) {
    uint8_t b = MC.read();
    lastByte = now;
    switch (state) {
      case 0: if (b == '>') state = 1; break;
      case 1: want = b; state = 2; break;
      case 2:
        want |= (uint16_t)b << 8;
        have = 0;
        state = (want == 0 || want > sizeof(buf)) ? 0 : 3;  // ignore bogus lengths
        break;
      case 3:
        buf[have++] = b;
        if (have == want) {
          mcHandleFrame(buf, have);
          state = 0;
        }
        break;
    }
  }
}

// ----------------------------------------------------------------------------
// Meshtastic side: Serial Module in PROTO mode = client API stream framing
//   0x94 0xC3 len_hi len_lo <protobuf FromRadio / ToRadio>
// ----------------------------------------------------------------------------
static const uint8_t  MT_START1 = 0x94, MT_START2 = 0xC3;
static const uint16_t MT_MAX_FRAME = 512;

static uint32_t mtMyNum = 0;
static uint32_t mtLastFrameAt = 0;
static uint32_t mtNonce = 0;          // want_config_id of the last config request
static uint32_t mtConfigAskedAt = 0;
static bool     mtConfigDone = false; // packets before config_complete are stored backlog

// Node number -> short name, learned from NodeInfo (bounded table).
struct NodeName { uint32_t num; char shortName[12]; };
static NodeName nodeNames[64];
static uint8_t nodeNamesNext = 0;

static void rememberName(uint32_t num, const uint8_t *name, size_t len) {
  if (num == 0 || !name || len == 0) return;
  NodeName *slot = nullptr;
  for (auto &n : nodeNames) if (n.num == num) { slot = &n; break; }
  if (!slot) { slot = &nodeNames[nodeNamesNext]; nodeNamesNext = (nodeNamesNext + 1) % 64; }
  slot->num = num;
  sanitizeText(name, len, slot->shortName, sizeof(slot->shortName));
}

static const char *nameFor(uint32_t num) {
  static char buf[12];
  for (auto &n : nodeNames) if (n.num == num && n.shortName[0]) return n.shortName;
  snprintf(buf, sizeof(buf), "!%08x", (unsigned)num);
  return buf;
}

static void mtSendFrame(const uint8_t *data, size_t len) {
  if (len == 0 || len > MT_MAX_FRAME) return;
  MT.write(MT_START1);
  MT.write(MT_START2);
  MT.write((uint8_t)(len >> 8));
  MT.write((uint8_t)(len & 0xFF));
  MT.write(data, len);
}

static void mtWantConfig() {
  // Random id; 69420 / 69421 ask the firmware for a partial download.
  do mtNonce = (esp_random() % 0x7FFFFFF0u) + 2; while (mtNonce == 69420 || mtNonce == 69421);
  mtConfigDone = false;
  mtConfigAskedAt = millis();
  uint8_t buf[8];
  mtSendFrame(buf, mtEncodeWantConfig(buf, sizeof(buf), mtNonce));
}

static void mtHeartbeat() {
  uint8_t buf[4];
  mtSendFrame(buf, mtEncodeHeartbeat(buf, sizeof(buf)));
}

static void mtSendChannelText(const char *text, uint8_t channel) {
  uint8_t buf[300];
  mtSendFrame(buf, mtEncodeText(buf, sizeof(buf), text, strlen(text), channel, esp_random() | 1, MT_HOP_LIMIT));
}

static void onMeshtasticText(const MtEvent &ev) {
  if (!mtConfigDone) return;                      // stored while we were away: stale
  if (ev.to != MT_BROADCAST) return;              // direct message: never relayed
  int mcChannel = ev.channel <= MT_MAX_SLOT ? pairs.mcFor((uint8_t)ev.channel) : -1;
  if (mcChannel < 0) return;                      // channel not bridged Meshtastic -> MeshCore
  if (ev.from == 0 || ev.from == mtMyNum) return; // our own transmission
  char sender[MAX_NAME_BYTES * 2 + 1], body[240], key[12];
  const char *name = nameFor(ev.from);
  sanitizeText((const uint8_t *)name, strlen(name), sender, sizeof(sender));
  sender[utf8Cut(sender, strlen(sender), MAX_NAME_BYTES)] = 0;
  sanitizeText(ev.text, ev.textLen, body, sizeof(body));
  snprintf(key, sizeof(key), "%08x", (unsigned)ev.from);
  if (!accept("mt", key, body)) return;
  // MeshCore prepends "OurName: " and cuts the whole text at 160 bytes.
  size_t budget = MAX_BYTES_MC;
  size_t selfLen = strlen(mcSelfName);
  if (selfLen + 2 + budget > 160) budget = 160 > selfLen + 2 + 40 ? 160 - selfLen - 2 : 40;
  char out[Outbox::SLOT_BYTES];
  size_t n = formatRelay(out, sizeof(out), TAG_FROM_MT, sender, body, budget);
  if (!toMC.push(out, (uint8_t)mcChannel)) Serial.println("MC outbox full, dropped");
  Serial.printf("MT -> MC (%u bytes)\n", (unsigned)n);
}

static void mtHandleFrame(const uint8_t *p, size_t len) {
  mtLastFrameAt = millis();
  MtEvent ev;
  if (!mtDecodeFromRadio(p, len, ev)) return;  // malformed: skip
  switch (ev.kind) {
    case MT_MY_INFO: mtMyNum = ev.num; break;
    case MT_NODE_INFO: rememberName(ev.num, ev.shortName, ev.shortNameLen); break;
    case MT_CONFIG_COMPLETE: if (ev.configId == mtNonce) mtConfigDone = true; break;
    case MT_REBOOTED: mtWantConfig(); break;  // radio restarted: start a fresh session
    case MT_TEXT: onMeshtasticText(ev); break;
    default: break;
  }
}

static void mtPoll(uint32_t now) {
  static uint8_t buf[MT_MAX_FRAME];
  static uint16_t want = 0, have = 0;
  static uint8_t state = 0;  // 0 = wait 0x94, 1 = wait 0xC3, 2 = len hi, 3 = len lo, 4 = payload
  static uint32_t lastByte = 0;
  if (state != 0 && now - lastByte > FRAME_GAP_MS) state = 0;  // cut-off frame: drop it
  while (MT.available()) {
    uint8_t b = MT.read();
    lastByte = now;
    switch (state) {
      case 0: if (b == MT_START1) state = 1; break;
      case 1: state = (b == MT_START2) ? 2 : (b == MT_START1 ? 1 : 0); break;
      case 2: want = (uint16_t)b << 8; state = 3; break;
      case 3:
        want |= b; have = 0;
        state = (want == 0 || want > MT_MAX_FRAME) ? 0 : 4;  // ignore bogus lengths
        break;
      case 4:
        buf[have++] = b;
        if (have == want) { mtHandleFrame(buf, have); state = 0; }
        break;
    }
  }
}

// ----------------------------------------------------------------------------
// Arduino entry points
// ----------------------------------------------------------------------------
void setup() {
  Serial.begin(115200);  // USB debug log
  MT.begin(MT_BAUD, SERIAL_8N1, MT_RX_PIN, MT_TX_PIN);
  MC.begin(MC_BAUD, SERIAL_8N1, MC_RX_PIN, MC_TX_PIN);
  delay(2000);  // let both radios boot

#if ESP_ARDUINO_VERSION_MAJOR >= 3
  esp_task_wdt_config_t wdt = {.timeout_ms = WDT_SECONDS * 1000, .idle_core_mask = 0, .trigger_panic = true};
  esp_task_wdt_reconfigure(&wdt);
#else
  esp_task_wdt_init(WDT_SECONDS, true);
#endif
  esp_task_wdt_add(NULL);

  Serial.println("meshbridge_esp32 starting");
  pairs.n = 0;
  for (const auto &p : CHANNEL_PAIRS)
    if (!pairs.add(p)) Serial.println("CHANNEL_PAIRS: bad or too many pairs; extra ignored");
  dedupe.clear();
  senders.clear();
  toMC.clear();
  toMT.clear();
  mcHello();
  mcLastFrameAt = millis();
  mtWantConfig();
  mtLastFrameAt = millis();
}

void loop() {
  esp_task_wdt_reset();
  uint32_t now = millis();
  mcPoll(now);
  mtPoll(now);

  now = millis();
  if (now - toMC.lastSend >= GAP_MC_MS && toMC.front()) {
    mcSendChannelText(toMC.front(), toMC.frontChannel());
    toMC.pop();
    toMC.lastSend = now;
  }
  if (now - toMT.lastSend >= GAP_MT_MS && toMT.front()) {
    mtSendChannelText(toMT.front(), toMT.frontChannel());
    toMT.pop();
    toMT.lastSend = now;
  }

  // Every 10 minutes log free heap: a steady number over days means no leak.
  static uint32_t lastHeapLog = 0;
  if (now - lastHeapLog > 600000) {
    lastHeapLog = now;
    Serial.printf("free heap %u bytes, min ever %u\n", ESP.getFreeHeap(), ESP.getMinFreeHeap());
  }

  // Every 30 s: Meshtastic heartbeat, MeshCore poll, and recovery if either
  // radio has gone quiet (rebooted, unplugged, or lost our session).
  static uint32_t lastPoll = 0;
  if (now - lastPoll > 30000) {
    lastPoll = now;
    mtHeartbeat();
    if (!mtConfigDone && now - mtConfigAskedAt > 60000) {
      // The radio was not ready for the first request, or a frame was lost.
      Serial.println("Meshtastic config not complete, asking again");
      mtWantConfig();
    } else if (now - mtLastFrameAt > 300000) {
      Serial.println("Meshtastic silent, re-requesting config");
      mtWantConfig();
      mtLastFrameAt = now;
    }
    if (now - mcLastFrameAt > 120000) {
      Serial.println("MeshCore silent, re-handshaking");
      mcHello();
      mcLastFrameAt = now;  // give it time before the next retry
    } else if (!mcSyncing) {
      mcRequestNext();
    } else {
      mcSyncing = false;  // a sync reply was lost; allow the next poll
    }
  }
  delay(2);
}
