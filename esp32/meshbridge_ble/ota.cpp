// ota.cpp: firmware updates from the paired phone. See ota.h for the two
// ways (ESP32 writes the image itself, nRF52840 hands over to its
// bootloader) and ota_logic.h for the transfer protocol.
//
// Security (also in docs/security.md):
//   - Every "ota" command and every DATA write must come from the phone that
//     paired with the control passkey over an encrypted, authenticated link
//     (the characteristics require it, and control.cpp checks again). The
//     USB console can only confirm, abort or show the state.
//   - The image's SHA-256 is announced first and checked over every byte
//     actually written, before the bridge switches to it.
//   - With a release signing key in ota_key.h, the bridge also checks an
//     ECDSA P-256 signature over the board name, version, size and SHA-256,
//     so only images signed for this board install.
//   - ESP32: the bootloader's own image check runs too (esp_ota_end), and a
//     new image that is not confirmed in time, crashes or hangs is rolled
//     back by the bootloader.

#include "ota.h"
#include "config.h"
#include "ota_key.h"
#include "ota_logic.h"
#include "platform.h"
#include "settings.h"

#ifdef MB_BOARD_ID
static const char BOARD_ID[] = MB_BOARD_ID;
#elif defined(ARDUINO_BOARD)
static const char BOARD_ID[] = ARDUINO_BOARD;
#else
static const char BOARD_ID[] = "unknown";
#endif

const char *otaBoard() { return BOARD_ID; }

// --- Someone at the board -------------------------------------------------
// Unsigned updates (and every nRF52840 update) need a recent owner action,
// so a passkey alone can't replace the firmware. 0 = window closed.
static uint32_t s_ownerUntil = 0;

void otaOwnerPresent() {
  if (!OTA_OWNER_MINUTES) return;
  s_ownerUntil = (millis() + OTA_OWNER_MINUTES * 60000UL) | 1;
  out(TO_ALL, "log firmware updates allowed for %u minutes", (unsigned)OTA_OWNER_MINUTES);
}

static bool ownerRecent() {
  if (!OTA_OWNER_MINUTES) return true;
  if (s_ownerUntil && (int32_t)(s_ownerUntil - millis()) <= 0) s_ownerUntil = 0;
  return s_ownerUntil != 0;
}

static uint32_t ownerSecondsLeft() {
  return ownerRecent() && s_ownerUntil && OTA_OWNER_MINUTES ? (s_ownerUntil - millis()) / 1000 : 0;
}

// The owner was at the board when it started: switched on or reset by hand.
static void ownerAtBoot() {
  if (!strcmp(g_bootReason, "power_on") || !strcmp(g_bootReason, "reset_button")) otaOwnerPresent();
}

static const char OWNER_HINT[] =
    "err ota owner this bridge can't check a signature on this update, so someone must be at it: switch it "
    "off and on (or hold its pair button 1 s), then start the update within %u minutes";

// Tokens printed back to the phone must not contain spaces; ARDUINO_BOARD
// never does, and MB_BOARD_ID comes from our build scripts.

#if !ENABLE_BLE_CONTROL
// No phone link, no updates over Bluetooth.
void otaBegin() { (void)ownerAtBoot; (void)ownerSecondsLeft; (void)ownerRecent; (void)OWNER_HINT; }
void otaPoll(uint32_t) {}
void otaData(const Event &) {}
void otaPhoneGone() {}
void otaCommand(int, char **, uint8_t replyTo) { out(replyTo, "err ota updates need ENABLE_BLE_CONTROL"); }
void otaStatusLine(uint8_t) {}
const char *otaMode() { return "none"; }
int otaPercent() { return -1; }
uint32_t otaTrialSeconds() { return 0; }
bool otaSigned() { return false; }

// ===========================================================================
#elif PLATFORM_ESP32
// ===========================================================================
#include <esp_ota_ops.h>
#include <esp_partition.h>
#include <mbedtls/sha256.h>
#include <mbedtls/ecdsa.h>
#include <mbedtls/ecp.h>
#include <mbedtls/bignum.h>

// Arduino normally marks a new image as good as soon as it starts. Saying
// "later" keeps it on probation until otaConfirm(), so the bootloader can
// still roll back. (Called by the core before setup(), C linkage.)
extern "C" bool verifyRollbackLater() { return true; }

