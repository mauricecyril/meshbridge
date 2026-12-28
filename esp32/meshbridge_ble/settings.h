// settings.h: what the bridge remembers (radio addresses, pairing PINs,
// channel pairs, control passkey) and the input checks for the text commands
// that change it. Plain C++ (no Arduino), so it is unit tested on the host.
//
// Where the values come from:
//   1. config.h (compile time) gives the defaults.
//   2. Changes made at runtime (phone app or USB serial console) are saved
//      to flash and win over config.h...
//   3. ...until you flash a build whose config.h values differ from the ones
//      the saved settings were based on: then config.h wins again. So
//      "edit config.h and re-flash" always does what you expect, and
//      "factory-reset" goes back to config.h.
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <ctype.h>
#include <stdlib.h>
#include "bridge_logic.h"

// What the bridge connects:
//   MODE_MC_MT  a MeshCore radio and a Meshtastic radio (the default)
//   MODE_MT_MT  two Meshtastic radios on meshes that cannot hear each other,
//               e.g. one on the LongFast preset and one on LongTurbo.
enum BridgeMode : uint8_t { MODE_MC_MT = 0, MODE_MT_MT = 1 };
static inline const char *modeName(uint8_t m) { return m == MODE_MT_MT ? "mt-mt" : "mc-mt"; }
static inline bool parseMode(const char *s, BridgeMode &m) {
  if (strcmp(s, "mc-mt") == 0) { m = MODE_MC_MT; return true; }
  if (strcmp(s, "mt-mt") == 0) { m = MODE_MT_MT; return true; }
  return false;
}

// Encrypted passthrough (MODE_MT_MT only): channel pairs whose two slots
// hold the same channel (name and key) cross as the original encrypted
// packets instead of tagged text; PT_ALL also passes encrypted direct
// messages. See docs/meshtastic-to-meshtastic.md.
enum Passthrough : uint8_t { PT_OFF = 0, PT_CHANNELS = 1, PT_ALL = 2 };
static inline const char *passthroughName(uint8_t p) {
  return p == PT_ALL ? "all" : p == PT_CHANNELS ? "channels" : "off";
}
static inline bool parsePassthrough(const char *s, Passthrough &p) {
  if (strcmp(s, "off") == 0) { p = PT_OFF; return true; }
  if (strcmp(s, "channels") == 0) { p = PT_CHANNELS; return true; }
  if (strcmp(s, "all") == 0 || strcmp(s, "on") == 0) { p = PT_ALL; return true; }
  return false;
}

// ---------------------------------------------------------------------------
// Relay settings: numbers and tags a person can change at runtime with the
// "set" command (USB console or the phone app's Relay settings card).
// Each has a range the bridge refuses to leave, a recommended value, and a
// short warning shown when a value is allowed but risky. config.h gives the
// values a freshly flashed bridge starts with.
//
// Not here on purpose: the phone passkey, pairing window, firmware-update
// timers, the console and Bluetooth control switches and the pair button.
// Changing those over Bluetooth could weaken the bridge's protections or
// lock you out of it, so they stay in config.h (see docs/esp32-ble.md).
// ---------------------------------------------------------------------------
enum TunableId : uint8_t {
  TUN_SENDER_LIMIT,   // messages a minute relayed per sender (0 = no limit)
  TUN_PT_LIMIT,       // passthrough packets a minute in each direction
  TUN_DEDUPE_MIN,     // same sender + text relayed once per this many minutes (0 = off)
  TUN_GAP_MT,         // seconds between transmissions on a Meshtastic radio
  TUN_GAP_MC,         // seconds between transmissions on the MeshCore radio
  TUN_BYTES_MT,       // longest relayed text into Meshtastic, bytes
  TUN_BYTES_MC,       // longest relayed text into MeshCore, bytes
  TUN_NAME_BYTES,     // sender names are cut to this many bytes
  TUN_HOP_LIMIT,      // hop limit of what the bridge sends into Meshtastic
  TUN_STUCK_REBOOT,   // minutes a chosen radio may stay unreachable before a restart (0 = never)
  TUN_COUNT
};

