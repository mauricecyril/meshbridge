// Host-side tests for the BLE bridge's plain C++ parts (bridge_logic.h and
// settings.h, chacha_rng.h, ota_logic.h). CI runs them with address and undefined-behaviour sanitizers:
//   g++ -std=c++17 -Wall -Wextra -fsanitize=address,undefined -I esp32/meshbridge_ble
//       esp32/tests/test_ble_bridge_logic.cpp -o /tmp/bletest && /tmp/bletest
#include "bridge_logic.h"
#include "settings.h"
#include "chacha_rng.h"
#include "ota_logic.h"
#include <cstdio>
#include <cstdlib>

static int failures = 0;
#define CHECK(cond)                                                  \
  do {                                                               \
    if (!(cond)) {                                                   \
      std::printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);    \
      failures++;                                                    \
    }                                                                \
  } while (0)

static size_t san(const char *in, char *out, size_t cap) {
  return sanitizeText((const uint8_t *)in, strlen(in), out, cap);
}

static void testSanitize() {
  char out[64];
  san("  hello\r\nworld\t ", out, sizeof(out));
  CHECK(strcmp(out, "hello  world") == 0);
  san("a\xE2\x80\xAE" "b\xE2\x81\xA6" "c\xEF\xBB\xBF" "d\xE2\x80\x8B" "e", out, sizeof(out));  // bidi, BOM, ZWSP
  CHECK(strcmp(out, "abcde") == 0);
  // Cut at capacity on a character boundary: "é" is 2 bytes.
  san("ab\xC3\xA9", out, 4);  // room for 3 bytes: "ab" + half of é -> "ab"
  CHECK(strcmp(out, "ab") == 0);
  // Truncated input character is dropped.
  const uint8_t trunc[] = {'x', 0xE2, 0x82};
  sanitizeText(trunc, sizeof(trunc), out, sizeof(out));
  CHECK(strcmp(out, "x") == 0);
  // Bytes left around a removed character must not join into a new one
  // (found by fuzzing): E2 80 [E2 80 AE] AE used to become E2 80 AE = U+202E.
  san("a\xE2\x80\xE2\x80\xAE\xAE" "b", out, sizeof(out));
  CHECK(strchr(out, '\xE2') == nullptr);
  CHECK(strcmp(out, "a?" "?" "?b") == 0);
  // Overlong encodings, surrogates and stray continuation bytes become '?'.
  san("<\xC0\xBC>\xED\xA0\x80|\x80", out, sizeof(out));
  CHECK(strcmp(out, "<?" "?>?" "??|?") == 0);
  // C1 controls (8-bit CSI), line/paragraph separators -> space; word
  // joiner, bidi isolates, Arabic letter mark, soft hyphen -> removed.
  san("a\xC2\x9B" "b\xE2\x80\xA8" "c\xE2\x81\xA0" "d\xD8\x9C" "e\xC2\xAD" "f", out, sizeof(out));
  CHECK(strcmp(out, "a b cdef") == 0);
  // 4-byte characters are kept whole or not at all.
  san("ok\xF0\x9F\x98\x80", out, 5);
  CHECK(strcmp(out, "ok") == 0);
  san("ok\xF0\x9F\x98\x80", out, 7);
  CHECK(strcmp(out, "ok\xF0\x9F\x98\x80") == 0);
  // Embedded NUL ends the text.
  const uint8_t nul[] = {'o', 'k', 0, 'x'};
  sanitizeText(nul, sizeof(nul), out, sizeof(out));
  CHECK(strcmp(out, "ok") == 0);
  CHECK(sanitizeText((const uint8_t *)"abc", 3, out, 0) == 0);  // zero capacity is safe

  char name[] = "Bob's node 1";
  tokenSafe(name);
  CHECK(strcmp(name, "Bob_s_node_1") == 0);
}

static void testUtf8Cut() {
  const char *s = "h\xC3\xA9llo";       // hello with é
  CHECK(utf8Cut(s, strlen(s), 2) == 1);  // would split é
  CHECK(utf8Cut(s, strlen(s), 3) == 3);
  CHECK(utf8Cut(s, strlen(s), 100) == strlen(s));
  // Text already cut at a byte count (snprintf, a full buffer) loses the
  // partial character at its end even when it is under the limit (fuzzing).
  CHECK(utf8Cut("ab\xE2\x82", 4, 100) == 2);
  CHECK(utf8Cut("ab\xF0\x9F\x98", 5, 5) == 2);
  CHECK(utf8DropPartial("ab\xC3\xA9", 4) == 4);
  // formatRelay into a buffer smaller than the text never ends mid-character.
  char small[8];
  size_t r = formatRelay(small, sizeof(small), "[MC]", "\xC3\xA9\xC3\xA9", "x", 200);
  CHECK(r == 7 && strcmp(small, "[MC] \xC3\xA9") == 0);
}

static void testPairs() {
  PairTable t = {};
  CHECK(t.add({0, 0, DIR_BOTH}));
  CHECK(t.add({1, 2, DIR_MC_TO_MT}));
  CHECK(t.add({3, 4, DIR_MT_TO_MC}));
  CHECK(t.mtFor(0) == 0 && t.mcFor(0) == 0);
  CHECK(t.mtFor(1) == 2 && t.mcFor(2) == -1);   // one way only
  CHECK(t.mtFor(3) == -1 && t.mcFor(4) == 3);
  CHECK(t.mtFor(9) == -1);                       // unlisted channels stay local
  CHECK(!t.add({40, 0, DIR_BOTH}));              // out of range
  CHECK(!t.add({0, 8, DIR_BOTH}));
  CHECK(!t.add({0, 0, (Direction)7}));
  CHECK(t.add({1, 2, DIR_BOTH}) && t.n == 3 && t.mcFor(2) == 1);  // replace keeps the count
  CHECK(t.remove(1, 2) && t.n == 2 && !t.remove(1, 2));
  for (uint8_t i = 0; i < MAX_PAIRS; i++) t.add({(uint8_t)(10 + i), (uint8_t)(i % 8), DIR_BOTH});
  CHECK(t.n == MAX_PAIRS && !t.add({39, 7, DIR_BOTH}));
  CHECK(t.valid());
  t.n = MAX_PAIRS + 1;
  CHECK(!t.valid());
}

static void testDedupeAndOutbox() {
  Deduper d;
  d.clear();
  uint32_t h = fnvAdd(FNV_START, "mc|Alice|Hi", 11);
  CHECK(fnvAdd(FNV_START, "MC|alice|hi", 11) == h);  // case-insensitive
  CHECK(!d.seen(h, 1000, 600000));
  CHECK(d.seen(h, 2000, 600000));
  CHECK(!d.seen(h, 1000 + 600001, 600000));          // window over
  // millis() wrap-around still works.
  Deduper w;
  w.clear();
  CHECK(!w.seen(42, 0xFFFFFF00u, 1000));
  CHECK(w.seen(42, 0x00000010u, 1000));

  Outbox o;
  o.clear();
  for (int i = 0; i < Outbox::SLOTS; i++) CHECK(o.push("x", (uint8_t)i));
  CHECK(!o.push("overflow", 0));
  CHECK(o.frontChannel() == 0);
  o.pop();
  CHECK(o.push("y", 9));
  for (int i = 0; i < Outbox::SLOTS - 1; i++) o.pop();
  CHECK(strcmp(o.front(), "y") == 0 && o.frontChannel() == 9);
  o.pop();
  CHECK(o.front() == nullptr);
  o.pop();  // popping empty is harmless
  char longText[600];
  memset(longText, 'a', sizeof(longText) - 1);
  longText[sizeof(longText) - 1] = 0;
  CHECK(o.push(longText, 1) && strlen(o.front()) == Outbox::SLOT_BYTES - 1);
}

static void testFormat() {
  char out[64];
  formatRelay(out, sizeof(out), "[MC]", "Alice", "hello", 200);
  CHECK(strcmp(out, "[MC] Alice: hello") == 0);
  formatRelay(out, sizeof(out), "[MT]", "Bob", "abcdefghij", 14);
  CHECK(strcmp(out, "[MT] Bob: abcd") == 0);
  formatRelay(out, 8, "[MT]", "Bob", "abcdefghij", 200);  // capacity wins
  CHECK(strlen(out) == 7);
  CHECK(hasRelayTag("[MC] Alice: hi", "[MC]", "[MT]"));
  CHECK(!hasRelayTag("plain", "[MC]", "[MT]"));
}

