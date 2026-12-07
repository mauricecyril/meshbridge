#!/bin/bash
# DietPi runs this once, as root, early in first boot, while dietpi.txt still
# holds the plain-text password. It only checks for a weak password; the
# actual install happens in Automation_Custom_Script.sh.
for d in /boot/firmware /boot; do
  [ -f "$d/dietpi.txt" ] && CONF="$d/dietpi.txt" && break
done
pw=$(sed -n 's/^AUTO_SETUP_GLOBAL_PASSWORD=//p' "${CONF:-/dev/null}" | tr -d '\r')
case "$pw" in
  ""|dietpi|CHANGE_ME|raspberry|password) touch /var/lib/meshbridge-weak-password ;;
esac
exit 0
