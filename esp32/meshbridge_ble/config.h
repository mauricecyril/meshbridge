// config.h: compile-time settings for meshbridge_ble.
//
// You can leave every radio setting empty here and set the radios later from
// the phone app or the USB serial console ("runtime setup"), or fill them in
// here so the bridge works straight after flashing ("preconfigured setup").
// See docs/esp32-ble.md for both walk-throughs (docs/nrf52840.md for
// nRF52840 boards: same settings).
//
// Do not commit your real addresses or PINs to a public fork.
#pragma once
#include "bridge_logic.h"

// ---------------------------------------------------------------------------
// What to bridge
// ---------------------------------------------------------------------------
// MODE_MC_MT  a MeshCore radio and a Meshtastic radio (the default).
// MODE_MT_MT  two Meshtastic radios whose meshes cannot hear each other, for
//             example one set to the LongFast preset and one to LongTurbo,
//             or the same preset on two frequency slots. Then MT_ADDRESS /
//             MT_PIN are radio A, MC_ADDRESS / MC_PIN are radio B, and in the
//             channel pairs below the first number is radio B's slot (0-7).
// Can also be changed later with the phone app or the "mode" command.
// See docs/meshtastic-to-meshtastic.md.
#define BRIDGE_MODE MODE_MC_MT

// Encrypted passthrough, MODE_MT_MT only (see docs/meshtastic-to-meshtastic.md):
// PT_OFF       every bridged channel pair crosses as tagged text ("[MTA] Name: hi")
// PT_CHANNELS  pairs whose two slots hold the same channel (same name AND key)
//              cross as the original encrypted packets: real sender, same
//              channel, no tag; the bridge never sees the text. Other pairs
//              stay tagged text.
// PT_ALL       PT_CHANNELS, plus encrypted direct messages to people on the
//              other mesh.
// The first time it is on, the bridge turns on what the radios need (MQTT
// through the client, channel uplink / downlink) and they restart once.
// Can also be changed with the phone app or the "passthrough" command.
#define PASSTHROUGH PT_OFF

// ---------------------------------------------------------------------------
// Boards the Arduino board list does not know
// ---------------------------------------------------------------------------
// The original M5Stick (black and white 1.3" screen, one front button; not
// the M5StickC models) has no entry of its own: select "ESP32 Dev Module" and
// remove the // below. tools/build-esp32.sh does this by itself.
// #define ARDUINO_M5STICK
#if defined(ARDUINO_M5STICK) && !defined(MB_BOARD_ID)
#define MB_BOARD_ID "M5STICK"  // so updates from the phone app are the M5Stick's too
#endif

// ---------------------------------------------------------------------------
// The two radios (preconfigured setup)
// ---------------------------------------------------------------------------
// Bluetooth address of each radio, "AA:BB:CC:DD:EE:FF", or "" to set it at
// runtime. Find it with the serial console's "scan" command, the phone app's
// scan, or the radio's own app (Meshtastic: Settings > Bluetooth; it is also
// shown on the Heltec screen on some firmware versions).
#define MT_ADDRESS ""   // Meshtastic radio
#define MC_ADDRESS ""   // MeshCore radio (BLE companion firmware), or radio B in MODE_MT_MT

// Pairing PIN of each radio: six digits (e.g. 123456), or -1 for none.
//   Meshtastic: Settings > Bluetooth > Pairing mode. "Fixed PIN" (default
//     123456) is the easiest; with "Random PIN" leave -1 here and type the
//     PIN shown on the radio's screen when the bridge asks (console or app).
//     "No PIN" needs no PIN at all.
//   MeshCore: the companion firmware's BLE PIN (default 123456, or the one
//     shown on the radio's screen / set in the MeshCore app).
// The PIN is only needed the first time; after that the radio and the bridge
// remember each other ("bonding").
#define MT_PIN -1
#define MC_PIN -1

// ---------------------------------------------------------------------------
// Channel pairs: { MeshCore slot, Meshtastic slot, direction }
// ---------------------------------------------------------------------------
// MeshCore slot 0 = Public; Meshtastic slot 0 = primary channel (e.g. LongFast).
// Direction: DIR_BOTH, DIR_MC_TO_MT (MeshCore -> Meshtastic only) or DIR_MT_TO_MC.
// In MODE_MT_MT: { radio B slot, radio A slot, direction }, where DIR_MT_TO_MC
// means A -> B only and DIR_MC_TO_MT means B -> A only.
// Unlisted channels are never bridged, and direct messages never are.
static const ChannelPair DEFAULT_CHANNEL_PAIRS[] = {
  {0, 0, DIR_BOTH},
  // {1, 2, DIR_MC_TO_MT},   // example: MeshCore slot 1 -> Meshtastic slot 2, one way
};