static void testMeshtastic() {
  uint8_t buf[300];
  size_t n = mtEncodeText(buf, sizeof(buf), "hi all", 6, 2, 0x1234, 3);
  CHECK(n > 0);
  // Our encoder writes ToRadio{packet}; re-wrap the packet as FromRadio{packet}
  // (field 2) and decode it as if it had been heard.
  const uint8_t *p = buf, *end = buf + n;
  PbField f;
  CHECK(pbNext(p, end, f) && f.num == 1 && f.type == 2);
  uint8_t from[320];
  PbWriter w(from, sizeof(from));
  uint8_t pkt[300];
  PbWriter pw(pkt, sizeof(pkt));
  pw.fixed32(1, 0xABCD);  // from
  for (size_t i = 0; i < f.len; i++) pw.byte(f.data[i]);
  w.bytes(2, pkt, pw.len);
  MtEvent ev;
  CHECK(mtDecodeFromRadio(from, w.len, ev));
  CHECK(ev.kind == MT_TEXT && ev.from == 0xABCD && ev.to == MT_BROADCAST && ev.channel == 2);
  CHECK(ev.textLen == 6 && memcmp(ev.text, "hi all", 6) == 0);

  // config_complete_id, my_info, node_info, rebooted
  uint8_t m[64];
  PbWriter c(m, sizeof(m));
  c.uvarint(7, 77);
  CHECK(mtDecodeFromRadio(m, c.len, ev) && ev.kind == MT_CONFIG_COMPLETE && ev.configId == 77);
  uint8_t inner[16];
  PbWriter iw(inner, sizeof(inner));
  iw.uvarint(1, 0x55);
  PbWriter c2(m, sizeof(m));
  c2.bytes(3, inner, iw.len);
  CHECK(mtDecodeFromRadio(m, c2.len, ev) && ev.kind == MT_MY_INFO && ev.num == 0x55);
  uint8_t user[16], node[32];
  PbWriter uw(user, sizeof(user));
  uw.bytes(3, (const uint8_t *)"AB12", 4);
  PbWriter nw(node, sizeof(node));
  nw.uvarint(1, 0x99);
  nw.bytes(2, user, uw.len);
  PbWriter c3(m, sizeof(m));
  c3.bytes(4, node, nw.len);
  CHECK(mtDecodeFromRadio(m, c3.len, ev) && ev.kind == MT_NODE_INFO && ev.num == 0x99 && ev.shortNameLen == 4);
  PbWriter c4(m, sizeof(m));
  c4.uvarint(8, 1);
  CHECK(mtDecodeFromRadio(m, c4.len, ev) && ev.kind == MT_REBOOTED);

  // A packet without decoded text (e.g. encrypted for a channel we lack) is not text.
  uint8_t enc[32];
  PbWriter ew(enc, sizeof(enc));
  ew.fixed32(1, 1);
  ew.fixed32(2, MT_BROADCAST);
  PbWriter c5(m, sizeof(m));
  c5.bytes(2, enc, ew.len);
  CHECK(mtDecodeFromRadio(m, c5.len, ev) && ev.kind == MT_OTHER);

  // Malformed input is rejected, never read out of bounds.
  const uint8_t bad[] = {0x12, 0x7F, 0x00};
  CHECK(!mtDecodeFromRadio(bad, sizeof(bad), ev));
  CHECK(!mtDecodeFromRadio(bad, 0, ev));

  // Long text is capped to the Meshtastic payload limit.
  char big[400];
  memset(big, 'z', sizeof(big));
  CHECK(mtEncodeText(buf, sizeof(buf), big, sizeof(big), 0, 1, 3) > 0);
  CHECK(mtEncodeWantConfig(buf, sizeof(buf), 12345) > 0 && mtEncodeHeartbeat(buf, sizeof(buf)) == 2);
  CHECK(mtEncodeText(buf, 10, "hello", 5, 0, 1, 3) == 0);  // too small: refused, not overflowed
}

static void testMeshCore() {
  // v3 channel message: [11][snr][rsv x2][chan][path][type][ts x4][text]
  uint8_t f[64] = {MC_RESP_CHANNEL_MSG_V3, 0, 0, 0, 3, 1, 0, 0x10, 0x20, 0x30, 0x40};
  memcpy(&f[11], "Alice: hi", 9);
  McChannelMsg m;
  CHECK(mcDecodeChannelMsg(f, 20, m) && m.channel == 3 && m.textType == 0 && m.timestamp == 0x40302010);
  CHECK(m.textLen == 9);
  size_t sl, bs;
  CHECK(mcSplitSender(m.text, m.textLen, sl, bs) && sl == 5 && bs == 7);
  CHECK(!mcSplitSender((const uint8_t *)"no separator", 12, sl, bs));
  // v2
  uint8_t g[32] = {MC_RESP_CHANNEL_MSG, 5, 1, 0, 1, 2, 3, 4};
  memcpy(&g[8], "Bob: yo", 7);
  CHECK(mcDecodeChannelMsg(g, 15, m) && m.channel == 5 && m.textLen == 7);
  CHECK(!mcDecodeChannelMsg(g, 7, m));                     // too short
  uint8_t other[] = {MC_RESP_CONTACT_MSG_V3, 0, 0};
  CHECK(!mcDecodeChannelMsg(other, sizeof(other), m));     // DMs are not channel messages

  uint8_t out[32];
  size_t n = mcEncodeSendChannel(out, sizeof(out), 2, 0x01020304, "hey", 3);
  CHECK(n == 10 && out[0] == MC_CMD_SEND_CHANNEL_MSG && out[2] == 2 && out[3] == 4 && out[6] == 1);
  CHECK(mcEncodeSendChannel(out, 9, 2, 0, "hello", 5) == 9);  // capped to capacity
  n = mcEncodeAppStart(out, sizeof(out), "meshbridge");
  CHECK(n == 18 && out[0] == MC_CMD_APP_START && out[1] == 3);

  uint8_t self[70] = {MC_RESP_SELF_INFO};
  memcpy(&self[58], "Node\x01X", 6);
  char name[16];
  CHECK(mcDecodeSelfName(self, 64, name, sizeof(name)) > 0 && strcmp(name, "Node X") == 0);
  CHECK(mcDecodeSelfName(self, 40, name, sizeof(name)) == 0 && name[0] == 0);
}

static void testInputChecks() {
  char a[18];
  CHECK(parseAddress("AA:bb:0C:dd:EE:01", a) && strcmp(a, "aa:bb:0c:dd:ee:01") == 0);
  CHECK(parseAddress("", a) && a[0] == 0);
  CHECK(!parseAddress("aa:bb:cc:dd:ee", a));
  CHECK(!parseAddress("aa-bb-cc-dd-ee-ff", a));
  CHECK(!parseAddress("gg:bb:cc:dd:ee:ff", a));
  CHECK(!parseAddress("00:00:00:00:00:00", a));
  CHECK(!parseAddress("aa:bb:cc:dd:ee:ff0", a));
  uint32_t pin;
  CHECK(parsePin("012345", pin) && pin == 12345);
  CHECK(!parsePin("12345", pin) && !parsePin("1234567", pin) && !parsePin("12a456", pin) && !parsePin("", pin));
  RadioId r;
  CHECK(parseRadio("mt", r) && r == RADIO_MT && parseRadio("mc", r) && r == RADIO_MC && !parseRadio("x", r));
  Direction d;
  CHECK(parseDirection("mc2mt", d) && d == DIR_MC_TO_MT && !parseDirection("up", d));
  uint32_t v;
  CHECK(parseSmall("39", 39, v) && v == 39 && !parseSmall("40", 39, v) && !parseSmall("-1", 39, v));
  CHECK(!parseSmall("", 39, v) && !parseSmall("999999", 99999, v));

  char line[] = "  radio  mt aa:bb:cc:dd:ee:ff  123456 \r\n";
  char *argv[6];
  int argc = tokenize(line, argv, 6);
  CHECK(argc == 4 && !strcmp(argv[0], "radio") && !strcmp(argv[2], "aa:bb:cc:dd:ee:ff") && !strcmp(argv[3], "123456"));
  char empty[] = "   ";
  CHECK(tokenize(empty, argv, 6) == 0);
  char many[] = "a b c d e f g h";
  CHECK(tokenize(many, argv, 3) == 3 && !strcmp(argv[2], "c d e f g h"));
}

