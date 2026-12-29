# Security notes

## Threat model

Anyone within radio range can send text to either mesh, so **all relayed text is untrusted**.
The bridge must not let that text harm the host, flood the other mesh, or impersonate people.
The host itself should expose as little as possible.

## What the bridge does

| Risk | Mitigation |
|---|---|
| Terminal-escape / log injection, bidi spoofing | C0 and C1 control characters (incl. the 8-bit escape CSI), Unicode bidi overrides and isolates, zero-width and other invisible characters are removed from names and text before logging or relaying, identically in the Python bridge, the phone app and the ESP32 code. The ESP32 code decodes UTF-8 strictly, so invalid bytes left around a removed character can't join into a new one |
| Oversized messages | text split at `max_bytes_*` (max 9 parts), names cut to 20 chars, input lines capped |
| Flooding the other mesh | per-sender limit (6/min by default, adjustable 0-60 on every bridge; 0 = off is warned about), queue limit (50, extra dropped; bridge board 8), gap between transmissions (at least 1 s, no setting can remove it) |
| A setting that weakens a protection | every bridge enforces the same ranges ([relay-rules §7](relay-rules.md#7-configuration-limits)); Python treats a negative number as a typo and uses the default; risky but allowed values are warned about. The bridge board's security settings (passkey window, OTA timers, control switches) can't be changed over Bluetooth |
| Relay loops / ping-pong between bridges | tags `[MC]`/`[MT]` on every part of a split message, own-node filter, 10-minute duplicate cache (same sender + same text) |
| Stale message bursts after downtime | messages the MeshCore radio queued while the bridge was offline are skipped at startup (`relay_backlog = false`) |
| Impersonation | relayed messages always carry a tag and the original sender name, so a relay can't pass for a local user |
| Direct messages leaking between meshes | only channel broadcasts on mapped channels are relayed |

The bridge never executes, parses or evaluates message content beyond splitting on `": "`.

**Logs and privacy.** By default only the direction and size of each relayed message is
logged, not its text (`log_messages = false`). If you turn it on, remember that journald keeps
logs on disk: DietPi's default RAM log is cleared hourly, while a standard Linux install keeps
them until `journalctl --vacuum-time=7d` or the size limits in `/etc/systemd/journald.conf`.

**Config validation.** Numeric settings are clamped to safe ranges (for example send gaps of
at least 1 s and message sizes within the radios' limits), channel slots must be 0–7, and the
two tags must be non-empty and different, since they are what prevents relay loops.

**Supply chain.** Python dependencies are pinned to exact tested versions
(`bridge/requirements.txt`), and the Docker base image is pinned by digest. CI checks the
Python dependencies with `pip-audit` and the phone app's `pubspec.lock` with OSV-Scanner on
every push. Their own dependencies are pinned by version, not by hash. Third-party GitHub
Actions are pinned to commit SHAs (GitHub's own `actions/*` by version), and ESP Web Tools in
the web flasher is checked against its published integrity hash.

## Bluetooth bridge board (setup F, ESP32-S3 or nRF52840)

| Risk | Mitigation |
|---|---|
| Someone nearby reconfigures the bridge | the control service accepts commands only over an encrypted, MITM-authenticated (passkey) bond; numeric-comparison pairing is refused |
| Passkey guessing / drive-by pairing | new phones can pair only in a 2-minute window (power-on or reset, pair button, console command); outside it the passkey is random and unknown. Failed pairings are counted in flash: after 3, a random passkey is replaced (a fixed one locks pairing until the button or console reopens it), because each failed passkey-entry pairing reveals bits of the passkey. Guessable passkeys (`123456`, `000000`, ...) are refused. The ESP32 picks its passkey once Bluetooth runs (true hardware randomness); on nRF52840 the random numbers come from a ChaCha20 generator seeded from the hardware RNG, so packet ids sent on the air don't reveal passkeys |
| Pairing without the passkey | "Just Works" bonds from phones are deleted at once, so they can't push radio bonds out of the store |
| A device pretending to be a radio | with a radio PIN stored, the link must be PIN-authenticated or it is refused; old radio keys are deleted only after 3 refused pairings in a row; numeric comparison is refused |
| Passkey or radio PINs leaking | the passkey is shown only on the USB console and, while pairing is open, on the bridge's own screen (`SCREEN_SHOW_PASSKEY`); radio PINs are write-only (status says `pin=set`) |
| Command injection from the app | every argument is validated on the board; the app builds commands only from validated values |
| A paired phone faking "someone is at the board" through a wired screen or button | the app can choose GPIO pins for a screen and an extra button, but never the board's own button, and the extra button doesn't count as presence |
| A phone hogging the control slot | one phone at a time; unpaired connections are dropped after 90 s; a missed disconnect is noticed within 5 s; the event queue keeps room for connection events |
| Malicious or broken firmware update over Bluetooth | only the paired phone can send one (encrypted, authenticated link); the SHA-256 is checked over every byte written; release builds with a signing key accept only updates signed for that board (ECDSA P-256); the ESP32 keeps the old image and rolls back a new one that fails or isn't confirmed within 10 minutes. Updates the bridge can't verify (unsigned builds, every nRF52840) also need someone at the board within the last 5 minutes (power-on, reset, pair button, `ota allow` on the console), so a passkey alone can't replace the firmware |
| nRF52840 Bluetooth update mode | the Adafruit bootloader checks no signatures, so the phone app checks the package against the bridge's key before starting that mode, and sends it at once, only to the bridge's own bootloader address (Android) or, on iOS, only when exactly one board is in update mode. Anyone with physical access can start the mode by double-tapping reset |
| CI supply chain | third-party actions (setup-arduino-cli, action-gh-release, flutter-action) are pinned to commit SHAs; the esp32 core and libraries are pinned to versions; the update protocol parsers are fuzzed for 60 s on every run |
| Signing key leaking | only in the `FIRMWARE_SIGNING_KEY` Actions secret; passed only to jobs on pushes to `main`, written to a 0600 temp file and deleted after use; `*.pem` is git-ignored |
| GitHub token for private releases (phone app) | optional, read-only fine-grained token; kept in Android Keystore / iOS Keychain; sent only to `api.github.com` over HTTPS, never on redirects; downloads only from an allowlist of GitHub hosts, with size caps |
| Web flasher loading code from elsewhere | ESP Web Tools is vendored at a pinned version and checked against its npm integrity hash at build time; the page's Content-Security-Policy allows only its own files |
| Physical access | USB console can be disabled (`ENABLE_SERIAL_CONSOLE 0`); flash is not encrypted, so treat the board as trusted hardware |

Details: [esp32-ble.md, section 10](esp32-ble.md#10-security) and
[firmware-updates.md, section 10](firmware-updates.md#10-security).

## What the service is allowed to do

The systemd unit (`deploy/meshbridge.service`) runs as the `meshbridge` user with:
no capabilities, `NoNewPrivileges`, `ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`,
no network at all (`IPAddressDeny=any`, `RestrictAddressFamilies=AF_UNIX`), only
`ttyUSB`/`ttyACM` devices, a system-call allow-list, and a 200 MB memory cap.
Check it with `systemd-analyze security meshbridge`.

Config is `root:meshbridge 0640`: the bridge can read but not change it. `install.sh` sets this
on every run, also for a config copied in another way (the DietPi first-boot script installs it
`0600` first and removes its copy from `/opt/meshbridge-src`).

## The Pi image

- No default passwords: the builder refuses them; generic images force a change at first login.
- Secrets are never passed as command-line arguments (they are prompted for, or read from
  `MB_PASSWORD` / `MB_WIFI_PASS`), so they don't appear in `ps` or shell history.
- The DietPi download must match its published SHA-256, or the build stops.
- Images built with your Wi-Fi contain that password; `build/` and `*.img*` are git-ignored.
- Optional key-only SSH (`--ssh-key`).
- No web server or other listening services; only DietPi's Dropbear SSH on port 22.
  Disable it with `dietpi-software` if you never log in remotely.
- DietPi checks for updates; apply them with `dietpi-update` and `apt upgrade` now and then.

## Repository hygiene

No passwords, Wi-Fi details, keys, channel PSKs, hostnames or personal data are committed.
`.gitignore` excludes `config.toml`, `dietpi-wifi.txt`, build output and images. Keep your
real config outside the repository.

## Support

None: this is an unsupported proof of concept (see [SECURITY.md](../SECURITY.md)). Fix problems
in your own fork.

## Memory safety and leaks

- **Python bridge:** every buffer is bounded: send queues (50), duplicate cache (2000 entries,
  oldest evicted), rate limiter (1000 senders), message splitting (9 parts). The test suite
  includes a soak test that relays 50,000 messages and fails if memory keeps growing, and
  property-based fuzz tests (`tests/test_fuzz.py`, Hypothesis) of all text handling.
  systemd also caps the service at 200 MB (`MemoryMax`).
- **Wired ESP32 sketch (`meshbridge_esp32`):** shares `bridge_logic.h` with the Bluetooth
  bridge: the same bounds-checked protobuf and MeshCore frame parsers, text cleaning, fixed-size
  outboxes, duplicate cache and node-name table. It allocates nothing after `setup()` (no
  Arduino `String`, which fragments the heap over weeks; CI checks this). A frame cut off
  mid-way is dropped after 0.5 s instead of swallowing the next one. CI runs the whole sketch on
  the host against simulated radios for about 3 weeks of traffic, with sanitizers
  (`esp32/tests/soak_uart_sketch.cpp`).
- **Bluetooth bridge (`meshbridge_ble`):** no allocation in the relay path (see
  [esp32-ble.md, section 10](esp32-ble.md#10-security)); its parsers are fuzzed in CI with
  libFuzzer + ASan/UBSan (`esp32/tests/fuzz_parsers.cpp`).
- **Phone app:** logs, name tables, scan results and queues are capped; every radio connection
  attempt has a generation number, and its subscriptions and timers are cancelled on
  disconnect. Randomised tests feed every parser (`mobile/test/fuzz_parsers_test.dart`).
- **Firmware updates (Bluetooth bridge):** the update code keeps no heap buffers: each chunk is
  written straight from the fixed-size event queue entry. Every field of an `ota` command is
  validated (size against the app slot, hex digits, version characters) before anything is
  written, packets must carry the exact next offset, and a transfer that stops is closed and its
  flash handle released after 30 seconds or when the phone disconnects. The transfer rules are
  host-tested under AddressSanitizer and UBSan (`testOta` in `esp32/tests/test_ble_bridge_logic.cpp`) and fuzzed in CI
  (`esp32/tests/fuzz_ota.cpp`).
  The phone app caps every download and file (catalog 256 KB, firmware 4 MB), cancels its
  subscriptions and timers when a step ends, and the release tools are tested with pytest.

## What is not proven

These checks run on a PC. They cannot show how the firmware behaves on real radios and real
Bluetooth stacks: timing, the NimBLE stack's own memory use, pairing with every radio
firmware, or heap behaviour of the ESP32 / nRF52840 cores over weeks. The free-heap line on
the serial console (every 10 minutes) is the way to watch for that on real hardware.
