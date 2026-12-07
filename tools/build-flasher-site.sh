#!/usr/bin/env bash
# Assembles the web flasher site: the page (flasher/), the release files
# (tools/make-release.py output) and a pinned copy of ESP Web Tools, so the
# site loads nothing from other servers.
#
# Usage: tools/build-flasher-site.sh <release-dir> <site-dir>
# Try it locally (Web Serial needs https or localhost):
#   tools/build-flasher-site.sh build/release build/site
#   python3 -m http.server -d build/site 8000     # then open http://localhost:8000
set -euo pipefail

cd "$(dirname "$0")/.."
REL="${1:?release dir}"
SITE="${2:?site dir}"
EWT_VERSION="10.5.2"   # esphome/esp-web-tools, Apache-2.0
# npm checks the package against the registry's integrity hash; we also pin it.
EWT_INTEGRITY="sha512-i5qsHv1bnrb/9gmKEN7qIaDTMOMy6OctrgFVXStrU2s79erY2Z7IKydveNk0eDhQTarfwyR4eXspOUIF6kYawg=="

[ -f "$REL/firmware.json" ] || { echo "$REL/firmware.json missing: run tools/make-release.py first" >&2; exit 1; }
rm -rf "$SITE"
mkdir -p "$SITE/vendor/esp-web-tools" "$SITE/img"
cp flasher/index.html flasher/style.css flasher/app.js "$SITE/"
cp flasher/img/*.svg "$SITE/img/"
# Release files sit next to the page (the manifests name them relatively).
find "$REL" -maxdepth 1 -type f -exec cp {} "$SITE/" \;

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
(cd "$tmp" && npm pack "esp-web-tools@$EWT_VERSION" --json >pack.json)
got=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[0]['integrity'])" "$tmp/pack.json")
[ "$got" = "$EWT_INTEGRITY" ] || { echo "esp-web-tools integrity mismatch: $got" >&2; exit 1; }
tar xzf "$tmp/esp-web-tools-$EWT_VERSION.tgz" -C "$tmp"
cp "$tmp"/package/dist/web/*.js "$SITE/vendor/esp-web-tools/"
cp "$tmp/package/LICENSE" "$SITE/vendor/esp-web-tools/LICENSE"
# GitHub Pages runs Jekyll unless told not to (it would hide nothing here,
# but skipping it is faster and serves every file as is).
touch "$SITE/.nojekyll"
cat >"$SITE/README.txt" <<'TXT'
MeshBridge web flasher (offline copy)

Browsers only allow USB access from https pages or from your own computer
("localhost"), so opening index.html straight from the folder does not work.
Instead:

  1. Unzip this folder.
  2. Open a terminal in it and run:   python3 -m http.server 8000
  3. In Chrome or Edge on a computer, open:   http://localhost:8000
  4. Pick your board and press Install. Stop the server (Ctrl+C) when done.

Everything the page needs is in this folder; it loads nothing from the internet.
See docs/firmware-updates.md in the repository for the full guide.
TXT
echo "site in $SITE ($(find "$SITE" -type f | wc -l) files)"
