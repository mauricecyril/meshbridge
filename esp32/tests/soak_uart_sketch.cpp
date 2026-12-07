// Long-running host test ("soak") of the whole wired ESP32 sketch,
// esp32/meshbridge_esp32/meshbridge_esp32.ino, under address and
// undefined-behaviour sanitizers. Fake radios feed it a mix of valid traffic
// (channel messages on both meshes, node info, config downloads, reboots)
// and garbage (random bytes, cut-off frames, bogus lengths) for a few
// simulated days, and every frame the sketch sends back is checked:
//   g++ -std=c++17 -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all
//       -I esp32/tests/shim -I esp32/meshbridge_esp32 esp32/tests/soak_uart_sketch.cpp
//       -o /tmp/soak && /tmp/soak [iterations]
// What it cannot show: real UART timing, real radio firmware behaviour, and
// heap use by the ESP32 core itself (the sketch allocates nothing after setup).
#include "Arduino.h"
#include "esp_task_wdt.h"

uint32_t g_fakeMillis = 0;
HardwareSerial Serial, Serial1, Serial2;
FakeEsp ESP;
static uint64_t s_rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd() {
  s_rng ^= s_rng << 13; s_rng ^= s_rng >> 7; s_rng ^= s_rng << 17;
  return (uint32_t)(s_rng >> 16);
}
uint32_t esp_random() { return rnd(); }

#include "../meshbridge_esp32/meshbridge_esp32.ino"

#include <cstdlib>
#include <string>

static void must(bool ok, const char *what) {
  if (!ok) { fprintf(stderr, "FAIL: %s\n", what); abort(); }
}

// ---- fake radio traffic ------------------------------------------------------
static void mcFrame(const std::vector<uint8_t> &payload) {
  Serial2.rx.push_back('>');
  Serial2.rx.push_back(payload.size() & 0xFF);
  Serial2.rx.push_back(payload.size() >> 8);
  for (uint8_t b : payload) Serial2.rx.push_back(b);
}
static void mtFrame(const uint8_t *d, size_t n) {
  Serial1.rx.push_back(0x94); Serial1.rx.push_back(0xC3);
  Serial1.rx.push_back((uint8_t)(n >> 8)); Serial1.rx.push_back((uint8_t)n);
  for (size_t i = 0; i < n; i++) Serial1.rx.push_back(d[i]);
}

static std::string randomText(size_t maxLen) {
  static const char *pieces[] = {"hello", " ", "world", "\xC3\xA9", "\xF0\x9F\x98\x80", "\xE2\x80\xAE", "\n",
                                 "[MC]", "\x1B[31m", "\xC2\x9B", "\xFF", "\xE2\x80", ": ", "\0x"};
  std::string s;
  size_t n = rnd() % maxLen;
  while (s.size() < n) s += pieces[rnd() % (sizeof(pieces) / sizeof(pieces[0]))];
  return s;
}

static void feedMeshCore() {
  std::vector<uint8_t> f;
  switch (rnd() % 8) {
    case 0: case 1: case 2: {  // channel message, v2 or v3
      std::string t = randomText(220);
      if (rnd() % 2) { f = {MC_RESP_CHANNEL_MSG, (uint8_t)(rnd() % 3), 0, 0, 1, 2, 3, 4}; }
      else { f = {MC_RESP_CHANNEL_MSG_V3, 0, 0, 0, (uint8_t)(rnd() % 3), 0, 0, 1, 2, 3, 4}; }
      f.insert(f.end(), t.begin(), t.end());
      break;
    }
    case 3: f = {MC_RESP_NO_MORE_MSGS}; break;
    case 4: f = {MC_RESP_CURR_TIME, 0x00, 0x10, 0x5E, 0x66}; break;
    case 5: {
      f.assign(58, 0); f[0] = MC_RESP_SELF_INFO;
      std::string t = randomText(40);
      f.insert(f.end(), t.begin(), t.end());
      break;
    }
    case 6: f = {MC_PUSH_MSG_WAITING}; break;
    default:  // garbage, cut-off frames, bogus lengths
      for (int i = rnd() % 40; i > 0; i--) Serial2.rx.push_back((uint8_t)rnd());
      return;
  }
  mcFrame(f);
}

