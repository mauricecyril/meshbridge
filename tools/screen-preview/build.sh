#!/usr/bin/env bash
# Pictures of the bridge's screens, one PNG per screen size (see preview.cpp).
# Usage: tools/screen-preview/build.sh <LovyanGFX folder> [output folder]
set -euo pipefail
[ $# -ge 1 ] || { echo "usage: $0 <LovyanGFX folder> [output folder]" >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
LGFX="$(cd "$1" && pwd)"
OUT="${2:-build/screens}"
mkdir -p "$OUT"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mapfile -t sdl < <(sdl2-config --cflags --libs | tr " " "\n" | grep .)
# The library's font tables and picture decoders are C files.
(cd "$work" && find "$LGFX/src/lgfx/Fonts" "$LGFX/src/lgfx/utility" -name '*.c' -print0 | xargs -0 -P 4 -n 4 gcc -O0 -c)
g++ -std=c++17 -O0 -DLGFX_USE_V1 -I "$LGFX/src" -I "$HERE/../../esp32/meshbridge_ble" \
    "$HERE/preview.cpp" "$LGFX"/src/lgfx/v1/*.cpp "$work"/*.o "${sdl[@]}" -o "$work/preview"
for size in "128 64 oled" "128 128 atoms3" "320 240 core" "240 135 stick" "160 80 small" "480 320 large"; do
  read -r w h name <<<"$size"
  "$work/preview" "$w" "$h" | python3 -I "$HERE/to_png.py" "$OUT/bridge-screens-$name.png"
done
ls -l "$OUT"
