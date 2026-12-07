// ota_logic.h: the plain C++ parts of firmware updates over Bluetooth, kept
// free of chip APIs so the host tests (esp32/tests) can run them with
// sanitizers. ota.cpp does the flash writing, hashing and signature check.
//
// How an update travels (details and diagrams in docs/firmware-updates.md):
//
//   phone                                   bridge
//   "ota begin <size> <sha256> <version>" ->  checks size, opens the spare
//                                             app slot      <- "ok ota begin chunk=240 window=8"
//   "ota sig <r||s hex>"                  ->  kept for the end  <- "ok ota sig"
//   DATA writes: [offset u32 LE][<=240 B] ->  written in order; every few
//                                             chunks            <- "ota ack <next offset>"
//                                             a lost chunk      <- "ota nak <expected offset>"
//   "ota end"                             ->  SHA-256 of what was written ==
//                                             announced? signature valid for
//                                             this board?   <- "ok ota end" (then reboots)
//
// The phone keeps at most `window` chunks in flight past the last ack and
// goes back to the bridge's offset after a nak or a quiet spell, so a chunk
// the bridge had to drop (full event queue) is simply sent again.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <stdio.h>

static const uint32_t OTA_CHUNK_BYTES = 240;   // data bytes per DATA write (plus the 4-byte offset)
static const uint32_t OTA_WINDOW_CHUNKS = 8;   // chunks the phone may send ahead of the last ack
static const uint32_t OTA_ACK_EVERY = 4;       // the bridge acks at least every this many chunks
static const size_t OTA_SHA256_HEX = 64;
static const size_t OTA_SIG_BYTES = 64;        // ECDSA P-256 signature as r || s, 32 bytes each
static const size_t OTA_VERSION_MAX = 31;