static void testSettings() {
  const ChannelPair pairs[] = {{0, 0, DIR_BOTH}, {1, 2, DIR_MC_TO_MT}};
  Settings s;
  const char *why;
  CHECK(settingsFromDefaults(s, "AA:BB:CC:DD:EE:01", 123456, "", -1, pairs, 2, -1, &why));
  CHECK(why == nullptr && !strcmp(s.radio[RADIO_MT].addr, "aa:bb:cc:dd:ee:01") && s.radio[RADIO_MT].pin == 123456);
  CHECK(s.radio[RADIO_MC].addr[0] == 0 && s.radio[RADIO_MC].pin == NO_PIN && s.pairs.n == 2);
  CHECK(s.controlPasskey == NO_PIN);  // -1: chosen at random on first boot
  CHECK(!settingsValid(s));           // ...so not valid until then
  s.controlPasskey = 654321;
  CHECK(settingsValid(s));

  // Changing config.h changes the hash, so the new values win after re-flashing.
  Settings s2;
  settingsFromDefaults(s2, "AA:BB:CC:DD:EE:01", 111111, "", -1, pairs, 2, -1, &why);
  CHECK(s2.compiledHash != s.compiledHash);
  Settings s3;
  settingsFromDefaults(s3, "AA:BB:CC:DD:EE:01", 123456, "", -1, pairs, 2, -1, &why);
  CHECK(s3.compiledHash == s.compiledHash);

  // Typos in config.h are reported, and the bad value is ignored.
  CHECK(!settingsFromDefaults(s, "not-an-address", -1, "", 1234567, pairs, 2, 482913, &why) && why != nullptr);
  CHECK(s.radio[RADIO_MT].addr[0] == 0 && s.radio[RADIO_MC].pin == NO_PIN && s.controlPasskey == 482913);
  // A guessable passkey in config.h is refused (a random one is used instead).
  CHECK(!settingsFromDefaults(s, "", -1, "", -1, pairs, 2, 123456, &why) && why != nullptr);
  CHECK(s.controlPasskey == NO_PIN);
  CHECK(!settingsFromDefaults(s, "", -1, "", -1, pairs, 2, 0, &why) && s.controlPasskey == NO_PIN);

  // Corrupt data from flash is rejected.
  Settings bad = s3;
  bad.controlPasskey = 1;
  CHECK(settingsValid(bad));
  bad.radio[0].pin = 1000000;
  CHECK(!settingsValid(bad));
  bad = s3;
  bad.controlPasskey = 1;
  memset(bad.radio[1].addr, 'x', sizeof(bad.radio[1].addr));  // unterminated
  CHECK(!settingsValid(bad));
  bad = s3;
  bad.controlPasskey = 1;
  bad.version = 99;
  CHECK(!settingsValid(bad));
}

static uint32_t s_fakeRandom = 0;
static uint32_t fakeRng() { return s_fakeRandom++ * 2654435761u; }

static void testSettingsModes() {
  // Meshtastic-to-Meshtastic: both slots hold Meshtastic radios, so the
  // "mc" slot's channel can only be 0-7.
  const ChannelPair ok[] = {{0, 0, DIR_BOTH}, {3, 1, DIR_MT_TO_MC}};
  const ChannelPair bad[] = {{12, 0, DIR_BOTH}};
  Settings s;
  const char *why;
  CHECK(settingsFromDefaults(s, "", -1, "", -1, ok, 2, 482913, &why, MODE_MT_MT) && s.mode == MODE_MT_MT);
  CHECK(settingsValid(s));
  CHECK(!settingsFromDefaults(s, "", -1, "", -1, bad, 1, 482913, &why, MODE_MT_MT) && why != nullptr);
  CHECK(s.pairs.n == 0);
  CHECK(!settingsFromDefaults(s, "", -1, "", -1, ok, 2, 482913, &why, 7) && why != nullptr && s.mode == MODE_MC_MT);
  // Same pair table is fine for MeshCore (40 slots), and invalid once the mode says Meshtastic.
  CHECK(settingsFromDefaults(s, "", -1, "", -1, bad, 1, 482913, &why) && settingsValid(s));
  s.mode = MODE_MT_MT;
  CHECK(!settingsValid(s));
  s.mode = 2;
  CHECK(!settingsValid(s));

  // The default mode does not change the config.h hash (older saved
  // settings keep matching); the other mode does.
  Settings a, b;
  settingsFromDefaults(a, "", -1, "", -1, ok, 2, 482913, &why);
  settingsFromDefaults(b, "", -1, "", -1, ok, 2, 482913, &why, MODE_MT_MT);
  CHECK(a.compiledHash != b.compiledHash);
  SettingsV1 v1;
  memset(&v1, 0, sizeof(v1));
  v1.version = 1;
  memcpy(v1.radio, a.radio, sizeof(v1.radio));
  v1.pairs = a.pairs;
  v1.controlPasskey = a.controlPasskey;
  v1.compiledHash = a.compiledHash;
  strcpy(v1.radio[RADIO_MC].addr, "aa:bb:cc:dd:ee:02");
  Settings up;
  CHECK(settingsFromV1(v1, a, up) && up.mode == MODE_MC_MT && up.version == SETTINGS_VERSION);
  CHECK(up.compiledHash == a.compiledHash && !strcmp(up.radio[RADIO_MC].addr, "aa:bb:cc:dd:ee:02"));
  CHECK(up.pairs.n == 2 && up.controlPasskey == 482913);
  CHECK(up.tunCount == TUN_COUNT && up.tun[TUN_SENDER_LIMIT] == 6 && !strcmp(up.tags[TAG_MC], "[MC]"));
  v1.version = 2;
  CHECK(!settingsFromV1(v1, a, up));
  // The layouts are told apart by size.
  CHECK(sizeof(SettingsV1) != sizeof(Settings) && sizeof(SettingsV2) != sizeof(Settings));
  CHECK(sizeof(SettingsV1) != sizeof(SettingsV2));

  // Input words for the second Meshtastic radio.
  RadioId r;
  Direction d;
  BridgeMode m;
  CHECK(parseRadio("a", r) && r == RADIO_MT && parseRadio("b", r) && r == RADIO_MC && !parseRadio("c", r));
  CHECK(parseDirection("a2b", d) && d == DIR_MT_TO_MC && parseDirection("b2a", d) && d == DIR_MC_TO_MT);
  CHECK(parseMode("mt-mt", m) && m == MODE_MT_MT && parseMode("mc-mt", m) && m == MODE_MC_MT && !parseMode("mt", m));
  CHECK(!strcmp(radioName(RADIO_MC, MODE_MT_MT), "Meshtastic B") && !strcmp(radioName(RADIO_MC), "MeshCore"));
}

static void testPasskeys() {
  CHECK(weakPasskey(0) && weakPasskey(111111) && weakPasskey(999999));
  CHECK(weakPasskey(123456) && weakPasskey(654321) && weakPasskey(12345) && weakPasskey(456789));
  CHECK(weakPasskey(1000000));
  CHECK(!weakPasskey(482913) && !weakPasskey(100000) && !weakPasskey(123457));
  for (int i = 0; i < 2000; i++) {
    uint32_t p = randomPasskey(fakeRng);
    CHECK(p >= 100000 && p <= 999999 && !weakPasskey(p));
  }
  // A generator stuck on a weak value is skipped past, not returned.
  int calls = 0;
  uint32_t p = randomPasskey([&calls]() -> uint32_t { return calls++ < 3 ? 23456u : 382913u; });
  CHECK(p == 100000 + 382913u % 900000 && calls == 4);
}

