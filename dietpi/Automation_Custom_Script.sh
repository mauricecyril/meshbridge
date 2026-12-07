#!/bin/bash
# DietPi runs this once, as root, at the end of the first-boot setup
# (AUTO_SETUP_CUSTOM_SCRIPT_EXEC=0). It installs meshbridge from the copy of
# this repository placed in the boot partition under meshbridge/.
# Log: /var/lib/dietpi/logs/dietpi-firstrun-setup.log
set -euo pipefail

for d in /boot/firmware /boot; do
  if [ -f "$d/meshbridge/install.sh" ]; then BOOT="$d"; break; fi
done
[ -n "${BOOT:-}" ] || { echo "meshbridge: repository not found in boot partition" >&2; exit 1; }

echo "meshbridge: installing from $BOOT/meshbridge"
rm -rf /opt/meshbridge-src
cp -r "$BOOT/meshbridge" /opt/meshbridge-src
chown -R root:root /opt/meshbridge-src
chmod -R go-w /opt/meshbridge-src
# Ship-your-own config: boot/meshbridge/config.toml wins over the example.
# It may hold a Bluetooth PIN, so it is never world-readable (install.sh
# then gives the service's group read access).
if [ -f /opt/meshbridge-src/config.toml ]; then
  install -d -m 750 /etc/meshbridge
  install -m 600 /opt/meshbridge-src/config.toml /etc/meshbridge/config.toml
  rm -f /opt/meshbridge-src/config.toml
fi
if [ -f /opt/meshbridge-src/WITH_BLE ]; then
  bash /opt/meshbridge-src/install.sh --with-ble
else
  bash /opt/meshbridge-src/install.sh
fi

# Security: Automation_Custom_PreScript.sh leaves a marker when the
# password in dietpi.txt was left at a well-known value. Force a change at
# first login instead of leaving it usable.
if [ -f /var/lib/meshbridge-weak-password ]; then
  passwd -e root >/dev/null; passwd -e dietpi >/dev/null 2>&1 || true
  rm -f /var/lib/meshbridge-weak-password
  echo "meshbridge: default password detected; change forced at next login"
fi

# The boot partition copy is no longer needed (it may hold your config).
rm -rf "$BOOT/meshbridge"
echo "meshbridge: done"