// Exactly 2*n hex digits -> n bytes. Upper or lower case. False on anything
// else, and then `out` is left untouched.
static inline int otaHexDigit(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

static inline bool otaParseHex(const char *s, uint8_t *out, size_t n) {
  if (!s || strlen(s) != 2 * n) return false;
  for (size_t i = 0; i < 2 * n; i++)
    if (otaHexDigit(s[i]) < 0) return false;
  for (size_t i = 0; i < n; i++) out[i] = (uint8_t)(otaHexDigit(s[2 * i]) << 4 | otaHexDigit(s[2 * i + 1]));
  return true;
}

static inline void otaToHex(const uint8_t *in, size_t n, char *out /* 2n+1 */) {
  static const char digits[] = "0123456789abcdef";
  for (size_t i = 0; i < n; i++) {
    out[2 * i] = digits[in[i] >> 4];
    out[2 * i + 1] = digits[in[i] & 15];
  }
  out[2 * n] = 0;
}

// Firmware versions are short words: 0.2.0, 0.2.0+g1a2b3c4, 0.3.0-rc1.
static inline bool otaVersionValid(const char *v) {
  if (!v) return false;
  const size_t n = strlen(v);
  if (n == 0 || n > OTA_VERSION_MAX) return false;
  for (size_t i = 0; i < n; i++) {
    const char c = v[i];
    const bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '.' ||
                    c == '-' || c == '+' || c == '_';
    if (!ok) return false;
  }
  return true;
}

// A decimal size, 1..maxValue, digits only (no sign, no spaces, no overflow).
static inline bool otaParseSize(const char *s, uint32_t maxValue, uint32_t &v) {
  if (!s || !s[0] || strlen(s) > 10) return false;
  uint64_t x = 0;
  for (const char *p = s; *p; p++) {
    if (*p < '0' || *p > '9') return false;
    x = x * 10 + (uint64_t)(*p - '0');
  }
  if (x == 0 || x > maxValue) return false;
  v = (uint32_t)x;
  return true;
}

// The text that the release signing key signs for one firmware image. The
// bridge rebuilds it from its own board name, so an image signed for another
// board is refused even though its signature is genuine.
// tools/sign-firmware.py writes exactly the same text.
static inline size_t otaDescriptor(char *out, size_t cap, const char *board, const char *version, uint32_t size,
                                   const char *sha256hex) {
  int n = snprintf(out, cap, "meshbridge-ota-v1\nboard=%s\nversion=%s\nsize=%u\nsha256=%s\n", board, version,
                   (unsigned)size, sha256hex);
  if (n < 0 || (size_t)n >= cap) return 0;
  return (size_t)n;
}

// True if the 65-byte public key is all zeros (no release signing key built
// in: then any image is accepted from the paired phone, see ota_key.h).
static inline bool otaKeyUnset(const uint8_t key[65]) {
  uint8_t acc = 0;
  for (int i = 0; i < 65; i++) acc |= key[i];
  return acc == 0;
}

// Receiver side of the DATA stream: decides what to do with each chunk.
struct OtaReceiver {
  enum Action : uint8_t {
    WRITE,      // the next expected chunk: write it, then call wrote()
    DUPLICATE,  // already have it (the phone went back): ignore; maybe re-ack
    GAP,        // a chunk before it is missing: ignore; nak (once) the expected offset
    INVALID,    // empty, too long, or past the end: abort
  };

  uint32_t size = 0;      // announced image size
  uint32_t next = 0;      // next expected offset == bytes written
  uint32_t acked = 0;     // offset last acked
  uint32_t nakedAt = 0xFFFFFFFF;    // `next` when we last sent a nak (one nak per gap)
  uint32_t reackedAt = 0xFFFFFFFF;  // `next` when we last re-acked a duplicate
  uint32_t chunksSinceAck = 0;

  void begin(uint32_t imageSize) {
    size = imageSize;
    next = 0;
    acked = 0;
    nakedAt = 0xFFFFFFFF;
    reackedAt = 0xFFFFFFFF;
    chunksSinceAck = 0;
  }

  Action classify(uint32_t offset, size_t len) const {
    if (len == 0 || len > OTA_CHUNK_BYTES) return INVALID;
    if ((uint64_t)offset + len > size) return INVALID;
    if (offset == next) return WRITE;
    if (offset < next) return DUPLICATE;
    return GAP;
  }

  // After a WRITE chunk was stored. Returns true if an ack should be sent now.
  bool wrote(size_t len) {
    next += (uint32_t)len;
    chunksSinceAck++;
    if (next == size || chunksSinceAck >= OTA_ACK_EVERY) {
      acked = next;
      chunksSinceAck = 0;
      return true;
    }
    return false;
  }

  // After a GAP chunk. Returns true if a nak should be sent (first one for this gap).
  bool gap() {
    if (nakedAt == next) return false;
    nakedAt = next;
    return true;
  }

  // After a DUPLICATE: re-ack so a phone that rewound too far catches up,
  // but only once per position.
  bool duplicate() {
    if (reackedAt == next) return false;
    reackedAt = next;
    acked = next;
    chunksSinceAck = 0;
    return true;
  }

  bool complete() const { return size && next == size; }
};

// Little-endian offset at the start of a DATA write.
static inline bool otaSplitData(const uint8_t *p, size_t n, uint32_t &offset, const uint8_t *&data, size_t &len) {
  if (!p || n < 5) return false;
  offset = (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
  data = p + 4;
  len = n - 4;
  return true;
}

// ESP32 app image header check (first bytes of an app .bin): magic 0xE9 and
// the chip id at byte 12 of the extended header. Chip ids: ESP32 0, S2 2,
// C3 5, S3 9, C2 12, C6 13, H2 16. esp_ota_end() checks this and more; this
// early check lets the bridge refuse a wrong image at the first chunk.
static inline bool otaEspHeaderOk(const uint8_t *p, size_t n, uint16_t expectedChipId) {
  if (n < 16) return false;
  if (p[0] != 0xE9) return false;
  const uint16_t chip = (uint16_t)(p[12] | (p[13] << 8));
  return chip == expectedChipId;
}
