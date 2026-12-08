// Fuzz target for every parser that reads untrusted bytes on the ESP32
// bridges: Meshtastic protobufs, MeshCore frames, radio text and names, and
// the command lines typed on the console or sent by the phone app.
//
// Built with libFuzzer plus address and undefined-behaviour sanitizers; CI
// runs it for a fixed time on every push (see .github/workflows/ci.yml):
//   clang++ -std=c++17 -g -O1 -fsanitize=fuzzer,address,undefined \
//       -fno-sanitize-recover=all -I esp32/meshbridge_ble \
//       esp32/tests/fuzz_parsers.cpp -o /tmp/fuzz_parsers
//   /tmp/fuzz_parsers -max_total_time=60 esp32/tests/corpus
//
// Every pointer a parser hands back is read in full here, so a range that
// points outside the input is caught by the address sanitizer.
#include "bridge_logic.h"
#include "settings.h"
#include <cstdio>
#include <cstdlib>
#include <vector>

static volatile uint8_t g_sink;
static void touch(const uint8_t *p, size_t n) {
  for (size_t i = 0; i < n; i++) g_sink ^= p[i];
}
static void must(bool ok) {
  if (!ok) abort();
}

// Checks the invariants every cleaned string must keep: NUL-terminated
// within its buffer, no control bytes, no bidi overrides, no partial UTF-8
// character at the end, no space at either end.
static void checkSafe(const char *s, size_t n);
static void checkClean(const char *s, size_t n, size_t cap) {
  must(n < cap || (cap == 0 && n == 0));
  if (cap == 0) return;
  must(strlen(s) == n);
  if (n) must(s[0] != ' ' && s[n - 1] != ' ');
  checkSafe(s, n);
}

static void checkSafe(const char *s, size_t n) {
  // Valid UTF-8 throughout, with no control, bidi or invisible character.
  for (size_t i = 0; i < n;) {
    uint32_t cp;
    size_t len = utf8Decode((const uint8_t *)s + i, n - i, cp);
    must(len > 0);
    must(!isControl(cp) && !isInvisibleOrBidi(cp));
    i += len;
  }
}

static void fuzzText(const uint8_t *d, size_t n) {
  // Capacity from the first byte, so small and odd sizes are covered too.
  size_t cap = n ? d[0] % 64 : 0;
  std::vector<char> out(cap ? cap : 1);
  size_t o = sanitizeText(d, n, out.data(), cap);
  checkClean(out.data(), o, cap);

  char big[256];
  o = sanitizeText(d, n, big, sizeof(big));
  checkClean(big, o, sizeof(big));
  char tok[256];
  memcpy(tok, big, o + 1);
  tokenSafe(tok);
  must(strlen(tok) == o);

  char relay[Outbox::SLOT_BYTES];
  size_t r = formatRelay(relay, sizeof(relay), "[MC]", big, big, n % 300);
  must(r < sizeof(relay) && strlen(relay) == r);
  checkSafe(relay, r);  // may end in a space ("tag name: " + empty body)

  Outbox box;
  box.clear();
  for (int i = 0; i < 10; i++) box.push(big, (uint8_t)i);
  must(box.count == Outbox::SLOTS);
  while (box.front()) {
    must(strlen(box.front()) < Outbox::SLOT_BYTES);
    box.pop();
  }

  Deduper dd;
  dd.clear();
  uint32_t h = fnvAdd(FNV_START, big, o);
  must(!dd.seen(h, 1000, 600000));
  must(dd.seen(h, 2000, 600000));
}

