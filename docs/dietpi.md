# Raspberry Pi image details (DietPi)

## What the image changes in stock DietPi

`tools/build-image.sh` (and the ready-made [`dietpi/dietpi.txt`](../dietpi/dietpi.txt)) set:

| Setting | Value | Why |
|---|---|---|
| `AUTO_SETUP_AUTOMATED` | `1` | unattended first boot |
| `AUTO_SETUP_GLOBAL_PASSWORD` | yours, prompted or `MB_PASSWORD` (`CHANGE_ME` in the repo file) | login password for `root` and `dietpi` |
| `AUTO_SETUP_NET_HOSTNAME` | `meshbridge` | reach it as `meshbridge.local` |
| `AUTO_SETUP_TIMEZONE` / `LOCALE` / `KEYBOARD` | `UTC` / `C.UTF-8` / `us` (`--timezone`, `--locale`) | set for your location |
| `AUTO_SETUP_NET_WIFI_COUNTRY_CODE` | `US` (`--country`) | set to your country for legal Wi-Fi channels |
| `AUTO_SETUP_NET_WIFI_ENABLED` | `1` if you gave an SSID | Wi-Fi, else Ethernet |
| `AUTO_SETUP_BOOT_WAIT_FOR_NETWORK` | `0` | the bridge doesn't need the network; boot faster |
| `CONFIG_SERIAL_CONSOLE_ENABLE` | `0` | not needed |
| `AUTO_SETUP_APT_INSTALLS` | `python3 python3-venv python3-pip` | runtime |
| `AUTO_SETUP_CUSTOM_SCRIPT_EXEC` | `0` | run `Automation_Custom_Script.sh` from the boot partition |
| `SURVEY_OPTED_IN` | `0` | no DietPi survey upload |
| `AUTO_SETUP_SSH_PUBKEY` + `SOFTWARE_DISABLE_SSH_PASSWORD_LOGINS=1` | only with `--ssh-key` | key-only SSH |

Everything else is DietPi's default (Dropbear SSH, RAM logging, no web server, no desktop).

## First boot sequence

1. `Automation_Custom_PreScript.sh` notes if the password was left at a known default.
2. DietPi expands the filesystem, connects to the network, updates Debian and installs Python.
3. `Automation_Custom_Script.sh` copies `boot/meshbridge/` to `/opt/meshbridge-src`, runs
   `install.sh`, forces a password change if the default was kept, and deletes the copy from
   the boot partition.
4. The bridge service starts and is enabled for every boot.

Progress: `/var/lib/dietpi/logs/dietpi-firstrun-setup.log`.

## Generic image for publishing

`./tools/build-image.sh --board rpi234 --generic` makes an image with no Wi-Fi and the
password `dietpi`, which must be changed at the first login. Only this kind of image is safe
to attach to a GitHub release; images built with your own settings contain your Wi-Fi password.

## Pi Zero 2 W notes

- It has one micro-USB data port (the one marked USB, not PWR). Use an OTG hub for the two radios.
- First boot takes 10–20 minutes. Leave it alone until `meshbridge.local` answers SSH.
- Use a 2.5 A supply; a weak supply plus two radios causes random resets.
