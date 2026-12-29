/*
 * meshbridge_ble — MeshCore <-> Meshtastic text bridge on any ESP32 with Bluetooth LE,
 * connected to both radios over Bluetooth LE (no wires to the radios)
 * ============================================================================
 *
 * EXPERIMENTAL. AI-assisted code, not yet tested on real radios: read it
 * before trusting it on the air.
 *
 *   [LoRa radio #1] ))) BLE (((   [ESP32 bridge]      ))) BLE ((( [LoRa radio #2]
 *   Meshtastic                    this sketch                      MeshCore
 *   stock firmware                                                 "BLE Companion"
 *                                        ▲
 *                                        │ BLE (optional), passkey-protected
 *                                   [phone app]  set radios, PINs, channel
 *                                                pairs; watch status
 *
 * The bridge is a Bluetooth central to both radios, exactly like the phone
 * apps normally are, so both radios keep their stock firmware. It pairs with
 * each radio using the radio's PIN, remembers the pairing, and reconnects by
 * itself after errors and radio power cycles.
 *
 * Set it up either way (details and diagrams in docs/esp32-ble.md):
 *   1. Preconfigured: put the radio addresses, PINs and channel pairs in
 *      config.h, then flash.
 *   2. At runtime: flash as is, then use the MeshBridge phone app ("ESP32
 *      bridge" screen) or the USB serial console (115200 baud, type "help").
 *
 * Rules (same as the other meshbridge variants): only channel broadcasts on
 * the channel pairs you choose are relayed, in the direction you choose;
 * direct messages are never relayed.
 *
 * Build: Arduino IDE 2.x or arduino-cli, board package "esp32" by Espressif
 * (3.x), library "NimBLE-Arduino" by h2zero (2.x). The bridge needs no LoRa: any
 * ESP32 with Bluetooth LE works (ESP32-S3 recommended, e.g. M5Stack AtomS3 Lite
 * or ESP32-S3-DevKitC-1; also ESP32, ESP32-C3, ESP32-C6; not ESP32-S2, which
 * has no Bluetooth). Select your board, e.g. "M5AtomS3" or "ESP32S3 Dev Module".
 *
 * Code layout:
 *   config.h        compile-time settings (edit this)
 *   bridge.cpp      settings storage, relay rules, main loop
 *   radios.cpp      Bluetooth connections to the two radios
 *   control.cpp     phone control service and USB serial console
 *   screen.cpp      the button, and the screen on boards that have one
 *   screen_logic.h  screens, menus and what the button does (host unit tested)
 *   screen_config.h a screen wired to any pins: what is allowed (host unit tested)
 *   screen_draw.h   draws the pages (library "LovyanGFX", ESP32 only)
 *   bridge_logic.h  relay rules and message formats (host unit tested)
 *   settings.h      settings and command input checks (host unit tested)
 *   protobuf_lite.h minimal protobuf reader/writer (shared with meshbridge_esp32)
 */

// setup() and loop() are in bridge.cpp, so all code is in ordinary C++ files
// (this .ino only names the sketch).
