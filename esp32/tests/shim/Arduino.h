// Minimal stand-ins for the Arduino-ESP32 calls meshbridge_esp32.ino uses, so
// the whole sketch can be built and driven on a PC under sanitizers
// (esp32/tests/soak_uart_sketch.cpp). Not a general Arduino emulator.
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <deque>
#include <vector>

extern uint32_t g_fakeMillis;
inline uint32_t millis() { return g_fakeMillis; }
inline void delay(uint32_t ms) { g_fakeMillis += ms; }
uint32_t esp_random();

#define SERIAL_8N1 0
#define ESP_ARDUINO_VERSION_MAJOR 3

// strlcpy: glibc 2.38+ and macOS have it.

class HardwareSerial {
 public:
  std::deque<uint8_t> rx;     // bytes the "radio" sends us
  std::vector<uint8_t> tx;    // bytes we sent
  bool quiet = true;
  void begin(long, int = 0, int = -1, int = -1) {}
  int available() { return (int)rx.size(); }
  int read() { if (rx.empty()) return -1; uint8_t b = rx.front(); rx.pop_front(); return b; }
  size_t write(uint8_t b) { tx.push_back(b); if (tx.size() > 65536) tx.clear(); return 1; }
  size_t write(const uint8_t *d, size_t n) { for (size_t i = 0; i < n; i++) write(d[i]); return n; }
  void println(const char *s) { if (!quiet) puts(s); }
  int printf(const char *fmt, ...) __attribute__((format(printf, 2, 3))) {
    char buf[512];
    va_list ap; va_start(ap, fmt); int n = vsnprintf(buf, sizeof(buf), fmt, ap); va_end(ap);
    if (!quiet) fputs(buf, stdout);
    return n;
  }
};
extern HardwareSerial Serial, Serial1, Serial2;

struct FakeEsp {
  uint32_t getFreeHeap() { return 200000; }
  uint32_t getMinFreeHeap() { return 150000; }
};
extern FakeEsp ESP;
