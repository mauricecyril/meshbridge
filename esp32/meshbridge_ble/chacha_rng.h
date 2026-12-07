// chacha_rng.h: a small random number generator built on the ChaCha20 block
// function (RFC 8439), for boards whose hardware random number generator
// belongs to the Bluetooth stack once it runs (nRF52840 with NimBLE).
//
// It is seeded once at boot with 32 bytes from the hardware generator,
// before Bluetooth starts. Each output block uses a fresh counter value, and
// the key is replaced after every block ("fast key erasure"), so outputs that
// end up on the air (Meshtastic packet ids) do not reveal earlier or later
// outputs (passkeys).
//
// No Arduino dependencies: unit tested on the host (esp32/tests).
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>

static inline uint32_t chachaRotl(uint32_t v, int n) { return (v << n) | (v >> (32 - n)); }

#define CHACHA_QR(a, b, c, d)                     \
  a += b; d ^= a; d = chachaRotl(d, 16);          \
  c += d; b ^= c; b = chachaRotl(b, 12);          \
  a += b; d ^= a; d = chachaRotl(d, 8);           \
  c += d; b ^= c; b = chachaRotl(b, 7);

// The ChaCha20 block function: 32-byte key (8 words), block counter and
// 12-byte nonce (3 words) -> 64 bytes of key stream (16 words).
static inline void chacha20Block(const uint32_t key[8], uint32_t counter, const uint32_t nonce[3], uint32_t out[16]) {
  uint32_t in[16] = {0x61707865, 0x3320646e, 0x79622d32, 0x6b206574,
                     key[0], key[1], key[2], key[3], key[4], key[5], key[6], key[7],
                     counter, nonce[0], nonce[1], nonce[2]};
  uint32_t x[16];
  memcpy(x, in, sizeof(x));
  for (int i = 0; i < 10; i++) {
    CHACHA_QR(x[0], x[4], x[8], x[12]) CHACHA_QR(x[1], x[5], x[9], x[13])
    CHACHA_QR(x[2], x[6], x[10], x[14]) CHACHA_QR(x[3], x[7], x[11], x[15])
    CHACHA_QR(x[0], x[5], x[10], x[15]) CHACHA_QR(x[1], x[6], x[11], x[12])
    CHACHA_QR(x[2], x[7], x[8], x[13]) CHACHA_QR(x[3], x[4], x[9], x[14])
  }
  for (int i = 0; i < 16; i++) out[i] = x[i] + in[i];
}
#undef CHACHA_QR

class ChaChaRng {
 public:
  // seed: 32 bytes from a true random source.
  void seed(const uint8_t seed[32]) {
    memcpy(m_key, seed, 32);
    m_counter = 0;
    m_used = 16;  // no buffered output yet
    m_seeded = true;
  }
  bool seeded() const { return m_seeded; }

  // Mixes extra bytes into the key (e.g. a timer value); never hurts.
  void stir(uint32_t v) { m_key[m_counter % 8] ^= v; m_used = 16; }

  uint32_t next() {
    if (m_used >= 8) refill();
    return m_buf[m_used++];
  }

 private:
  // One block: words 0..7 are output, words 8..15 become the next key.
  void refill() {
    static const uint32_t nonce[3] = {0x6873656d, 0x64697262, 0x00006567};  // "meshbridge"
    uint32_t block[16];
    chacha20Block(m_key, m_counter++, nonce, block);
    memcpy(m_buf, block, 32);
    memcpy(m_key, block + 8, 32);
    memset(block, 0, sizeof(block));
    m_used = 0;
  }

  uint32_t m_key[8] = {};
  uint32_t m_buf[8] = {};
  uint32_t m_counter = 0;
  uint8_t m_used = 16;
  bool m_seeded = false;
};
