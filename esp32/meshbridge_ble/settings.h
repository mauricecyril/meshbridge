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

struct Settings {
  uint16_t version;          // layout version of this struct in flash
  RadioSettings radio[2];    // indexed by RadioId
  PairTable pairs;           // in MODE_MT_MT: .mt = radio A's slot, .mc = radio B's slot (0-7)
  uint32_t controlPasskey;   // passkey the phone types to pair with the bridge (NO_PIN until chosen)
  uint32_t compiledHash;     // hash of the config.h defaults these were based on
  uint8_t mode;              // BridgeMode
  uint8_t passthrough;       // Passthrough (was reserved: older firmware saved 0 = off)
  uint8_t reserved[2];       // zero
};
static const uint16_t SETTINGS_VERSION = 2;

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
  return s.controlPasskey <= 999999;
}

// Hash of the compile-time defaults (radios, PINs, pairs, passkey), used to
// notice that config.h changed since the saved settings were made.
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
  return h;
}

// Settings saved by firmware with layout version 1 -> current layout.
// False if they are not valid version-1 settings.
static inline bool settingsFromV1(const SettingsV1 &old, Settings &s) {
  if (old.version != 1) return false;
  memset(&s, 0, sizeof(s));
  s.version = SETTINGS_VERSION;
  memcpy(s.radio, old.radio, sizeof(s.radio));
  s.pairs = old.pairs;
  s.controlPasskey = old.controlPasskey;
  s.compiledHash = old.compiledHash;
  s.mode = MODE_MC_MT;
  return settingsValid(s);
}

// Builds settings from compile-time values. Returns false (with a reason)
// if config.h contains an invalid address, PIN or pair, so a typo is
// reported on the console instead of silently ignored.
static inline bool settingsFromDefaults(Settings &s, const char *mtAddr, long mtPin, const char *mcAddr,
                                        long mcPin, const ChannelPair *pairs, size_t nPairs,
                                        long passkey, const char **why, int mode = MODE_MC_MT,
                                        int passthrough = PT_OFF) {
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
  s.compiledHash = settingsHash(s);
  return *why == nullptr;
}
