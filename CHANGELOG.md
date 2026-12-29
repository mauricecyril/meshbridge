# Changelog

All notable changes. The project is pre-1.0: settings and behaviour may still change.

## Unreleased

### Fixed
- **Bridge board: pairing with a PIN shown on the radio's screen.**
  - The typed PIN was stored and used again on the next try, but the radio shows a new one each
    time, so every later try failed. It is now used once and asked for again when needed. (A
    fixed PIN typed at that prompt is not stored either; set it ahead with the radio or `pin`.)
  - Choosing *PIN on screen* after trying a fixed PIN kept using the fixed one. The app now
    removes it.
  - *Try again*, *Pair now* or `pair` while the bridge was connecting or pairing could leave
    both radios waiting until a reboot.
  - App: the PIN prompt closes when the radio stops waiting, and a late PIN is not sent. A radio
    that hangs up while waiting is reported as "no PIN in time", not as a wrong PIN.
- **Bridge board: reaching the bridge from the phone.** If a phone's connection broke while it was
  being set up, the bridge could stop advertising until a reboot; it now starts again within
  seconds. While connecting to a radio it leaves airtime for the phone. The app retries the bridge
  at most about 15 s apart (was 60 s) and explains Android errors 133 and 147.

- **Bridge board: updates over Bluetooth that undid themselves.** The bridge lost the end of its
  status when it was longer than Bluetooth could take at once, so the app never learned that new
  firmware needed confirming, and the bridge went back to the old one. The bridge now waits for
  room, and the app also asks for that line. The app keeps trying for 9 minutes (was 3) and no longer
  advises switching the bridge off, which undoes the update.
- **Bridge board: a screen that looked frozen.** The display is switched off before a restart, and
  *Restart bridge* in the menu keeps new firmware instead of undoing it.

