// ota.h: firmware updates from the paired phone (see ota_logic.h for the
// protocol and docs/firmware-updates.md for the whole picture).
//
//   ESP32      the bridge itself writes the new image to its spare app slot,
//              checks SHA-256 and the release signature, and restarts into
//              it. The new firmware must be confirmed ("ota confirm", which
//              the app sends when it reconnects) within OTA_CONFIRM_MINUTES,
//              otherwise, or if it crashes or hangs before that, the chip's
//              bootloader goes back to the previous firmware.
//   nRF52840   "ota dfu" restarts into the board's own (Adafruit) bootloader
//              in Bluetooth update mode; the app then sends the update
//              package with Nordic's DFU protocol.
#pragma once
#include <stdint.h>
#include "bridge.h"

void otaBegin();                     // in setup(): notes whether this boot is an unconfirmed update
void otaPoll(uint32_t now);          // in loop(): timeouts, confirmation deadline
void otaData(const Event &e);        // EV_OTA_DATA from the phone
void otaCommand(int argc, char **argv, uint8_t replyTo);  // "ota ..." command lines
void otaPhoneGone();                 // the phone disconnected: stop a transfer in progress
void otaStatusLine(uint8_t sinks);   // "ota state=... " line for status
// Someone is at the board (power-on, reset or pair button, "ota allow" on the
// console): opens the OTA_OWNER_MINUTES window that updates the bridge can't
// check a signature for need (see config.h).
void otaOwnerPresent();

// Firmware update being received: 0-100 %, or -1 if there is none.
int otaPercent();

// Seconds left to confirm the new firmware before it is undone, or 0 if the
// running firmware is not on trial.
uint32_t otaTrialSeconds();

// "esp" (the bridge writes updates itself), "dfu" (bootloader update mode)
// or "none" (this build cannot update over Bluetooth).
const char *otaMode();
// True if a release signing key is built in (ota_key.h) and enforced by the bridge.
bool otaSigned();
// Board name for update packages (from the board you build for).
const char *otaBoard();