static void testRecovery() {
  RecoveryWatch w;
  w.stuckMs = 3600000;
  w.lowHeapBytes = 20000;
  w.lowHeapMs = 60000;
  w.begin(1000);
  const bool both[2] = {true, true}, mtOnly[2] = {true, false};
  const bool up[2] = {true, true}, down[2] = {false, false}, mtUp[2] = {true, false};
  // Healthy: never.
  CHECK(w.update(1000 + 7200000, both, up, 100000, false) == RECOVERY_NONE);
  // MeshCore down for just under an hour: wait; at an hour: reboot.
  uint32_t t = 1000 + 7200000;
  CHECK(w.update(t + 3599000, both, mtUp, 100000, false) == RECOVERY_NONE);
  CHECK(w.update(t + 3600000, both, mtUp, 100000, false) == RECOVERY_STUCK);
  // ...but not while a phone is connected.
  CHECK(w.update(t + 3600000, both, mtUp, 100000, true) == RECOVERY_NONE);
  // A radio that isn't configured is never "stuck".
  w.begin(0);
  CHECK(w.update(5000000, mtOnly, mtUp, 100000, false) == RECOVERY_NONE);
  // Low memory has to last a minute.
  w.begin(0);
  CHECK(w.update(1000, both, up, 15000, false) == RECOVERY_NONE);
  CHECK(w.update(30000, both, up, 25000, false) == RECOVERY_NONE);  // recovered: timer restarts
  CHECK(w.update(40000, both, up, 15000, false) == RECOVERY_NONE);
  CHECK(w.update(99000, both, up, 15000, false) == RECOVERY_NONE);
  CHECK(w.update(100000, both, up, 15000, false) == RECOVERY_LOW_MEMORY);
  // millis() wrap-around is harmless (unsigned differences).
  w.begin(0xFFFFF000u);
  CHECK(w.update(0x00001000u, both, down, 100000, false) == RECOVERY_NONE);
  // Both checks off.
  RecoveryWatch off;
  off.begin(0);
  CHECK(off.update(0x7FFFFFFF, both, down, 100, false) == RECOVERY_NONE);
}

static void testChaCha() {
  // RFC 8439 section 2.3.2 test vector for the block function.
  uint32_t key[8], out[16];
  for (int i = 0; i < 8; i++)
    key[i] = (uint32_t)(4 * i) | (uint32_t)(4 * i + 1) << 8 | (uint32_t)(4 * i + 2) << 16 | (uint32_t)(4 * i + 3) << 24;
  const uint32_t nonce[3] = {0x09000000, 0x4a000000, 0x00000000};
  chacha20Block(key, 1, nonce, out);
  const uint32_t want[16] = {0xe4e7f110, 0x15593bd1, 0x1fdd0f50, 0xc47120a3, 0xc7f4d1c7, 0x0368c033,
                             0x9aaa2204, 0x4e6cd4c3, 0x466482d2, 0x09aa9f07, 0x05d7c214, 0xa2028bd9,
                             0xd19c12b5, 0xb94e16de, 0xe883d0cb, 0x4e3c50a2};
  CHECK(memcmp(out, want, sizeof(want)) == 0);

  // The generator: same seed -> same stream; different seed -> different;
  // no obvious repeats over a few blocks.
  uint8_t seedA[32], seedB[32];
  for (int i = 0; i < 32; i++) { seedA[i] = (uint8_t)i; seedB[i] = (uint8_t)i; }
  seedB[31] ^= 1;
  ChaChaRng a, a2, b;
  CHECK(!a.seeded());
  a.seed(seedA); a2.seed(seedA); b.seed(seedB);
  CHECK(a.seeded());
  uint32_t seen[64];
  int same = 0;
  for (int i = 0; i < 64; i++) {
    uint32_t v = a.next();
    CHECK(v == a2.next());
    if (v == b.next()) same++;
    for (int j = 0; j < i; j++) CHECK(seen[j] != v);
    seen[i] = v;
  }
  CHECK(same == 0);
}


static void testOta() {
  // Hex parsing: exact length, both cases, nothing else.
  uint8_t b[4];
  CHECK(otaParseHex("00ffA5c3", b, 4) && b[0] == 0 && b[1] == 0xff && b[2] == 0xa5 && b[3] == 0xc3);
  CHECK(!otaParseHex("00ffA5c", b, 4));
  CHECK(!otaParseHex("00ffA5c3aa", b, 4));
  CHECK(!otaParseHex("00ffA5cg", b, 4));
  CHECK(!otaParseHex(nullptr, b, 4));
  char hex[9];
  otaToHex(b, 4, hex);
  CHECK(strcmp(hex, "00ffa5c3") == 0);

  // Sizes: digits only, 1..max, no overflow.
  uint32_t v = 0;
  CHECK(otaParseSize("1310720", 1310720, v) && v == 1310720);
  CHECK(!otaParseSize("1310721", 1310720, v));
  CHECK(!otaParseSize("0", 100, v));
  CHECK(!otaParseSize("-5", 100, v));
  CHECK(!otaParseSize("99999999999", 0xFFFFFFFF, v));
  CHECK(!otaParseSize("4294967296", 0xFFFFFFFF, v));
  CHECK(!otaParseSize("12a", 1000, v));
  CHECK(!otaParseSize("", 1000, v));

  // Versions: short, no spaces or odd characters.
  CHECK(otaVersionValid("0.2.0+g1a2b3c4"));
  CHECK(otaVersionValid("0.3.0-rc_1"));
  CHECK(!otaVersionValid(""));
  CHECK(!otaVersionValid("1.0 beta"));
  CHECK(!otaVersionValid("1.0;rm"));
  CHECK(!otaVersionValid("01234567890123456789012345678901"));  // 32 chars

  // The signed text (tools/sign-firmware.py and the app build the same).
  char d[200];
  size_t n = otaDescriptor(d, sizeof(d), "M5STACK_ATOMS3", "0.2.0", 1234,
                           "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
  CHECK(n == strlen(d));
  CHECK(strcmp(d, "meshbridge-ota-v1\nboard=M5STACK_ATOMS3\nversion=0.2.0\nsize=1234\n"
                  "sha256=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\n") == 0);
  CHECK(otaDescriptor(d, 20, "B", "1", 1, "00") == 0);  // too small: refused, not cut

  uint8_t key[65] = {0};
  CHECK(otaKeyUnset(key));
  key[64] = 1;
  CHECK(!otaKeyUnset(key));

  // Data packet split.
  const uint8_t pkt[] = {0x10, 0x02, 0, 0, 0xAA, 0xBB};
  uint32_t off;
  const uint8_t *data;
  size_t len;
  CHECK(otaSplitData(pkt, sizeof(pkt), off, data, len) && off == 0x210 && len == 2 && data[0] == 0xAA);
  CHECK(!otaSplitData(pkt, 4, off, data, len));  // offset only, no data
  CHECK(!otaSplitData(nullptr, 10, off, data, len));

  // ESP32 image header.
  uint8_t hdr[24] = {0xE9};
  hdr[12] = 9;  // ESP32-S3
  CHECK(otaEspHeaderOk(hdr, sizeof(hdr), 9));
  CHECK(!otaEspHeaderOk(hdr, sizeof(hdr), 5));
  CHECK(!otaEspHeaderOk(hdr, 10, 9));
  hdr[0] = 0x7F;
  CHECK(!otaEspHeaderOk(hdr, sizeof(hdr), 9));

  // Receiver: in-order chunks, acks, a lost chunk, the phone going back.
  OtaReceiver rx;
  rx.begin(1000);
  CHECK(rx.classify(0, 0) == OtaReceiver::INVALID);
  CHECK(rx.classify(0, OTA_CHUNK_BYTES + 1) == OtaReceiver::INVALID);
  CHECK(rx.classify(900, 200) == OtaReceiver::INVALID);          // past the end
  CHECK(rx.classify(0xFFFFFF00u, 200) == OtaReceiver::INVALID);  // offset + len overflows
  int acks = 0;
  for (uint32_t o = 0; o < 4 * 100; o += 100) {
    CHECK(rx.classify(o, 100) == OtaReceiver::WRITE);
    if (rx.wrote(100)) acks++;
  }
  CHECK(acks == 1 && rx.acked == 400 && rx.next == 400);
  // Chunk 500 arrives before 400 (400 was dropped): one nak, not one per chunk.
  CHECK(rx.classify(500, 100) == OtaReceiver::GAP);
  CHECK(rx.gap());
  CHECK(rx.classify(600, 100) == OtaReceiver::GAP);
  CHECK(!rx.gap());
  // The phone goes back further than needed: one re-ack.
  CHECK(rx.classify(300, 100) == OtaReceiver::DUPLICATE);
  CHECK(rx.duplicate());
  CHECK(!rx.duplicate());
  // Resume and finish: the last chunk is always acked.
  for (uint32_t o = 400; o < 1000; o += 100) {
    CHECK(rx.classify(o, 100) == OtaReceiver::WRITE);
    rx.wrote(100);
  }
  CHECK(rx.complete() && rx.acked == 1000);
  // A new gap at the same position after progress naks again.
  rx.begin(1000);
  CHECK(rx.classify(100, 100) == OtaReceiver::GAP && rx.gap());
  rx.wrote(100);  // (the chunk at 0 arrived)
  CHECK(rx.classify(200, 100) == OtaReceiver::GAP && rx.gap());
}

// ---- encrypted passthrough ----------------------------------------------

// FromRadio{channel{index, settings{psk, name, uplink, downlink}, role}}
static size_t ptChannelMsg(uint8_t *out, size_t cap, uint8_t slot, const char *name, const uint8_t *psk,
                           size_t pskLen, bool up = false, bool down = false, uint8_t role = 2) {
  uint8_t st[100], ch[120];
  PbWriter s(st, sizeof(st));
  s.bytes(2, psk, pskLen);
  if (name[0]) s.bytes(3, (const uint8_t *)name, strlen(name));
  if (up) s.uvarint(5, 1);
  if (down) s.uvarint(6, 1);
  PbWriter c(ch, sizeof(ch));
  if (slot) c.uvarint(1, slot);
  c.bytes(2, st, s.len);
  c.uvarint(3, role);
  PbWriter w(out, cap);
  w.bytes(10, ch, c.len);
  return w.len;
}

static size_t ptLoraMsg(uint8_t *out, size_t cap, uint32_t preset, bool ignoreMqtt = false) {
  uint8_t lo[40], cf[50];
  PbWriter l(lo, sizeof(lo));
  l.uvarint(1, 1);
  if (preset) l.uvarint(2, preset);
  l.uvarint(7, 3);  // region
  if (ignoreMqtt) l.uvarint(104, 1);
  PbWriter c(cf, sizeof(cf));
  c.bytes(6, lo, l.len);
  PbWriter w(out, cap);
  w.bytes(5, cf, c.len);
  return w.len;
}

static size_t ptMqttMsg(uint8_t *out, size_t cap, bool enabled, bool proxy, const char *addr = "") {
  uint8_t mq[80], mc[90];
  PbWriter q(mq, sizeof(mq));
  if (enabled) q.uvarint(1, 1);
  if (addr[0]) q.bytes(2, (const uint8_t *)addr, strlen(addr));
  q.bytes(3, (const uint8_t *)"user", 4);
  if (proxy) q.uvarint(9, 1);
  PbWriter m(mc, sizeof(mc));
  m.bytes(1, mq, q.len);
  PbWriter w(out, cap);
  w.bytes(9, mc, m.len);
  return w.len;
}

static void ptFeed(MtRadioCfg &c, const uint8_t *buf, size_t n) {
  MtEvent ev;
  CHECK(mtDecodeFromRadio(buf, n, ev));
  c.onEvent(ev);
}

static const uint8_t KEY_CLUB[32] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
                                     17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32};