struct TunableInfo {
  const char *key;    // word used by "set" and in "setting" lines
  uint16_t lo, hi;    // allowed range (lo > 0 with zeroOff: 0 is also allowed)
  uint16_t rec;       // recommended value (what "set <key> default" restores)
  bool zeroOff;       // 0 means "off"
  uint16_t warnLo, warnHi;  // allowed but risky below warnLo / above warnHi
  const char *warnLow, *warnHigh;  // why (nullptr = no warning on that side)
};

// Upper bounds the code relies on (buffer sizes): keep hi at or below them.
static const uint16_t TUN_MAX_BYTES_MT = 228;  // Meshtastic payload limit with margin
static const uint16_t TUN_MAX_BYTES_MC = 160;  // MeshCore cuts channel text at 160 bytes
static const uint16_t TUN_MAX_NAME_BYTES = 40;

static const TunableInfo TUNABLES[TUN_COUNT] = {
  {"sender_limit", 1, 60, 6, true, 1, 20,
   "0 = no per-sender limit: one person (or a stuck node) can fill the queue and the other mesh's airtime",
   "one sender can take most of the airtime on the other mesh"},
  {"pt_limit", 1, 120, 20, false, 5, 40, "most passthrough traffic will be dropped",
   "positions and telemetry cross too: a busy mesh can crowd the other one"},
  {"dedupe_min", 1, 1440, 10, true, 1, 1440,
   "0 = repeats and re-deliveries are relayed again every time", nullptr},
  {"gap_mt", 1, 60, 2, false, 2, 30, "less than 2 s between transmissions can congest a Meshtastic mesh",
   "a long gap makes bursts wait; the queue (8 messages) may fill and drop"},
  {"gap_mc", 1, 60, 3, false, 3, 30, "less than 3 s between transmissions can congest a MeshCore mesh",
   "a long gap makes bursts wait; the queue (8 messages) may fill and drop"},
  {"bytes_mt", 40, TUN_MAX_BYTES_MT, 200, false, 80, 200, "short messages are cut a lot",
   "close to Meshtastic's limit: some apps and radios may drop the message"},
  {"bytes_mc", 40, TUN_MAX_BYTES_MC, 130, false, 80, 130, "short messages are cut a lot",
   "MeshCore cuts channel text at 160 bytes including the bridge radio's name: the end may be lost"},
  {"name_bytes", 4, TUN_MAX_NAME_BYTES, 20, false, 8, 24, "names this short are hard to tell apart",
   "long names leave less room for the message"},
  {"hop_limit", 1, 7, 3, false, 2, 3, "relayed messages may not reach far into the mesh",
   "every extra hop is repeated by more nodes: more airtime on the whole mesh"},
  {"stuck_reboot", 10, 1440, 60, true, 10, 1440,
   "0 = the bridge never restarts itself when a radio stays unreachable", nullptr},
};

static inline bool tunableAllowed(TunableId id, uint32_t v) {
  const TunableInfo &t = TUNABLES[id];
  return (v == 0 && t.zeroOff) || (v >= t.lo && v <= t.hi);
}

// Why value v of a setting is risky, or nullptr if it is not.
static inline const char *tunableWarning(TunableId id, uint32_t v) {
  const TunableInfo &t = TUNABLES[id];
  if (v < t.warnLo || (v == 0 && t.zeroOff)) return t.warnLow;
  if (v > t.warnHi) return t.warnHigh;
  return nullptr;
}

static inline bool parseTunableKey(const char *s, TunableId &id) {
  for (uint8_t i = 0; i < TUN_COUNT; i++)
    if (strcmp(s, TUNABLES[i].key) == 0) { id = (TunableId)i; return true; }
  return false;
}

// Tags put in front of relayed text, and recognised in heard text so that
// nothing is relayed twice (loop protection). In both modes.
enum TagId : uint8_t { TAG_MC, TAG_MT, TAG_MTA, TAG_MTB, TAG_COUNT };
static const size_t TAG_MAX_BYTES = 8;
static const char *const TAG_KEYS[TAG_COUNT] = {"tag_from_mc", "tag_from_mt", "tag_from_mta", "tag_from_mtb"};
static const char *const TAG_DEFAULTS[TAG_COUNT] = {"[MC]", "[MT]", "[MTA]", "[MTB]"};
static const char TAG_WARNING[] =
    "other bridges only recognise their own tags: give every bridge on these meshes the same tags, "
    "or their relays can be copied back and forth";

