#!/usr/bin/env bash
# Build a ready-to-flash meshbridge image from the official DietPi image.
# No root needed: the FAT boot partition is edited in place with mtools.
#
#   ./tools/build-image.sh --board rpi234   # Pi Zero 2 W, Pi 3B/3B+, Pi 4, Pi 400
#   ./tools/build-image.sh --board rpi5     # Pi 5 / Pi 500
#
# Options:
#   --wifi-ssid S     Wi-Fi network name (omit for Ethernet only)
#   --ssh-key FILE    public key to install; password SSH logins are then disabled
#   --timezone TZ     an IANA zone such as Europe/London (default UTC)
#   --locale L        such as en_GB.UTF-8 (default C.UTF-8)
#   --country CC      Wi-Fi regulatory country, e.g. US, GB, DE (default US)
#   --no-verify       build even if DietPi publishes no checksum (not recommended)
#   --ble             set up Bluetooth on first boot (for radios connected over BLE;
#                     use with --config pointing at a config with transport = "ble")
#   --config FILE     your config.toml to bake in (default: config.example.toml)
#   --generic         no secrets at all: password defaults to "dietpi" with a forced
#                     change at first login, no Wi-Fi (Ethernet or edit the card).
#                     Use this for images you publish.
#   --out DIR         output folder (default: build/)
#
# Secrets are never taken as command-line arguments (they would show in `ps`
# and shell history). The login password and Wi-Fi password are prompted for,
# or read from the environment variables MB_PASSWORD and MB_WIFI_PASS.
# An image built with your Wi-Fi contains that password: don't share it.
#
# Needs: curl xz-utils mtools fdisk (sudo apt install curl xz-utils mtools fdisk)
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOARD=rpi234 SSID="" SSHKEY="" CONFIG="" GENERIC=0 OUT="$REPO/build"
PASSWORD="${MB_PASSWORD:-}" WIFIPASS="${MB_WIFI_PASS:-}"
TIMEZONE=UTC LOCALE=C.UTF-8 COUNTRY=US VERIFY=1 BLE=0
BASE_URL=https://dietpi.com/downloads/images

while [ $# -gt 0 ]; do
  case "$1" in
    --board) BOARD="$2"; shift 2 ;;
    --password|--wifi-pass) echo "$1 is not accepted on the command line; you will be prompted (or set MB_PASSWORD / MB_WIFI_PASS)" >&2; exit 1 ;;
    --wifi-ssid) SSID="$2"; shift 2 ;;
    --timezone) TIMEZONE="$2"; shift 2 ;;
    --locale) LOCALE="$2"; shift 2 ;;
    --country) COUNTRY="$2"; shift 2 ;;
    --no-verify) VERIFY=0; shift ;;
    --ble) BLE=1; shift ;;
    --ssh-key) SSHKEY="$2"; shift 2 ;;
    --config) CONFIG="$2"; shift 2 ;;
    --generic) GENERIC=1; shift ;;
    --out) OUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,36p' "$0"; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 1 ;;
  esac
done

for tool in curl xz mcopy mtype mmd sfdisk sha256sum; do
  command -v "$tool" >/dev/null || { echo "missing $tool: sudo apt install curl xz-utils mtools fdisk" >&2; exit 1; }
done

# DietPi has renamed its Pi images over time; try the known names newest first.
case "$BOARD" in
  rpi234) CANDIDATES="DietPi_RPi234-ARMv8-Trixie DietPi_RPi-ARMv8-Trixie DietPi_RPi234-ARMv8-Bookworm DietPi_RPi-ARMv8-Bookworm" ;;
  rpi5)   CANDIDATES="DietPi_RPi5-ARMv8-Trixie DietPi_RPi-ARMv8-Trixie DietPi_RPi5-ARMv8-Bookworm DietPi_RPi-ARMv8-Bookworm" ;;
  *) echo "--board must be rpi234 or rpi5" >&2; exit 1 ;;
esac

# ---- secrets (never written anywhere except into the image) ----
if [ "$GENERIC" = 1 ]; then
  PASSWORD=dietpi SSID="" SSHKEY=""