static const uint8_t KEY_DEFAULT[1] = {1};

// Radio A on LongFast (preset 0), B on LongTurbo (9): each has its default
// primary channel and a private "Club" channel (A slot 1, B slot 2).
static void ptRadios(MtRadioCfg &a, MtRadioCfg &b, bool sameKey = true) {
  uint8_t buf[200];
  a.clear();
  b.clear();
  ptFeed(a, buf, ptLoraMsg(buf, sizeof(buf), 0));
  ptFeed(a, buf, ptMqttMsg(buf, sizeof(buf), false, false));
  ptFeed(a, buf, ptChannelMsg(buf, sizeof(buf), 0, "", KEY_DEFAULT, 1, false, false, 1));
  ptFeed(a, buf, ptChannelMsg(buf, sizeof(buf), 1, "Club", KEY_CLUB, 32));
  ptFeed(b, buf, ptLoraMsg(buf, sizeof(buf), 9, true));
  ptFeed(b, buf, ptMqttMsg(buf, sizeof(buf), false, false));
  ptFeed(b, buf, ptChannelMsg(buf, sizeof(buf), 0, "", KEY_DEFAULT, 1, false, false, 1));
  uint8_t other[32];
  memcpy(other, KEY_CLUB, 32);
  if (!sameKey) other[31] ^= 1;
  ptFeed(b, buf, ptChannelMsg(buf, sizeof(buf), 2, "Club", other, 32));
}

static size_t ptEnvelope(uint8_t *out, size_t cap, uint32_t from, uint32_t id, const char *channel, uint32_t gateway,
                         uint32_t to = MT_BROADCAST, bool viaMqtt = false, bool decoded = false) {
  uint8_t pkt[80], payload[20];
  memset(payload, 0x99, sizeof(payload));
  PbWriter p(pkt, sizeof(pkt));
  p.fixed32(1, from);
  p.fixed32(2, to);
  if (decoded) p.bytes(4, payload, 4);
  else p.bytes(5, payload, sizeof(payload));
  p.fixed32(6, id);
  p.uvarint(9, 3);
  if (viaMqtt) p.uvarint(14, 1);
  char gw[12];
  snprintf(gw, sizeof(gw), "!%08x", (unsigned)gateway);
  PbWriter w(out, cap);
  w.bytes(1, pkt, p.len);
  w.bytes(2, (const uint8_t *)channel, strlen(channel));
  w.bytes(3, (const uint8_t *)gw, strlen(gw));
  return w.len;
}

static void testPassthroughPlan() {
  CHECK(strcmp(mtPresetName(true, 0), "LongFast") == 0 && strcmp(mtPresetName(true, 7), "LongMod") == 0);
  CHECK(strcmp(mtPresetName(true, 9), "LongTurbo") == 0 && strcmp(mtPresetName(false, 0), "Custom") == 0);
  CHECK(mtPresetName(true, 2)[0] == 0 && mtPresetName(true, 200)[0] == 0);
  MtRadioCfg a, b;
  ptRadios(a, b);
  char id[PT_ID_MAX + 1];
  CHECK(a.channelId(0, id) && strcmp(id, "LongFast") == 0);
  CHECK(b.channelId(0, id) && strcmp(id, "LongTurbo") == 0);
  CHECK(!mtSameChannel(a, 0, b, 0, id));                       // different presets: different channels
  CHECK(mtSameChannel(a, 1, b, 2, id) && strcmp(id, "Club") == 0);
  CHECK(!a.channelId(5, id));                                  // slot not present

  PairTable pairs = {};
  pairs.add({0, 0, DIR_BOTH});  // {B slot, A slot}
  pairs.add({2, 1, DIR_BOTH});
  PtPlan plan;
  ptMakePlan(pairs, a, b, false, plan);
  CHECK(plan.active() && plan.nIds[0] == 1 && plan.nIds[1] == 1 && plan.allows(0, "Club") && plan.allows(1, "Club"));
  CHECK(!plan.allows(0, "LongFast") && !plan.dms);
  CHECK(plan.textSkip[0] == 0x02 && plan.textSkip[1] == 0x04);
  CHECK(plan.uplink[0] == 0x02 && plan.downlink[0] == 0x02 && plan.uplink[1] == 0x04 && plan.downlink[1] == 0x04);
  CHECK(plan.pairPasses(1, 2) && !plan.pairPasses(0, 0));

  // One way only: A -> B.
  PairTable oneWay = {};
  oneWay.add({2, 1, DIR_MT_TO_MC});
  ptMakePlan(oneWay, a, b, false, plan);
  CHECK(plan.allows(0, "Club") && !plan.allows(1, "Club") && plan.uplink[0] == 0x02 && plan.downlink[1] == 0x04);
  CHECK(plan.uplink[1] == 0 && plan.downlink[0] == 0);

  // Direct messages need some uplink and downlink on both radios.
  PairTable primaries = {};
  primaries.add({0, 0, DIR_BOTH});
  ptMakePlan(primaries, a, b, true, plan);
  CHECK(plan.active() && plan.nIds[0] == 0 && plan.uplink[0] == 1 && plan.downlink[1] == 1);
  ptMakePlan(primaries, a, b, false, plan);
  CHECK(!plan.active());

  // Same name, different key: not the same channel.
  ptRadios(a, b, false);
  ptMakePlan(pairs, a, b, false, plan);
  CHECK(!plan.active());
}

