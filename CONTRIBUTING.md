# Building and forking

Thanks for wanting to build on meshbridge. This guide shows how to build and test every part
from source and how the pieces fit together, so you can fork it and make it your own.

> This project is AI-assisted (see the disclaimer in the [README](README.md)) and is an
> **unsupported proof of concept**. There is no issue tracker and no support, and pull requests
> may not be reviewed. Forking is welcome: the steps below work the same in your fork.

## Before you change anything

1. Read [docs/relay-rules.md](docs/relay-rules.md). It's the spec that every version (Python,
   ESP32, phone app) follows. A change to relay behaviour must be made in **all** versions,
   or documented as a difference.
2. Skim [docs/architecture.md](docs/architecture.md) for where things live.

## Fork and clone

```bash
# on GitHub: press "Fork", then
git clone https://github.com/<you>/meshbridge.git
cd meshbridge
git remote add upstream https://github.com/YOUR_GITHUB_USER/meshbridge.git   # to pull later fixes
```

If you publish your fork, replace `YOUR_GITHUB_USER` in the README and in
`deploy/meshbridge.service` (`Documentation=` line) with your account.

## Build and test each part

### Python bridge (Pi, Linux, Docker)

Needs Python 3.9+ (3.11+ recommended).

```bash
python3 -m venv .venv
.venv/bin/pip install -r bridge/requirements.txt pytest bandit
.venv/bin/python -m pytest -q tests/          # ~10 s, no radios needed
.venv/bin/bandit -q -r bridge -lll           # security lint, as in CI
```

Run against real radios (both plugged in, your user in the `dialout` group):

```bash
.venv/bin/python bridge/meshbridge.py --list-ports
.venv/bin/python bridge/meshbridge.py --list-channels -c bridge/config.example.toml
.venv/bin/python bridge/meshbridge.py -v -c bridge/config.example.toml     # -v = debug log
```

Install it as a service from your working copy: `sudo ./install.sh`.

**Tests use fake radios.** `tests/test_meshbridge.py` has fakes for both libraries
(`FakeMC`, `FakeIface`) and an end-to-end test that runs the real `Bridge.run()` against them.
Copy that pattern for new features. There is also a soak test that relays 50,000 messages and
fails if memory keeps growing.

**Upgrading the radio libraries:** bump the exact versions in `bridge/requirements.txt`, run
the tests, and try it on real radios before committing.

### Raspberry Pi image

Needs a Linux machine with `curl xz-utils mtools fdisk` (no root).

```bash
./tools/build-image.sh --board rpi234 --generic      # Pi Zero 2 W, 3, 4
./tools/build-image.sh --board rpi5 --generic        # Pi 5
```

Check the result without flashing:

```bash
IMG=build/meshbridge-rpi234.img.xz
xz -dk "$IMG"
START=$(sfdisk -d "${IMG%.xz}" | awk -F'[=,]' '/start=/{gsub(/ /,"",$2); print $2; exit}')
MTOOLS_SKIP_CHECK=1 mdir -i "${IMG%.xz}@@$((START*512))" ::/meshbridge
MTOOLS_SKIP_CHECK=1 mtype -i "${IMG%.xz}@@$((START*512))" ::/dietpi.txt | grep '^AUTO_SETUP_'
```

Test a real first boot on a spare SD card whenever you change `dietpi/` or `tools/`.

### Docker

```bash
docker compose build && docker compose up
```

To update the pinned base image, look up the new digest
(`docker buildx imagetools inspect python:3.12-slim`) and replace it in the `Dockerfile`.

### ESP32 sketch