static const uint32_t DATA_TIMEOUT_MS = 30000;  // no data for this long: abort

static struct {
  bool active = false;
  esp_ota_handle_t handle = 0;
  const esp_partition_t *part = nullptr;
  OtaReceiver rx;
  mbedtls_sha256_context sha;
  uint8_t expectSha[32];
  char expectHex[OTA_SHA256_HEX + 1];
  char version[OTA_VERSION_MAX + 1];
  uint8_t sig[OTA_SIG_BYTES];
  bool haveSig = false;
  uint32_t lastActivity = 0;
} s;

static bool s_pending = false;       // running an update that is not confirmed yet
static uint32_t s_pendingSince = 0;

const char *otaMode() { return esp_ota_get_next_update_partition(nullptr) ? "esp" : "none"; }
bool otaSigned() { return !otaKeyUnset(OTA_PUBLIC_KEY); }
int otaPercent() { return s.active && s.rx.size ? (int)((uint64_t)s.rx.next * 100 / s.rx.size) : -1; }
uint32_t otaTrialSeconds() {
  if (!s_pending || !OTA_CONFIRM_MINUTES) return 0;
  const uint32_t gone = (millis() - s_pendingSince) / 1000, total = OTA_CONFIRM_MINUTES * 60;
  return gone < total ? total - gone : 0;
}

static void stopTransfer() {
  if (!s.active) return;
  esp_ota_abort(s.handle);  // frees the handle; the half-written slot is never booted
  mbedtls_sha256_free(&s.sha);
  memset(s.sig, 0, sizeof(s.sig));
  s.active = false;
  s.haveSig = false;
  s.handle = 0;
  s.part = nullptr;
}

static void fail(const char *why) {
  stopTransfer();
  out(TO_ALL, "err ota %s", why);
}

void otaBegin() {
  ownerAtBoot();
  const esp_partition_t *running = esp_ota_get_running_partition();
  esp_ota_img_states_t st;
  if (running && esp_ota_get_state_partition(running, &st) == ESP_OK && st == ESP_OTA_IMG_PENDING_VERIFY) {
    s_pending = true;
    s_pendingSince = millis();
    out(TO_SERIAL, "This is a new firmware update: confirm it within %u minutes (the app does this when it "
                   "reconnects, or type 'ota confirm'), or the bridge goes back to the previous firmware.",
        (unsigned)OTA_CONFIRM_MINUTES);
  }
}

static void confirm(uint8_t replyTo) {
  if (!s_pending) { out(replyTo, "ok ota confirm (nothing to confirm)"); return; }
  if (esp_ota_mark_app_valid_cancel_rollback() != ESP_OK) { out(replyTo, "err ota confirm failed"); return; }
  s_pending = false;
  out(TO_ALL, "ok ota confirm");
}

void otaPoll(uint32_t now) {
  if (s.active && now - s.lastActivity > DATA_TIMEOUT_MS) fail("timeout (no data for 30 s)");
  if (s_pending && OTA_CONFIRM_MINUTES && now - s_pendingSince > OTA_CONFIRM_MINUTES * 60000UL) {
    out(TO_ALL, "log update not confirmed within %u minutes; going back to the previous firmware",
        (unsigned)OTA_CONFIRM_MINUTES);
    screenEnd();  // the previous firmware may not know this screen
    delay(300);
    esp_ota_mark_app_invalid_rollback_and_reboot();  // does not return if a previous image exists
    s_pending = false;  // no previous image to go back to: keep running this one
  }
}

void otaPhoneGone() {
  if (s.active) fail("phone disconnected");
}

void otaStatusLine(uint8_t sinks) {
  const char *state = s.active ? "receiving" : s_pending ? "unconfirmed" : "idle";
  out(sinks, "ota state=%s mode=%s signed=%d board=%s got=%u size=%u confirm_in=%u owner_in=%u", state,
      otaMode(), otaSigned() ? 1 : 0, BOARD_ID, (unsigned)(s.active ? s.rx.next : 0),
      (unsigned)(s.active ? s.rx.size : 0), (unsigned)otaTrialSeconds(), (unsigned)ownerSecondsLeft());
  // Tell the phone once per start that the last update was undone: the
  // bridge looks the same either way.
  static bool told = false;
  if (!told && (sinks & TO_PHONE) && !s.active && esp_ota_get_last_invalid_partition()) {
    told = true;
    out(TO_PHONE, "log the last firmware update was not kept (not confirmed in time, or it restarted first); "
                  "this is the previous firmware");
  }
}