static void testPassthroughSettings() {
  MtRadioCfg a, b;
  ptRadios(a, b);
  PtChanges x = ptNeeded(a, 0x02, 0x02);
  CHECK(!x.conflict && x.mqtt && !x.lora && x.channels == 0x02);
  x = ptNeeded(b, 0x04, 0x04);
  CHECK(!x.conflict && x.mqtt && x.lora && x.channels == 0x04);  // B ignored MQTT
  CHECK(ptNeeded(a, 0x80, 0).conflict && strcmp(ptNeeded(a, 0x80, 0).conflict, "channel_unknown") == 0);

  // The written settings, read back the way the radio would: last value wins,
  // the user's other settings (username, region, key, name) stay.
  uint8_t admin[400];
  size_t n = ptAdminSetMqtt(admin, sizeof(admin), a);
  CHECK(n > 0);
  {
    const uint8_t *p = admin, *end = admin + n; PbField f;
    CHECK(pbNext(p, end, f) && f.num == 35);
    uint8_t fr[400];
    PbWriter w(fr, sizeof(fr));
    w.bytes(9, f.data, f.len);  // as FromRadio.moduleConfig
    MtRadioCfg c; c.clear();
    ptFeed(c, fr, w.len);
    CHECK(c.mqttEnabled && c.mqttProxy && c.mqttEncryption && !c.mqttJson && !c.mqttMap && c.mqttAddressOk);
    bool sawUser = false;
    const uint8_t *q = c.mqtt, *qend = c.mqtt + c.mqttLen; PbField g;
    while (pbNext(q, qend, g)) if (g.num == 3 && g.len == 4 && !memcmp(g.data, "user", 4)) sawUser = true;
    CHECK(sawUser);
  }
  n = ptAdminSetLora(admin, sizeof(admin), b);
  CHECK(n > 0);
  {
    const uint8_t *p = admin, *end = admin + n; PbField f;
    CHECK(pbNext(p, end, f) && f.num == 34);
    uint8_t fr[200];
    PbWriter w(fr, sizeof(fr));
    w.bytes(5, f.data, f.len);  // as FromRadio.config
    MtRadioCfg c; c.clear();
    ptFeed(c, fr, w.len);
    CHECK(c.haveLora && !c.ignoreMqtt && c.preset == 9 && c.usePreset);
  }
  n = ptAdminSetChannel(admin, sizeof(admin), b, 2, true, true);
  CHECK(n > 0);
  {
    const uint8_t *p = admin, *end = admin + n; PbField f;
    CHECK(pbNext(p, end, f) && f.num == 33);
    uint8_t fr[200];
    PbWriter w(fr, sizeof(fr));
    w.bytes(10, f.data, f.len);  // as FromRadio.channel
    MtRadioCfg c = b;
    ptFeed(c, fr, w.len);
    char id[PT_ID_MAX + 1];
    CHECK(c.ch[2].uplink && c.ch[2].downlink && c.ch[2].role == 2 && c.channelId(2, id) && !strcmp(id, "Club"));
    CHECK(c.ch[2].pskLen == 32 && !memcmp(c.ch[2].psk, KEY_CLUB, 32));
  }
  // A radio whose MQTT uses its own network is left alone.
  uint8_t buf[200];
  ptFeed(a, buf, ptMqttMsg(buf, sizeof(buf), true, false, "mqtt.example"));
  CHECK(ptNeeded(a, 0x02, 0x02).conflict && !strcmp(ptNeeded(a, 0x02, 0x02).conflict, "mqtt_own_network"));
  // Set up already: nothing to do.
  ptFeed(b, buf, ptMqttMsg(buf, sizeof(buf), true, true, "127.0.0.1"));
  ptFeed(b, buf, ptLoraMsg(buf, sizeof(buf), 9, false));
  ptFeed(b, buf, ptChannelMsg(buf, sizeof(buf), 2, "Club", KEY_CLUB, 32, true, true));
  // ptMqttMsg sets no encryption: still needs that one.
  CHECK(ptNeeded(b, 0x04, 0x04).mqtt && !ptNeeded(b, 0x04, 0x04).lora && !ptNeeded(b, 0x04, 0x04).channels);

  // add_contact carries the node, names and key.
  uint8_t pk[32];
  memset(pk, 7, 32);
  n = ptAdminAddContact(admin, sizeof(admin), 0xABCD, "ANNA", "Anna", pk);
  const uint8_t *p = admin, *end = admin + n; PbField f;
  CHECK(pbNext(p, end, f) && f.num == 66);
  bool num = false, user = false;
  const uint8_t *q = f.data, *qend = f.data + f.len; PbField g;
  while (pbNext(q, qend, g)) {
    if (g.num == 1 && g.val == 0xABCD) num = true;
    if (g.num == 2) {
      MtEvent ev; memset(&ev, 0, sizeof(ev));
      mtDecodeUser(g.data, g.len, ev);
      user = ev.publicKeyLen == 32 && ev.shortNameLen == 4 && !memcmp(ev.shortName, "ANNA", 4);
    }
  }
  CHECK(num && user);
}

static void testPassthroughRules() {
  MtRadioCfg a, b;
  ptRadios(a, b);
  PairTable pairs = {};
  pairs.add({0, 0, DIR_BOTH});
  pairs.add({2, 1, DIR_BOTH});
  PtPlan plan;
  ptMakePlan(pairs, a, b, true, plan);
  PtFilter flt;
  flt.clear();
  const uint32_t A = 0x1111, B = 0x2222;
  PtContext fromA = {A, B, A, false, false}, fromB = {A, B, B, false, false};
  uint8_t buf[200];
  MtEnvelope e;
  auto check = [&](size_t n, int side, const PtContext &ctx, uint32_t now) {
    if (!mtParseEnvelope((const uint8_t *)"msh/2/e/x/!00001111", 19, buf, n, e)) return (PtVerdict)255;
    return ptCheck(flt, plan, side, e, ctx, now, 600000, 2, 3);
  };
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xABCD, 1, "Club", A), 0, fromA, 1000) == PT_PASS);
  CHECK(e.from == 0xABCD && e.id == 1 && !strcmp(e.channelId, "Club") && !strcmp(e.gatewayId, "!00001111"));
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xABCD, 1, "Club", A), 0, fromA, 1100) == PT_DUPLICATE);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xABCD, 1, "Club", B), 1, fromB, 1200) == PT_DUPLICATE);  // overlap
  CHECK(check(ptEnvelope(buf, sizeof(buf), A, 2, "Club", A), 0, fromA, 1300) == PT_OWN);
  CHECK(check(ptEnvelope(buf, sizeof(buf), B, 3, "Club", A), 0, fromA, 1300) == PT_OWN);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xABCD, 4, "Club", A, MT_BROADCAST, true), 0, fromA, 1300) == PT_VIA_MQTT);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xABCD, 5, "Club", 0x9999), 0, fromA, 1300) == PT_NOT_GATEWAY);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xABCD, 6, "LongFast", A), 0, fromA, 1300) == PT_CHANNEL);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xABCD, 7, "Club", A, MT_BROADCAST, false, true), 0, fromA, 1300) == 255);
  // Not an encrypted-packet topic (map report): not parsed.
  size_t n = ptEnvelope(buf, sizeof(buf), 0xABCD, 8, "Club", A);
  CHECK(!mtParseEnvelope((const uint8_t *)"msh/2/map/", 10, buf, n, e));
  // Malformed and truncated envelopes are refused.
  for (size_t cut = 0; cut < n; cut++) {
    MtEnvelope t;
    if (mtParseEnvelope((const uint8_t *)"msh/2/e/", 8, buf, cut, t)) CHECK(t.encrypted);
  }
  // Per sender: 2 a minute (the first passed above).
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xABCD, 10, "Club", A), 0, fromA, 2000) == PT_PASS);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xABCD, 11, "Club", A), 0, fromA, 2000) == PT_SENDER_LIMIT);
  // Per direction: 3 a minute.
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xBEEF, 12, "Club", A), 0, fromA, 3000) == PT_PASS);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xCAFE, 13, "Club", A), 0, fromA, 3000) == PT_LIMIT);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xCAFE, 14, "Club", B), 1, fromB, 3000) == PT_PASS);  // other way
  // A minute later the limits reset; the duplicate window does not.
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xCAFE, 13, "Club", A), 0, fromA, 70000) == PT_PASS);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xABCD, 1, "Club", A), 0, fromA, 70000) == PT_DUPLICATE);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xABCD, 1, "Club", A), 0, fromA, 700000) == PT_PASS);

  // Direct messages: only towards a recipient heard over the air on the other mesh.
  PtContext dm = fromA;
  dm.recipientThere = true;
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xD001, 20, "PKI", A, 0x7777), 0, dm, 800000) == PT_PASS);
  dm.recipientHere = true;
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xD002, 21, "PKI", A, 0x7777), 0, dm, 800000) == PT_NOT_RECIPIENT);
  dm.recipientHere = dm.recipientThere = false;
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xD003, 22, "PKI", A, 0x7777), 0, dm, 800000) == PT_NOT_RECIPIENT);
  dm.recipientThere = true;
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xD004, 23, "PKI", A, B), 0, dm, 800000) == PT_NOT_DM);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xD005, 24, "PKI", A, MT_BROADCAST), 0, dm, 800000) == PT_NOT_DM);
  ptMakePlan(pairs, a, b, false, plan);
  CHECK(check(ptEnvelope(buf, sizeof(buf), 0xD006, 25, "PKI", A, 0x7777), 0, dm, 800000) == PT_NO_DMS);

  // ToRadio{mqttClientProxyMessage} carries the radio's message unchanged.
  uint8_t proxy[220], out[240];
  PbWriter pw(proxy, sizeof(proxy));
  pw.bytes(1, (const uint8_t *)"msh/2/e/Club/!00001111", 22);
  pw.bytes(2, buf, n);
  uint8_t fr[240];
  PbWriter fw(fr, sizeof(fr));
  fw.bytes(14, proxy, pw.len);
  MtEvent ev;
  CHECK(mtDecodeFromRadio(fr, fw.len, ev) && ev.kind == MT_MQTT_PROXY && ev.dataLen == n && ev.topicLen == 22);
  size_t m = mtEncodeProxy(out, sizeof(out), ev.proxy, ev.proxyLen);
  const uint8_t *p = out, *end = out + m; PbField f;
  CHECK(pbNext(p, end, f) && f.num == 6 && f.len == pw.len && !memcmp(f.data, proxy, pw.len));
}

