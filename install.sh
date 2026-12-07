#!/usr/bin/env bash
# meshbridge installer for any systemd Linux (x86_64, arm64, armhf):
# Debian, Ubuntu, Raspberry Pi OS, DietPi, Fedora, Arch.
#
#   sudo ./install.sh              install or upgrade (keeps your config)
#   sudo ./install.sh --with-ble   also set up Bluetooth, for radios connected
#                                  over BLE (done automatically if your config
#                                  already uses transport = "ble")
#   sudo ./install.sh --uninstall  remove service, user and /opt/meshbridge
#                                  (keeps /etc/meshbridge/config.toml)
set -euo pipefail

PREFIX=/opt/meshbridge
CONF_DIR=/etc/meshbridge
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() { echo "error: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run as root (sudo $0)"
command -v systemctl >/dev/null || die "systemd is required"

WITH_BLE=0
[ "${1:-}" = "--with-ble" ] && WITH_BLE=1
grep -qsE '^[[:space:]]*transport[[:space:]]*=[[:space:]]*"ble"' "$CONF_DIR/config.toml" && WITH_BLE=1

if [ "${1:-}" = "--uninstall" ]; then
  systemctl disable --now meshbridge.service 2>/dev/null || true
  rm -f /etc/systemd/system/meshbridge.service /etc/udev/rules.d/99-meshbridge.rules
  systemctl daemon-reload; udevadm control --reload 2>/dev/null || true
  rm -rf "$PREFIX"
  id meshbridge >/dev/null 2>&1 && userdel meshbridge
  echo "meshbridge removed. Config kept in $CONF_DIR."
  exit 0
fi

echo "==> Installing system packages"
if command -v apt-get >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq python3 python3-venv python3-pip >/dev/null
elif command -v dnf >/dev/null; then
  dnf install -y -q python3 python3-pip
elif command -v pacman >/dev/null; then
  pacman -Sy --noconfirm --needed python python-pip >/dev/null
else
  command -v python3 >/dev/null || die "install Python 3.9+ first"
fi
python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' || die "Python 3.9+ required"

echo "==> Creating service user"
SERIAL_GROUP=dialout
getent group dialout >/dev/null || SERIAL_GROUP="uucp"   # Arch uses uucp
if ! id meshbridge >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir /var/lib/meshbridge \
          --shell /usr/sbin/nologin --groups "$SERIAL_GROUP" meshbridge
fi

if [ "$WITH_BLE" = 1 ]; then
  echo "==> Bluetooth support"
  if command -v apt-get >/dev/null; then
    apt-get install -y -qq bluez >/dev/null
  elif command -v dnf >/dev/null; then
    dnf install -y -q bluez
  elif command -v pacman >/dev/null; then
    pacman -S --noconfirm --needed bluez bluez-utils >/dev/null
  fi
  # DietPi ships with the on-board Bluetooth turned off.
  if [ -x /boot/dietpi/func/dietpi-set_hardware ]; then
    /boot/dietpi/func/dietpi-set_hardware bluetooth enable \
      || echo "    could not enable Bluetooth; use dietpi-config > Advanced Options > Bluetooth" >&2
  fi
  systemctl enable --now bluetooth.service 2>/dev/null \
    || echo "    bluetooth.service not running yet (a reboot may be needed)" >&2
  getent group bluetooth >/dev/null && usermod -aG bluetooth meshbridge
  echo "    Pair each radio once: see docs/bluetooth.md"
fi

echo "==> Copying program to $PREFIX"
install -d -m 755 "$PREFIX/bridge"
install -m 644 "$SRC/bridge/meshbridge.py" "$SRC/bridge/requirements.txt" "$PREFIX/bridge/"

echo "==> Python virtual environment (this takes a few minutes on a Pi Zero)"
[ -x "$PREFIX/venv/bin/python" ] || python3 -m venv "$PREFIX/venv"
"$PREFIX/venv/bin/pip" install -q --upgrade pip
python3 -c 'import sys; sys.exit(sys.version_info >= (3, 11))' && \
  "$PREFIX/venv/bin/pip" install -q tomli
"$PREFIX/venv/bin/pip" install -q -r "$PREFIX/bridge/requirements.txt"
chown -R root:root "$PREFIX"

echo "==> Config"
install -d -m 750 -o root -g meshbridge "$CONF_DIR"
if [ ! -f "$CONF_DIR/config.toml" ]; then
  install -m 640 -o root -g meshbridge "$SRC/bridge/config.example.toml" "$CONF_DIR/config.toml"
  echo "    wrote $CONF_DIR/config.toml (edit it to change channels)"
else
  echo "    keeping existing $CONF_DIR/config.toml"
fi
# The config can hold a Bluetooth PIN: readable by root and the service only,
# also when it was copied in some other way (e.g. the DietPi first-boot script).
chown root:meshbridge "$CONF_DIR/config.toml"
chmod 640 "$CONF_DIR/config.toml"

echo "==> systemd service and udev rule"
UNIT=/etc/systemd/system/meshbridge.service
install -m 644 "$SRC/deploy/meshbridge.service" "$UNIT"
[ "$SERIAL_GROUP" = dialout ] || sed -i "s/^SupplementaryGroups=dialout/SupplementaryGroups=$SERIAL_GROUP/" "$UNIT"
install -m 644 "$SRC/deploy/99-meshbridge.rules" /etc/udev/rules.d/99-meshbridge.rules
udevadm control --reload 2>/dev/null || true
systemctl daemon-reload
systemctl enable meshbridge.service >/dev/null
systemctl restart meshbridge.service

echo
echo "Done. meshbridge starts at every boot."
echo "  Live log:  journalctl -u meshbridge -f"
echo "  Status:    systemctl status meshbridge"
echo "  Config:    $CONF_DIR/config.toml  (then: sudo systemctl restart meshbridge)"
