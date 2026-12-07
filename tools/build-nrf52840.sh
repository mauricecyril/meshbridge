#!/usr/bin/env bash
# Builds the Bluetooth bridge (esp32/meshbridge_ble) for nRF52840 boards and
# writes two UF2 files, one per bootloader type:
#
# and, for updates over Bluetooth from the phone app, one DFU package each
# (meshbridge_ble-nrf52840-s140v6-dfu.zip, ...-s140v7-dfu.zip).
#
#   meshbridge_ble-nrf52840-s140v6.uf2   bootloaders with SoftDevice S140 6.x:
#                                         Heltec Mesh Node T1, Heltec T114,
#                                         Heltec MeshPocket, RAK4631,
#                                         LilyGO T-Echo, ProMicro / nice!nano
#   meshbridge_ble-nrf52840-s140v7.uf2   bootloaders with SoftDevice S140 7.x:
#                                         Seeed XIAO nRF52840 (and its Wio-SX1262 kit)
#
# Not sure which one? Double-tap the board's reset button and open
# INFO_UF2.TXT on the USB drive that appears: it names the SoftDevice.
#
# Usage: tools/build-nrf52840.sh [output-dir] [version]
#        (defaults: build/nrf52840, the version in bridge.h)
# Needs: arduino-cli (https://arduino.github.io/arduino-cli/), python3 and
# adafruit-nrfutil (pip install adafruit-nrfutil).
# Downloads the n-able core and NimBLE-Arduino the first time. See
# docs/nrf52840.md for what this does step by step and how to use the
# Arduino IDE instead.
set -euo pipefail

cd "$(dirname "$0")/.."
OUT="${1:-build/nrf52840}"
VERSION="${2:-}"
if [ -n "$VERSION" ]; then
  [[ "$VERSION" =~ ^[A-Za-z0-9.+_-]{1,31}$ ]] || { echo "bad version: $VERSION" >&2; exit 1; }
fi
SKETCH=esp32/meshbridge_ble

# Pinned versions: the combination CI builds and tests.
CORE_URL=https://h2zero.github.io/n-able-Arduino/package_n-able_boards_index.json
CORE="n-able-Arduino:arm-ble@0.4.0"
NIMBLE="NimBLE-Arduino@2.6.0"
# The core's "Generic nRF52840" board: it sets up no pins at all, unlike the
# real-board definitions (the Feather one, for example, drives P1.10 and
# P1.15 as LED outputs, which are a button, a flash select or a LoRa pin on
# other boards). The firmware only uses the chip itself (USB, Bluetooth,
# flash, one optional button by GPIO number), so one build runs on every
# board with the same bootloader type. Low-frequency clock: the internal RC
# oscillator, which every board has (not all boards have a 32 kHz crystal).
FQBN="n-able-Arduino:arm-ble:Generic_nRF52840:bootloader=adafruit_ble,lfclk=lfrc,role=all,cppDbgLvl=none"
# The Generic board has no USB settings: add native USB serial (TinyUSB CDC)
# as the console, with the Adafruit bootloader flags. USB ids: the ones the
# Adafruit-style UF2 bootloaders on these boards use for applications.
EXTRA_FLAGS="-DNRF52_SERIES -DNRF52840_XXAA -DUSE_ADA_BL -DADA_SD_BL -DUSB_CDC_DEFAULT_SERIAL=1 {build.flags.usb} -DCONFIG_NIMBLE_CPP_LOG_LEVEL=0 {build.nimble_flags}"

command -v arduino-cli >/dev/null || { echo "arduino-cli not found: see docs/nrf52840.md" >&2; exit 1; }
# The core also packs a DFU .zip after each build (for serial updates with
# adafruit-nrfutil), so it needs that tool even when you only want the UF2.
command -v adafruit-nrfutil >/dev/null || { echo "adafruit-nrfutil not found: pip install adafruit-nrfutil" >&2; exit 1; }

arduino-cli core update-index --additional-urls "$CORE_URL"
arduino-cli core install "$CORE" --additional-urls "$CORE_URL"
arduino-cli lib install "$NIMBLE"

mkdir -p "$OUT"
# name  linker script (where the app starts)  expected start address
for build in "s140v6 nrf52840_s140_v6_adabl.ld 0x26000" "s140v7 nrf52840_s140_v7_adabl.ld 0x27000"; do
  read -r name ldscript start <<<"$build"
  echo "== $name ($ldscript, app at $start)"
  # The board name the bridge reports and update packages are signed for
  # (one per bootloader type, because the app starts at a different address).
  board="NRF52840_${name^^}"
  flags="$EXTRA_FLAGS -DMB_BOARD_ID=\"$board\""
  [ -n "$VERSION" ] && flags="$flags -DMB_FW_VERSION=\"$VERSION\""
  arduino-cli compile --fqbn "$FQBN" --warnings all \
    --additional-urls "$CORE_URL" \
    --build-property "build.ldscript=$ldscript" \
    --build-property "build.extra_flags=$flags" \
    --build-property "build.vid=0x239A" \
    --build-property "build.pid=0x8029" \
    --build-property 'build.usb_product="MeshBridge"' \
    --build-property 'build.usb_manufacturer="meshbridge"' \
    --output-dir "$OUT/$name" "$SKETCH"
  python3 tools/hex2uf2.py "$OUT/$name/meshbridge_ble.ino.hex" \
    "$OUT/meshbridge_ble-nrf52840-$name.uf2" --expect-start "$start"
  # Update package for the bootloader's Bluetooth update mode (legacy
  # Nordic DFU). Device type 0x0052 is what Adafruit bootloaders require;
  # 0xFFFE = any SoftDevice version (the app picks the package by the board
  # name the bridge reports, which says which bootloader type it has).
  rm -f "$OUT/meshbridge_ble-nrf52840-$name-dfu.zip"
  adafruit-nrfutil dfu genpkg --dev-type 0x0052 --sd-req 0xFFFE \
    --application "$OUT/$name/meshbridge_ble.ino.hex" "$OUT/meshbridge_ble-nrf52840-$name-dfu.zip"
  printf '{"slug": "nrf52840-%s", "board": "%s", "mcu": "nrf52840", "start": "%s"}\n' \
    "$name" "$board" "$start" >"$OUT/meshbridge_ble-nrf52840-$name.json"
done
ls -l "$OUT"/*.uf2 "$OUT"/*-dfu.zip