static void testPassthroughNodes() {
  PtNodeTable t;
  t.clear();
  uint8_t user[100], ni[120], fr[140], pk[32];
  memset(pk, 5, 32);
  PbWriter u(user, sizeof(user));
  u.bytes(2, (const uint8_t *)"Anna", 4);
  u.bytes(3, (const uint8_t *)"ANNA", 4);
  u.bytes(8, pk, 32);
  PbWriter n(ni, sizeof(ni));
  n.uvarint(1, 0xABCD);
  n.bytes(2, user, u.len);
  PbWriter w(fr, sizeof(fr));
  w.bytes(4, ni, n.len);
  MtEvent ev;
  CHECK(mtDecodeFromRadio(fr, w.len, ev) && ev.kind == MT_NODE_INFO);
  t.update(ev);
  const PtNode *x = t.find(0xABCD);
  CHECK(x && x->hasKey && !strcmp(x->shortName, "ANNA") && !strcmp(x->longName, "Anna") && t.local(0xABCD));
  // Heard via MQTT only: not local.
  PbWriter n2(ni, sizeof(ni));
  n2.uvarint(1, 0x7777);
  n2.bytes(2, user, u.len);
  n2.uvarint(8, 1);
  PbWriter w2(fr, sizeof(fr));
  w2.bytes(4, ni, n2.len);
  CHECK(mtDecodeFromRadio(fr, w2.len, ev));
  t.update(ev);
  CHECK(t.find(0x7777) && !t.local(0x7777));
  // Added by us: known (with key), but not local.
  PtNodeTable other;
  other.clear();
  other.markAdded(*x);
  CHECK(other.find(0xABCD)->hasKey && !other.local(0xABCD));
  // A NODEINFO_APP packet is a node announcing itself.
  uint8_t data[120], pkt[140];
  PbWriter d(data, sizeof(data));
  d.uvarint(1, MT_PORT_NODEINFO);
  d.bytes(2, user, u.len);
  PbWriter pp(pkt, sizeof(pkt));
  pp.fixed32(1, 0x5555);
  pp.fixed32(2, MT_BROADCAST);
  pp.bytes(4, data, d.len);
  PbWriter w3(fr, sizeof(fr));
  w3.bytes(2, pkt, pp.len);
  CHECK(mtDecodeFromRadio(fr, w3.len, ev) && ev.kind == MT_USER && ev.num == 0x5555);
  t.update(ev);
  CHECK(t.local(0x5555));
  // The table stays bounded.
  for (uint32_t i = 1; i < 500; i++) { ev.num = 0x10000 + i; t.update(ev); }
  CHECK(t.find(0x10000 + 499) && !t.find(0xABCD));
}

static void testPassthroughSettingsField() {
  Settings s;
  const char *why;
  const ChannelPair pairs[] = {{0, 0, DIR_BOTH}};
  CHECK(settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MT_MT, PT_ALL));
  CHECK(s.passthrough == PT_ALL && settingsValid(s));
  Settings off;
  CHECK(settingsFromDefaults(off, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MT_MT));
  CHECK(off.passthrough == PT_OFF && off.compiledHash != s.compiledHash);
  CHECK(!settingsFromDefaults(off, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MT_MT, 7));
  s.passthrough = 3;
  CHECK(!settingsValid(s));
  Passthrough p;
  CHECK(parsePassthrough("channels", p) && p == PT_CHANNELS && parsePassthrough("on", p) && p == PT_ALL);
  CHECK(!parsePassthrough("yes", p) && !strcmp(passthroughName(PT_OFF), "off"));
}

