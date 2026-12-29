// Minimal stand-ins for what radios.cpp and control.cpp use from Arduino
// (esp32/tests/test_ble_links.cpp). Not a general Arduino emulator.
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

extern uint32_t g_fakeMillis;
inline uint32_t millis() { return g_fakeMillis; }
inline void delay(uint32_t ms) { g_fakeMillis += ms; }
struct FakeSerial { int available() { return 0; } int read() { return -1; } };
extern FakeSerial Serial;
