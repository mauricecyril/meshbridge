#!/usr/bin/env bash
# CI helper for the release signing key. The private key comes in the
# SIGNING_KEY environment variable (the FIRMWARE_SIGNING_KEY secret, which
# ci.yml passes only on pushes to main). It is written to a private temporary
# file for the one command that needs it and deleted afterwards. Without a key
# both modes build unsigned firmware and say so.
#
#   tools/ci-signing-key.sh header
#       writes the public key into esp32/meshbridge_ble/ota_key.h
#   tools/ci-signing-key.sh release <make-release.py arguments>
#       runs tools/make-release.py, adding --key when there is one
set -euo pipefail

cd "$(dirname "$0")/.."
mode="${1:?header or release}"
shift

if [ -z "${SIGNING_KEY:-}" ]; then
  echo "No signing key: building UNSIGNED firmware (any phone paired with the bridge can update it)."
  case "$mode" in
    header) exit 0 ;;
    release) exec python3 tools/make-release.py "$@" ;;
    *) echo "unknown mode: $mode" >&2; exit 2 ;;
  esac
fi

umask 077
keyfile=$(mktemp "${RUNNER_TEMP:-/tmp}/mb-signing-XXXXXX")
trap 'rm -f "$keyfile"' EXIT
printf '%s\n' "$SIGNING_KEY" >"$keyfile"
# Fails (without printing the key) if it is not a P-256 private key.
pub=$(python3 tools/sign-firmware.py pubkey "$keyfile")
echo "Signing with release key ${pub:0:16}..."

case "$mode" in
  header)
    python3 tools/sign-firmware.py header "$keyfile" >esp32/meshbridge_ble/ota_key.h
    ;;
  release)
    python3 tools/make-release.py "$@" --key "$keyfile"
    ;;
  *) echo "unknown mode: $mode" >&2; exit 2 ;;
esac
