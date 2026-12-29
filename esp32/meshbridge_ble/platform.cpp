// platform.cpp: board-specific pieces behind platform.h. One branch per chip
// family; the rest of the sketch never uses chip APIs directly.

#include "platform.h"

// ===========================================================================
#if PLATFORM_ESP32
// ===========================================================================
#include <Preferences.h>
#include <esp_task_wdt.h>
#include <esp_system.h>

static Preferences s_prefs;
static portMUX_TYPE s_lock = portMUX_INITIALIZER_UNLOCKED;

// A reboot we ask for leaves its reason in RTC memory, which survives a
// software restart but not a power loss; the chip itself knows the rest.
static const uint32_t REBOOT_MAGIC = 0x4D425254;  // "MBRT"
RTC_NOINIT_ATTR static uint32_t s_rebootMagic;
RTC_NOINIT_ATTR static char s_rebootWhy[16];
static char s_bootReasonBuf[16];
static const char *s_bootReason = "other";

static void noteBootReason() {
  const esp_reset_reason_t r = esp_reset_reason();
  const bool ours = r == ESP_RST_SW && s_rebootMagic == REBOOT_MAGIC;
  s_rebootMagic = 0;
  if (ours) {
    s_rebootWhy[sizeof(s_rebootWhy) - 1] = 0;
    strlcpy(s_bootReasonBuf, s_rebootWhy, sizeof(s_bootReasonBuf));
    s_bootReason = s_bootReasonBuf;
    return;
  }
  switch (r) {
    case ESP_RST_POWERON: s_bootReason = "power_on"; break;
    case ESP_RST_BROWNOUT: s_bootReason = "power_dip"; break;
    case ESP_RST_TASK_WDT:
    case ESP_RST_INT_WDT:
    case ESP_RST_WDT: s_bootReason = "watchdog"; break;
    case ESP_RST_PANIC: s_bootReason = "crash"; break;
    case ESP_RST_SW: s_bootReason = "restart"; break;
    default: s_bootReason = "other"; break;
  }
}

const char *hwChipName() { return CONFIG_IDF_TARGET; }

void hwBegin() {
  s_prefs.begin("meshbridge", false);
  noteBootReason();
}

uint32_t hwRandom() { return esp_random(); }

void hwWatchdogBegin(uint32_t seconds) {
#if ESP_ARDUINO_VERSION_MAJOR >= 3
  esp_task_wdt_config_t wdt = {.timeout_ms = seconds * 1000, .idle_core_mask = 0, .trigger_panic = true};
  esp_task_wdt_reconfigure(&wdt);
#else
  esp_task_wdt_init(seconds, true);
#endif
  esp_task_wdt_add(NULL);
}

void hwWatchdogFeed() { esp_task_wdt_reset(); }

uint32_t hwFreeHeap() { return ESP.getFreeHeap(); }
uint32_t hwMinFreeHeap() { return ESP.getMinFreeHeap(); }

void hwIdBytes(uint8_t out[2]) {
  uint64_t mac = ESP.getEfuseMac();
  out[0] = (uint8_t)((mac >> 32) & 0xFF);
  out[1] = (uint8_t)((mac >> 40) & 0xFF);
}

void hwRestart(const char *why) {
  strlcpy(s_rebootWhy, why, sizeof(s_rebootWhy));
  s_rebootMagic = REBOOT_MAGIC;
  ESP.restart();
  for (;;) {}
}

const char *hwBootReason() { return s_bootReason; }

bool hwLoadSettings(void *dst, size_t len) {
  return s_prefs.getBytesLength("cfg") == len && s_prefs.getBytes("cfg", dst, len) == len;
}
void hwSaveSettings(const void *src, size_t len) { s_prefs.putBytes("cfg", src, len); }
void hwEraseSettings() {
  s_prefs.remove("cfg");
  s_prefs.remove("pkfail");
  hwEraseScreen();
}

bool hwLoadScreen(void *dst, size_t len) {
  return s_prefs.getBytesLength("screen") == len && s_prefs.getBytes("screen", dst, len) == len;
}
void hwSaveScreen(const void *src, size_t len) { s_prefs.putBytes("screen", src, len); }
void hwEraseScreen() { s_prefs.remove("screen"); }

uint8_t hwLoadPairFailures() { return s_prefs.getUChar("pkfail", 0); }
void hwSavePairFailures(uint8_t n) {
  if (s_prefs.getUChar("pkfail", 0) != n) s_prefs.putUChar("pkfail", n);
}

void hwLock() { portENTER_CRITICAL(&s_lock); }
void hwUnlock() { portEXIT_CRITICAL(&s_lock); }