// ECDSA P-256 over SHA-256 of the descriptor text. Constant inputs only;
// every mbedtls object is freed on every path.
static bool signatureValid() {
  char desc[200];
  const size_t n = otaDescriptor(desc, sizeof(desc), BOARD_ID, s.version, s.rx.size, s.expectHex);
  if (!n) return false;
  uint8_t digest[32];
  if (mbedtls_sha256((const unsigned char *)desc, n, digest, 0) != 0) return false;
  mbedtls_ecp_group grp;
  mbedtls_ecp_point q;
  mbedtls_mpi r, sv;
  mbedtls_ecp_group_init(&grp);
  mbedtls_ecp_point_init(&q);
  mbedtls_mpi_init(&r);
  mbedtls_mpi_init(&sv);
  bool ok = mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1) == 0 &&
            mbedtls_ecp_point_read_binary(&grp, &q, OTA_PUBLIC_KEY, sizeof(OTA_PUBLIC_KEY)) == 0 &&
            mbedtls_ecp_check_pubkey(&grp, &q) == 0 && mbedtls_mpi_read_binary(&r, s.sig, 32) == 0 &&
            mbedtls_mpi_read_binary(&sv, s.sig + 32, 32) == 0 &&
            mbedtls_ecdsa_verify(&grp, digest, sizeof(digest), &q, &r, &sv) == 0;
  mbedtls_mpi_free(&sv);
  mbedtls_mpi_free(&r);
  mbedtls_ecp_point_free(&q);
  mbedtls_ecp_group_free(&grp);
  return ok;
}

static bool sameBytes(const uint8_t *a, const uint8_t *b, size_t n) {
  uint8_t d = 0;
  for (size_t i = 0; i < n; i++) d |= a[i] ^ b[i];  // constant time
  return d == 0;
}

static void cmdBegin(int argc, char **argv, uint8_t replyTo) {
  if (argc < 5) { out(replyTo, "err ota usage: ota begin <size> <sha256> <version>"); return; }
  if (s.active) { out(replyTo, "err ota an update is already running (ota abort first)"); return; }
  if (s_pending) {
    out(replyTo, "err ota the last update is not confirmed yet (ota confirm first)");
    return;
  }
  if (!otaSigned() && !ownerRecent()) { out(replyTo, OWNER_HINT, (unsigned)OTA_OWNER_MINUTES); return; }
  const esp_partition_t *part = esp_ota_get_next_update_partition(nullptr);
  if (!part) {
    out(replyTo, "err ota no spare app slot on this board (flash once over USB with an OTA partition scheme)");
    return;
  }
  uint32_t size;
  if (!otaParseSize(argv[2], part->size, size)) { out(replyTo, "err ota size must be 1-%u bytes", (unsigned)part->size); return; }
  if (!otaParseHex(argv[3], s.expectSha, sizeof(s.expectSha))) { out(replyTo, "err ota sha256 must be 64 hex digits"); return; }
  if (!otaVersionValid(argv[4])) { out(replyTo, "err ota bad version"); return; }
  esp_ota_handle_t h = 0;
  // Sequential writes: each 4 KB sector is erased just before it is written,
  // so no long erase stalls the loop (and the watchdog) here.
  if (esp_ota_begin(part, OTA_WITH_SEQUENTIAL_WRITES, &h) != ESP_OK) { out(replyTo, "err ota could not open the app slot"); return; }
  s.handle = h;
  s.part = part;
  otaToHex(s.expectSha, sizeof(s.expectSha), s.expectHex);
  strlcpy(s.version, argv[4], sizeof(s.version));
  s.rx.begin(size);
  mbedtls_sha256_init(&s.sha);
  mbedtls_sha256_starts(&s.sha, 0);
  s.haveSig = false;
  s.active = true;
  s.lastActivity = millis();
  out(TO_SERIAL, "update %s started: %u bytes into %s", s.version, (unsigned)size, part->label);
  out(replyTo, "ok ota begin chunk=%u window=%u", (unsigned)OTA_CHUNK_BYTES, (unsigned)OTA_WINDOW_CHUNKS);
}

