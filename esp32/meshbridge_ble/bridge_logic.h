// bridge_logic.h: the bridge's rules and the two radios' message formats,
// written as plain C++ with no Arduino or Bluetooth calls, so the same code
// runs on the ESP32 and in the host unit tests (esp32/tests/).
//
// Everything here works on caller-supplied, fixed-size buffers: nothing
// allocates memory, so memory use stays constant however long the bridge
// runs.
//
// Message formats:
//   Meshtastic: protobufs from meshtastic/protobufs mesh.proto (GPL-3.0),
//     the same client API the phone app uses. Over Bluetooth each read of the
//     FromRadio characteristic returns one FromRadio message, and each write
//     to ToRadio is one ToRadio message (no stream framing).
//   MeshCore: the companion protocol (https://docs.meshcore.io/companion_protocol/).
//     Over Bluetooth each write / notification is one frame: [code][payload].
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <ctype.h>
#include "protobuf_lite.h"

// ---------------------------------------------------------------------------
// Channel pairs
// ---------------------------------------------------------------------------
enum Direction : uint8_t { DIR_BOTH = 0, DIR_MC_TO_MT = 1, DIR_MT_TO_MC = 2 };

// One bridged pair: MeshCore channel slot <-> Meshtastic channel slot.
struct ChannelPair { uint8_t mc; uint8_t mt; Direction dir; };

static const uint8_t MAX_PAIRS = 16;
static const uint8_t MC_MAX_SLOT = 39;  // MeshCore has up to 40 channel slots
static const uint8_t MT_MAX_SLOT = 7;   // Meshtastic has 8

struct PairTable {
  ChannelPair p[MAX_PAIRS];
  uint8_t n;

  // Meshtastic slot for a MeshCore channel message, or -1 if not bridged that way.
  int mtFor(uint8_t mc) const {
    for (uint8_t i = 0; i < n; i++)
      if (p[i].mc == mc && p[i].dir != DIR_MT_TO_MC) return p[i].mt;
    return -1;
  }
  // MeshCore slot for a Meshtastic channel message, or -1 if not bridged that way.
  int mcFor(uint8_t mt) const {
    for (uint8_t i = 0; i < n; i++)
      if (p[i].mt == mt && p[i].dir != DIR_MC_TO_MT) return p[i].mc;
    return -1;
  }
  // Adds or replaces (same mc+mt) a pair. False if invalid or the table is full.
  bool add(ChannelPair c) {
    if (c.mc > MC_MAX_SLOT || c.mt > MT_MAX_SLOT || c.dir > DIR_MT_TO_MC) return false;
    for (uint8_t i = 0; i < n; i++)
      if (p[i].mc == c.mc && p[i].mt == c.mt) { p[i].dir = c.dir; return true; }
    if (n >= MAX_PAIRS) return false;
    p[n++] = c;
    return true;
  }
  bool remove(uint8_t mc, uint8_t mt) {
    for (uint8_t i = 0; i < n; i++)
      if (p[i].mc == mc && p[i].mt == mt) {
        memmove(&p[i], &p[i + 1], (n - i - 1) * sizeof(ChannelPair));
        n--;
        return true;
      }
    return false;
  }
  // True if every entry is in range (used to validate data loaded from flash).
  bool valid() const {
    if (n > MAX_PAIRS) return false;
    for (uint8_t i = 0; i < n; i++)
      if (p[i].mc > MC_MAX_SLOT || p[i].mt > MT_MAX_SLOT || p[i].dir > DIR_MT_TO_MC) return false;
    return true;
  }
};

static inline const char *directionName(Direction d) {
  return d == DIR_MC_TO_MT ? "mc2mt" : d == DIR_MT_TO_MC ? "mt2mc" : "both";
}

// ---------------------------------------------------------------------------
// Text hygiene
// ---------------------------------------------------------------------------

// Length of s[0..len) without a UTF-8 character cut off at the end (for
// text that was truncated at a byte count, e.g. by snprintf).
static inline size_t utf8DropPartial(const char *s, size_t len) {
  size_t i = len;
  while (i > 0 && ((uint8_t)s[i - 1] & 0xC0) == 0x80) i--;  // back up to the last lead byte
  if (i == 0) return len;
  const uint8_t lead = (uint8_t)s[i - 1];
  const size_t need = (lead & 0xE0) == 0xC0 ? 2 : (lead & 0xF0) == 0xE0 ? 3 : (lead & 0xF8) == 0xF0 ? 4 : 1;
  return len - (i - 1) < need ? i - 1 : len;
}

// Length of the longest prefix of s[0..len) that is at most maxBytes long and
// does not end in the middle of a UTF-8 character.
static inline size_t utf8Cut(const char *s, size_t len, size_t maxBytes) {
  if (len <= maxBytes) return utf8DropPartial(s, len);
  size_t cut = maxBytes;
  while (cut > 0 && ((uint8_t)s[cut] & 0xC0) == 0x80) cut--;  // back up to a character start
  return cut;
}