void hwButtonBegin(int pin) {
#if CONFIG_IDF_TARGET_ESP32
  // GPIO 34-39 have no internal pull-up; boards with a button there bring their own.
  if (pin >= 34) { pinMode(pin, INPUT); return; }
#endif
  pinMode(pin, INPUT_PULLUP);
}
bool hwButtonPressed(int pin) { return digitalRead(pin) == LOW; }

// ===========================================================================
#elif PLATFORM_NRF52840
// ===========================================================================
// n-able core: FreeRTOS + NimBLE (host and controller) on the nRF52840, no
// SoftDevice. The Adafruit UF2 bootloader stays as it is.
#include <EEPROM.h>  // brings the core's flash record store (FCStore)
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include "chacha_rng.h"

static ChaChaRng s_rng;
static uint32_t s_wdtFeedMask = 0;
static const char *s_bootReason = "other";

// Settings: one record in the core's flash store (the two flash pages the
// core reserves for user data, next to the Bluetooth bond pages).
static EEPROMStoreCBs s_storeCallbacks;
static FCStore *s_store = nullptr;
static const uint32_t SETTINGS_RECORD = 0x4D420001;       // "MB" record 1
static const uint32_t PAIR_FAILURES_RECORD = 0x4D420002;  // "MB" record 2

// Reboot reasons we leave for the next start, in GPREGRET2: a register that
// keeps its value through a software reset and is cleared by power loss.
// (The Adafruit bootloader only uses GPREGRET, never GPREGRET2.)
static const char *const REBOOT_WORDS[] = {"restart", "recovery", "low_memory"};
static const uint8_t REBOOT_TAG = 0xB0;

static void noteBootReason() {
  const uint32_t r = getResetReason();  // RESETREAS, saved and cleared by the core at startup
  const uint8_t tag = (uint8_t)NRF_POWER->GPREGRET2;
  NRF_POWER->GPREGRET2 = 0;
  const uint8_t idx = tag & 0x0F;
  const bool ours = (tag & 0xF0) == REBOOT_TAG && idx < sizeof(REBOOT_WORDS) / sizeof(REBOOT_WORDS[0]);
  if (r & POWER_RESETREAS_DOG_Msk) s_bootReason = "watchdog";
  else if (r & POWER_RESETREAS_LOCKUP_Msk) s_bootReason = "crash";
  else if ((r & POWER_RESETREAS_SREQ_Msk) && ours) s_bootReason = REBOOT_WORDS[idx];
  else if (r & POWER_RESETREAS_RESETPIN_Msk) s_bootReason = "reset_button";
  // A software reset we did not ask for: the core's fault handler, or the
  // UF2 bootloader starting new firmware after an update.
  else if (r & POWER_RESETREAS_SREQ_Msk) s_bootReason = "software_reset";
  // The nRF52840 cannot tell a power-on from a brown-out: both leave 0.
  else if (r == 0) s_bootReason = "power_on";
  else s_bootReason = "other";
}

// 32 bytes from the hardware random number generator. Only before
// NimBLEDevice::init(): after that the Bluetooth controller owns the RNG.
static void seedRandom() {
  uint8_t seed[32];
  NRF_RNG->CONFIG = RNG_CONFIG_DERCEN_Enabled << RNG_CONFIG_DERCEN_Pos;  // bias correction
  NRF_RNG->EVENTS_VALRDY = 0;
  NRF_RNG->TASKS_START = 1;
  for (size_t i = 0; i < sizeof(seed); i++) {
    while (!NRF_RNG->EVENTS_VALRDY) {}
    NRF_RNG->EVENTS_VALRDY = 0;
    seed[i] = (uint8_t)NRF_RNG->VALUE;
  }
  NRF_RNG->TASKS_STOP = 1;
  s_rng.seed(seed);
  memset(seed, 0, sizeof(seed));
}

const char *hwChipName() { return "nrf52840"; }

void hwBegin() {
  seedRandom();
  static FCStore store(&s_storeCallbacks, flash_get_page_size());
  store.begin();
  s_store = &store;
  noteBootReason();
}

uint32_t hwRandom() {
  // Called from loop() and from Bluetooth callbacks: keep the generator's
  // state change atomic. One ChaCha block takes a few microseconds.
  taskENTER_CRITICAL();
  uint32_t v = s_rng.next();
  taskEXIT_CRITICAL();
  return v;
}

void hwWatchdogBegin(uint32_t seconds) {
  if (NRF_WDT->RUNSTATUS) {
    // Already started (by a bootloader or a core option) and it cannot be
    // reconfigured until the next reset: feed whatever it watches.
    s_wdtFeedMask = NRF_WDT->RREN;
    return;
  }
  // Keep counting while the CPU sleeps (a stuck loop() that only waits must
  // still trigger it); pause while a debugger halts the CPU.
  NRF_WDT->CONFIG = (WDT_CONFIG_HALT_Pause << WDT_CONFIG_HALT_Pos) | (WDT_CONFIG_SLEEP_Run << WDT_CONFIG_SLEEP_Pos);
  NRF_WDT->CRV = seconds * 32768 - 1;
  // The core's idle task writes RR[0] all the time; we only enable RR[1],
  // which only loop() feeds, so a stuck loop() resets the chip.
  NRF_WDT->RREN = WDT_RREN_RR1_Msk;
  NRF_WDT->TASKS_START = 1;
  s_wdtFeedMask = WDT_RREN_RR1_Msk;
}