static void cmdEnd(uint8_t replyTo) {
  if (!s.active) { out(replyTo, "err ota no update running"); return; }
  if (!s.rx.complete()) { out(replyTo, "err ota only %u of %u bytes received", (unsigned)s.rx.next, (unsigned)s.rx.size); return; }
  uint8_t got[32];
  const bool hashed = mbedtls_sha256_finish(&s.sha, got) == 0;
  if (!hashed || !sameBytes(got, s.expectSha, sizeof(got))) { fail("image damaged (SHA-256 does not match)"); return; }
  if (otaSigned()) {
    if (!s.haveSig) { fail("this bridge only installs signed firmware, and no signature was sent"); return; }
    if (!signatureValid()) { fail("signature is not valid for this board (not an official image for it)"); return; }
  }
  // esp_ota_end checks the image format, chip and the image's own checksum,
  // and frees the handle whatever the result.
  const esp_err_t e = esp_ota_end(s.handle);
  s.handle = 0;
  mbedtls_sha256_free(&s.sha);
  s.active = false;
  if (e != ESP_OK) { out(TO_ALL, "err ota image rejected (%s)", e == ESP_ERR_OTA_VALIDATE_FAILED ? "not a valid app for this chip" : "write error"); return; }
  if (esp_ota_set_boot_partition(s.part) != ESP_OK) { out(TO_ALL, "err ota could not select the new firmware"); return; }
  out(TO_ALL, "ok ota end version=%s", s.version);
  bridgeReboot("update");
}

void otaCommand(int argc, char **argv, uint8_t replyTo) {
  const char *sub = argc > 1 ? argv[1] : "status";
  if (!strcmp(sub, "status")) { otaStatusLine(replyTo); return; }
  if (!strcmp(sub, "confirm")) { confirm(replyTo); return; }
  if (!strcmp(sub, "abort")) {
    if (s.active) { stopTransfer(); out(TO_ALL, "ok ota abort"); }
    else out(replyTo, "ok ota abort (nothing running)");
    return;
  }
  if (!strcmp(sub, "allow")) {
    // Console only: typing here proves someone is at the board.
    if (replyTo != TO_SERIAL) { out(replyTo, "err ota 'ota allow' works only on the USB console"); return; }
    otaOwnerPresent();
    out(replyTo, "ok ota allow");
    return;
  }
  if (!strcmp(sub, "key")) {
    char hex[sizeof(OTA_PUBLIC_KEY) * 2 + 1];
    otaToHex(OTA_PUBLIC_KEY, sizeof(OTA_PUBLIC_KEY), hex);
    out(replyTo, "ota key %s", otaSigned() ? hex : "none");
    return;
  }
  // Starting and finishing an update: only from the paired phone (the data
  // arrives over its link). The console can't send images.
  if (replyTo != TO_PHONE) { out(replyTo, "err ota updates are sent from the phone app"); return; }
  if (!strcmp(sub, "begin")) { cmdBegin(argc, argv, replyTo); return; }
  if (!strcmp(sub, "sig")) {
    if (!s.active) { out(replyTo, "err ota no update running"); return; }
    if (argc < 3 || !otaParseHex(argv[2], s.sig, sizeof(s.sig))) { out(replyTo, "err ota signature must be 128 hex digits"); return; }
    s.haveSig = true;
    out(replyTo, "ok ota sig");
    return;
  }
  if (!strcmp(sub, "end")) { cmdEnd(replyTo); return; }
  if (!strcmp(sub, "dfu")) { out(replyTo, "err ota this board updates with 'ota begin'"); return; }
  out(replyTo, "err ota usage: ota [status|begin|sig|end|abort|confirm|key|allow]");
}