Needs [arduino-cli](https://arduino.github.io/arduino-cli/) (or Arduino IDE 2) and the
Espressif ESP32 core.

```bash
arduino-cli core update-index
arduino-cli core install esp32:esp32
arduino-cli compile --fqbn esp32:esp32:esp32s3 esp32/meshbridge_esp32
arduino-cli compile --fqbn esp32:esp32:heltec_wifi_lora_32_V3 esp32/meshbridge_esp32

# host test of the protobuf helpers, with sanitizers (needs g++)
g++ -std=c++17 -Wall -fsanitize=address,undefined -I esp32/meshbridge_esp32 \
    esp32/tests/test_protobuf_lite.cpp -o /tmp/pbtest && /tmp/pbtest
```

Keep helper structs and functions that appear in function signatures in a header (like
`protobuf_lite.h`): the Arduino build puts generated prototypes at the top of the `.ino`,
before any struct defined there.

### ESP32 Bluetooth sketch (setup F)

Also needs the **NimBLE-Arduino** library (2.x; 1.x will not compile).

```bash
arduino-cli lib install "NimBLE-Arduino@2.6.0" "LovyanGFX@1.3.2"   # LovyanGFX: the screen
arduino-cli compile --warnings all --fqbn esp32:esp32:esp32s3 esp32/meshbridge_ble
arduino-cli compile --warnings all --fqbn esp32:esp32:heltec_wifi_lora_32_V3 esp32/meshbridge_ble

# host tests of its rules, message codecs and command input checks, with sanitizers
g++ -std=c++17 -Wall -Wextra -Werror -fsanitize=address,undefined -I esp32/meshbridge_ble \
    esp32/tests/test_ble_bridge_logic.cpp -o /tmp/bletest && /tmp/bletest
# its screen and button
g++ -std=c++17 -Wall -Wextra -Werror -fsanitize=address,undefined -I esp32/meshbridge_ble \
    esp32/tests/test_screen_logic.cpp -o /tmp/screentest && /tmp/screentest
g++ -std=c++17 -Wall -Wextra -Werror -fsanitize=address,undefined -I esp32/meshbridge_ble \
    esp32/tests/test_screen_config.cpp -o /tmp/screencfg && /tmp/screencfg
```

All code lives in `.cpp`/`.h` files; the `.ino` only names the sketch. `protobuf_lite.h` is a
copy of the one in `meshbridge_esp32/` (CI fails if they differ): change both. Put your own
radio addresses and PINs in `config.h` only locally, never in a commit. The phone side of its
control protocol is `mobile/lib/src/core/remote_proto.dart` (tests in `mobile/test/remote_test.dart`).

### The same sketch on nRF52840

`esp32/meshbridge_ble` also builds for nRF52840 boards with the
[n-able core](https://github.com/h2zero/n-able-Arduino). Chip-specific code lives only in
`platform.h` / `platform.cpp`; a change anywhere else must compile for both chips (CI builds
both). Needs `arduino-cli`, Python 3 and `pip install adafruit-nrfutil`:

```bash
tools/build-nrf52840.sh                      # → build/nrf52840/*.uf2 (S140 v6 and v7 bootloaders)
python -m pytest -q tests/test_hex2uf2.py    # the HEX → UF2 converter it uses
```

Details, the Arduino IDE route and the board table: [docs/nrf52840.md](docs/nrf52840.md).

### Firmware releases, signing and the web flasher

```bash
pip install cryptography
tools/build-esp32.sh build/esp32 0.2.0+mytest        # every ESP32 board in its BOARDS list
tools/build-nrf52840.sh build/nrf52840 0.2.0+mytest  # both nRF52840 bootloader types
python3 tools/make-release.py --esp32 build/esp32 --nrf build/nrf52840 \
    --version 0.2.0+mytest --out build/release      # add --key signing-key.pem to sign
tools/build-flasher-site.sh build/release build/site # needs npm (fetches the pinned ESP Web Tools)
python3 -m http.server -d build/site 8000            # web flasher at http://localhost:8000
python -m pytest -q tests/test_firmware_tools.py     # signing and release tool tests
```

The signed text (descriptor) is built in three places that must agree:
`tools/sign-firmware.py` (`descriptor()`), `esp32/meshbridge_ble/ota_logic.h`
(`otaDescriptor()`) and `mobile/lib/src/firmware/firmware_catalog.dart` (`otaDescriptor()`).
The app test checks a signature made by the Python tool. Never commit a private key or a
generated `ota_key.h` with a real key; CI writes it from the `FIRMWARE_SIGNING_KEY` secret.
Full guide: [docs/firmware-updates.md](docs/firmware-updates.md).

### Phone app

See [mobile/README.md](mobile/README.md) ("Building for Android", "Building for iOS", "Testing").
In short:

```bash
cd mobile
flutter pub get
flutter analyze
flutter test
flutter build apk --release
```

### Run everything CI runs

```bash
.venv/bin/pip install cryptography
.venv/bin/python -m pytest -q tests/ && .venv/bin/bandit -q -r bridge tools -lll
shellcheck install.sh tools/*.sh dietpi/*.sh
g++ -std=c++17 -fsanitize=address,undefined -I esp32/meshbridge_esp32 esp32/tests/test_protobuf_lite.cpp -o /tmp/pbtest && /tmp/pbtest
g++ -std=c++17 -Wall -Wextra -Werror -fsanitize=address,undefined -I esp32/meshbridge_ble esp32/tests/test_ble_bridge_logic.cpp -o /tmp/bletest && /tmp/bletest
cmp esp32/meshbridge_esp32/protobuf_lite.h esp32/meshbridge_ble/protobuf_lite.h
arduino-cli compile --fqbn esp32:esp32:esp32s3 esp32/meshbridge_esp32
tools/build-esp32.sh
tools/build-nrf52840.sh
(cd mobile && flutter analyze && flutter test)
```

GitHub Actions runs the same steps on every push and pull request
([.github/workflows/ci.yml](.github/workflows/ci.yml)). Forks get it automatically once you
enable Actions on the fork.

## Making a change

1. Create a branch: `git checkout -b my-change`.
2. Keep the style of the file you're editing: plain, commented code; no new dependencies
   unless they clearly pay for themselves (the bridge has to run on a Pi Zero and an ESP32).
3. Add or update tests. Relay-rule changes need tests in every version they touch.
4. Update the docs: README (user-facing), `docs/relay-rules.md` (behaviour), `CHANGELOG.md`.
5. Run the checks above, then open a pull request. The template has a short checklist.

### Rules that keep the project safe

- **Never commit personal data:** no passwords, Wi-Fi names or keys, channel PSKs, real
  hostnames, IP addresses, home-directory paths or e-mail addresses. Use placeholders such as
  `MyWiFi`, `CHANGE_ME`, `YOUR_GITHUB_USER`. `config.toml`, `build/` and images are git-ignored.
- **Never relay DMs.** Only channel broadcasts on configured pairs cross between meshes.
- **Every buffer must be bounded** (queues, caches, line buffers), and radio input must be
  length-checked before use.
- **Secrets never go on a command line** (they show in `ps` and shell history).
- Keep the systemd sandbox tight; if a feature needs more (network, Bluetooth), open only that.

## Releasing (maintainers)

1. Update `CHANGELOG.md` and the version note at its top.
2. Make sure CI is green and test on real radios (at least the Pi version).
3. Build generic images: `./tools/build-image.sh --board rpi234 --generic` and `--board rpi5 --generic`.
4. Tag (`git tag v0.x.y && git push --tags`) and create a GitHub release with the two
   `.img.xz` files and their `.sha256` files. **Only attach `--generic` images.**
5. Firmware is published by CI on every push to `main` (the `firmware-test-build`
   pre-release, signed if `FIRMWARE_SIGNING_KEY` is set). Before the first signed build, make
   the key once (`tools/sign-firmware.py keygen`), store it as that secret and keep an offline
   backup: bridges running signed firmware accept updates only from that key.

## Security

This is an unsupported proof of concept; see [SECURITY.md](SECURITY.md). If you find a
security problem, fix it in your fork.