// 2-8 printable ASCII characters, no spaces (the tag must survive every
// radio's text handling unchanged, and be long enough not to appear in
// ordinary messages).
static inline bool tagValid(const char *s) {
  size_t n = strlen(s);
  if (n < 2 || n > TAG_MAX_BYTES) return false;
  for (size_t i = 0; i < n; i++)
    if (s[i] < 0x21 || s[i] > 0x7E) return false;
  return true;
}

static inline void strlcpyTag(char out[TAG_MAX_BYTES + 1], const char *s) {
  size_t n = strlen(s);
  if (n > TAG_MAX_BYTES) n = TAG_MAX_BYTES;
  memcpy(out, s, n);
  out[n] = 0;
}

static inline bool parseTagKey(const char *s, TagId &id) {
  for (uint8_t i = 0; i < TAG_COUNT; i++)
    if (strcmp(s, TAG_KEYS[i]) == 0) { id = (TagId)i; return true; }
  return false;
}

// The two radio slots. The names stay "mt" and "mc" in the text protocol in
// both modes; in MODE_MT_MT the "mc" slot holds the second Meshtastic radio
// (radio B), and "a" / "b" are accepted for the slots on input.
enum RadioId : uint8_t { RADIO_MT = 0, RADIO_MC = 1 };
static inline const char *radioTag(RadioId r) { return r == RADIO_MT ? "mt" : "mc"; }
static inline const char *radioName(RadioId r, uint8_t mode = MODE_MC_MT) {
  if (mode == MODE_MT_MT) return r == RADIO_MT ? "Meshtastic A" : "Meshtastic B";
  return r == RADIO_MT ? "Meshtastic" : "MeshCore";
}

static const uint32_t NO_PIN = 0xFFFFFFFF;

struct RadioSettings {
  char addr[18];    // "aa:bb:cc:dd:ee:ff" (lower case) or "" = not chosen
  uint32_t pin;     // 0..999999, or NO_PIN: none stored
};

// Layout version 1 (firmware 0.2.0 and earlier): read once after an update
// and turned into the current layout, so nothing has to be set up again.
struct SettingsV1 {
  uint16_t version;
  RadioSettings radio[2];
  PairTable pairs;
  uint32_t controlPasskey;
  uint32_t compiledHash;
};

// Layout version 2 (firmware before the relay settings): converted the same way.
struct SettingsV2 {
  uint16_t version;          // layout version of this struct in flash
  RadioSettings radio[2];    // indexed by RadioId
  PairTable pairs;           // in MODE_MT_MT: .mt = radio A's slot, .mc = radio B's slot (0-7)
  uint32_t controlPasskey;   // passkey the phone types to pair with the bridge (NO_PIN until chosen)
  uint32_t compiledHash;     // hash of the config.h defaults these were based on
  uint8_t mode;              // BridgeMode
  uint8_t passthrough;       // Passthrough (was reserved: older firmware saved 0 = off)
  uint8_t reserved[2];       // zero
};

static const uint8_t TUN_SLOTS = 16;  // room for settings added later without a new layout

struct Settings {
  uint16_t version;          // layout version of this struct in flash
  RadioSettings radio[2];    // indexed by RadioId
  PairTable pairs;           // in MODE_MT_MT: .mt = radio A's slot, .mc = radio B's slot (0-7)
  uint32_t controlPasskey;   // passkey the phone types to pair with the bridge (NO_PIN until chosen)
  uint32_t compiledHash;     // hash of the config.h defaults these were based on
  uint8_t mode;              // BridgeMode
  uint8_t passthrough;       // Passthrough
  uint8_t tunCount;          // how many of tun[] the firmware that saved them knew (TUN_COUNT)
  uint8_t pinTyped;          // bit per RadioId: see pinTyped() (was reserved: older firmware saved 0)
  uint16_t tun[TUN_SLOTS];   // relay settings, indexed by TunableId
  char tags[TAG_COUNT][TAG_MAX_BYTES + 1];  // indexed by TagId
  // The bridge's own screen (screen_logic.h); 0 in each = the default, which is
  // also what firmware without a screen saved here. Out-of-range = default.
  uint8_t screenOff;         // index into SCREEN_OFF
  uint8_t screenBright;      // index into SCREEN_BRIGHT
  uint8_t screenFlip;        // 1 = upside down
  uint8_t reserved2;         // zero
};
static const uint16_t SETTINGS_VERSION = 3;