static void feedMeshtastic() {
  uint8_t buf[600], pkt[400], data[300], inner[120];
  switch (rnd() % 8) {
    case 0: case 1: case 2: {  // text packet
      std::string t = randomText(260);
      PbWriter d(data, sizeof(data));
      d.uvarint(1, 1);
      d.bytes(2, (const uint8_t *)t.data(), t.size());
      PbWriter m(pkt, sizeof(pkt));
      m.fixed32(1, 0x1000 + rnd() % 50);
      m.fixed32(2, rnd() % 5 ? MT_BROADCAST : 0x1234);
      m.uvarint(3, rnd() % 3);
      m.bytes(4, data, d.len);
      PbWriter w(buf, sizeof(buf));
      w.bytes(2, pkt, m.len);
      if (d.ok && m.ok && w.ok) mtFrame(buf, w.len);
      break;
    }
    case 3: {  // node info with a random short name
      std::string name = randomText(30);
      PbWriter u(inner, sizeof(inner));
      u.bytes(3, (const uint8_t *)name.data(), name.size());
      PbWriter n(pkt, sizeof(pkt));
      n.uvarint(1, 0x1000 + rnd() % 200);
      n.bytes(2, inner, u.len);
      PbWriter w(buf, sizeof(buf));
      w.bytes(4, pkt, n.len);
      if (u.ok && n.ok && w.ok) mtFrame(buf, w.len);
      break;
    }
    case 4: {  // config complete: usually for our request, sometimes stale
      PbWriter w(buf, sizeof(buf));
      w.uvarint(7, rnd() % 4 ? mtNonce : rnd());
      mtFrame(buf, w.len);
      break;
    }
    case 5: {  // my_info, or a reboot notice
      PbWriter w(buf, sizeof(buf));
      if (rnd() % 4) { PbWriter m(inner, sizeof(inner)); m.uvarint(1, 0x1001); w.bytes(3, inner, m.len); }
      else w.uvarint(8, 1);
      mtFrame(buf, w.len);
      break;
    }
    default:
      for (int i = rnd() % 60; i > 0; i--) Serial1.rx.push_back((uint8_t)rnd());
      return;
  }
}

// ---- checks on what the sketch transmits -------------------------------------
static size_t s_mcTexts = 0, s_mtTexts = 0;

static void checkText(const uint8_t *t, size_t n, const char *tag, size_t max) {
  must(n <= max, "relayed text within budget");
  must(n >= strlen(tag) && memcmp(t, tag, strlen(tag)) == 0, "relayed text carries the bridge tag");
  for (size_t i = 0; i < n;) {
    uint32_t cp;
    size_t len = utf8Decode(t + i, n - i, cp);
    must(len > 0, "relayed text is valid UTF-8");
    must(!isControl(cp) && !isInvisibleOrBidi(cp), "relayed text has no control or bidi characters");
    i += len;
  }
}

static void drainMeshCoreTx() {
  auto &tx = Serial2.tx;
  size_t i = 0;
  while (i < tx.size()) {
    must(tx[i] == '<' && i + 3 <= tx.size(), "MeshCore frame start");
    size_t n = tx[i + 1] | (tx[i + 2] << 8);
    must(i + 3 + n <= tx.size() && n > 0, "MeshCore frame length");
    const uint8_t *f = &tx[i + 3];
    if (f[0] == MC_CMD_SEND_CHANNEL_MSG) {
      must(n >= 7, "send frame header");
      checkText(f + 7, n - 7, TAG_FROM_MT, MAX_BYTES_MC);
      s_mcTexts++;
    }
    i += 3 + n;
  }
  tx.clear();
}

static void drainMeshtasticTx() {
  auto &tx = Serial1.tx;
  size_t i = 0;
  while (i < tx.size()) {
    must(i + 4 <= tx.size() && tx[i] == 0x94 && tx[i + 1] == 0xC3, "Meshtastic frame start");
    size_t n = (tx[i + 2] << 8) | tx[i + 3];
    must(n > 0 && n <= 512 && i + 4 + n <= tx.size(), "Meshtastic frame length");
    const uint8_t *p = &tx[i + 4], *end = p + n;
    PbField f;
    while (pbNext(p, end, f)) {
      if (f.num != 1 || f.type != 2) continue;  // ToRadio.packet
      const uint8_t *q = f.data, *qe = f.data + f.len;
      PbField g;
      while (pbNext(q, qe, g)) {
        if (g.num == 2) must(g.val == MT_BROADCAST, "only broadcasts are sent");
        if (g.num != 4 || g.type != 2) continue;
        const uint8_t *r = g.data, *re = g.data + g.len;
        PbField h;
        while (pbNext(r, re, h))
          if (h.num == 2 && h.type == 2) { checkText(h.data, h.len, TAG_FROM_MC, MAX_BYTES_MT); s_mtTexts++; }
      }
    }
    must(p == end, "Meshtastic frame parses completely");
    i += 4 + n;
  }
  tx.clear();
}

int main(int argc, char **argv) {
  long iterations = argc > 1 ? atol(argv[1]) : 2000000;
  setup();
  for (long it = 0; it < iterations; it++) {
    if (rnd() % 3 == 0) feedMeshCore();
    if (rnd() % 3 == 0) feedMeshtastic();
    g_fakeMillis += rnd() % 2000;  // ~1 s per pass on average: 2M passes = ~23 days
    loop();
    drainMeshCoreTx();
    drainMeshtasticTx();
    must(toMC.count <= Outbox::SLOTS && toMT.count <= Outbox::SLOTS, "queues bounded");
  }
  printf("soak ok: %ld passes, %.1f simulated days, %zu texts into MeshCore, %zu into Meshtastic\n", iterations,
         g_fakeMillis / 86400000.0, s_mcTexts, s_mtTexts);
  must(s_mcTexts > 100 && s_mtTexts > 100, "messages were relayed both ways");
  return 0;
}
