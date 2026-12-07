// ota_key.h: the public half of the release signing key, built into the
// firmware. When it is set, the bridge installs only firmware images that
// were signed with the matching private key (ECDSA P-256), on top of the
// usual checks (paired phone with the passkey, SHA-256 of the image).
//
// All zeros = no key: the bridge then accepts any image from the paired
// phone. That is what you get when you build the sketch yourself.
//
// The project's CI replaces this file before building release firmware (see
// .github/workflows/ci.yml and tools/sign-firmware.py), when the repository
// has a FIRMWARE_SIGNING_KEY secret. To sign your own builds, see "Signing
// your own firmware" in docs/firmware-updates.md.
//
// Uncompressed P-256 point: 0x04, then X (32 bytes), then Y (32 bytes).
#pragma once
#include <stdint.h>

static const uint8_t OTA_PUBLIC_KEY[65] = {0};
