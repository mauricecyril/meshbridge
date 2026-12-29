# Credits and similar projects

meshbridge stands on the work of these projects. Licences as stated by each project at the
time of writing (December 2026); check the project for the current terms.

## Used directly

| Project | Used for | Licence |
|---|---|---|
| [meshtastic/python](https://github.com/meshtastic/python) | talking to the Meshtastic radio over USB (`meshtastic` on PyPI) | GPL-3.0 |
| [meshcore-dev/meshcore_py](https://github.com/meshcore-dev/meshcore_py) | talking to the MeshCore companion radio over USB (`meshcore` on PyPI) | MIT |
| [MichaIng/DietPi](https://github.com/MichaIng/DietPi) | base OS image and first-boot automation (`dietpi.txt` is an edited copy of theirs) | GPL-2.0 |
| [pyserial](https://github.com/pyserial/pyserial), [PyPubSub](https://github.com/schollii/pypubsub) | pulled in by the libraries above | BSD-3 / BSD-2 |
| [espressif/arduino-esp32](https://github.com/espressif/arduino-esp32) | ESP32 variant build platform | LGPL-2.1 |
| [h2zero/NimBLE-Arduino](https://github.com/h2zero/NimBLE-Arduino) | Bluetooth LE stack for the Bluetooth bridge (`esp32/meshbridge_ble`) on ESP32 and nRF52840, central and peripheral roles, bonding | Apache-2.0 |
| [lovyan03/LovyanGFX](https://github.com/lovyan03/LovyanGFX) | drives the bridge board's screen | BSD-2-Clause (FreeBSD) |
| [m5stack/StickWatch](https://github.com/m5stack/StickWatch), [olikraus/u8g2](https://github.com/olikraus/u8g2), [nopnop2002/esp-idf-m5stick](https://github.com/nopnop2002/esp-idf-m5stick) | the M5Stick's screen pins, start-up commands and orientation (reference only, no code copied) | see each project |
| [olikraus/u8g2](https://github.com/olikraus/u8g2), [m5stack/M5GFX](https://github.com/m5stack/M5GFX), [m5stack/M5Unified](https://github.com/m5stack/M5Unified) | start-up commands for SH1106 displays, the SH1107's offset, and the M5StickC Plus2's power-hold pin (reference only, no code copied) | see each project |
| [Bodmer/TFT_eSPI](https://github.com/Bodmer/TFT_eSPI), [witnessmenow/ESP32-Cheap-Yellow-Display](https://github.com/witnessmenow/ESP32-Cheap-Yellow-Display), [meshtastic/firmware](https://github.com/meshtastic/firmware) | which pins the screens of LilyGO, Heltec and ESP32-2432S028 boards are on (reference only, no code copied) | see each project |
| [h2zero/n-able-Arduino](https://github.com/h2zero/n-able-Arduino) | Arduino core that runs NimBLE (host and controller) on the nRF52840, so the same sketch builds there; its flash record store and TinyUSB serial | LGPL-2.1 |

## Phone app (`mobile/`)

| Project | Used for | Licence |
|---|---|---|
| [Flutter](https://github.com/flutter/flutter) and Material UI | app framework | BSD-3-Clause |
| [universal_ble](https://github.com/Navideck/universal_ble) | Bluetooth LE | BSD-3-Clause |
| [shared_preferences](https://github.com/flutter/packages/tree/main/packages/shared_preferences) | settings storage | BSD-3-Clause |
| [nordic_dfu](https://github.com/juliansteenbakker/nordic_dfu) and Nordic's [Android-DFU-Library](https://github.com/NordicSemiconductor/Android-DFU-Library) / [IOS-DFU-Library](https://github.com/NordicSemiconductor/IOS-DFU-Library) | firmware updates of nRF52840 bridges through the bootloader's Bluetooth update mode | MIT / BSD-3-Clause |
| [usb_serial](https://github.com/altera2015/usbserial) | USB serial on Android, for installing the bridge on a new ESP32 board | BSD-3-Clause |
| [file_picker](https://github.com/miguelpruivo/flutter_file_picker) | choosing a firmware file on the phone | MIT |
| [flutter_secure_storage](https://github.com/juliansteenbakker/flutter_secure_storage) | keeping an optional GitHub token in the system keystore | BSD-3-Clause |
| [pointycastle](https://github.com/bcgit/pc-dart) | checking firmware release signatures (ECDSA P-256) | MIT |
| [http](https://github.com/dart-lang/http), [crypto](https://github.com/dart-lang/core/tree/main/pkgs/crypto), [path_provider](https://github.com/flutter/packages/tree/main/packages/path_provider) | firmware downloads, SHA-256/MD5, a temporary file for the DFU library | BSD-3-Clause |
| [fake_async](https://github.com/dart-lang/test/tree/master/pkgs/fake_async) | tests only | BSD-3-Clause |
| [AndroidX Core](https://developer.android.com/jetpack/androidx/releases/core) | Android foreground service | Apache-2.0 |
| [meshtastic/firmware](https://github.com/meshtastic/firmware) | consulted for hop-limit handling | GPL-3.0 |
| [meshcore.js](https://github.com/meshcore-dev/meshcore.js), [meshcore_py](https://github.com/meshcore-dev/meshcore_py) | consulted for the BLE companion protocol | MIT |

## Reference material

| Source | Used for |
|---|---|
| [MeshCore companion protocol docs](https://docs.meshcore.io/companion_protocol/) | frame layouts used by the ESP32 sketch |
| [meshcore_py `serial_cx.py`](https://github.com/meshcore-dev/meshcore_py) | serial framing (`<`/`>` + 16-bit length) |
| [meshtastic/protobufs `mesh.proto`](https://github.com/meshtastic/protobufs) (GPL-3.0) | field numbers for the ESP32 sketch's protobuf reader/writer and stream framing |
| [Meshtastic Serial Module docs](https://meshtastic.org/docs/configuration/module/serial/) | PROTO mode setup |
| [Meshtastic client API](https://meshtastic.org/docs/development/device/client-api/) and [Bluetooth settings](https://meshtastic.org/docs/configuration/radio/bluetooth/) docs | BLE service/characteristic UUIDs, want_config flow, pairing modes (ESP32 Bluetooth bridge) |
| [NimBLE-Arduino examples](https://github.com/h2zero/NimBLE-Arduino/tree/master/examples) | client/server security callbacks used in `esp32/meshbridge_ble` |
| [MeshCore firmware](https://github.com/meshcore-dev/MeshCore) | companion firmware behaviour (MIT); which nRF52840 boards have BLE and USB companion builds, and their default BLE PINs |
| [Meshtastic firmware board definitions](https://github.com/meshtastic/firmware/tree/master/boards) | SoftDevice versions of the nRF52840 boards' bootloaders, user button pins, USB ids |
| [microsoft/uf2](https://github.com/microsoft/uf2) | the UF2 file format written by `tools/hex2uf2.py` |
| [RFC 8439](https://www.rfc-editor.org/rfc/rfc8439) | ChaCha20 block function and test vector (`chacha_rng.h`) |
| [Adafruit nRF52 bootloader](https://github.com/adafruit/Adafruit_nRF52_Bootloader) | which retained registers the bootloader uses (it leaves `GPREGRET2` alone); its Bluetooth update mode (`GPREGRET = 0xA8`, "AdaDFU", single-bank legacy DFU, device type `0x0052`) |
| [Espressif serial protocol](https://docs.espressif.com/projects/esptool/en/latest/esp32/advanced-topics/serial-protocol.html) and [esptool](https://github.com/espressif/esptool) (GPL-2.0) | the ROM bootloader commands and reset sequences re-implemented in `mobile/lib/src/firmware/esp_loader.dart` (no code copied) |
| [ESP-IDF OTA and app rollback docs](https://docs.espressif.com/projects/esp-idf/en/stable/esp32/api-reference/system/ota.html) | the update and rollback design of `esp32/meshbridge_ble/ota.cpp` |

## Web flasher (`flasher/`)

| Project | Used for | Licence |
|---|---|---|
| [esphome/esp-web-tools](https://github.com/esphome/esp-web-tools) | the Install button: flashing from Chrome or Edge over Web Serial (loaded from unpkg.com) | Apache-2.0 |

## Similar projects (inspiration, and alternatives worth a look)

| Project | What it is | Licence | Notes |
|---|---|---|---|
| [mr-tbot/mesh-api](https://github.com/mr-tbot/mesh-api) | Python hub for Meshtastic and MeshCore with AI/bot features; can mirror chat between the two | GPL-3.0 | Beta; MeshCore side described by its author as lightly tested |
| [AkitaEngineering/Akita-Meshtastic-Meshcore-Bridge](https://github.com/AkitaEngineering/Akita-Meshtastic-Meshcore-Bridge) | Python Meshtastic ↔ MeshCore/MQTT bridge with REST API, health checks, rate limiting | GPL-3.0 | Most feature-rich dedicated bridge found |
| [MTMC-Bridge](https://sourceforge.net/projects/mtmc-bridge/) | Rust app relaying public channels between Meshtastic and MeshCore, with web UI | GPL-3.0 | Beta, new in 2026; its `[name] message` format and anti-loop idea are similar to ours |
| [geoffwhittington/meshtastic-bridge](https://github.com/geoffwhittington/meshtastic-bridge) | Meshtastic ↔ Meshtastic / MQTT bridge with plugins | GPL-3.0 | Meshtastic only |
| [IceNet-01/Mesh-Bridge](https://github.com/IceNet-01/Mesh-Bridge) | Node.js Meshtastic radio-to-radio bridge with web UI | non-commercial | Meshtastic only |

meshbridge does not copy code from the similar projects above; it was written to be a small,
single-file, easy-to-read alternative focused on running unattended on a Pi Zero.
