#!/usr/bin/env bash
# Builds the Bluetooth bridge (esp32/meshbridge_ble) for every ESP32 board in
# the list below and collects, per board, the files the flashers need:
#
#   meshbridge_ble-<slug>.bootloader.bin   \
#   meshbridge_ble-<slug>.partitions.bin    > first install over USB (web
#   boot_app0.bin (shared)                 /  flasher, phone USB flasher)
#   meshbridge_ble-<slug>.bin              the app: first install AND updates
#                                          over Bluetooth from the phone app
#   meshbridge_ble-<slug>.json             build facts for tools/make-release.py
#
# Usage: tools/build-esp32.sh [output-dir] [version]
#        (defaults: build/esp32, the version in bridge.h)
# Needs: arduino-cli with the "esp32" core, NimBLE-Arduino and LovyanGFX installed (see
# docs/esp32-ble.md, or what .github/workflows/ci.yml does).
set -euo pipefail

cd "$(dirname "$0")/.."
OUT="${1:-build/esp32}"
VERSION="${2:-}"
SKETCH=esp32/meshbridge_ble

# slug|FQBN (options after the board name)|name people know it by[|board name]
# The board name (build.board) is only for boards the ESP32 core has no entry
# for: it becomes ARDUINO_<name> for config.h, and the name updates go by.
BOARDS=(
  "esp32s3|esp32:esp32:esp32s3|ESP32-S3 DevKit and most plain ESP32-S3 boards"
  "m5stack_atoms3|esp32:esp32:m5stack_atoms3|M5Stack AtomS3 / AtomS3 Lite"
  "xiao_esp32s3|esp32:esp32:XIAO_ESP32S3|Seeed XIAO ESP32S3"
  "heltec_wifi_lora_32_v3|esp32:esp32:heltec_wifi_lora_32_V3|Heltec WiFi LoRa 32 V3"
  "esp32|esp32:esp32:esp32|ESP32 DevKit and most plain ESP32 boards"
  "m5stick|esp32:esp32:esp32|M5Stack M5Stick (the original, black and white screen)|M5STICK"
  "m5stickc|esp32:esp32:m5stack_stickc:PartitionScheme=default|M5Stack M5StickC"
  "m5stickc_plus|esp32:esp32:m5stack_stickc_plus:PartitionScheme=default|M5Stack M5StickC Plus"
  "m5stickc_plus2|esp32:esp32:m5stack_stickc_plus2|M5Stack M5StickC Plus2"
  "m5stack_atom|esp32:esp32:m5stack_atom:PartitionScheme=default|M5Stack Atom Lite / Atom Matrix"
  "m5stack_core|esp32:esp32:m5stack_core|M5Stack Core (Basic / Gray)"
  "lilygo_t_display|esp32:esp32:lilygo_t_display|LilyGO T-Display (ESP32, 1.14 inch color screen)"
  "lilygo_lora32_v21|esp32:esp32:ttgo-lora32:Revision=TTGO_LoRa32_v21new|LilyGO / TTGO LoRa32 V2.1 (T3 V1.6)"
  "heltec_wifi_lora_32_v2|esp32:esp32:heltec_wifi_lora_32_V2|Heltec WiFi LoRa 32 V2"
  "esp32c3|esp32:esp32:esp32c3|ESP32-C3 DevKit and SuperMini boards"
  "xiao_esp32c3|esp32:esp32:XIAO_ESP32C3|Seeed XIAO ESP32C3"
  "esp32c6|esp32:esp32:esp32c6|ESP32-C6 DevKit and most plain ESP32-C6 boards"
)

command -v arduino-cli >/dev/null || { echo "arduino-cli not found: see docs/esp32-ble.md" >&2; exit 1; }
mkdir -p "$OUT"
EXTRA=()
if [ -n "$VERSION" ]; then
  # Shown by the bridge ("hello ... fw=") and signed into update packages.
  [[ "$VERSION" =~ ^[A-Za-z0-9.+_-]{1,31}$ ]] || { echo "bad version: $VERSION" >&2; exit 1; }
  EXTRA+=(--build-property "compiler.cpp.extra_flags=-DMB_FW_VERSION=\"$VERSION\"")
fi
# Extra arguments for arduino-cli (CI uses this for --build-property
# runtime.tools.ctags.path=... on machines without the default tools).
if [ -n "${ARDUINO_CLI_EXTRA:-}" ]; then
  read -r -a more <<<"$ARDUINO_CLI_EXTRA"
  EXTRA+=("${more[@]}")
fi

for entry in "${BOARDS[@]}"; do
  IFS='|' read -r slug fqbn name board_name <<<"$entry"
  board_args=()
  [ -z "$board_name" ] || board_args=(--build-property "build.board=$board_name")
  echo "== $slug ($fqbn)"
  work="$OUT/work/$slug"
  arduino-cli compile --fqbn "$fqbn" --warnings all "${EXTRA[@]}" "${board_args[@]}" --output-dir "$work" "$SKETCH"
  props=$(arduino-cli compile --fqbn "$fqbn" "${EXTRA[@]}" "${board_args[@]}" --show-properties "$SKETCH")
  prop() { grep -m1 "^$1=" <<<"$props" | cut -d= -f2-; }
  board=$(prop build.board)
  mcu=$(prop build.mcu)
  boot_addr=$(prop build.bootloader_addr)
  flash_size=$(prop build.flash_size)
  core_path=$(prop runtime.platform.path)
  cp "$work/meshbridge_ble.ino.bootloader.bin" "$OUT/meshbridge_ble-$slug.bootloader.bin"
  cp "$work/meshbridge_ble.ino.partitions.bin" "$OUT/meshbridge_ble-$slug.partitions.bin"
  cp "$work/meshbridge_ble.ino.bin" "$OUT/meshbridge_ble-$slug.bin"
  cp "$core_path/tools/partitions/boot_app0.bin" "$OUT/boot_app0.bin"
  python3 - "$OUT/meshbridge_ble-$slug.json" "$slug" "$fqbn" "$name" "$board" "$mcu" "$boot_addr" "$flash_size" <<'EOF'
import json, sys
out, slug, fqbn, name, board, mcu, boot, flash = sys.argv[1:]
json.dump({"slug": slug, "fqbn": fqbn, "name": name, "board": board, "mcu": mcu,
           "bootloader_offset": int(boot, 16), "flash_size": flash}, open(out, "w"), indent=1)
EOF
done
rm -rf "$OUT/work"
ls -l "$OUT"