else
  if [ -z "$PASSWORD" ]; then
    read -rsp "Login password for the Pi (root and dietpi): " PASSWORD; echo
  fi
  case "$PASSWORD" in ""|dietpi|CHANGE_ME|raspberry|password)
    echo "Pick a real password (or use --generic for a shareable image)." >&2; exit 1 ;;
  esac
  if [ -n "$SSID" ] && [ -z "$WIFIPASS" ]; then
    read -rsp "Wi-Fi password for $SSID: " WIFIPASS; echo
  fi
fi
# Plain values only: these go into config files via sed.
[[ "$TIMEZONE" =~ ^[A-Za-z0-9_+/-]+$ ]] || { echo "bad --timezone" >&2; exit 1; }
[[ "$LOCALE" =~ ^[A-Za-z0-9_.@-]+$ ]] || { echo "bad --locale" >&2; exit 1; }
[[ "$COUNTRY" =~ ^[A-Z]{2}$ ]] || { echo "--country must be two capital letters" >&2; exit 1; }
if [ -n "$SSHKEY" ]; then
  KEYLINE="$(head -1 "$SSHKEY")"
  [[ "$KEYLINE" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)\ [A-Za-z0-9+/=]+(\ [A-Za-z0-9@._-]*)?$ ]] \
    || { echo "--ssh-key: first line is not a valid public key (or has an unusual comment)" >&2; exit 1; }
fi
for v in "$PASSWORD" "$SSID" "$WIFIPASS"; do
  # These characters would break the sed/quoting used below.
  case "$v" in *"'"*|*$'\n'*|*"|"*|*"&"*|*"\\"*)
    echo "Passwords and SSID may not contain ' | & \\ or newlines" >&2; exit 1 ;; esac
done

mkdir -p "$OUT/cache"
cd "$OUT/cache"

# ---- download + verify ----
NAME=""
for c in $CANDIDATES; do
  if curl -fsI "$BASE_URL/$c.img.xz" >/dev/null 2>&1; then NAME="$c"; break; fi
done
[ -n "$NAME" ] || { echo "Could not find a DietPi image for $BOARD at $BASE_URL" >&2; exit 1; }
echo "==> Base image: $NAME"
[ -f "$NAME.img.xz" ] || curl -fL --progress-bar -o "$NAME.img.xz" "$BASE_URL/$NAME.img.xz"
if curl -fsSL -o "$NAME.img.xz.sha256" "$BASE_URL/$NAME.img.xz.sha256"; then
  echo "$(awk '{print $1}' "$NAME.img.xz.sha256")  $NAME.img.xz" | sha256sum -c - \
    || { rm -f "$NAME.img.xz"; echo "checksum mismatch, deleted download; rerun" >&2; exit 1; }
elif [ "$VERIFY" = 1 ]; then
  echo "No .sha256 published next to the image, refusing to build an unverified image." >&2
  echo "Re-run with --no-verify only if you trust the download." >&2
  exit 1
else
  echo "warning: --no-verify given, image NOT verified" >&2
fi

WORK="$OUT/meshbridge-$BOARD.img"
echo "==> Unpacking"
xz -dc "$NAME.img.xz" > "$WORK"

# ---- locate the FAT boot partition (first partition) ----
START=$(sfdisk -d "$WORK" | awk -F'[=,]' '/start=/{gsub(/ /,"",$2); print $2; exit}')
IMG="$WORK@@$((START * 512))"
export MTOOLS_SKIP_CHECK=1