static void testRelaySettings() {
  const ChannelPair pairs[] = {{0, 0, DIR_BOTH}};
  const char *why;
  Settings rec, s;
  // No relay values given: the recommended ones, and the hash is the same
  // as before relay settings existed (older saved settings keep matching).
  CHECK(settingsFromDefaults(rec, "", -1, "", -1, pairs, 1, 482913, &why));
  CHECK(rec.tunCount == TUN_COUNT && settingsValid(rec));
  for (uint8_t i = 0; i < TUN_COUNT; i++) CHECK(rec.tun[i] == TUNABLES[i].rec);
  for (uint8_t i = 0; i < TAG_COUNT; i++) CHECK(!strcmp(rec.tags[i], TAG_DEFAULTS[i]));
  // The recommended values are allowed, and none of them is risky.
  for (uint8_t i = 0; i < TUN_COUNT; i++) {
    CHECK(tunableAllowed((TunableId)i, TUNABLES[i].rec));
    CHECK(tunableWarning((TunableId)i, TUNABLES[i].rec) == nullptr);
    CHECK(TUNABLES[i].lo >= 1 && TUNABLES[i].lo <= TUNABLES[i].hi);  // 0 only through zeroOff
  }

  // config.h values: same as recommended -> same hash; different -> new hash.
  long tun[TUN_COUNT];
  for (uint8_t i = 0; i < TUN_COUNT; i++) tun[i] = TUNABLES[i].rec;
  const char *tags[TAG_COUNT] = {"[MC]", "[MT]", "[MTA]", "[MTB]"};
  CHECK(settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MC_MT, PT_OFF, tun, tags));
  CHECK(s.compiledHash == rec.compiledHash);
  tun[TUN_SENDER_LIMIT] = 12;
  CHECK(settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MC_MT, PT_OFF, tun, tags));
  CHECK(s.tun[TUN_SENDER_LIMIT] == 12 && s.compiledHash != rec.compiledHash);
  tun[TUN_SENDER_LIMIT] = 0;  // off is allowed
  CHECK(settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MC_MT, PT_OFF, tun, tags));
  CHECK(s.tun[TUN_SENDER_LIMIT] == 0 && tunableWarning(TUN_SENDER_LIMIT, 0) != nullptr);
  // Out of range in config.h: reported, recommended value used.
  tun[TUN_SENDER_LIMIT] = 61;
  CHECK(!settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MC_MT, PT_OFF, tun, tags) && why);
  CHECK(s.tun[TUN_SENDER_LIMIT] == 6);
  tun[TUN_SENDER_LIMIT] = -1;
  CHECK(!settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MC_MT, PT_OFF, tun, tags));
  tun[TUN_SENDER_LIMIT] = 6;
  tun[TUN_GAP_MT] = 0;  // no zero for send gaps: that would flood the mesh
  CHECK(!settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MC_MT, PT_OFF, tun, tags));
  CHECK(s.tun[TUN_GAP_MT] == 2);
  tun[TUN_GAP_MT] = 2;
  tun[TUN_BYTES_MC] = 161;  // past MeshCore's limit (and the send buffer)
  CHECK(!settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MC_MT, PT_OFF, tun, tags));
  tun[TUN_BYTES_MC] = 130;
  tun[TUN_STUCK_REBOOT] = 5;  // a restart every few minutes is not allowed; 0 (never) is
  CHECK(!settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MC_MT, PT_OFF, tun, tags));
  tun[TUN_STUCK_REBOOT] = 0;
  CHECK(settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MC_MT, PT_OFF, tun, tags));
  tun[TUN_STUCK_REBOOT] = 60;

  // Tags: 2-8 printable characters, no spaces, the two of a mode different.
  CHECK(tagValid("[MC]") && tagValid("<<") && tagValid("[ABCDEF]"));
  CHECK(!tagValid("") && !tagValid("x") && !tagValid("[A B]") && !tagValid("[ABCDEFG]") && !tagValid("\xC3\xA9\xC3\xA9"));
  const char *same[TAG_COUNT] = {"[X]", "[X]", "[MTA]", "[MTB]"};
  CHECK(!settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MC_MT, PT_OFF, tun, same) && why);
  CHECK(!strcmp(s.tags[TAG_MC], "[MC]") && !strcmp(s.tags[TAG_MT], "[MT]"));
  const char *custom[TAG_COUNT] = {"{MC}", "{MT}", "[MTA]", "[MTB]"};
  CHECK(settingsFromDefaults(s, "", -1, "", -1, pairs, 1, 482913, &why, MODE_MC_MT, PT_OFF, tun, custom));
  CHECK(!strcmp(s.tags[TAG_MC], "{MC}") && s.compiledHash != rec.compiledHash && settingsValid(s));

  // Corrupt relay settings from flash are rejected.
  Settings bad = rec;
  bad.tun[TUN_HOP_LIMIT] = 8;
  CHECK(!settingsValid(bad));
  bad = rec;
  bad.tun[TUN_DEDUPE_MIN] = 0;  // 0 = off is allowed
  CHECK(settingsValid(bad));
  bad.tunCount = 0;
  CHECK(!settingsValid(bad));
  bad = rec;
  memset(bad.tags[TAG_MTA], 'x', sizeof(bad.tags[TAG_MTA]));  // unterminated
  CHECK(!settingsValid(bad));
  bad = rec;
  strcpy(bad.tags[TAG_MTB], "[MTA]");
  CHECK(!settingsValid(bad));

  // Saved by firmware that knew fewer relay settings: the new ones come
  // from config.h. Saved by newer firmware with more: the extra are ignored.
  Settings older = rec;
  older.tunCount = 3;
  older.tun[TUN_GAP_MT] = 0;  // garbage past tunCount does not matter
  CHECK(settingsValid(older));
  settingsAddNewTunables(older, rec);
  CHECK(older.tunCount == TUN_COUNT && older.tun[TUN_GAP_MT] == 2 && settingsValid(older));
  Settings newer = rec;
  newer.tunCount = TUN_SLOTS;
  newer.tun[TUN_SLOTS - 1] = 9999;
  CHECK(settingsValid(newer));

  // Layout 2 (before relay settings) converts and keeps everything else.
  SettingsV2 v2;
  memset(&v2, 0, sizeof(v2));
  v2.version = 2;
  memcpy(v2.radio, rec.radio, sizeof(v2.radio));
  strcpy(v2.radio[RADIO_MT].addr, "aa:bb:cc:dd:ee:03");
  v2.pairs = rec.pairs;
  v2.controlPasskey = rec.controlPasskey;
  v2.compiledHash = rec.compiledHash;
  v2.mode = MODE_MT_MT;
  v2.passthrough = PT_CHANNELS;
  Settings up;
  CHECK(settingsFromV2(v2, rec, up) && up.version == SETTINGS_VERSION && up.mode == MODE_MT_MT);
  CHECK(up.passthrough == PT_CHANNELS && !strcmp(up.radio[RADIO_MT].addr, "aa:bb:cc:dd:ee:03"));
  CHECK(up.compiledHash == rec.compiledHash && up.tun[TUN_SENDER_LIMIT] == 6 && !strcmp(up.tags[TAG_MTB], "[MTB]"));
  v2.version = 1;
  CHECK(!settingsFromV2(v2, rec, up));

  // Names, words and warnings.
  TunableId id;
  TagId tg;
  CHECK(parseTunableKey("sender_limit", id) && id == TUN_SENDER_LIMIT);
  CHECK(parseTunableKey("stuck_reboot", id) && id == TUN_STUCK_REBOOT && !parseTunableKey("sender", id));
  CHECK(parseTagKey("tag_from_mtb", tg) && tg == TAG_MTB && !parseTagKey("tag", tg));
  CHECK(tunableWarning(TUN_SENDER_LIMIT, 30) != nullptr && tunableWarning(TUN_SENDER_LIMIT, 10) == nullptr);
  CHECK(tunableWarning(TUN_GAP_MT, 1) != nullptr && tunableWarning(TUN_HOP_LIMIT, 5) != nullptr);
  CHECK(tunableWarning(TUN_BYTES_MC, 150) != nullptr && tunableWarning(TUN_DEDUPE_MIN, 0) != nullptr);
  CHECK(!tunableAllowed(TUN_PT_LIMIT, 0) && !tunableAllowed(TUN_HOP_LIMIT, 0) && tunableAllowed(TUN_HOP_LIMIT, 7));
  for (uint8_t i = 0; i < TUN_COUNT; i++) CHECK(strlen(TUNABLES[i].key) < 16);
}

static void testSenderLimiter() {
  SenderLimiter l;
  l.clear();
  // 3 a minute per sender; others are not affected.
  CHECK(l.allows(1, 1000, 3) && l.allows(1, 2000, 3) && l.allows(1, 3000, 3));
  CHECK(!l.allows(1, 4000, 3));
  CHECK(l.allows(2, 4000, 3));
  CHECK(l.allows(1, 61001, 3));  // a new minute
  CHECK(l.allows(1, 5000, 0));   // 0 = no limit
  // Many senders: memory stays fixed, and a sender still inside its minute
  // is not pushed out while idle slots exist.
  l.clear();
  CHECK(l.allows(7, 100, 1) && !l.allows(7, 200, 1));
  for (uint32_t k = 100; k < 131; k++) CHECK(l.allows(k, 300, 1));  // fills the other 31 slots
  CHECK(!l.allows(7, 400, 1));
  // Every slot busy: the oldest window makes room, the limit still holds for new keys.
  CHECK(l.allows(999, 500, 1) && !l.allows(999, 600, 1));
  // Clock wrap-around.
  l.clear();
  CHECK(l.allows(3, 0xFFFFFF00u, 1) && !l.allows(3, 0x00000010u, 1));
}

int main() {
  testOta();
  testRecovery();
  testChaCha();
  testSanitize();
  testUtf8Cut();
  testPairs();
  testDedupeAndOutbox();
  testFormat();
  testMeshtastic();
  testMeshCore();
  testInputChecks();
  testSettings();
  testSettingsModes();
  testRelaySettings();
  testSenderLimiter();
  testPasskeys();
  testPassthroughPlan();
  testPassthroughSettings();
  testPassthroughRules();
  testPassthroughNodes();
  testPassthroughSettingsField();
  if (failures) {
    std::printf("%d check(s) failed\n", failures);
    return 1;
  }
  std::puts("ble bridge logic ok");
  return 0;
}
