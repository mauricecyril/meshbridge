// libFuzzer harness for the firmware-update protocol (ota_logic.h).
//   clang++ -g -O1 -fsanitize=fuzzer,address,undefined -I esp32/meshbridge_ble \
//     esp32/tests/fuzz_ota.cpp -o fuzz_ota && ./fuzz_ota -max_total_time=60
// First byte picks a target: command fields, or a stream of DATA packets
// fed to OtaReceiver and checked against a simple model of the image.
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "ota_logic.h"

static void fields(const uint8_t *d, size_t n) {
  char s[160];
  const size_t m = n < sizeof(s) - 1 ? n : sizeof(s) - 1;
  memcpy(s, d, m);
  s[m] = 0;
  uint8_t out[66];
  memset(out, 0xA5, sizeof(out));
  const size_t want = (d[0] % 65) + 1;
  if (otaParseHex(s, out, want)) {
    assert(strlen(s) == 2 * want);
    char back[2 * 66 + 1];
    otaToHex(out, want, back);
    for (size_t i = 0; i < 2 * want; i++) assert(back[i] == (s[i] | 0x20) || (s[i] >= '0' && s[i] <= '9' && back[i] == s[i]));
  } else {
    for (size_t i = 0; i < sizeof(out); i++) assert(out[i] == 0xA5);  // untouched on failure
  }
  assert(out[want] == 0xA5);  // never past n bytes
  uint32_t v = 0;
  const uint32_t maxv = 0x140000;
  if (otaParseSize(s, maxv, v)) assert(v >= 1 && v <= maxv);
  if (otaVersionValid(s)) {
    assert(strlen(s) <= OTA_VERSION_MAX);
    // ota.cpp builds the signed text in a 200-byte buffer with a board name
    // of up to 40 characters: every valid version must fit.
    char desc[200];
    const char board[] = "BOARD_NAME_THAT_IS_FORTY_CHARACTERS_LONG";
    static_assert(sizeof(board) - 1 == 40, "40 chars");
    char hex[65];
    memset(hex, 'a', 64);
    hex[64] = 0;
    assert(otaDescriptor(desc, sizeof(desc), board, s, 0xFFFFFFFFu, hex) > 0);
  }
}

static void stream(const uint8_t *d, size_t n) {
  if (n < 4) return;
  const uint32_t size = 1 + ((uint32_t)d[0] | (uint32_t)d[1] << 8) % 4000;
  d += 2;
  n -= 2;
  OtaReceiver rx;
  rx.begin(size);
  static uint8_t image[4096];
  uint32_t written = 0;
  while (n >= 3) {
    // packet: [len][offset delta][kind] then bytes taken from the input
    const size_t len = d[0] % 250;
    const uint8_t kind = d[1] % 4;
    const uint8_t delta = d[2];
    d += 3;
    n -= 3;
    uint8_t pkt[4 + 256];
    uint32_t off = kind == 0 ? rx.next : kind == 1 ? rx.next - delta : kind == 2 ? rx.next + delta : (uint32_t)delta << 24 | delta;
    pkt[0] = off;
    pkt[1] = off >> 8;
    pkt[2] = off >> 16;
    pkt[3] = off >> 24;
    const size_t take = len < n ? len : n;
    memcpy(pkt + 4, d, take);
    d += take;
    n -= take;
    uint32_t o;
    const uint8_t *data;
    size_t dl;
    if (!otaSplitData(pkt, 4 + take, o, data, dl)) {
      assert(take == 0);
      continue;
    }
    assert(o == off && dl == take && data == pkt + 4);
    const uint32_t before = rx.next;
    switch (rx.classify(o, dl)) {
      case OtaReceiver::INVALID:
        assert(dl == 0 || dl > OTA_CHUNK_BYTES || (uint64_t)o + dl > rx.size);
        return;  // the bridge aborts
      case OtaReceiver::DUPLICATE:
        assert(o < rx.next);
        rx.duplicate();
        break;
      case OtaReceiver::GAP:
        assert(o > rx.next);
        rx.gap();
        break;
      case OtaReceiver::WRITE:
        assert(o == written && o + dl <= size && dl <= OTA_CHUNK_BYTES);
        memcpy(image + written, data, dl);
        written += (uint32_t)dl;
        rx.wrote(dl);
        assert(rx.next == before + dl);
        break;
    }
    assert(rx.next == written && rx.next <= rx.size && rx.acked <= rx.next);
    assert(rx.complete() == (written == size));
  }
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *d, size_t n) {
  if (n < 2) return 0;
  if (d[0] & 1) fields(d + 1, n - 1);
  else stream(d + 1, n - 1);
  return 0;
}