// True if this radio was paired with a PIN typed when it asked for one. That
// PIN is not kept: a radio that shows its PIN on screen makes a new one for
// every pairing, so a kept one would be wrong next time. Only the fact that it
// has a PIN is, so that a device pairing without one is still refused.
static inline bool pinTyped(const Settings &s, RadioId r) { return (s.pinTyped >> r) & 1; }
static inline void setPinTyped(Settings &s, RadioId r, bool on) {
  s.pinTyped = (uint8_t)(on ? s.pinTyped | (1u << r) : s.pinTyped & ~(1u << r));
}
// True if the link to this radio must be authenticated with a PIN.
static inline bool pinRequired(const Settings &s, RadioId r) { return s.radio[r].pin != NO_PIN || pinTyped(s, r); }


// ---------------------------------------------------------------------------
// Input checks (all text from the console or the phone goes through these)
// ---------------------------------------------------------------------------

// "AA:BB:CC:DD:EE:FF" (either case) -> "aa:bb:cc:dd:ee:ff". Empty string is
// accepted as "no radio". False on anything else.
static inline bool parseAddress(const char *s, char out[18]) {
  if (s[0] == 0) { out[0] = 0; return true; }
  if (strlen(s) != 17) return false;
  for (int i = 0; i < 17; i++) {
    char c = s[i];
    if (i % 3 == 2) { if (c != ':') return false; continue; }
    if (!isxdigit((unsigned char)c)) return false;
    out[i] = (char)tolower((unsigned char)c);
  }
  for (int i = 2; i < 17; i += 3) out[i] = ':';
  out[17] = 0;
  return strcmp(out, "00:00:00:00:00:00") != 0;
}

// Exactly six digits (Bluetooth passkeys are 000000..999999).
static inline bool parsePin(const char *s, uint32_t &pin) {
  if (strlen(s) != 6) return false;
  uint32_t v = 0;
  for (int i = 0; i < 6; i++) {
    if (!isdigit((unsigned char)s[i])) return false;
    v = v * 10 + (uint32_t)(s[i] - '0');
  }
  pin = v;
  return true;
}

// Passkeys that are easy to guess: one digit repeated (000000, 111111...)
// and straight runs (123456, 654321, 012345...).
static inline bool weakPasskey(uint32_t p) {
  if (p > 999999) return true;
  uint8_t d[6];
  for (int i = 5; i >= 0; i--) { d[i] = (uint8_t)(p % 10); p /= 10; }
  bool same = true, up = true, down = true;
  for (int i = 1; i < 6; i++) {
    same = same && d[i] == d[0];
    up = up && d[i] == d[i - 1] + 1;
    down = down && d[i] + 1 == d[i - 1];
  }
  return same || up || down;
}

// A random six-digit passkey (100000..999999, never a weak one) from a
// source of random 32-bit values.
template <typename Rng>
static inline uint32_t randomPasskey(Rng rnd) {
  for (;;) {
    uint32_t p = 100000 + rnd() % 900000;
    if (!weakPasskey(p)) return p;
  }
}

// Passkey-entry pairing gives away the passkey one bit per round to a
// phone that tries a wrong one (Bluetooth Core spec, Vol 3 Part H, 2.3.5.3),
// so a passkey that never changes can be worked out in about 20 failed
// pairings. The bridge therefore allows only this many failed phone
// pairings (counted across restarts) before it changes a random passkey,
// or, with a passkey fixed in config.h, stops pairing new phones until
// someone with the USB console or the pair button opens pairing again.
static const uint8_t PAIRING_MAX_FAILURES = 3;