// Decodes one UTF-8 character from s[0..n). Returns its length (1..4) and
// sets cp, or returns 0 if the bytes are not a valid, shortest-form UTF-8
// character (overlong forms, surrogates and values above U+10FFFF are
// invalid). n must be at least 1.
static inline size_t utf8Decode(const uint8_t *s, size_t n, uint32_t &cp) {
  const uint8_t c = s[0];
  if (c < 0x80) { cp = c; return 1; }
  size_t len;
  uint32_t min;
  if ((c & 0xE0) == 0xC0) { len = 2; cp = c & 0x1F; min = 0x80; }
  else if ((c & 0xF0) == 0xE0) { len = 3; cp = c & 0x0F; min = 0x800; }
  else if ((c & 0xF8) == 0xF0) { len = 4; cp = c & 0x07; min = 0x10000; }
  else return 0;
  if (len > n) return 0;
  for (size_t k = 1; k < len; k++) {
    if ((s[k] & 0xC0) != 0x80) return 0;
    cp = (cp << 6) | (s[k] & 0x3F);
  }
  if (cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return 0;
  return len;
}

// True if s[0..n) is the start of a UTF-8 character cut off by the end of
// the input (a lead byte followed only by continuation bytes).
static inline bool utf8TruncatedTail(const uint8_t *s, size_t n) {
  const uint8_t c = s[0];
  size_t need = (c & 0xE0) == 0xC0 ? 2 : (c & 0xF0) == 0xE0 ? 3 : (c & 0xF8) == 0xF0 ? 4 : 0;
  if (need == 0 || n >= need) return false;
  for (size_t k = 1; k < n; k++)
    if ((s[k] & 0xC0) != 0x80) return false;
  return true;
}

// Characters that are removed: invisible, zero-width and direction-changing
// characters that can make a name or message look like something else.
static inline bool isInvisibleOrBidi(uint32_t cp) {
  return cp == 0x00AD ||                     // soft hyphen
         cp == 0x061C ||                     // Arabic letter mark
         (cp >= 0x200B && cp <= 0x200F) ||   // zero-width space/joiners, LRM, RLM
         (cp >= 0x202A && cp <= 0x202E) ||   // bidi embeddings and overrides
         (cp >= 0x2060 && cp <= 0x206F) ||   // word joiner, invisible operators, bidi isolates
         cp == 0xFEFF;                       // BOM / zero-width no-break space
}

// Characters that become a space: C0 and C1 controls (incl. line breaks and
// the 8-bit terminal escape CSI), DEL, and the Unicode line and paragraph
// separators.
static inline bool isControl(uint32_t cp) {
  return cp < 0x20 || (cp >= 0x7F && cp <= 0x9F) || cp == 0x2028 || cp == 0x2029;
}

// Copies untrusted radio text into out (NUL-terminated, at most cap-1 bytes):
//  - the input is decoded as UTF-8; an invalid byte becomes '?', so bytes
//    left over around a removed character can never join up into a new one;
//  - control characters (incl. line breaks) become spaces, so text can't
//    break log lines or the other mesh's display;
//  - bidi overrides and isolates, zero-width and direction marks, the BOM
//    and other invisible characters are removed, so a name or message can't
//    be visually spoofed;
//  - leading and trailing spaces are trimmed;
//  - only whole characters are copied, and a character cut off by the end
//    of the input is dropped.
// Returns the output length.
static inline size_t sanitizeText(const uint8_t *in, size_t n, char *out, size_t cap) {
  if (cap == 0) return 0;
  size_t o = 0;
  for (size_t i = 0; i < n;) {
    uint32_t cp;
    size_t len = utf8Decode(&in[i], n - i, cp);
    if (len == 0) {
      if (utf8TruncatedTail(&in[i], n - i)) break;  // cut off by the sender: drop it
      if (o + 1 >= cap) break;
      out[o++] = '?';
      i += 1;
      continue;
    }
    i += len;
    if (cp == 0) break;  // embedded NUL ends the text
    if (isInvisibleOrBidi(cp)) continue;
    if (isControl(cp)) {
      if (o == 0) continue;  // trim leading spaces
      if (o + 1 >= cap) break;
      out[o++] = ' ';
      continue;
    }
    if (cp == ' ' && o == 0) continue;  // trim leading spaces
    if (o + len >= cap) break;  // only whole characters
    memcpy(&out[o], &in[i - len], len);
    o += len;
  }
  while (o > 0 && out[o - 1] == ' ') o--;  // trim trailing spaces
  out[o] = 0;
  return o;
}

// Keeps only characters that are safe in a one-word status token (names
// shown in the app or on the serial console): letters, digits, - _ . and
// any UTF-8 multibyte character; spaces and the rest become '_'.
static inline void tokenSafe(char *s) {
  for (; *s; s++) {
    uint8_t c = (uint8_t)*s;
    if (c >= 0x80 || isalnum(c) || c == '-' || c == '.' || c == '_') continue;
    *s = '_';
  }
}

// ---------------------------------------------------------------------------
// Duplicate detection
// ---------------------------------------------------------------------------

// FNV-1a over lower-cased bytes. Call with h = FNV_START for the first part.
static const uint32_t FNV_START = 2166136261u;
static inline uint32_t fnvAdd(uint32_t h, const char *s, size_t n) {
  for (size_t i = 0; i < n; i++) {
    h ^= (uint8_t)tolower((uint8_t)s[i]);
    h *= 16777619u;
  }
  return h;
}

// Ring buffer of recently relayed (side + sender + text) hashes: the same
// person repeating the same text within the window is relayed only once.
struct Deduper {
  struct Entry { uint32_t hash; uint32_t at; };
  Entry e[32];
  uint8_t next;
  void clear() { memset(e, 0, sizeof(e)); next = 0; }
  // True if remembered within windowMs (a window of 0 never matches).
  bool contains(uint32_t hash, uint32_t nowMs, uint32_t windowMs) const {
    for (const auto &x : e)
      if (x.at != 0 && x.hash == hash && nowMs - x.at < windowMs) return true;
    return false;
  }
  void remember(uint32_t hash, uint32_t nowMs) {
    e[next] = {hash, nowMs | 1};  // |1 so a stored entry is never 0
    next = (uint8_t)((next + 1) % (sizeof(e) / sizeof(e[0])));
  }
  // Returns true if seen within windowMs; otherwise remembers it and returns false.
  bool seen(uint32_t hash, uint32_t nowMs, uint32_t windowMs) {
    if (contains(hash, nowMs, windowMs)) return true;
    remember(hash, nowMs);
    return false;
  }
};

// Per-sender flood limit: at most perMin messages from one sender (a hash
// of mesh + sender) in a one-minute window. perMin = 0 means no limit.
// Fixed size: a sender whose window is over (or, with every slot busy, the
// oldest one) makes room for a new one, so memory never grows.
struct SenderLimiter {
  struct Sender { uint32_t key, start; uint8_t count; };
  Sender s[32];
  void clear() { memset(s, 0, sizeof(s)); }
  static uint32_t age(const Sender &x, uint32_t now) { return x.start ? now - x.start : 0xFFFFFFFFu; }
  bool allows(uint32_t key, uint32_t now, uint8_t perMin) {
    if (!perMin) return true;
    // Not known yet: take the slot whose window started longest ago (an
    // empty slot first, then one whose minute is over).
    Sender *hit = nullptr, *spare = &s[0];
    for (auto &x : s) {
      if (x.start && x.key == key) { hit = &x; break; }
      if (age(x, now) > age(*spare, now)) spare = &x;
    }
    if (!hit) {
      hit = spare;
      *hit = {key, now | 1, 0};
    }
    if (now - hit->start >= 60000) { hit->start = now | 1; hit->count = 0; }
    if (hit->count >= perMin) return false;
    hit->count++;
    return true;
  }
};

// ---------------------------------------------------------------------------
// Outgoing queue: bursts are paced instead of lost. Fixed slots, no heap.
// ---------------------------------------------------------------------------
struct Outbox {
  static const uint8_t SLOTS = 8;
  static const size_t SLOT_BYTES = 232;
  char text[SLOTS][SLOT_BYTES];
  uint8_t channel[SLOTS];
  uint8_t head, count;
  uint32_t lastSend;
  void clear() { head = count = 0; lastSend = 0; }
  bool push(const char *s, uint8_t ch) {
    if (count == SLOTS) return false;  // full: drop rather than block
    uint8_t i = (uint8_t)((head + count) % SLOTS);
    size_t n = utf8Cut(s, strlen(s), SLOT_BYTES - 1);
    memcpy(text[i], s, n);
    text[i][n] = 0;
    channel[i] = ch;
    count++;
    return true;
  }
  const char *front() const { return count ? text[head] : nullptr; }
  uint8_t frontChannel() const { return channel[head]; }
  void pop() {
    if (!count) return;
    head = (uint8_t)((head + 1) % SLOTS);
    count--;
  }
};

// ---------------------------------------------------------------------------
// Relay text: "<tag> <sender>: <body>", cut to maxBytes on a UTF-8 boundary.
// ---------------------------------------------------------------------------
static inline size_t formatRelay(char *out, size_t cap, const char *tag, const char *sender,
                                 const char *body, size_t maxBytes) {
  if (cap == 0) return 0;
  size_t o = 0;
  const char *parts[] = {tag, " ", sender, ": ", body};
  for (const char *p : parts)
    for (; *p && o + 1 < cap; p++) out[o++] = *p;
  if (maxBytes > cap - 1) maxBytes = cap - 1;
  o = utf8Cut(out, o, maxBytes);
  out[o] = 0;
  return o;
}

// True if the text already carries a bridge tag: it came from a bridge (this
// one or another), so relaying it again would start a loop.
static inline bool hasRelayTag(const char *body, const char *tagA, const char *tagB) {
  return strstr(body, tagA) != nullptr || strstr(body, tagB) != nullptr;
}

// ---------------------------------------------------------------------------
// Meshtastic (client API protobufs)
// ---------------------------------------------------------------------------
// Field numbers (mesh.proto, config.proto, channel.proto, module_config.proto, mqtt.proto):
//   FromRadio: packet=2, my_info=3, node_info=4, config=5, config_complete_id=7, rebooted=8,
//              moduleConfig=9, channel=10, mqttClientProxyMessage=14
//   ToRadio:   packet=1, want_config_id=3, mqttClientProxyMessage=6, heartbeat=7
//   MeshPacket: from=1 (fixed32), to=2 (fixed32), channel=3, decoded=4, encrypted=5,
//               id=6 (fixed32), rx_time=7 (fixed32), hop_limit=9, via_mqtt=14
//   Data: portnum=1 (TEXT_MESSAGE_APP = 1, NODEINFO_APP = 4, ADMIN_APP = 6), payload=2
//   NodeInfo: num=1, user=2, via_mqtt=8;  MyNodeInfo: my_node_num=1
//   User: id=1, long_name=2, short_name=3, public_key=8
//   Config: lora=6;  LoRaConfig: use_preset=1, modem_preset=2, ignore_mqtt=104
//   ModuleConfig: mqtt=1;  MQTTConfig: enabled=1, address=2, encryption_enabled=5,
//               json_enabled=6, proxy_to_client_enabled=9, map_reporting_enabled=10
//   Channel: index=1, settings=2, role=3;  ChannelSettings: psk=2, name=3, uplink_enabled=5,
//               downlink_enabled=6
//   MqttClientProxyMessage: topic=1, data=2;  ServiceEnvelope: packet=1, channel_id=2, gateway_id=3
//   AdminMessage: set_channel=33, set_config=34, set_module_config=35,
//               begin_edit_settings=64, commit_edit_settings=65, add_contact=66
//   SharedContact: node_num=1, user=2
static const uint32_t MT_BROADCAST = 0xFFFFFFFF;
static const uint32_t MT_PORT_TEXT = 1;
static const uint32_t MT_PORT_NODEINFO = 4;
static const uint32_t MT_PORT_ADMIN = 6;

enum MtKind : uint8_t {
  MT_OTHER, MT_TEXT, MT_MY_INFO, MT_NODE_INFO, MT_CONFIG_COMPLETE, MT_REBOOTED,
  MT_USER,        // a NODEINFO_APP packet: a node announced its name and key
  MT_CHANNEL,     // one of the radio's channel slots (config download)
  MT_LORA,        // the radio's LoRa settings (config download)
  MT_MQTT,        // the radio's MQTT module settings (config download)
  MT_MQTT_PROXY,  // an MQTT message the radio hands to us (encrypted passthrough)
};

// One decoded FromRadio. Pointers point into the caller's buffer.
struct MtEvent {
  MtKind kind;
  uint32_t from, to, channel, rxTime;      // MT_TEXT / MT_USER
  bool viaMqtt;                            // MT_TEXT / MT_USER / MT_NODE_INFO: came over MQTT
  const uint8_t *text; size_t textLen;     // MT_TEXT
  uint32_t num;                            // MT_MY_INFO (our node) / MT_NODE_INFO
  // MT_NODE_INFO / MT_USER: the node's user record
  bool hasUser;
  const uint8_t *shortName; size_t shortNameLen;
  const uint8_t *longName; size_t longNameLen;
  const uint8_t *publicKey; size_t publicKeyLen;
  uint32_t configId;                       // MT_CONFIG_COMPLETE
  // MT_CHANNEL: index, role, the whole ChannelSettings, and its name / key / flags
  uint32_t chIndex, chRole;
  const uint8_t *chSettings; size_t chSettingsLen;
  const uint8_t *chName; size_t chNameLen;
  const uint8_t *chPsk; size_t chPskLen;
  bool chUplink, chDownlink;
  // MT_LORA: the whole LoRaConfig and the fields passthrough reads
  const uint8_t *lora; size_t loraLen;
  bool usePreset, ignoreMqtt; uint32_t preset;
  // MT_MQTT: the whole MQTTConfig and the fields passthrough reads
  const uint8_t *mqtt; size_t mqttLen;
  bool mqttEnabled, mqttProxy, mqttEncryption, mqttJson, mqttMap;
  const uint8_t *mqttAddress; size_t mqttAddressLen;
  // MT_MQTT_PROXY: the whole MqttClientProxyMessage, and its topic and data
  const uint8_t *proxy; size_t proxyLen;
  const uint8_t *topic; size_t topicLen;
  const uint8_t *data; size_t dataLen;
};

static inline void mtDecodeUser(const uint8_t *p, size_t len, MtEvent &ev) {
  const uint8_t *end = p + len;
  PbField f;
  ev.hasUser = true;
  while (pbNext(p, end, f)) {
    if (f.type != 2) continue;
    if (f.num == 2) { ev.longName = f.data; ev.longNameLen = f.len; }
    else if (f.num == 3) { ev.shortName = f.data; ev.shortNameLen = f.len; }
    else if (f.num == 8) { ev.publicKey = f.data; ev.publicKeyLen = f.len; }
  }
}

static inline void mtDecodePacket(const uint8_t *p, size_t len, MtEvent &ev) {
  const uint8_t *end = p + len;
  uint32_t port = 0;
  const uint8_t *payload = nullptr;
  size_t payloadLen = 0;
  PbField f;
  while (pbNext(p, end, f)) {
    if (f.num == 1 && f.type == 5) ev.from = (uint32_t)f.val;
    else if (f.num == 2 && f.type == 5) ev.to = (uint32_t)f.val;
    else if (f.num == 3 && f.type == 0) ev.channel = (uint32_t)f.val;
    else if (f.num == 7 && f.type == 5) ev.rxTime = (uint32_t)f.val;
    else if (f.num == 14 && f.type == 0) ev.viaMqtt = f.val != 0;
    else if (f.num == 4 && f.type == 2) {  // decoded Data (absent if the radio could not decrypt)
      const uint8_t *q = f.data, *qend = f.data + f.len;
      PbField g;
      while (pbNext(q, qend, g)) {
        if (g.num == 1 && g.type == 0) port = (uint32_t)g.val;
        else if (g.num == 2 && g.type == 2) { payload = g.data; payloadLen = g.len; }
      }
    }
  }
  if (port == MT_PORT_TEXT && payload) { ev.text = payload; ev.textLen = payloadLen; ev.kind = MT_TEXT; }
  else if (port == MT_PORT_NODEINFO && payload) { ev.num = ev.from; mtDecodeUser(payload, payloadLen, ev); ev.kind = MT_USER; }
}

static inline void mtDecodeChannel(const uint8_t *p, size_t len, MtEvent &ev) {
  const uint8_t *end = p + len;
  PbField f;
  while (pbNext(p, end, f)) {
    if (f.num == 1 && f.type == 0) ev.chIndex = (uint32_t)f.val;
    else if (f.num == 3 && f.type == 0) ev.chRole = (uint32_t)f.val;
    else if (f.num == 2 && f.type == 2) {
      ev.chSettings = f.data; ev.chSettingsLen = f.len;
      const uint8_t *q = f.data, *qend = f.data + f.len;
      PbField g;
      while (pbNext(q, qend, g)) {
        if (g.num == 2 && g.type == 2) { ev.chPsk = g.data; ev.chPskLen = g.len; }
        else if (g.num == 3 && g.type == 2) { ev.chName = g.data; ev.chNameLen = g.len; }
        else if (g.num == 5 && g.type == 0) ev.chUplink = g.val != 0;
        else if (g.num == 6 && g.type == 0) ev.chDownlink = g.val != 0;
      }
    }
  }
  ev.kind = MT_CHANNEL;
}

// Decodes one FromRadio message. Returns false on malformed input.
static inline bool mtDecodeFromRadio(const uint8_t *p, size_t len, MtEvent &ev) {
  memset(&ev, 0, sizeof(ev));
  ev.kind = MT_OTHER;
  const uint8_t *end = p + len;
  PbField f;
  bool any = false;
  while (p < end) {
    if (!pbNext(p, end, f)) return false;
    any = true;
    if (f.num == 2 && f.type == 2) {
      mtDecodePacket(f.data, f.len, ev);
    } else if (f.num == 3 && f.type == 2) {
      const uint8_t *q = f.data, *qend = f.data + f.len; PbField g;
      while (pbNext(q, qend, g)) if (g.num == 1 && g.type == 0) ev.num = (uint32_t)g.val;
      ev.kind = MT_MY_INFO;
    } else if (f.num == 4 && f.type == 2) {
      const uint8_t *q = f.data, *qend = f.data + f.len; PbField g;
      while (pbNext(q, qend, g)) {
        if (g.num == 1 && g.type == 0) ev.num = (uint32_t)g.val;
        else if (g.num == 2 && g.type == 2) mtDecodeUser(g.data, g.len, ev);
        else if (g.num == 8 && g.type == 0) ev.viaMqtt = g.val != 0;
      }
      ev.kind = MT_NODE_INFO;
    } else if (f.num == 5 && f.type == 2) {  // Config: only the LoRa part matters here
      const uint8_t *q = f.data, *qend = f.data + f.len; PbField g;
      while (pbNext(q, qend, g)) {
        if (g.num != 6 || g.type != 2) continue;
        ev.lora = g.data; ev.loraLen = g.len;
        const uint8_t *r = g.data, *rend = g.data + g.len; PbField h;
        while (pbNext(r, rend, h)) {
          if (h.num == 1 && h.type == 0) ev.usePreset = h.val != 0;
          else if (h.num == 2 && h.type == 0) ev.preset = (uint32_t)h.val;
          else if (h.num == 104 && h.type == 0) ev.ignoreMqtt = h.val != 0;
        }
        ev.kind = MT_LORA;
      }
    } else if (f.num == 9 && f.type == 2) {  // ModuleConfig: only the MQTT part matters here
      const uint8_t *q = f.data, *qend = f.data + f.len; PbField g;
      while (pbNext(q, qend, g)) {
        if (g.num != 1 || g.type != 2) continue;
        ev.mqtt = g.data; ev.mqttLen = g.len;
        const uint8_t *r = g.data, *rend = g.data + g.len; PbField h;
        while (pbNext(r, rend, h)) {
          if (h.num == 1 && h.type == 0) ev.mqttEnabled = h.val != 0;
          else if (h.num == 2 && h.type == 2) { ev.mqttAddress = h.data; ev.mqttAddressLen = h.len; }
          else if (h.num == 5 && h.type == 0) ev.mqttEncryption = h.val != 0;
          else if (h.num == 6 && h.type == 0) ev.mqttJson = h.val != 0;
          else if (h.num == 9 && h.type == 0) ev.mqttProxy = h.val != 0;
          else if (h.num == 10 && h.type == 0) ev.mqttMap = h.val != 0;
        }
        ev.kind = MT_MQTT;
      }
    } else if (f.num == 10 && f.type == 2) {
      mtDecodeChannel(f.data, f.len, ev);
    } else if (f.num == 14 && f.type == 2) {
      ev.proxy = f.data; ev.proxyLen = f.len;
      const uint8_t *q = f.data, *qend = f.data + f.len; PbField g;
      while (pbNext(q, qend, g)) {
        if (g.num == 1 && g.type == 2) { ev.topic = g.data; ev.topicLen = g.len; }
        else if (g.num == 2 && g.type == 2) { ev.data = g.data; ev.dataLen = g.len; }
      }
      ev.kind = MT_MQTT_PROXY;
    } else if (f.num == 7 && f.type == 0) {
      ev.configId = (uint32_t)f.val;
      ev.kind = MT_CONFIG_COMPLETE;
    } else if (f.num == 8 && f.type == 0) {
      ev.kind = MT_REBOOTED;
    }
  }
  return any;
}

// ToRadio{want_config_id}: asks for our node info and the node list.
static inline size_t mtEncodeWantConfig(uint8_t *out, size_t cap, uint32_t nonce) {
  PbWriter w(out, cap);
  w.uvarint(3, nonce);
  return w.ok ? w.len : 0;
}

// ToRadio{heartbeat{}}: keeps the API session alive.
static inline size_t mtEncodeHeartbeat(uint8_t *out, size_t cap) {
  PbWriter w(out, cap);
  w.bytes(7, nullptr, 0);
  return w.ok ? w.len : 0;
}

// ToRadio{packet}: a text broadcast on channel slot `channel`.
static inline size_t mtEncodeText(uint8_t *out, size_t cap, const char *text, size_t n,
                                  uint8_t channel, uint32_t packetId, uint8_t hopLimit) {
  uint8_t data[256], pkt[300];
  if (n > 228) n = 228;  // Meshtastic payload limit (DATA_PAYLOAD_LEN 233) with margin
  PbWriter d(data, sizeof(data));
  d.uvarint(1, MT_PORT_TEXT);                     // Data.portnum
  d.bytes(2, (const uint8_t *)text, n);           // Data.payload
  PbWriter m(pkt, sizeof(pkt));
  m.fixed32(2, MT_BROADCAST);                     // MeshPacket.to
  if (channel) m.uvarint(3, channel);             // MeshPacket.channel
  m.bytes(4, data, d.len);                        // MeshPacket.decoded
  m.fixed32(6, packetId);                         // MeshPacket.id
  m.uvarint(9, hopLimit);                         // MeshPacket.hop_limit
  PbWriter t(out, cap);
  t.bytes(1, pkt, m.len);                         // ToRadio.packet
  return (d.ok && m.ok && t.ok) ? t.len : 0;
}

// ---------------------------------------------------------------------------
// Encrypted passthrough (Meshtastic-to-Meshtastic)
// ---------------------------------------------------------------------------
// The firmware does not let a client send a packet under another node's
// number (it fills in its own, and the packet can then no longer be
// decrypted). It does offer MQTT through the client: a radio hands us each
// packet it hears on an "uplink" channel as the original encrypted packet in
// a ServiceEnvelope (FromRadio.mqttClientProxyMessage), and puts an envelope
// we hand it (ToRadio.mqttClientProxyMessage) onto its mesh unchanged, marked
// "via MQTT". So the bridge passes envelopes from one radio to the other. It
// never sees keys or text. Same rules as the Python bridge (docs/relay-rules.md
// section 10).

static const char PT_MQTT_ADDRESS[] = "127.0.0.1";  // never contacted; private, so every packet is uplinked
static const size_t PT_ID_MAX = 12;                 // Meshtastic channel names are at most 11 bytes

// The name the firmware gives a primary channel with no name of its own:
// the preset's display name. "" if unknown (then it is never matched).
static inline const char *mtPresetName(bool usePreset, uint32_t preset) {
  static const char *names[] = {"LongFast", "LongSlow", "", "MediumSlow", "MediumFast",
                                "ShortSlow", "ShortFast", "LongMod", "ShortTurbo", "LongTurbo"};
  if (!usePreset) return "Custom";
  return preset < sizeof(names) / sizeof(names[0]) ? names[preset] : "";
}

// What passthrough needs to know about one radio, copied during its config
// download (the FromRadio buffers are gone afterwards).
struct MtChannelCfg {
  bool present;
  uint8_t role;                 // 0 disabled, 1 primary, 2 secondary
  char name[PT_ID_MAX + 1];
  uint8_t psk[32]; uint8_t pskLen;
  bool uplink, downlink;
  uint8_t settings[120]; uint8_t settingsLen;  // the whole ChannelSettings, to write it back
  bool tooBig;
};

struct MtRadioCfg {
  MtChannelCfg ch[MT_MAX_SLOT + 1];
  bool haveLora, usePreset, ignoreMqtt; uint32_t preset;
  uint8_t lora[120]; uint8_t loraLen; bool loraTooBig;
  bool haveMqtt, mqttEnabled, mqttProxy, mqttEncryption, mqttJson, mqttMap, mqttAddressOk;
  uint8_t mqtt[255]; uint8_t mqttLen; bool mqttTooBig;

  void clear() { memset(this, 0, sizeof(*this)); }

  // Takes what it needs from a config-download event.
  void onEvent(const MtEvent &ev) {
    if (ev.kind == MT_CHANNEL && ev.chIndex <= MT_MAX_SLOT) {
      MtChannelCfg &c = ch[ev.chIndex];
      memset(&c, 0, sizeof(c));
      c.present = true;
      c.role = (uint8_t)(ev.chRole > 2 ? 0 : ev.chRole);
      c.uplink = ev.chUplink;
      c.downlink = ev.chDownlink;
      c.tooBig = ev.chNameLen > PT_ID_MAX || ev.chPskLen > sizeof(c.psk) || ev.chSettingsLen > sizeof(c.settings);
      if (c.tooBig) return;
      if (ev.chNameLen) memcpy(c.name, ev.chName, ev.chNameLen);
      c.name[ev.chNameLen] = 0;
      if (ev.chPskLen) memcpy(c.psk, ev.chPsk, ev.chPskLen);
      c.pskLen = (uint8_t)ev.chPskLen;
      if (ev.chSettingsLen) memcpy(c.settings, ev.chSettings, ev.chSettingsLen);
      c.settingsLen = (uint8_t)ev.chSettingsLen;
    } else if (ev.kind == MT_LORA) {
      haveLora = true;
      usePreset = ev.usePreset; preset = ev.preset; ignoreMqtt = ev.ignoreMqtt;
      loraTooBig = ev.loraLen > sizeof(lora);
      loraLen = loraTooBig ? 0 : (uint8_t)ev.loraLen;
      if (!loraTooBig && ev.loraLen) memcpy(lora, ev.lora, ev.loraLen);
    } else if (ev.kind == MT_MQTT) {
      haveMqtt = true;
      mqttEnabled = ev.mqttEnabled; mqttProxy = ev.mqttProxy; mqttEncryption = ev.mqttEncryption;
      mqttJson = ev.mqttJson; mqttMap = ev.mqttMap;
      mqttAddressOk = ev.mqttAddressLen == strlen(PT_MQTT_ADDRESS) &&
                      ev.mqttAddress && memcmp(ev.mqttAddress, PT_MQTT_ADDRESS, ev.mqttAddressLen) == 0;
      mqttTooBig = ev.mqttLen > sizeof(mqtt);
      mqttLen = mqttTooBig ? 0 : (uint8_t)ev.mqttLen;
      if (!mqttTooBig && ev.mqttLen) memcpy(mqtt, ev.mqtt, ev.mqttLen);
    }
  }

  // The channel id ("Club", or the preset name for an unnamed primary) of an
  // enabled slot; false if the slot is off or unknown.
  bool channelId(uint8_t slot, char out[PT_ID_MAX + 1]) const {
    if (slot > MT_MAX_SLOT) return false;
    const MtChannelCfg &c = ch[slot];
    if (!c.present || c.tooBig || c.role == 0) return false;
    const char *name = c.name[0] ? c.name : (haveLora ? mtPresetName(usePreset, preset) : "");
    if (!name[0] || strlen(name) > PT_ID_MAX) return false;
    strcpy(out, name);
    return true;
  }
};

// Two slots hold the same channel (same id and key): a packet sent on one is
// decrypted by the other, so it can pass through unchanged.
static inline bool mtSameChannel(const MtRadioCfg &a, uint8_t slotA, const MtRadioCfg &b, uint8_t slotB,
                                 char id[PT_ID_MAX + 1]) {
  char ida[PT_ID_MAX + 1], idb[PT_ID_MAX + 1];
  if (!a.channelId(slotA, ida) || !b.channelId(slotB, idb)) return false;
  const MtChannelCfg &ca = a.ch[slotA], &cb = b.ch[slotB];
  if (strcmp(ida, idb) != 0 || ca.pskLen != cb.pskLen || memcmp(ca.psk, cb.psk, ca.pskLen) != 0) return false;
  strcpy(id, ida);
  return true;
}

// Side 0 = heard by radio A (the "mt" slot), going to B; side 1 = heard by B.
// What passthrough does for each side: which channel ids pass, which source
// slots therefore skip the text relay, and which slots need uplink /
// downlink turned on, per radio.
struct PtPlan {
  char ids[2][MAX_PAIRS][PT_ID_MAX + 1];
  uint8_t nIds[2];
  uint8_t textSkip[2];          // bit n = slot n on that side's radio
  uint8_t uplink[2], downlink[2];
  bool dms;
  void clear() { memset(this, 0, sizeof(*this)); }
  bool allows(int side, const char *id) const {
    for (uint8_t i = 0; i < nIds[side]; i++)
      if (strcmp(ids[side][i], id) == 0) return true;
    return false;
  }
  bool active() const { return nIds[0] || nIds[1] || dms; }
  bool pairPasses(uint8_t slotA, uint8_t slotB) const {
    return ((textSkip[0] >> slotA) & 1) || ((textSkip[1] >> slotB) & 1);
  }
};

static inline void ptAddId(PtPlan &p, int side, const char *id) {
  if (p.allows(side, id) || p.nIds[side] >= MAX_PAIRS) return;
  strcpy(p.ids[side][p.nIds[side]++], id);
}

// In MODE_MT_MT the pair table keeps radio A's slot in .mt and radio B's in
// .mc; DIR_MT_TO_MC is A -> B and DIR_MC_TO_MT is B -> A.
static inline void ptMakePlan(const PairTable &pairs, const MtRadioCfg &a, const MtRadioCfg &b, bool dms, PtPlan &p) {
  p.clear();
  for (uint8_t i = 0; i < pairs.n; i++) {
    const ChannelPair &cp = pairs.p[i];
    char id[PT_ID_MAX + 1];
    if (cp.mt > MT_MAX_SLOT || cp.mc > MT_MAX_SLOT || !mtSameChannel(a, cp.mt, b, cp.mc, id)) continue;
    if (cp.dir != DIR_MC_TO_MT) {  // A -> B
      ptAddId(p, 0, id);
      p.textSkip[0] |= (uint8_t)(1u << cp.mt);
      p.uplink[0] |= (uint8_t)(1u << cp.mt);
      p.downlink[1] |= (uint8_t)(1u << cp.mc);
    }
    if (cp.dir != DIR_MT_TO_MC) {  // B -> A
      ptAddId(p, 1, id);
      p.textSkip[1] |= (uint8_t)(1u << cp.mc);
      p.uplink[1] |= (uint8_t)(1u << cp.mc);
      p.downlink[0] |= (uint8_t)(1u << cp.mt);
    }
  }
  p.dms = dms;
  if (dms) {
    // The firmware hands over direct messages only if some channel has
    // uplink on, and takes them only if some channel has downlink on.
    for (int r = 0; r < 2; r++) {
      if (!p.uplink[r]) p.uplink[r] = 1;
      if (!p.downlink[r]) p.downlink[r] = 1;
    }
  }
}

// What one radio still needs. `conflict` names why passthrough can't be set
// up on it (then nothing is written).
struct PtChanges {
  bool mqtt, lora;
  uint8_t channels;  // bit n = slot n
  const char *conflict;
  bool any() const { return mqtt || lora || channels; }
};

static inline PtChanges ptNeeded(const MtRadioCfg &c, uint8_t uplink, uint8_t downlink) {
  PtChanges x = {false, false, 0, nullptr};
  if (!c.haveMqtt || c.mqttTooBig) { x.conflict = "mqtt_unknown"; return x; }
  if (c.mqttEnabled && !c.mqttProxy) { x.conflict = "mqtt_own_network"; return x; }
  if (!c.haveLora || c.loraTooBig) { x.conflict = "lora_unknown"; return x; }
  x.mqtt = !c.mqttEnabled || !c.mqttProxy || !c.mqttEncryption || c.mqttJson || c.mqttMap || !c.mqttAddressOk;
  x.lora = c.ignoreMqtt;
  for (uint8_t s = 0; s <= MT_MAX_SLOT; s++) {
    const bool up = (uplink >> s) & 1, down = (downlink >> s) & 1;
    if (!up && !down) continue;
    const MtChannelCfg &ch = c.ch[s];
    if (!ch.present || ch.tooBig) { x.conflict = "channel_unknown"; return x; }
    if ((up && !ch.uplink) || (down && !ch.downlink)) x.channels |= (uint8_t)(1u << s);
  }
  return x;
}

// ToRadio{packet{to = our own node, decoded{ADMIN_APP, admin}}}: a settings
// command to the radio we are connected to.
static inline size_t mtEncodeAdmin(uint8_t *out, size_t cap, uint32_t myNum, uint32_t packetId,
                                   const uint8_t *admin, size_t n) {
  uint8_t data[400], pkt[420];
  PbWriter d(data, sizeof(data));
  d.uvarint(1, MT_PORT_ADMIN);
  d.bytes(2, admin, n);
  PbWriter m(pkt, sizeof(pkt));
  m.fixed32(2, myNum);
  m.bytes(4, data, d.len);
  m.fixed32(6, packetId);
  PbWriter t(out, cap);
  t.bytes(1, pkt, m.len);
  return (d.ok && m.ok && t.ok) ? t.len : 0;
}

// AdminMessage bodies. Each copies the radio's own settings and appends the
// fields to change: in protobuf the last value of a field wins, so nothing
// else the user set is touched.
static inline size_t ptAdminFlag(uint8_t *out, size_t cap, uint32_t field) {  // begin / commit_edit_settings
  PbWriter w(out, cap);
  w.uvarint(field, 1);
  return w.ok ? w.len : 0;
}

static inline size_t ptAdminSetMqtt(uint8_t *out, size_t cap, const MtRadioCfg &c) {
  uint8_t mq[320];
  PbWriter q(mq, sizeof(mq));
  q.raw(c.mqtt, c.mqttLen);
  q.uvarint(1, 1);                                                       // enabled
  q.bytes(2, (const uint8_t *)PT_MQTT_ADDRESS, strlen(PT_MQTT_ADDRESS));  // address
  q.uvarint(5, 1);                                                       // encryption_enabled
  q.uvarint(6, 0);                                                       // json_enabled
  q.uvarint(9, 1);                                                       // proxy_to_client_enabled
  q.uvarint(10, 0);                                                      // map_reporting_enabled
  uint8_t mc[330];
  PbWriter m(mc, sizeof(mc));
  m.bytes(1, mq, q.len);                                                 // ModuleConfig.mqtt
  PbWriter w(out, cap);
  w.bytes(35, mc, m.len);                                                // set_module_config
  return (q.ok && m.ok && w.ok) ? w.len : 0;
}

static inline size_t ptAdminSetLora(uint8_t *out, size_t cap, const MtRadioCfg &c) {
  uint8_t lo[140];
  PbWriter l(lo, sizeof(lo));
  l.raw(c.lora, c.loraLen);
  l.uvarint(104, 0);                                                     // ignore_mqtt off
  uint8_t cf[150];
  PbWriter f(cf, sizeof(cf));
  f.bytes(6, lo, l.len);                                                 // Config.lora
  PbWriter w(out, cap);
  w.bytes(34, cf, f.len);                                                // set_config
  return (l.ok && f.ok && w.ok) ? w.len : 0;
}

static inline size_t ptAdminSetChannel(uint8_t *out, size_t cap, const MtRadioCfg &c, uint8_t slot, bool up, bool down) {
  const MtChannelCfg &ch = c.ch[slot];
  uint8_t st[140];
  PbWriter s(st, sizeof(st));
  s.raw(ch.settings, ch.settingsLen);
  if (up || ch.uplink) s.uvarint(5, 1);
  if (down || ch.downlink) s.uvarint(6, 1);
  uint8_t cb[160];
  PbWriter b(cb, sizeof(cb));
  b.uvarint(1, slot);
  b.bytes(2, st, s.len);
  b.uvarint(3, ch.role);
  PbWriter w(out, cap);
  w.bytes(33, cb, b.len);                                                // set_channel
  return (s.ok && b.ok && w.ok) ? w.len : 0;
}

// AdminMessage{add_contact{num, user{id, long_name, short_name, public_key}}}:
// tells a radio about a node from the other mesh, so it accepts direct
// messages between that node and its own mesh.
static inline size_t ptAdminAddContact(uint8_t *out, size_t cap, uint32_t num, const char *shortName,
                                       const char *longName, const uint8_t pk[32]) {
  char id[12];
  static const char hex[] = "0123456789abcdef";
  id[0] = '!';
  for (int i = 0; i < 8; i++) id[1 + i] = hex[(num >> (28 - 4 * i)) & 0xF];
  id[9] = 0;
  uint8_t us[140];
  PbWriter u(us, sizeof(us));
  u.bytes(1, (const uint8_t *)id, 9);
  u.bytes(2, (const uint8_t *)longName, strlen(longName));
  u.bytes(3, (const uint8_t *)shortName, strlen(shortName));
  u.bytes(8, pk, 32);
  uint8_t sc[160];
  PbWriter c(sc, sizeof(sc));
  c.uvarint(1, num);
  c.bytes(2, us, u.len);
  PbWriter w(out, cap);
  w.bytes(66, sc, c.len);
  return (u.ok && c.ok && w.ok) ? w.len : 0;
}

// ToRadio{mqttClientProxyMessage}: the envelope one radio handed us, given
// to the other one unchanged.
static inline size_t mtEncodeProxy(uint8_t *out, size_t cap, const uint8_t *proxy, size_t n) {
  PbWriter t(out, cap);
  t.bytes(6, proxy, n);
  return t.ok ? t.len : 0;
}

// The parts of an MQTT envelope the rules look at.
struct MtEnvelope {
  uint32_t from, to, id;
  bool viaMqtt, encrypted, decoded;
  char channelId[PT_ID_MAX + 1];
  char gatewayId[12];
};

static inline bool ptCopyString(const uint8_t *d, size_t n, char *out, size_t cap) {
  if (n >= cap) return false;
  for (size_t i = 0; i < n; i++) if (d[i] == 0) return false;
  memcpy(out, d, n);
  out[n] = 0;
  return true;
}

// Only "<root>/2/e/<channel>/<gateway>" topics carry encrypted packets (not
// map reports, status or JSON). False for anything else or malformed input.
static inline bool mtParseEnvelope(const uint8_t *topic, size_t topicLen, const uint8_t *data, size_t len,
                                   MtEnvelope &e) {
  memset(&e, 0, sizeof(e));
  bool encTopic = false;
  for (size_t i = 0; topic && i + 5 <= topicLen; i++)
    if (memcmp(topic + i, "/2/e/", 5) == 0) { encTopic = true; break; }
  if (!encTopic || !data) return false;
  const uint8_t *p = data, *end = data + len;
  PbField f;
  bool havePacket = false, haveChannel = false, haveGateway = false;
  while (p < end) {
    if (!pbNext(p, end, f)) return false;
    if (f.num == 1 && f.type == 2) {
      havePacket = true;
      const uint8_t *q = f.data, *qend = f.data + f.len;
      PbField g;
      while (q < qend) {
        if (!pbNext(q, qend, g)) return false;
        if (g.num == 1 && g.type == 5) e.from = (uint32_t)g.val;
        else if (g.num == 2 && g.type == 5) e.to = (uint32_t)g.val;
        else if (g.num == 6 && g.type == 5) e.id = (uint32_t)g.val;
        else if (g.num == 4 && g.type == 2) e.decoded = true;
        else if (g.num == 5 && g.type == 2) e.encrypted = true;
        else if (g.num == 14 && g.type == 0) e.viaMqtt = g.val != 0;
      }
    } else if (f.num == 2 && f.type == 2) {
      if (!ptCopyString(f.data, f.len, e.channelId, sizeof(e.channelId))) return false;
      haveChannel = true;
    } else if (f.num == 3 && f.type == 2) {
      if (!ptCopyString(f.data, f.len, e.gatewayId, sizeof(e.gatewayId))) return false;
      haveGateway = true;
    }
  }
  return havePacket && haveChannel && haveGateway && e.encrypted && !e.decoded;
}

// Why an envelope is not passed on (PT_PASS = pass it).
enum PtVerdict : uint8_t {
  PT_PASS, PT_OWN, PT_VIA_MQTT, PT_NOT_GATEWAY, PT_DUPLICATE, PT_NO_DMS, PT_NOT_DM, PT_NOT_RECIPIENT,
  PT_CHANNEL, PT_SENDER_LIMIT, PT_LIMIT,
};
static inline const char *ptVerdictName(PtVerdict v) {
  static const char *names[] = {"pass", "own_radio", "via_mqtt", "not_gateway", "duplicate", "dms_off",
                                "not_dm", "not_recipient", "channel", "sender_limit", "limit"};
  return names[v];
}

// What the rules need to know besides the envelope.
struct PtContext {
  uint32_t ownA, ownB;       // node numbers of the two bridge radios
  uint32_t source;           // the radio that handed us the envelope (ownA or ownB)
  bool recipientThere;       // DM: recipient heard over the air on the other radio's mesh
  bool recipientHere;        // DM: recipient heard over the air on this radio's mesh
};

static const char PT_DM_CHANNEL[] = "PKI";  // channel id of encrypted direct messages

// Remembers what passed (sender + packet id) and counts packets per sender
// and per direction. Fixed size: no allocation.
struct PtFilter {
  struct Seen { uint32_t from, id, at; };
  Seen seen[96];
  uint8_t seenNext;
  SenderLimiter senders;
  uint32_t dirStart[2];
  uint8_t dirCount[2];

  void clear() { memset(this, 0, sizeof(*this)); }

  bool wasSeen(uint32_t from, uint32_t id, uint32_t now, uint32_t windowMs) const {
    for (const auto &x : seen)
      if (x.at && x.from == from && x.id == id && now - x.at < windowMs) return true;
    return false;
  }
  void remember(uint32_t from, uint32_t id, uint32_t now) {
    seen[seenNext] = {from, id, now | 1};
    seenNext = (uint8_t)((seenNext + 1) % (sizeof(seen) / sizeof(seen[0])));
  }
  // One-minute windows. perMin = 0 means no limit.
  bool senderAllows(uint32_t num, uint32_t now, uint8_t perMin) { return senders.allows(num, now, perMin); }
  bool directionAllows(int side, uint32_t now, uint8_t perMin) {
    if (!dirStart[side] || now - dirStart[side] >= 60000) { dirStart[side] = now | 1; dirCount[side] = 0; }
    if (dirCount[side] >= perMin) return false;
    dirCount[side]++;
    return true;
  }
};

static inline PtVerdict ptCheck(PtFilter &flt, const PtPlan &plan, int side, const MtEnvelope &e,
                                const PtContext &ctx, uint32_t now, uint32_t dedupeMs, uint8_t senderPerMin,
                                uint8_t perMin) {
  if (e.from == 0 || e.from == ctx.ownA || e.from == ctx.ownB) return PT_OWN;
  if (e.viaMqtt) return PT_VIA_MQTT;
  char gw[12];
  static const char hex[] = "0123456789abcdef";
  gw[0] = '!';
  for (int i = 0; i < 8; i++) gw[1 + i] = hex[(ctx.source >> (28 - 4 * i)) & 0xF];
  gw[9] = 0;
  if (!ctx.source || strcmp(e.gatewayId, gw) != 0) return PT_NOT_GATEWAY;
  if (flt.wasSeen(e.from, e.id, now, dedupeMs)) return PT_DUPLICATE;
  if (strcmp(e.channelId, PT_DM_CHANNEL) == 0) {
    if (!plan.dms) return PT_NO_DMS;
    if (e.to == MT_BROADCAST || e.to == 0 || e.to == ctx.ownA || e.to == ctx.ownB) return PT_NOT_DM;
    if (!ctx.recipientThere || ctx.recipientHere) return PT_NOT_RECIPIENT;
  } else if (!plan.allows(side, e.channelId)) {
    return PT_CHANNEL;
  }
  if (!flt.senderAllows(e.from, now, senderPerMin)) return PT_SENDER_LIMIT;
  if (!flt.directionAllows(side, now, perMin)) return PT_LIMIT;
  flt.remember(e.from, e.id, now);
  return PT_PASS;
}

// Nodes a radio knows, for direct messages: whether each was heard over the
// air there (not only via MQTT, not added by us) and its public key. Fixed
// table, oldest entry replaced first.
struct PtNode {
  uint32_t num;
  bool hasUser, viaMqtt, added, hasKey;
  uint8_t pk[32];
  char shortName[12];
  char longName[40];
};

struct PtNodeTable {
  static const uint8_t SIZE = 64;
  PtNode n[SIZE];
  uint8_t next;
  void clear() { memset(this, 0, sizeof(*this)); }
  const PtNode *find(uint32_t num) const {
    if (!num) return nullptr;
    for (const auto &x : n) if (x.num == num) return &x;
    return nullptr;
  }
  PtNode *slotFor(uint32_t num) {
    for (auto &x : n) if (x.num == num) return &x;
    PtNode *s = &n[next];
    next = (uint8_t)((next + 1) % SIZE);
    memset(s, 0, sizeof(*s));
    s->num = num;
    return s;
  }
  // From a node-list entry (MT_NODE_INFO) or a NODEINFO_APP packet (MT_USER).
  void update(const MtEvent &ev) {
    if (!ev.num || !ev.hasUser) return;
    PtNode *s = slotFor(ev.num);
    s->hasUser = true;
    s->viaMqtt = ev.viaMqtt;
    s->added = false;  // the radio has its own record of the node now
    if (ev.shortName) sanitizeText(ev.shortName, ev.shortNameLen, s->shortName, sizeof(s->shortName));
    if (ev.longName) sanitizeText(ev.longName, ev.longNameLen, s->longName, sizeof(s->longName));
    if (ev.publicKey && ev.publicKeyLen == 32) { memcpy(s->pk, ev.publicKey, 32); s->hasKey = true; }
  }
  // Heard over the air on this radio's mesh.
  bool local(uint32_t num) const {
    const PtNode *x = find(num);
    return x && x->hasUser && !x->viaMqtt && !x->added;
  }
  // Remembers that we gave the radio this node (with add_contact).
  void markAdded(const PtNode &src) {
    PtNode *s = slotFor(src.num);
    *s = src;
    s->added = true;
    s->viaMqtt = false;
  }
};

// ---------------------------------------------------------------------------
// MeshCore (companion protocol)
// ---------------------------------------------------------------------------
enum : uint8_t {
  MC_CMD_APP_START        = 0x01,
  MC_CMD_SEND_CHANNEL_MSG = 0x03,
  MC_CMD_GET_DEVICE_TIME  = 0x05,
  MC_CMD_SYNC_NEXT_MSG    = 0x0A,
  MC_CMD_DEVICE_QUERY     = 0x16,

  MC_RESP_OK              = 0x00,
  MC_RESP_ERR             = 0x01,
  MC_RESP_SELF_INFO       = 0x05,
  MC_RESP_SENT            = 0x06,
  MC_RESP_CONTACT_MSG     = 0x07,
  MC_RESP_CHANNEL_MSG     = 0x08,
  MC_RESP_CURR_TIME       = 0x09,
  MC_RESP_NO_MORE_MSGS    = 0x0A,
  MC_RESP_CONTACT_MSG_V3  = 0x10,
  MC_RESP_CHANNEL_MSG_V3  = 0x11,
  MC_PUSH_MSG_WAITING     = 0x83,
};

// A channel message frame. `text` is "SenderName: body" as sent over the air.
struct McChannelMsg { uint8_t channel; uint8_t textType; uint32_t timestamp; const uint8_t *text; size_t textLen; };

static inline uint32_t le32(const uint8_t *p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// Parses CHANNEL_MSG (v2) and CHANNEL_MSG_V3 frames. False for anything else.
static inline bool mcDecodeChannelMsg(const uint8_t *f, size_t n, McChannelMsg &m) {
  if (n >= 8 && f[0] == MC_RESP_CHANNEL_MSG) {          // [08][chan][path][type][ts x4][text]
    m = {f[1], f[3], le32(&f[4]), &f[8], n - 8};
    return true;
  }
  if (n >= 11 && f[0] == MC_RESP_CHANNEL_MSG_V3) {      // [11][snr][rsv x2][chan][path][type][ts x4][text]
    m = {f[4], f[6], le32(&f[7]), &f[11], n - 11};
    return true;
  }
  return false;
}

// SELF_INFO: fixed fields occupy bytes 1..57, the node name follows.
static inline size_t mcDecodeSelfName(const uint8_t *f, size_t n, char *out, size_t cap) {
  if (n <= 58 || f[0] != MC_RESP_SELF_INFO) { if (cap) out[0] = 0; return 0; }
  return sanitizeText(&f[58], n - 58, out, cap);
}

// Splits "Sender: body". Returns false (and leaves sender empty) if there is
// no separator; then the whole text is the body.
static inline bool mcSplitSender(const uint8_t *t, size_t n, size_t &senderLen, size_t &bodyStart) {
  for (size_t i = 1; i + 1 < n; i++)
    if (t[i] == ':' && t[i + 1] == ' ') { senderLen = i; bodyStart = i + 2; return true; }
  senderLen = 0; bodyStart = 0;
  return false;
}

static inline size_t mcEncodeSendChannel(uint8_t *out, size_t cap, uint8_t channel, uint32_t ts,
                                         const char *text, size_t n) {
  if (cap < 7) return 0;
  if (n > cap - 7) n = cap - 7;
  out[0] = MC_CMD_SEND_CHANNEL_MSG;
  out[1] = 0;  // text type: plain
  out[2] = channel;
  for (int i = 0; i < 4; i++) out[3 + i] = (uint8_t)(ts >> (8 * i));
  memcpy(&out[7], text, n);
  return 7 + n;
}

static inline size_t mcEncodeAppStart(uint8_t *out, size_t cap, const char *appName) {
  size_t n = strlen(appName);
  if (cap < 8 + n) return 0;
  out[0] = MC_CMD_APP_START;
  out[1] = 3;  // app protocol version
  memset(&out[2], ' ', 6);  // reserved
  memcpy(&out[8], appName, n);
  return 8 + n;
}

// ---------------------------------------------------------------------------
// Last-resort recovery. Each radio link already reconnects by itself, with
// backoff, after the radio reboots, loses power or drops the link. This
// watch covers what that can't: the ESP32's own Bluetooth stack getting
// stuck, or memory running low. It asks for a clean reboot when
//   - a configured radio has not been connected for stuckMs (e.g. 60 min), or
//   - free memory stayed below lowHeapBytes for lowHeapMs (e.g. 1 min).
// Settings and pairings are in flash, so the bridge comes back as it was.
// It never reboots while a phone is connected (the user may be setting it
// up), and the stuck timer starts over after every reboot, so a radio that
// is simply switched off for a day costs one short reboot per stuckMs.
// ---------------------------------------------------------------------------
enum RecoveryAction : uint8_t { RECOVERY_NONE, RECOVERY_STUCK, RECOVERY_LOW_MEMORY };

struct RecoveryWatch {
  uint32_t stuckMs = 0;        // 0 = never reboot for a stuck radio
  uint32_t lowHeapBytes = 0;   // 0 = never reboot for low memory
  uint32_t lowHeapMs = 60000;
  uint32_t lastGood[2] = {0, 0};  // last time each radio was fine (connected or not configured)
  uint32_t lowSince = 0;
  bool low = false;

  void begin(uint32_t now) { lastGood[0] = lastGood[1] = now; low = false; }

  RecoveryAction update(uint32_t now, const bool configured[2], const bool ready[2], uint32_t freeHeap,
                        bool phoneConnected) {
    for (int i = 0; i < 2; i++)
      if (!configured[i] || ready[i]) lastGood[i] = now;
    if (lowHeapBytes && freeHeap < lowHeapBytes) {
      if (!low) { low = true; lowSince = now; }
    } else {
      low = false;
    }
    if (phoneConnected) return RECOVERY_NONE;
    if (low && now - lowSince >= lowHeapMs) return RECOVERY_LOW_MEMORY;
    if (stuckMs)
      for (int i = 0; i < 2; i++)
        if (now - lastGood[i] >= stuckMs) return RECOVERY_STUCK;
    return RECOVERY_NONE;
  }
};