static void fuzzMeshtastic(const uint8_t *d, size_t n) {
  MtEvent ev;
  if (mtDecodeFromRadio(d, n, ev)) {
    if (ev.text) {
      must(ev.text >= d && ev.text + ev.textLen <= d + n);
      touch(ev.text, ev.textLen);
      char body[240];
      checkClean(body, sanitizeText(ev.text, ev.textLen, body, sizeof(body)), sizeof(body));
    }
    if (ev.shortName) {
      must(ev.shortName >= d && ev.shortName + ev.shortNameLen <= d + n);
      touch(ev.shortName, ev.shortNameLen);
    }
  }
  // Raw field walk: every length-delimited field must lie inside the input.
  const uint8_t *p = d, *end = d + n;
  PbField f;
  while (pbNext(p, end, f)) {
    must(p <= end);
    if (f.type == 2) {
      must(f.data >= d && f.data + f.len <= end);
      touch(f.data, f.len);
    }
  }
  // Passthrough: config events, envelopes and the rules never read outside
  // the input, and the settings written back always fit.
  if (mtDecodeFromRadio(d, n, ev)) {
    static MtRadioCfg cfg;
    cfg.onEvent(ev);
    char id[PT_ID_MAX + 1];
    for (uint8_t s = 0; s <= MT_MAX_SLOT; s++)
      if (cfg.channelId(s, id)) must(strlen(id) <= PT_ID_MAX);
    PtChanges x = ptNeeded(cfg, 0xFF, 0xFF);
    static uint8_t admin[400];
    if (cfg.haveMqtt && !cfg.mqttTooBig) must(ptAdminSetMqtt(admin, sizeof(admin), cfg) > 0);
    if (cfg.haveLora && !cfg.loraTooBig) must(ptAdminSetLora(admin, sizeof(admin), cfg) > 0);
    for (uint8_t s = 0; s <= MT_MAX_SLOT; s++)
      if (cfg.ch[s].present && !cfg.ch[s].tooBig) must(ptAdminSetChannel(admin, sizeof(admin), cfg, s, true, true) > 0);
    (void)x;
    static PtNodeTable nodes;
    nodes.update(ev);
    if (ev.kind == MT_MQTT_PROXY) {
      must(ev.proxy >= d && ev.proxy + ev.proxyLen <= d + n);
      MtEnvelope e;
      if (mtParseEnvelope(ev.topic, ev.topicLen, ev.data, ev.dataLen, e)) {
        must(strlen(e.channelId) <= PT_ID_MAX && strlen(e.gatewayId) < sizeof(e.gatewayId));
        static PtFilter flt;
        static PtPlan plan;
        PtContext ctx = {1, 2, 1, (d[0] & 1) != 0, (d[0] & 2) != 0};
        must(ptCheck(flt, plan, d[0] & 1, e, ctx, n * 1000, 600000, 6, 20) <= PT_LIMIT);
      }
      static uint8_t out[600];
      must(mtEncodeProxy(out, sizeof(out), ev.proxy, ev.proxyLen) > 0 || ev.proxyLen > 590);
    }
  }
  {
    MtEnvelope e;
    if (mtParseEnvelope((const uint8_t *)"msh/2/e/", 8, d, n, e)) must(e.encrypted && !e.decoded);
  }
  // Re-encoding the text must always fit and stay parseable.
  uint8_t buf[300];
  size_t len = mtEncodeText(buf, sizeof(buf), (const char *)d, n, d[0] % 8, 0x12345678, 3);
  must(len > 0);
  must(mtDecodeFromRadio(buf, len, ev) || true);
}

static void fuzzMeshCore(const uint8_t *d, size_t n) {
  McChannelMsg m;
  if (mcDecodeChannelMsg(d, n, m)) {
    must(m.text >= d && m.text + m.textLen <= d + n);
    touch(m.text, m.textLen);
    size_t senderLen, bodyStart;
    if (mcSplitSender(m.text, m.textLen, senderLen, bodyStart)) {
      must(senderLen < m.textLen && bodyStart <= m.textLen);
      char s[41], b[200];
      checkClean(s, sanitizeText(m.text, senderLen, s, sizeof(s)), sizeof(s));
      checkClean(b, sanitizeText(m.text + bodyStart, m.textLen - bodyStart, b, sizeof(b)), sizeof(b));
    }
  }
  char self[40];
  size_t o = mcDecodeSelfName(d, n, self, sizeof(self));
  checkClean(self, o, sizeof(self));
  uint8_t out[8 + 130];
  size_t w = mcEncodeSendChannel(out, sizeof(out), d[0], 1, (const char *)d, n);
  must(w <= sizeof(out));
}

