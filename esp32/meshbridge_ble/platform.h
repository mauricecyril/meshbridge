// platform.h: the few things that differ between the boards this sketch
// runs on. Everything else (Bluetooth via NimBLE-Arduino, relay rules,
// settings, phone control) is the same code on every board.
//
//   ESP32-S3 / ESP32   Arduino core "esp32" by Espressif (3.x)
//   nRF52840           Arduino core "n-able" by h2zero (0.4.x), which runs the
//                      same NimBLE stack instead of Nordic's SoftDevice
//
// Implemented in platform.cpp. To port the bridge to another chip that
// NimBLE-Arduino supports, add a branch there and in this file's
// PLATFORM_* section.
#pragma once
#include <Arduino.h>

#if defined(ESP_PLATFORM)
#define PLATFORM_ESP32 1
#elif defined(NRF52840_XXAA)
#define PLATFORM_NRF52840 1
#else
#error "meshbridge_ble builds for ESP32 (esp32 core) or nRF52840 (n-able core). See docs/nrf52840.md."
#endif

// Short chip name, sent to the app in the "hello" line ("esp32s3", "nrf52840").
const char *hwChipName();

// Call first thing in setup(), before Bluetooth starts (seeds the random
// number generator from hardware on nRF52840, opens settings storage).
void hwBegin();

// 32 random bits from a cryptographically strong source.
uint32_t hwRandom();

// Hardware watchdog: the chip resets if hwWatchdogFeed() is not called for
// this long.
void hwWatchdogBegin(uint32_t seconds);
void hwWatchdogFeed();

// Free heap now, and the lowest it has been since boot (bytes).
uint32_t hwFreeHeap();
uint32_t hwMinFreeHeap();

// Two bytes unique to this chip, for the "MeshBridge-xxxx" name.
void hwIdBytes(uint8_t out[2]);

// Restart, leaving `why` (one word, see bridgeReboot) for hwBootReason()
// after the restart. Does not return.
void hwRestart(const char *why);

// Why the chip last started: power_on, power_dip, watchdog, crash,
// software_reset, reset_button, other, or the word given to hwRestart().
const char *hwBootReason();

// Settings blob in flash. hwLoadSettings returns true only if exactly `len`
// bytes were stored.
bool hwLoadSettings(void *dst, size_t len);
void hwSaveSettings(const void *src, size_t len);
void hwEraseSettings();

// Failed phone pairings since the last successful one (see
// PAIRING_MAX_FAILURES in settings.h). Kept in flash, so a restart does
// not give an attacker new tries. 0 when never saved.
uint8_t hwLoadPairFailures();
void hwSavePairFailures(uint8_t n);

#if PLATFORM_ESP32
// The screen somebody wired to the board (ScreenConfig in screen_config.h),
// apart from the other settings: only ESP32 boards can have one.
bool hwLoadScreen(void *dst, size_t len);
void hwSaveScreen(const void *src, size_t len);
void hwEraseScreen();
#endif

// Short critical section for data shared between the Bluetooth task and loop().
void hwLock();
void hwUnlock();

// Push button to GND (internal pull-up). Pin number: ESP32 GPIO number; on
// nRF52840 the chip's GPIO number, port * 32 + pin (P1.10 = 42).
void hwButtonBegin(int pin);
bool hwButtonPressed(int pin);

// Bluetooth transmit power in dBm (the radios are usually next to the bridge).
#if PLATFORM_NRF52840
static const int8_t HW_TX_POWER_DBM = 8;  // nRF52840 maximum
#else
static const int8_t HW_TX_POWER_DBM = 9;
#endif