// "a" and "b" name the slots in Meshtastic-to-Meshtastic mode (A = "mt", B = "mc").
static inline bool parseRadio(const char *s, RadioId &r) {
  if (strcmp(s, "mt") == 0 || strcmp(s, "a") == 0) { r = RADIO_MT; return true; }
  if (strcmp(s, "mc") == 0 || strcmp(s, "b") == 0) { r = RADIO_MC; return true; }
  return false;
}

// a2b / b2a are the Meshtastic-to-Meshtastic names: A sits in the "mt"
// slot and B in the "mc" slot, so A -> B is stored as mt2mc.
static inline bool parseDirection(const char *s, Direction &d) {
  if (strcmp(s, "both") == 0) { d = DIR_BOTH; return true; }
  if (strcmp(s, "mc2mt") == 0 || strcmp(s, "b2a") == 0) { d = DIR_MC_TO_MT; return true; }
  if (strcmp(s, "mt2mc") == 0 || strcmp(s, "a2b") == 0) { d = DIR_MT_TO_MC; return true; }
  return false;
}

// Highest channel slot of the radio in the "mc" slot: MeshCore has 40,
// a second Meshtastic radio 8.
static inline uint8_t slotMaxMc(uint8_t mode) { return mode == MODE_MT_MT ? MT_MAX_SLOT : MC_MAX_SLOT; }

// Small non-negative integer with an upper bound (channel slots, seconds).
static inline bool parseSmall(const char *s, uint32_t maxValue, uint32_t &v) {
  if (!*s || strlen(s) > 5) return false;
  uint32_t x = 0;
  for (const char *p = s; *p; p++) {
    if (!isdigit((unsigned char)*p)) return false;
    x = x * 10 + (uint32_t)(*p - '0');
  }
  if (x > maxValue) return false;
  v = x;
  return true;
}