# ---- edit dietpi.txt from the image itself, so keys match its DietPi version ----
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mtype -i "$IMG" ::/dietpi.txt | tr -d '\r' > "$TMP/dietpi.txt"
setkey() { # key value
  if grep -q "^$1=" "$TMP/dietpi.txt"; then
    sed -i "s|^$1=.*|$1=$2|" "$TMP/dietpi.txt"
  else
    echo "$1=$2" >> "$TMP/dietpi.txt"
  fi
}
# Same settings as dietpi/dietpi.txt in this repo (documented in docs/dietpi.md)
setkey AUTO_SETUP_AUTOMATED 1
setkey AUTO_SETUP_GLOBAL_PASSWORD "$PASSWORD"
setkey AUTO_SETUP_LOCALE "$LOCALE"
setkey AUTO_SETUP_KEYBOARD_LAYOUT us
setkey AUTO_SETUP_TIMEZONE "$TIMEZONE"
setkey AUTO_SETUP_NET_HOSTNAME meshbridge
setkey AUTO_SETUP_NET_WIFI_COUNTRY_CODE "$COUNTRY"
setkey AUTO_SETUP_BOOT_WAIT_FOR_NETWORK 0
setkey CONFIG_SERIAL_CONSOLE_ENABLE 0
setkey AUTO_SETUP_CUSTOM_SCRIPT_EXEC 0
setkey AUTO_SETUP_APT_INSTALLS "python3 python3-venv python3-pip"
setkey SURVEY_OPTED_IN 0
if [ -n "$SSID" ]; then
  setkey AUTO_SETUP_NET_WIFI_ENABLED 1
  mtype -i "$IMG" ::/dietpi-wifi.txt | tr -d '\r' > "$TMP/dietpi-wifi.txt"
  sed -i "s|^aWIFI_SSID\[0\]=.*|aWIFI_SSID[0]='$SSID'|; s|^aWIFI_KEY\[0\]=.*|aWIFI_KEY[0]='$WIFIPASS'|" "$TMP/dietpi-wifi.txt"
  grep -q "^aWIFI_SSID\[0\]='$SSID'" "$TMP/dietpi-wifi.txt" || { echo "could not set Wi-Fi in dietpi-wifi.txt" >&2; exit 1; }
  mcopy -o -i "$IMG" "$TMP/dietpi-wifi.txt" ::/dietpi-wifi.txt
else
  setkey AUTO_SETUP_NET_WIFI_ENABLED 0
fi
if [ -n "$SSHKEY" ]; then
  setkey AUTO_SETUP_SSH_PUBKEY "$KEYLINE"
  setkey SOFTWARE_DISABLE_SSH_PASSWORD_LOGINS 1
fi
mcopy -o -i "$IMG" "$TMP/dietpi.txt" ::/dietpi.txt

# ---- add first-boot scripts and a clean copy of the repository ----
mcopy -o -i "$IMG" "$REPO/dietpi/Automation_Custom_Script.sh" ::/Automation_Custom_Script.sh
mcopy -o -i "$IMG" "$REPO/dietpi/Automation_Custom_PreScript.sh" ::/Automation_Custom_PreScript.sh
STAGE="$TMP/meshbridge"
mkdir -p "$STAGE/bridge" "$STAGE/deploy"
cp "$REPO/install.sh" "$STAGE/"
cp "$REPO/bridge/meshbridge.py" "$REPO/bridge/requirements.txt" "$REPO/bridge/config.example.toml" "$STAGE/bridge/"
cp "$REPO/deploy/meshbridge.service" "$REPO/deploy/99-meshbridge.rules" "$STAGE/deploy/"
[ -n "$CONFIG" ] && cp "$CONFIG" "$STAGE/config.toml"
if [ "$BLE" = 1 ] || { [ -n "$CONFIG" ] && grep -qE '^[[:space:]]*transport[[:space:]]*=[[:space:]]*"ble"' "$CONFIG"; }; then
  touch "$STAGE/WITH_BLE"
fi
mmd -i "$IMG" ::/meshbridge 2>/dev/null || true
mcopy -s -o -i "$IMG" "$STAGE"/* ::/meshbridge/

echo "==> Compressing"
xz -T0 -6 -f "$WORK"
( cd "$OUT" && sha256sum "$(basename "$WORK").xz" > "$(basename "$WORK").xz.sha256" )
echo
echo "Image ready: $WORK.xz"
[ -n "$SSID" ] && echo "This image contains your Wi-Fi password. Keep it private."
echo "Flash it with Raspberry Pi Imager (Use custom) or balenaEtcher, boot the Pi with"
echo "both Heltec boards plugged in, and wait ~10-20 min for the first-boot setup."
[ "$GENERIC" = 1 ] && echo "Generic image: log in as root / dietpi and you will be asked for a new password."