// ---------------------------------------------------------------------------
// Runtime control (phone app and serial console)
// ---------------------------------------------------------------------------
// 1 = the phone app can connect to the bridge to set radios, PINs and
// channel pairs and to watch its status. 0 = no control service at all
// (settings come only from this file and the serial console).
#define ENABLE_BLE_CONTROL 1

// 1 = text commands on the USB serial port (115200 baud). Anyone with a
// cable can then change the settings; set 0 for a sealed install.
#define ENABLE_SERIAL_CONSOLE 1

// Six-digit passkey the phone must type to pair with the bridge, or -1 to
// pick a random one on first boot. The random passkey is printed on the USB
// serial console at every boot and with the "passkey" console command, and
// shown on the bridge's screen (SCREEN_SHOW_PASSKEY below); it is never sent
// over Bluetooth. Don't use 000000 or 123456.
#define CONTROL_PASSKEY -1

// New phones can pair only while the pairing window is open: for this many
// seconds after every start (power-on or reset button), after holding
// PAIR_BUTTON_PIN for 1 s, or after the "pairing" command. Phones paired
// earlier can always reconnect.
#define PAIRING_WINDOW_SECONDS 120

// The bridge's button. Hold 1 s: opens the pairing window. On boards with a
// screen it also steps through the screens and settings (short press = next,
// hold = choose; see "Screen and button" in docs/esp32-ble.md). Holding it also
// keeps firmware that was just installed over Bluetooth. Picked from the board
// you select in the Arduino IDE / arduino-cli; set your own GPIO (or -1 for
// none) by replacing the whole #if block with one #define.
// -1 = none: the window also opens at every start (power-on or reset button).
#if defined(NRF52840_XXAA)
// nRF52840: the chip's GPIO number, port * 32 + pin (P1.10 = 42, P0.02 = 2).
//   Heltec Mesh Node T1, Heltec T114, LilyGO T-Echo   42  (user button, P1.10)
//   Heltec MeshPocket (V1 and V2)                      42  (user button, P1.10; its "RST"
//                                                          button may not restart the chip)
//   XIAO nRF52840 + Wio-SX1262 kit                     2   (button on the Wio board, D0 = P0.02)
//   RAK4631 on a base board, plain XIAO, ProMicro      -1  (no user button)
// The prebuilt UF2 files use -1, which is safe on every board.
#define PAIR_BUTTON_PIN -1
#elif defined(ARDUINO_M5STICK)
#define PAIR_BUTTON_PIN 35     // M5Stick (the original, with the black and white screen)
#elif defined(ARDUINO_M5STACK_ATOMS3)
#define PAIR_BUTTON_PIN 41     // M5Stack AtomS3 / AtomS3 Lite: the screen / top button
#elif defined(ARDUINO_M5STACK_ATOM) || defined(ARDUINO_M5STACK_CORE)
#define PAIR_BUTTON_PIN 39     // M5Stack Atom Lite / Matrix: top button; M5Stack Core: button A
#elif defined(ARDUINO_M5STACK_STICKC) || defined(ARDUINO_M5STACK_STICKC_PLUS) || defined(ARDUINO_M5STACK_STICKC_PLUS2)
#define PAIR_BUTTON_PIN 37     // M5StickC, C Plus, C Plus2: button A (front)
#elif defined(ARDUINO_M5STACK_STAMP_C3)
#define PAIR_BUTTON_PIN 3      // M5Stamp C3: the button
#elif defined(ARDUINO_M5STACK_CORES3)
#define PAIR_BUTTON_PIN -1     // M5Stack CoreS3: touch only; use power-on, the app or "pairing"
#elif defined(CONFIG_IDF_TARGET_ESP32C3) || defined(CONFIG_IDF_TARGET_ESP32C6) || defined(CONFIG_IDF_TARGET_ESP32H2)
#define PAIR_BUTTON_PIN 9      // BOOT button on ESP32-C3 / C6 / H2 boards (M5Stack NanoC6 too)
#else
#define PAIR_BUTTON_PIN 0      // BOOT button on ESP32 and ESP32-S3 dev boards, M5Stamp S3
#endif