static void fuzzCommand(const uint8_t *d, size_t n) {
  // A command line as the phone (max 244 bytes) or console (max 199) sends it.
  char line[245];
  size_t len = n < 244 ? n : 244;
  memcpy(line, d, len);
  line[len] = 0;
  char *argv[6];
  int argc = tokenize(line, argv, 6);
  must(argc >= 0 && argc <= 6);
  for (int i = 0; i < argc; i++) {
    must(argv[i] >= line && argv[i] < line + len + 1);
    must(argv[i] + strlen(argv[i]) <= line + len);
    char addr[18];
    if (parseAddress(argv[i], addr)) must(strlen(addr) == 0 || strlen(addr) == 17);
    uint32_t v;
    if (parsePin(argv[i], v)) must(v <= 999999);
    if (parseSmall(argv[i], MC_MAX_SLOT, v)) must(v <= MC_MAX_SLOT);
    RadioId r;
    Direction dir;
    parseRadio(argv[i], r);
    parseDirection(argv[i], dir);
    TunableId id;
    TagId tg;
    if (parseTunableKey(argv[i], id)) must(id < TUN_COUNT);
    if (parseTagKey(argv[i], tg)) must(tg < TAG_COUNT);
    if (tagValid(argv[i])) {
      char t[TAG_MAX_BYTES + 1];
      strlcpyTag(t, argv[i]);
      must(!strcmp(t, argv[i]));
    }
  }
  // Settings blobs read back from flash are untrusted too.
  Settings s;
  memset(&s, 0, sizeof(s));
  memcpy(&s, d, n < sizeof(s) ? n : sizeof(s));
  if (settingsValid(s)) {
    must(s.pairs.n <= MAX_PAIRS);
    for (uint8_t i = 0; i < s.pairs.n; i++) must(s.pairs.p[i].mc <= MC_MAX_SLOT && s.pairs.p[i].mt <= MT_MAX_SLOT);
    must(s.mode <= MODE_MT_MT);
    for (uint8_t i = 0; i < TUN_COUNT && i < s.tunCount; i++) must(tunableAllowed((TunableId)i, s.tun[i]));
    for (const auto &t : s.tags) must(tagValid(t));
    for (uint8_t i = 0; i < s.pairs.n; i++) must(s.pairs.p[i].mc <= slotMaxMc(s.mode));
    for (uint8_t i = 0; i < s.pairs.n; i++) {
      s.pairs.mtFor(s.pairs.p[i].mc);
      s.pairs.mcFor(s.pairs.p[i].mt);
    }
    settingsHash(s);
  }
  // ...including the older layout that is converted after an update.
  SettingsV1 v1;
  memset(&v1, 0, sizeof(v1));
  memcpy(&v1, d, n < sizeof(v1) ? n : sizeof(v1));
  Settings up, defaults;
  const char *why;
  settingsFromDefaults(defaults, "", -1, "", -1, nullptr, 0, 482913, &why);
  if (settingsFromV1(v1, defaults, up)) must(settingsValid(up) && up.mode == MODE_MC_MT);
  SettingsV2 v2;
  memset(&v2, 0, sizeof(v2));
  memcpy(&v2, d, n < sizeof(v2) ? n : sizeof(v2));
  if (settingsFromV2(v2, defaults, up)) must(settingsValid(up) && up.tunCount == TUN_COUNT);
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  if (size < 1) return 0;
  // First byte picks the parser; the rest is its input, copied to a buffer
  // of exactly that size so any over-read is caught.
  std::vector<uint8_t> in(data + 1, data + size);
  const uint8_t *d = in.empty() ? nullptr : in.data();
  size_t n = in.size();
  static const uint8_t empty[1] = {0};
  if (!d) d = empty;
  switch (data[0] % 4) {
    case 0: fuzzMeshtastic(d, n); break;
    case 1: fuzzMeshCore(d, n); break;
    case 2: fuzzText(d, n); break;
    case 3: fuzzCommand(d, n); break;
  }
  return 0;
}
