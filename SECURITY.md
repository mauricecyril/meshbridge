# Security policy

## Unsupported proof of concept

meshbridge is an AI-assisted, **unsupported proof of concept**. There is no security support,
no issue tracker and no promised response time, and fixes may never be released here. Review
the code before you run it, keep it off networks you don't control, and if you find a problem,
fix it in your own fork.

## What the code covers

- The Python bridge, installer, systemd unit and udev rule
- The Raspberry Pi image builder and DietPi first-boot scripts
- The ESP32 sketches (wired, and the Bluetooth bridge for ESP32 and nRF52840 boards),
  including firmware updates over Bluetooth and the release signing tools
- The web flasher in `flasher/`
- The phone app in `mobile/`

Radio firmware (MeshCore, Meshtastic) and the libraries we use belong to their own projects.

## Signed firmware

Release firmware is signed in CI with the `FIRMWARE_SIGNING_KEY` repository secret when it is
set (see [docs/firmware-updates.md](docs/firmware-updates.md#11-signing-your-own-builds-and-forks)).
Never commit a private key. In a fork, make your own key: bridges running signed firmware
accept updates only from the key they were built with.

## Design notes

See [docs/security.md](docs/security.md) for the threat model and protections, and
[docs/relay-rules.md](docs/relay-rules.md) for exactly what is and isn't relayed.