// ---------------------------------------------------------------------------
// Screen (docs/esp32-ble.md, "Screen and button")
// ---------------------------------------------------------------------------
//   SCREEN_WIRED       a screen somebody connects to the board's pins. Which
//                      one, and to which pins, is set in the phone app
//                      ("Screen and button") or with "screen set ..." on the
//                      console, so one firmware fits all. SCREEN_WIRED_DEFAULT
//                      is what a new bridge starts with ("" = no screen);
//                      boards sold with such a screen have theirs below.
//   SCREEN_M5STICK     the original M5Stick's SH1107
//   SCREEN_M5_COLOR    M5Stack boards LovyanGFX recognises by itself: Core
//                      (Basic, Gray), AtomS3, StickC, StickC Plus and Plus2.
//                      If it finds none (AtomS3 Lite), like SCREEN_WIRED.
//   SCREEN_NONE        no screen at all, and no LovyanGFX library needed
// Picked from the board, like the button. ESP32 only: nRF52840 builds have no
// screen support.
#define SCREEN_NONE 0
#define SCREEN_M5STICK 1
#define SCREEN_M5_COLOR 2
#define SCREEN_WIRED 3
#if defined(NRF52840_XXAA)
#define SCREEN_TYPE SCREEN_NONE
#elif defined(ARDUINO_M5STICK)
#define SCREEN_TYPE SCREEN_M5STICK
#elif defined(ARDUINO_M5STACK_ATOMS3) || defined(ARDUINO_M5STACK_CORE) || defined(ARDUINO_M5STACK_STICKC) || \
    defined(ARDUINO_M5STACK_STICKC_PLUS) || defined(ARDUINO_M5STACK_STICKC_PLUS2)
#define SCREEN_TYPE SCREEN_M5_COLOR
#else
#define SCREEN_TYPE SCREEN_WIRED
#endif
// The words are explained in screen_config.h and docs/esp32-ble.md.
#if defined(ARDUINO_HELTEC_WIFI_LORA_32_V3) || defined(ARDUINO_heltec_wifi_lora_32_V3) || \
    defined(ARDUINO_HELTEC_WIFI_KIT_32_V3)
#define SCREEN_WIRED_DEFAULT "ssd1306 sda=17 scl=18 rst=21 pwr=36"
#elif defined(ARDUINO_HELTEC_WIFI_LORA_32_V2)
#define SCREEN_WIRED_DEFAULT "ssd1306 sda=4 scl=15 rst=16 pwr=21"
#elif defined(ARDUINO_HELTEC_WIFI_LORA_32) || defined(ARDUINO_HELTEC_WIFI_KIT_32) || defined(ARDUINO_TTGO_LoRa32_V1)
#define SCREEN_WIRED_DEFAULT "ssd1306 sda=4 scl=15 rst=16"
#elif defined(ARDUINO_TTGO_LoRa32_V2) || defined(ARDUINO_TTGO_LoRa32_v21new)
#define SCREEN_WIRED_DEFAULT "ssd1306 sda=21 scl=22"
#elif defined(ARDUINO_LILYGO_T3_S3)
#define SCREEN_WIRED_DEFAULT "ssd1306 sda=18 scl=17"
#elif defined(ARDUINO_LILYGO_T_DISPLAY)
#define SCREEN_WIRED_DEFAULT "st7789 mosi=19 clk=18 cs=5 dc=16 rst=23 bl=4 w=135 h=240 btn=35"
#else
#define SCREEN_WIRED_DEFAULT ""
#endif

// A pin that must be driven high for the board to stay on when it runs from
// its battery, or -1.
#if defined(ARDUINO_M5STACK_STICKC_PLUS2)
#define POWER_HOLD_PIN 4
#else
#define POWER_HOLD_PIN -1
#endif

// 1 = show the phone passkey on the bridge's screen while the pairing window
// is open, so no USB console is needed to pair a phone. Anyone who can press
// the button can then read it (and pair), like anyone with a USB cable. Set 0
// if strangers can reach the board.
#define SCREEN_SHOW_PASSKEY 1