void otaData(const Event &e) {
  if (!s.active) return;  // stray write after an abort: ignore
  uint32_t offset;
  const uint8_t *data;
  size_t len;
  if (!otaSplitData(e.data, e.len, offset, data, len)) { fail("bad data packet"); return; }
  s.lastActivity = millis();
  switch (s.rx.classify(offset, len)) {
    case OtaReceiver::INVALID:
      fail("data past the announced size");
      return;
    case OtaReceiver::DUPLICATE:
      if (s.rx.duplicate()) out(TO_PHONE, "ota ack %u", (unsigned)s.rx.next);
      return;
    case OtaReceiver::GAP:
      if (s.rx.gap()) out(TO_PHONE, "ota nak %u", (unsigned)s.rx.next);
      return;
    case OtaReceiver::WRITE:
      break;
  }
  if (offset == 0 && !otaEspHeaderOk(data, len, CONFIG_IDF_FIRMWARE_CHIP_ID)) {
    fail("not a firmware image for this chip");
    return;
  }
  if (esp_ota_write(s.handle, data, len) != ESP_OK) { fail("flash write failed"); return; }
  mbedtls_sha256_update(&s.sha, data, len);
  if (s.rx.wrote(len)) out(TO_PHONE, "ota ack %u", (unsigned)s.rx.next);
}

// ===========================================================================
#elif PLATFORM_NRF52840
// ===========================================================================
// The Adafruit nRF52 bootloader (on every board this sketch supports) has a
// Bluetooth update mode ("OTA DFU", Nordic's legacy DFU protocol). Writing
// 0xA8 to GPREGRET and resetting starts it; the bootloader then advertises
// as "AdaDFU" and waits for the phone. It feeds our watchdog while it waits.
// The bootloader cannot check our signature: the app checks it (against the
// key this firmware reports with "ota key") before it sends the package.

static const uint8_t DFU_MAGIC_OTA_RESET = 0xA8;

const char *otaMode() { return "dfu"; }
int otaPercent() { return -1; }  // the bootloader receives it
uint32_t otaTrialSeconds() { return 0; }
bool otaSigned() { return false; }  // the bootloader installs any valid package

void otaBegin() { ownerAtBoot(); }
void otaPoll(uint32_t) {}
void otaData(const Event &) {}
void otaPhoneGone() {}

void otaStatusLine(uint8_t sinks) {
  out(sinks, "ota state=idle mode=dfu signed=0 board=%s got=0 size=0 confirm_in=0 owner_in=%u", BOARD_ID,
      (unsigned)ownerSecondsLeft());
}

void otaCommand(int argc, char **argv, uint8_t replyTo) {
  const char *sub = argc > 1 ? argv[1] : "status";
  if (!strcmp(sub, "status")) { otaStatusLine(replyTo); return; }
  if (!strcmp(sub, "confirm") || !strcmp(sub, "abort")) { out(replyTo, "ok ota %s (nothing to do)", sub); return; }
  if (!strcmp(sub, "allow")) {
    // Console only: typing here proves someone is at the board.
    if (replyTo != TO_SERIAL) { out(replyTo, "err ota 'ota allow' works only on the USB console"); return; }
    otaOwnerPresent();
    out(replyTo, "ok ota allow");
    return;
  }
  if (!strcmp(sub, "key")) {
    char hex[sizeof(OTA_PUBLIC_KEY) * 2 + 1];
    otaToHex(OTA_PUBLIC_KEY, sizeof(OTA_PUBLIC_KEY), hex);
    out(replyTo, "ota key %s", otaKeyUnset(OTA_PUBLIC_KEY) ? "none" : hex);
    return;
  }
  if (!strcmp(sub, "dfu")) {
    // Only from the paired phone, which then sends the package.
    if (replyTo != TO_PHONE) { out(replyTo, "err ota updates are sent from the phone app"); return; }
    // The bootloader installs any package, so this always needs the owner.
    if (!ownerRecent()) { out(replyTo, OWNER_HINT, (unsigned)OTA_OWNER_MINUTES); return; }
    out(TO_ALL, "ok ota dfu");
    out(TO_ALL, "log restarting into the bootloader's Bluetooth update mode (AdaDFU)");
    delay(500);  // let both lines reach the phone
    NRF_POWER->GPREGRET = DFU_MAGIC_OTA_RESET;
    NVIC_SystemReset();
    for (;;) {}
  }
  if (!strcmp(sub, "begin") || !strcmp(sub, "sig") || !strcmp(sub, "end")) {
    out(replyTo, "err ota this board updates with 'ota dfu'");
    return;
  }
  out(replyTo, "err ota usage: ota [status|dfu|key|allow]");
}
#endif