### Added
- **Bridge board: status screen and button menu** ([docs](docs/esp32-ble.md#screen-and-button)).
  M5Stick, M5Stack Core, AtomS3 and Heltec V3 show the radios, message counts, channels, the phone
  passkey and the settings. Press the button for the next screen, hold it for 1 second to choose or
  to pair a phone.
- **Bridge board: use a screen you wired yourself** ([docs](docs/esp32-ble.md#a-screen-you-wired-yourself)).
  Any ESP32, S3, C3 or C6 board can use an SSD1306, SH1106, SH1107, ST7735, ST7789, ILI9341 or
  ST7796 display and an extra button. Choose the display and its GPIO pins in the app (**Bridge
  board → Screen and button**) or with the new `screen` command; no special build is needed. Building
  the sketch yourself now needs the LovyanGFX library for every ESP32 board.
- **Bridge board: firmware for more boards with a screen**: M5StickC, M5StickC Plus and Plus2, LilyGO
  T-Display and LoRa32 V2.1, Heltec WiFi LoRa 32 V2. Not tested on real boards yet.
- **Bridge board: keep new firmware with the button on every ESP32 board.** Hold it for 1 second, also
  without a screen. The light of ESP32-S3, C3 and C6 boards blinks until then.
- **Bridge board: new firmware on trial is visible.** After an update the screen says **New firmware**
  until the phone app has confirmed it, and holding the button keeps it too. If the bridge went back
  to the previous firmware, the app's activity log says so.
- **Bridge board: firmware for the original M5Stick.** A bridge running the plain *ESP32 DevKit*
  build on an M5Stick changes over once, from the phone app with **Choose a .bin file**
  ([how](docs/firmware-updates.md#6-updating-from-the-phone-app-no-cable)), and keeps its settings.
  From then on **Newest from GitHub** updates it.
- **Every relay setting is user-configurable, with limits, recommended values and warnings**
  ([README, section 8](README.md#8-all-settings)). The **per-sender limit** (messages a minute
  relayed from one person, recommended 6, 0-60, 0 = off) can now be changed on every bridge:
  Pi `sender_limit_per_min`, bridge board `set sender_limit` (console or the app's new
  **Relay settings** card), app **Settings**, and a `SENDER_LIMIT_PER_MIN` constant in the wired
  ESP32 sketch. The bridge board and the wired sketch now apply a per-sender limit to text relay
  (before, only the Pi and the app did; the board only limited encrypted passthrough).
  - Bridge board: new `set` command for `sender_limit`, `dedupe_min`, `gap_mt`, `gap_mc`,
    `bytes_mt`, `bytes_mc`, `name_bytes`, `hop_limit`, `pt_limit`, `stuck_reboot` and the four
    tags; saved in flash (settings layout 3; layouts 1 and 2 are converted on update), starting
    values in `config.h`, `set=1` in the `hello` line. Security settings stay in `config.h`.
  - Phone app: Settings now also has the tags of both modes, send pauses, message sizes, name
    length and the passthrough limit; values are checked as you type, risky ones are warned
    about, and a reset puts everything back to recommended. Send pauses and passthrough limits
    change while bridging.
  - Pi/Linux: new `queue_size` and `max_parts`; risky values are logged as warnings at start-up.
- **Meshtastic-to-Meshtastic mode**: bridge two Meshtastic meshes that can't hear each other
  (e.g. LongFast and LongTurbo, or two frequency slots) with two Meshtastic radios, A and B.
  Pi/Linux: `[bridge] mode = "meshtastic-meshtastic"` with `[meshtastic]` (A) and
  `[meshtastic_b]` (B); refuses to start if both radios are on the same preset and slot.
  Bridge board (ESP32 / nRF52840): `mode mt-mt` command, `BRIDGE_MODE` in `config.h`, `mode=`
  in the `hello` line; saved settings from older firmware are converted on update. Phone app:
  *What to bridge* on the home screen, a new step 3 in the bridge board's guided setup, and a
  *Switch* on the bridge board screen. Relayed text carries `[MTA]` / `[MTB]`; packets from
  either bridge radio are ignored on both sides, and one sender's text heard on both meshes is
  relayed once. Every bridge tag now stops a relay in both modes. Guide:
  [docs/meshtastic-to-meshtastic.md](docs/meshtastic-to-meshtastic.md). The wired ESP32 sketch
  stays MeshCore-Meshtastic only.
- **Encrypted passthrough** (Meshtastic-to-Meshtastic; Pi/Linux bridge, bridge board and phone
  app). Pi: `[bridge] passthrough = true`; board: `passthrough channels|all` on the console or
  `PASSTHROUGH` in `config.h`; app: the *Encrypted passthrough* card (also for the board). Channel pairs whose two slots hold the same channel (name and key) cross as the
  original encrypted packets, with the real sender and packet id, instead of tagged text;
  encrypted direct messages cross when the recipient is on the other mesh
  (`passthrough_dms`). Uses the radios' own MQTT client proxy, so stock Meshtastic firmware
  works; the bridge sets the radios up on first start. Loops are stopped by the firmware's
  "via MQTT" mark and a packet-id dedupe; `passthrough_limit_per_min` caps airtime. Text relay
  now also skips packets that arrived via MQTT. Radio settings are written once per request; if
  they don't stick, passthrough stops with an error and text relay continues (no restart loop).

### Security and stability
- Settings can't switch a protection off by mistake: a negative number in `config.toml` (or in
  the app's stored settings) now means the default, not 0 (`sender_limit_per_min = -5` used to
  turn the flood limit off); `true`/`false` where a number belongs stops the Pi bridge; the app
  and the board refuse out-of-range values; the two tags of a mode must differ on every bridge.
  Encrypted passthrough keeps at least 10 minutes of packet memory whatever the dedupe setting.
- Bluetooth bridge: failed phone pairings are counted in flash; after 3, a random passkey is
  replaced and a fixed one stops accepting new phones until the pair button or console reopens
  pairing (each failed passkey-entry pairing reveals bits of the passkey). Guessable passkeys
  are refused. The ESP32's first random passkey is picked once Bluetooth runs (true hardware
  randomness).
- Bluetooth bridge: phone bonds made without the passkey are deleted at once; a radio with a
  stored PIN must authenticate with it (new failure code `not_secure`); numeric comparison with
  radios is refused; old radio keys are deleted only after 3 refused pairings in a row.
- Bluetooth bridge: the event queue keeps room for connection events, and a missed phone
  disconnect is noticed within 5 s (the phone slot could stay blocked until a reboot).
- Text cleaning (all variants): also removes C1 controls, soft hyphen, word joiner and other
  invisible characters; the ESP32 code now decodes UTF-8 strictly (fuzzing found that bytes
  around a removed bidi character could join into a new one) and never ends text mid-character.
- Python bridge: text with lone surrogates no longer crashes the relay; every part of a split
  message carries the tag and sender; config type errors are reported instead of crashing.
- Wired ESP32 sketch: rebuilt on the shared, heap-free `bridge_logic.h` (no Arduino `String`),
  skips Meshtastic backlog until its config download completes, drops cut-off frames.
- Installer: the config file is always `root:meshbridge 0640`; the DietPi first-boot script no
  longer leaves a world-readable copy. systemd unit: `ProtectProc`, `RemoveIPC`.
- CI: libFuzzer + sanitizer fuzzing of the ESP32 parsers, a host soak test of the wired
  sketch, Hypothesis fuzz tests (Python), randomised parser tests (app), `pip-audit`,
  OSV-Scanner for the app; the APK release step runs in its own job, the only one with write
  access.

### Changed
- Docs: README beginner quick start in four steps, a Downloads table (firmware, web flasher,
  APK), the button rule for unsigned updates, the bridge board's security in short, how to
  turn on signed firmware, and what CI checks; SECURITY.md covers firmware updates and the web
  flasher.
- Hardware prices are now general ranges for the US, Canada and the UK / Europe, with a
  band table (915 vs 868 MHz).
- Hardware list now covers radios beyond Heltec: Seeed XIAO + Wio-SX1262 kits, RAK4631,
  LilyGO T3-S3 / T-Beam / T-Echo and SenseCAP T1000-E, with which setups each suits.
- More radios from the Meshtastic device list (Heltec V4/T114/Tracker, Wio Tracker L1,
  RAK WisMesh, Elecrow ThinkNode, B&Q Station G2/Nano G2 Ultra, LilyGO T-Deck).
- M5Stack CardputerZero (Raspberry Pi CM0 handheld) listed as a Pi/Linux bridge host.
- ESP32 bridge boards: recommend a plain ESP32-S3 or M5Stack device (no LoRa needed).
- The project is marked as an unsupported proof of concept: no issue tracker or support
  requests; issue templates removed. Forks welcome.

### Added
- Firmware updates from the phone app over Bluetooth (Android and iOS). ESP32 bridges write the
  new firmware into a spare app slot and roll back by themselves if it fails or isn't confirmed
  within 10 minutes; nRF52840 bridges restart into their bootloader's Bluetooth update mode.
  Only the paired phone can update; SHA-256 checked over every byte; release builds signed
  with ECDSA P-256 accept only updates signed for their board. Updates the bridge can't verify
  (unsigned builds, nRF52840) also need someone at the board in the last 5 minutes (power-on,
  reset, pair button, or `ota allow` on the console). New `ota` commands, an OTA data
  characteristic, and `board=`, `ota=`, `signed=` in `hello`. Firmware version 0.2.0.
- Phone app: guided **Update bridge firmware** screen (newest from GitHub or a file, progress,
  plain-language recovery), **Firmware settings** (repository, tag, optional token for
  private repositories), and **Make a new bridge board**: first install on a blank ESP32 over a
  USB-OTG cable (Android only; iOS has no USB serial access). The app now uses the internet,
  only for firmware downloads from GitHub.
- Web flasher (`flasher/`): pick your board from pictures and press Install in Chrome or Edge
  (ESP Web Tools, pinned and vendored), then read the pairing passkey from the page; nRF52840
  UF2 steps.
- CI builds the Bluetooth bridge for 10 ESP32 boards and both nRF52840 bootloader types, and
  on `main` publishes the `firmware-test-build` pre-release (firmware, `firmware.json`,
  manifests, `SHA256SUMS`, the web flasher as a zip). Optional GitHub Pages deploy
  (`ENABLE_PAGES`). Signing with the `FIRMWARE_SIGNING_KEY` secret.
- Tools: `build-esp32.sh`, `make-release.py`, `sign-firmware.py`, `build-flasher-site.sh`,
  `ci-signing-key.sh`, with pytest tests. Guide: docs/firmware-updates.md.
- nRF52840 support (proof of concept, untested on hardware). The Bluetooth bridge
  (`esp32/meshbridge_ble`) now also builds for nRF52840 boards (Heltec Mesh Node T1, T114 and MeshPocket,
  Seeed XIAO nRF52840 and its Wio-SX1262 kit, RAK4631, T-Echo) with the n-able core: same
  relay rules, phone-app setup, USB console and self-recovery. Chip-specific code moved into
  `platform.h`/`platform.cpp`. `tools/build-nrf52840.sh` and CI build UF2 files for S140 v6
  and v7 bootloaders; `tools/hex2uf2.py` converts HEX to UF2. docs/nrf52840.md covers the
  bridge on nRF52840 and nRF52840 radios in every setup.
- Phone app: the bridge screen is now *Bridge board* (ESP32-S3 or nRF52840) and shows the
  board's chip; boot reasons `reset_button` and `software_reset` explained.
- udev rule also restarts the bridge when an nRF52840 radio (USB vendor 239a or 2886) is plugged in.
- Python bridge for Pi/Linux/Docker: two-way channel relay, `[MC]`/`[MT]` tags, loop and
  duplicate protection, per-sender rate limit, message splitting, auto-detection of radios,
  health checks with systemd watchdog, `--list-ports`, `--list-channels`.
- `install.sh` for any systemd Linux (x86_64, arm64), hardened service, udev replug restart.
- Raspberry Pi image builder on DietPi (Pi Zero 2 W, 3, 4, 5) and manual first-boot files.
- Docker image and compose file.
- ESP32 bridge sketch using the MeshCore companion protocol and the Meshtastic client API,
  with configurable channel pairs.
- Flutter phone app (Android, iOS) bridging over Bluetooth LE.
- CI: pytest, bandit, shellcheck, ESP32 compile, protobuf host test, Flutter analyze/test.
- Docs: README guide with diagrams, relay-rules spec, architecture, hardware, security,
  troubleshooting, contributing.

- Pi/Linux bridge over Bluetooth LE: `transport = "ble"` per radio (USB and Bluetooth can be
  mixed), `--scan-ble`, `install.sh --with-ble`, image builder `--ble`, docs/bluetooth.md.

- ESP32 Bluetooth bridge (setup F, `esp32/meshbridge_ble`): an ESP32-S3 pairs with both radios
  over Bluetooth LE using their PINs and bridges them; radios, PINs and channel pairs can be
  preconfigured in `config.h` or set at runtime from the phone app or a USB serial console;
  auto-reconnect with backoff; host tests with sanitizers; docs/esp32-ble.md. Not yet tested on
  real radios.
- Phone app: *ESP32 bridge* screen to remote-control setup F (choose the bridge, scan for and
  choose radios through it, enter PINs, edit channel pairs, see status).
- Phone app: **guided setup** for the ESP32 Bluetooth bridge: connect, pair the Meshtastic
  radio, pair the MeshCore radio, channel pairs, test message. Live pairing progress, PIN
  prompts for radios that show their PIN, plain-language failure help with Try again / Change
  PIN / Choose another radio; *Pair now* / *Pair again* on the bridge screen.
- ESP32 Bluetooth bridge: `pair <mt|mc>` (pair from scratch), `test` (test message into both
  meshes) and `fail <mt|mc> <code> <text>` lines with stable failure codes.
- Docs: guided setup walkthrough with screenshots rendered from the app (`docs/img/`).
- ESP32 Bluetooth bridge self-recovery: 4 s link-loss detection, automatic re-pairing when a
  radio forgot its pairing, last-resort self-restart when a radio stays unreachable for an hour
  or memory runs low (never while a phone is connected), and the reason for the last start
  (`boot=` in `stats`, shown in the app).
- CI builds the Android APK and keeps it as a downloadable artifact.
- ESP32 Bluetooth bridge runs on any Bluetooth-LE ESP32, no LoRa board needed (recommended:
  M5Stack AtomS3 Lite or an ESP32-S3 DevKit; also ESP32, ESP32-C3/C6, M5Stack Atom/Core);
  pairing button picked per board; CI compiles it for AtomS3, ESP32 and ESP32-C3 too.

### Security
- ESP32 Bluetooth bridge control service requires an authenticated (passkey) bond, new phones
  can pair only in a short window, radio PINs are write-only.
- Direct messages are never relayed by any version.
- Config values are clamped; empty or identical tags are rejected.
- Message text is not logged by default.
- Image builder never takes secrets on the command line and fails closed without a checksum.