void hwWatchdogFeed() {
  for (int i = 0; i < 8; i++)
    if (s_wdtFeedMask & (1u << i)) NRF_WDT->RR[i] = WDT_RR_RR_Reload;
}

uint32_t hwFreeHeap() { return (uint32_t)xPortGetFreeHeapSize(); }
uint32_t hwMinFreeHeap() { return (uint32_t)xPortGetMinimumEverFreeHeapSize(); }

void hwIdBytes(uint8_t out[2]) {
  // The low bytes of the chip's Bluetooth address, as a phone shows them last.
  const uint32_t a = NRF_FICR->DEVICEADDR[0];
  out[0] = (uint8_t)(a >> 8);
  out[1] = (uint8_t)a;
}

void hwRestart(const char *why) {
  uint8_t idx = 0;
  for (uint8_t i = 0; i < sizeof(REBOOT_WORDS) / sizeof(REBOOT_WORDS[0]); i++)
    if (strcmp(why, REBOOT_WORDS[i]) == 0) idx = i;
  NRF_POWER->GPREGRET2 = REBOOT_TAG | idx;
  NVIC_SystemReset();
  for (;;) {}
}

const char *hwBootReason() { return s_bootReason; }

bool hwLoadSettings(void *dst, size_t len) {
  if (!s_store) return false;
  FCStoreDesc *d = s_store->find(SETTINGS_RECORD);
  if (!d || d->getByteLength() != len) return false;
  return s_store->read(SETTINGS_RECORD, (uint8_t *)dst, (uint16_t)len);
}

void hwSaveSettings(const void *src, size_t len) {
  if (!s_store) return;
  if (!s_store->write(SETTINGS_RECORD, (uint8_t *)src, (uint16_t)len)) {
    s_store->defrag();  // store full of old copies: compact and retry once
    s_store->write(SETTINGS_RECORD, (uint8_t *)src, (uint16_t)len);
  }
}

// A single 0 byte deletes a record.
static void eraseRecord(uint32_t id) {
  if (!s_store || !s_store->find(id)) return;
  uint8_t zero = 0;
  s_store->write(id, &zero, 1);
}

void hwEraseSettings() {
  eraseRecord(SETTINGS_RECORD);
  eraseRecord(PAIR_FAILURES_RECORD);
}

// Stored as one 32-bit word (records are word-sized); no record = 0.
uint8_t hwLoadPairFailures() {
  if (!s_store) return 0;
  FCStoreDesc *d = s_store->find(PAIR_FAILURES_RECORD);
  uint32_t n = 0;
  if (!d || d->getByteLength() != sizeof(n) || !s_store->read(PAIR_FAILURES_RECORD, (uint8_t *)&n, sizeof(n)))
    return 0;
  return n > 255 ? 255 : (uint8_t)n;
}

void hwSavePairFailures(uint8_t count) {
  if (!s_store || hwLoadPairFailures() == count) return;
  if (count == 0) { eraseRecord(PAIR_FAILURES_RECORD); return; }
  uint32_t n = count;
  if (!s_store->write(PAIR_FAILURES_RECORD, (uint8_t *)&n, sizeof(n))) {
    s_store->defrag();
    s_store->write(PAIR_FAILURES_RECORD, (uint8_t *)&n, sizeof(n));
  }
}

void hwLock() { taskENTER_CRITICAL(); }
void hwUnlock() { taskEXIT_CRITICAL(); }

// Buttons by GPIO number (port * 32 + pin), straight on the GPIO registers,
// so the numbers do not depend on the Arduino board variant's pin map.
static NRF_GPIO_Type *gpioPort(int pin) { return pin >= 32 ? NRF_P1 : NRF_P0; }

void hwButtonBegin(int pin) {
  if (pin < 0 || pin > 47) return;
  gpioPort(pin)->PIN_CNF[pin & 31] = (GPIO_PIN_CNF_DIR_Input << GPIO_PIN_CNF_DIR_Pos) |
                                     (GPIO_PIN_CNF_INPUT_Connect << GPIO_PIN_CNF_INPUT_Pos) |
                                     (GPIO_PIN_CNF_PULL_Pullup << GPIO_PIN_CNF_PULL_Pos);
}

bool hwButtonPressed(int pin) {
  if (pin < 0 || pin > 47) return false;
  return ((gpioPort(pin)->IN >> (pin & 31)) & 1u) == 0;
}

#endif