// Splits a command line into words, in place. Returns the word count (at
// most maxWords; the rest of the line stays joined in the last word).
static inline bool isSpace(char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n'; }
static inline int tokenize(char *line, char *argv[], int maxWords) {
  int n = 0;
  char *p = line;
  while (*p && n < maxWords) {
    while (isSpace(*p)) p++;
    if (!*p) break;
    argv[n++] = p;
    if (n == maxWords) break;
    while (*p && !isSpace(*p)) p++;
    if (*p) *p++ = 0;
  }
  if (n) {  // strip trailing whitespace from the last word
    char *e = argv[n - 1] + strlen(argv[n - 1]);
    while (e > argv[n - 1] && isSpace(e[-1])) *--e = 0;
  }
  return n;
}

// ---------------------------------------------------------------------------
// Loading and checking
// ---------------------------------------------------------------------------

static inline bool settingsTagsValid(const Settings &s) {
  for (const auto &t : s.tags)
    if (memchr(t, 0, sizeof(t)) == nullptr || !tagValid(t)) return false;  // must be terminated
  // The two tags of a mode must differ: they say which mesh a relay came from.
  return strcmp(s.tags[TAG_MC], s.tags[TAG_MT]) != 0 && strcmp(s.tags[TAG_MTA], s.tags[TAG_MTB]) != 0;
}

static inline bool settingsValid(const Settings &s) {
  if (s.version != SETTINGS_VERSION || !s.pairs.valid() || s.mode > MODE_MT_MT || s.passthrough > PT_ALL) return false;
  for (uint8_t i = 0; i < s.pairs.n; i++)
    if (s.pairs.p[i].mc > slotMaxMc(s.mode)) return false;
  for (const auto &r : s.radio) {
    if (memchr(r.addr, 0, sizeof(r.addr)) == nullptr) return false;  // must be terminated
    char tmp[18];
    if (!parseAddress(r.addr, tmp)) return false;
    if (r.pin != NO_PIN && r.pin > 999999) return false;
  }
  // Settings saved by newer firmware may hold more relay settings than this
  // one knows (ignored); older firmware fewer (settingsAddNewTunables).
  if (s.tunCount == 0 || s.tunCount > TUN_SLOTS) return false;
  for (uint8_t i = 0; i < s.tunCount && i < TUN_COUNT; i++)
    if (!tunableAllowed((TunableId)i, s.tun[i])) return false;
  return settingsTagsValid(s) && s.controlPasskey <= 999999;
}

// Relay settings this firmware has but the one that saved `s` did not: take
// them from `defaults` (config.h).
static inline void settingsAddNewTunables(Settings &s, const Settings &defaults) {
  for (uint8_t i = s.tunCount; i < TUN_COUNT; i++) s.tun[i] = defaults.tun[i];
  if (s.tunCount < TUN_COUNT) s.tunCount = TUN_COUNT;
}

// Hash of the compile-time defaults (radios, PINs, pairs, passkey, relay
// settings), used to notice that config.h changed since the saved settings
// were made.
static inline uint32_t settingsHash(const Settings &s) {
  uint32_t h = FNV_START;
  for (const auto &r : s.radio) {
    h = fnvAdd(h, r.addr, strlen(r.addr));
    h = fnvAdd(h, (const char *)&r.pin, sizeof(r.pin));
  }
  h = fnvAdd(h, (const char *)&s.pairs.n, 1);
  for (uint8_t i = 0; i < s.pairs.n; i++) h = fnvAdd(h, (const char *)&s.pairs.p[i], sizeof(ChannelPair));
  h = fnvAdd(h, (const char *)&s.controlPasskey, sizeof(s.controlPasskey));
  // Only a non-default mode changes the hash, so settings saved by older
  // firmware (which had no mode) still match an unchanged config.h.
  if (s.mode != MODE_MC_MT) h = fnvAdd(h, (const char *)&s.mode, 1);
  if (s.passthrough != PT_OFF) h = fnvAdd(h, (const char *)&s.passthrough, 1);  // same idea
  // Same for relay settings and tags: only values that differ from the
  // recommended ones count.
  for (uint8_t i = 0; i < TUN_COUNT; i++) {
    if (s.tun[i] == TUNABLES[i].rec) continue;
    h = fnvAdd(h, (const char *)&i, 1);
    h = fnvAdd(h, (const char *)&s.tun[i], sizeof(s.tun[i]));
  }
  for (uint8_t i = 0; i < TAG_COUNT; i++) {
    if (strcmp(s.tags[i], TAG_DEFAULTS[i]) == 0) continue;
    uint8_t id = (uint8_t)(0x80 | i);
    h = fnvAdd(h, (const char *)&id, 1);
    h = fnvAdd(h, s.tags[i], strlen(s.tags[i]));
  }
  return h;
}

// The relay settings and tags of `defaults` into `s`.
static inline void settingsCopyRelay(Settings &s, const Settings &defaults) {
  memcpy(s.tun, defaults.tun, sizeof(s.tun));
  memcpy(s.tags, defaults.tags, sizeof(s.tags));
  s.tunCount = TUN_COUNT;
}

// Settings saved by firmware with layout version 1 -> current layout, with
// the relay settings from `defaults` (config.h). False if they are not valid
// version-1 settings.
static inline bool settingsFromV1(const SettingsV1 &old, const Settings &defaults, Settings &s) {
  if (old.version != 1) return false;
  memset(&s, 0, sizeof(s));
  s.version = SETTINGS_VERSION;
  memcpy(s.radio, old.radio, sizeof(s.radio));
  s.pairs = old.pairs;
  s.controlPasskey = old.controlPasskey;
  s.compiledHash = old.compiledHash;
  s.mode = MODE_MC_MT;
  settingsCopyRelay(s, defaults);
  return settingsValid(s);
}

// Same for layout version 2 (firmware before the relay settings).
static inline bool settingsFromV2(const SettingsV2 &old, const Settings &defaults, Settings &s) {
  if (old.version != 2) return false;
  memset(&s, 0, sizeof(s));
  s.version = SETTINGS_VERSION;
  memcpy(s.radio, old.radio, sizeof(s.radio));
  s.pairs = old.pairs;
  s.controlPasskey = old.controlPasskey;
  s.compiledHash = old.compiledHash;
  s.mode = old.mode;
  s.passthrough = old.passthrough;
  settingsCopyRelay(s, defaults);
  return settingsValid(s);
}

// Builds settings from compile-time values. Returns false (with a reason)
// if config.h contains an invalid address, PIN, pair, relay setting or tag,
// so a typo is reported on the console instead of silently ignored (the
// recommended value is used instead). tun (TUN_COUNT values) and tags
// (TAG_COUNT strings) may be nullptr: recommended values.
static inline bool settingsFromDefaults(Settings &s, const char *mtAddr, long mtPin, const char *mcAddr,
                                        long mcPin, const ChannelPair *pairs, size_t nPairs,
                                        long passkey, const char **why, int mode = MODE_MC_MT,
                                        int passthrough = PT_OFF, const long *tun = nullptr,
                                        const char *const *tags = nullptr) {
  memset(&s, 0, sizeof(s));
  s.version = SETTINGS_VERSION;
  *why = nullptr;
  if (mode == MODE_MT_MT) s.mode = MODE_MT_MT;
  else if (mode != MODE_MC_MT) *why = "BRIDGE_MODE in config.h must be MODE_MC_MT or MODE_MT_MT";
  if (passthrough == PT_CHANNELS || passthrough == PT_ALL) s.passthrough = (uint8_t)passthrough;
  else if (passthrough != PT_OFF) *why = "PASSTHROUGH in config.h must be PT_OFF, PT_CHANNELS or PT_ALL";
  const char *addrs[2] = {mtAddr, mcAddr};
  long pins[2] = {mtPin, mcPin};
  for (int i = 0; i < 2; i++) {
    if (!parseAddress(addrs[i], s.radio[i].addr)) { s.radio[i].addr[0] = 0; *why = "bad radio address in config.h"; }
    if (pins[i] < 0) s.radio[i].pin = NO_PIN;
    else if (pins[i] <= 999999) s.radio[i].pin = (uint32_t)pins[i];
    else { s.radio[i].pin = NO_PIN; *why = "radio PIN in config.h must be 6 digits"; }
  }
  for (size_t i = 0; i < nPairs; i++)
    if (pairs[i].mc > slotMaxMc(s.mode) || !s.pairs.add(pairs[i])) *why = "bad or too many channel pairs in config.h";
  // Negative = "pick a random passkey on first boot" (kept as NO_PIN here).
  if (passkey < 0) s.controlPasskey = NO_PIN;
  else if (passkey <= 999999 && !weakPasskey((uint32_t)passkey)) s.controlPasskey = (uint32_t)passkey;
  else { s.controlPasskey = NO_PIN; *why = "CONTROL_PASSKEY in config.h must be 6 digits that are not easy to guess, or -1"; }
  s.tunCount = TUN_COUNT;
  for (uint8_t i = 0; i < TUN_COUNT; i++) {
    s.tun[i] = TUNABLES[i].rec;
    if (!tun) continue;
    if (tun[i] >= 0 && tunableAllowed((TunableId)i, (uint32_t)tun[i])) s.tun[i] = (uint16_t)tun[i];
    else *why = "a relay setting in config.h is out of range (see the ranges in settings.h)";
  }
  for (uint8_t i = 0; i < TAG_COUNT; i++) {
    strlcpyTag(s.tags[i], TAG_DEFAULTS[i]);
    if (tags && tagValid(tags[i])) strlcpyTag(s.tags[i], tags[i]);
    else if (tags) *why = "a tag in config.h must be 2-8 printable characters without spaces";
  }
  if (strcmp(s.tags[TAG_MC], s.tags[TAG_MT]) == 0 || strcmp(s.tags[TAG_MTA], s.tags[TAG_MTB]) == 0) {
    for (uint8_t i = 0; i < TAG_COUNT; i++) strlcpyTag(s.tags[i], TAG_DEFAULTS[i]);
    *why = "the two tags of a mode in config.h must be different";
  }
  s.compiledHash = settingsHash(s);
  return *why == nullptr;
}
