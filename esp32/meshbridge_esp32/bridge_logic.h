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
  // Returns true if seen within windowMs; otherwise remembers it and returns false.
  bool seen(uint32_t hash, uint32_t nowMs, uint32_t windowMs) {
    for (auto &x : e)
      if (x.at != 0 && x.hash == hash && nowMs - x.at < windowMs) return true;
    e[next] = {hash, nowMs | 1};  // |1 so a stored entry is never 0
    next = (uint8_t)((next + 1) % (sizeof(e) / sizeof(e[0])));
    return false;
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
// Field numbers (mesh.proto):
//   FromRadio: packet=2, my_info=3, node_info=4, config_complete_id=7, rebooted=8
//   ToRadio:   packet=1, want_config_id=3, heartbeat=7
//   MeshPacket: from=1 (fixed32), to=2 (fixed32), channel=3, decoded=4,
//               id=6 (fixed32), rx_time=7 (fixed32), hop_limit=9
//   Data: portnum=1 (TEXT_MESSAGE_APP = 1), payload=2
//   NodeInfo: num=1, user=2;  User: short_name=3;  MyNodeInfo: my_node_num=1
static const uint32_t MT_BROADCAST = 0xFFFFFFFF;
static const uint32_t MT_PORT_TEXT = 1;

enum MtKind : uint8_t { MT_OTHER, MT_TEXT, MT_MY_INFO, MT_NODE_INFO, MT_CONFIG_COMPLETE, MT_REBOOTED };

// One decoded FromRadio. Pointers point into the caller's buffer.
struct MtEvent {
  MtKind kind;
  uint32_t from, to, channel, rxTime;      // MT_TEXT
  const uint8_t *text; size_t textLen;     // MT_TEXT
  uint32_t num;                            // MT_MY_INFO (our node) / MT_NODE_INFO
  const uint8_t *shortName; size_t shortNameLen;  // MT_NODE_INFO
  uint32_t configId;                       // MT_CONFIG_COMPLETE
};

static inline void mtDecodePacket(const uint8_t *p, size_t len, MtEvent &ev) {
  const uint8_t *end = p + len;
  uint32_t port = 0;
  PbField f;
  while (pbNext(p, end, f)) {
    if (f.num == 1 && f.type == 5) ev.from = (uint32_t)f.val;
    else if (f.num == 2 && f.type == 5) ev.to = (uint32_t)f.val;
    else if (f.num == 3 && f.type == 0) ev.channel = (uint32_t)f.val;
    else if (f.num == 7 && f.type == 5) ev.rxTime = (uint32_t)f.val;
    else if (f.num == 4 && f.type == 2) {  // decoded Data (absent if the radio could not decrypt)
      const uint8_t *q = f.data, *qend = f.data + f.len;
      PbField g;
      while (pbNext(q, qend, g)) {
        if (g.num == 1 && g.type == 0) port = (uint32_t)g.val;
        else if (g.num == 2 && g.type == 2) { ev.text = g.data; ev.textLen = g.len; }
      }
    }
  }
  if (port == MT_PORT_TEXT && ev.text) ev.kind = MT_TEXT;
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
        else if (g.num == 2 && g.type == 2) {  // User
          const uint8_t *r = g.data, *rend = g.data + g.len; PbField h;
          while (pbNext(r, rend, h))
            if (h.num == 3 && h.type == 2) { ev.shortName = h.data; ev.shortNameLen = h.len; }
        }
      }
      ev.kind = MT_NODE_INFO;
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