// ---------------------------------------------------------------------------
// Firmware updates from the phone app (docs/firmware-updates.md)
// ---------------------------------------------------------------------------
// After an update over Bluetooth (ESP32), the new firmware is on probation:
// the app confirms it when it reconnects. If nobody confirms it within this
// many minutes, or it crashes or restarts before that, the bridge goes back
// to the firmware it had before. 0 = never roll back on a timer (crashes
// before confirmation still roll back).
#define OTA_CONFIRM_MINUTES 10

// Updates the bridge cannot check a signature for (builds without a release
// key in ota_key.h, and every nRF52840 board, whose bootloader installs any
// package) also need someone at the board: they can only start within this
// many minutes of switching it on, pressing its reset button, holding the
// pair button for 1 s, or typing "ota allow" on the USB console. So knowing
// the passkey alone is not enough to replace the firmware. 0 = no such check.
#define OTA_OWNER_MINUTES 5

// ---------------------------------------------------------------------------
// Relay settings (same meaning as in the other meshbridge variants)
// ---------------------------------------------------------------------------
// What a freshly flashed (or factory-reset) bridge starts with. All of them
// can be changed later without re-flashing: "set <name> <value>" on the USB
// console, or the phone app's "Relay settings" card. Values outside the
// allowed range are refused (here: reported on the console at start-up and
// replaced by the recommended value). Ranges, recommendations and warnings:
// docs/esp32-ble.md, "Relay settings".
//                                    recommended  allowed   ("set" name)
#define SENDER_LIMIT_PER_MIN 6     // 6       0-60, 0 = no limit   (sender_limit)
                                   //   messages a minute relayed from one sender
#define PASSTHROUGH_LIMIT_PER_MIN 20  // 20   1-120                (pt_limit)
                                   //   encrypted passthrough packets a minute, each direction
#define DEDUPE_MINUTES 10          // 10      0-1440, 0 = off      (dedupe_min)
                                   //   the same sender + text is relayed once in this time
#define SEND_GAP_MESHTASTIC_S 2    // 2       1-60 s               (gap_mt)
#define SEND_GAP_MESHCORE_S 3      // 3       1-60 s               (gap_mc)
                                   //   minimum time between transmissions on each radio
#define MAX_BYTES_MESHTASTIC 200   // 200     40-228               (bytes_mt)
#define MAX_BYTES_MESHCORE 130     // 130     40-160               (bytes_mc)
                                   //   longer relayed text is cut (MeshCore adds the radio's
                                   //   name in front and cuts the whole at 160 bytes)
#define MAX_NAME_BYTES 20          // 20      4-40                 (name_bytes)
#define MESHTASTIC_HOP_LIMIT 3     // 3       1-7                  (hop_limit)
#define STUCK_REBOOT_MINUTES 60    // 60      0 or 10-1440, 0 = never (stuck_reboot)
                                   //   see "Self-recovery" below
// Tags in front of relayed text. Every bridge drops text carrying any of its
// tags (and the four standard ones), which is what stops relay loops: if you
// change them, change them the same way on every bridge on these meshes.
// 2-8 printable characters without spaces; the two tags of a mode must differ.
#define TAG_FROM_MESHCORE "[MC]"       // on messages going INTO Meshtastic  (tag_from_mc)
#define TAG_FROM_MESHTASTIC "[MT]"     // on messages going INTO MeshCore    (tag_from_mt)
#define TAG_FROM_MESHTASTIC_A "[MTA]"  // MODE_MT_MT: from radio A, into B   (tag_from_mta)
#define TAG_FROM_MESHTASTIC_B "[MTB]"  // MODE_MT_MT: from radio B, into A   (tag_from_mtb)

// Fixed (not settings)
static const uint32_t WDT_SECONDS = 30;    // hardware watchdog: reboot if loop() stalls

// ---------------------------------------------------------------------------
// Self-recovery (see "How it recovers" in docs/esp32-ble.md)
// ---------------------------------------------------------------------------
// The radio links reconnect by themselves, forever, with a pause of 2 s growing
// to 60 s between tries. As a last resort the bridge reboots itself when:
//   - a chosen radio has been unreachable for STUCK_REBOOT_MINUTES (above;
//     "set stuck_reboot", 0 = never);
static const uint32_t LOW_HEAP_REBOOT_BYTES = 20000; // free memory stayed below this for a minute (0 = never)
// It never does so while a phone is connected. After any power loss or
// reboot it starts bridging again by itself with its saved settings and
// pairings; nothing needs to be re-entered.
