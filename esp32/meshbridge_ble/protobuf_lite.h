// protobuf_lite.h: just enough protobuf to read and write the few Meshtastic
// fields meshbridge_esp32 needs, with no external library. Every length is
// checked against the buffer before it is used.
//
// Kept in a header because the Arduino build generates function prototypes
// at the top of the .ino, before any struct defined there.
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>

// --- minimal protobuf reading ------------------------------------------------
// A field: number, wire type, and either an integer value or a byte range.
struct PbField { uint32_t num; uint8_t type; uint64_t val; const uint8_t *data; size_t len; };

static inline bool pbVarint(const uint8_t *&p, const uint8_t *end, uint64_t &out) {
  out = 0;
  for (int shift = 0; shift < 64 && p < end; shift += 7) {
    uint8_t b = *p++;
    out |= (uint64_t)(b & 0x7F) << shift;
    if (!(b & 0x80)) return true;
  }
  return false;  // truncated or too long: treat the whole message as invalid
}

// Reads the next field; returns false at the end or on malformed input.
static inline bool pbNext(const uint8_t *&p, const uint8_t *end, PbField &f) {
  if (p >= end) return false;
  uint64_t key;
  if (!pbVarint(p, end, key)) return false;
  f.num = key >> 3; f.type = key & 7; f.val = 0; f.data = nullptr; f.len = 0;
  switch (f.type) {
    case 0: return pbVarint(p, end, f.val);
    case 1: if (end - p < 8) return false; memcpy(&f.val, p, 8); p += 8; return true;
    case 5: { if (end - p < 4) return false; uint32_t v; memcpy(&v, p, 4); f.val = v; p += 4; return true; }
    case 2: {
      uint64_t len;
      if (!pbVarint(p, end, len) || len > (uint64_t)(end - p)) return false;  // bounds check
      f.data = p; f.len = (size_t)len; p += len; return true;
    }
    default: return false;  // groups / unknown wire types are not used by Meshtastic
  }
}

// --- minimal protobuf writing ------------------------------------------------
struct PbWriter {
  uint8_t *buf; size_t cap; size_t len = 0; bool ok = true;
  PbWriter(uint8_t *b, size_t c) : buf(b), cap(c) {}
  void byte(uint8_t b) { if (len < cap) buf[len++] = b; else ok = false; }
  void varint(uint64_t v) { do { uint8_t b = v & 0x7F; v >>= 7; byte(v ? b | 0x80 : b); } while (v); }
  void tag(uint32_t num, uint8_t type) { varint((num << 3) | type); }
  void fixed32(uint32_t num, uint32_t v) { tag(num, 5); for (int i = 0; i < 4; i++) byte(v >> (8 * i)); }
  void uvarint(uint32_t num, uint64_t v) { tag(num, 0); varint(v); }
  void bytes(uint32_t num, const uint8_t *d, size_t n) { tag(num, 2); varint(n); for (size_t i = 0; i < n; i++) byte(d[i]); }
  void raw(const uint8_t *d, size_t n) { for (size_t i = 0; i < n; i++) byte(d[i]); }  // already-encoded fields
};

