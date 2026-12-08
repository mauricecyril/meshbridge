# Architecture

How the code is organised, for anyone who wants to change or fork it. The behaviour that every
version shares is specified in [relay-rules.md](relay-rules.md).

## Repository map

```
meshbridge/
├── bridge/                    Python bridge (Pi, Linux, Docker)
│   ├── meshbridge.py          the whole program, one file
│   ├── config.example.toml    every setting, with defaults
│   └── requirements.txt       pinned dependencies
├── tests/test_meshbridge.py   pytest suite with fake radios
├── install.sh                 installer for any systemd Linux
├── deploy/                    systemd unit + udev rule (used by install.sh and the image)
├── dietpi/                    DietPi first-boot files (dietpi.txt, Automation_Custom_*.sh)
├── tools/build-image.sh       builds the Raspberry Pi image from official DietPi
├── Dockerfile, docker-compose.yml
├── esp32/
│   ├── meshbridge_esp32/      Arduino sketch over UART (.ino) + protobuf_lite.h
│   ├── meshbridge_ble/        Bluetooth sketch (setup F) for ESP32-S3 and nRF52840, see below
│   └── tests/                 host-side C++ tests for both sketches
├── mobile/                    Flutter phone app (own README, own tests)
├── docs/                      guides (this file, relay rules, hardware, security, …)
└── .github/workflows/ci.yml   CI: tests, bandit, shellcheck, ESP32 compile, Flutter
```

## Python bridge (`bridge/meshbridge.py`)

One `asyncio` program. The MeshCore library is async; the Meshtastic library runs its own
reader thread and publishes packets through PyPubSub, so its callbacks hop onto the event
loop with `call_soon_threadsafe`.

In Meshtastic-to-Meshtastic mode (`[bridge] mode = "meshtastic-meshtastic"`) there is no
MeshCore connection: `detect_ports_mt_mt` resolves both ports, `connect_meshtastic` runs once
for `[meshtastic]` (radio A, `self.mt`) and once for `[meshtastic_b]` (radio B, `self.mt_b`),
`check_different_meshes` refuses two radios on the same LoRa settings, and `on_mt_text` tells
the radios apart by the `interface` PyPubSub passes in (`_mt_relay` then picks the tag, target
queue and channel map). Radio B has its own queue (`to_mt_b`) and sender task.

```mermaid
flowchart TB
    subgraph start["Start-up (Bridge.run)"]
        cfg["load_config<br/>+ validate_bridge"] --> det["detect_ports<br/>probe each tty for MeshCore"]
        det --> cmc["connect_meshcore<br/>skip backlog, subscribe"]
        cmc --> cmt["connect_meshtastic<br/>(thread) subscribe pubsub"]
    end
    subgraph run["Running"]
        mcev["MeshCore CHANNEL_MSG_RECV<br/>on_mc_channel"] --> drop1{"should_drop?"}
        mtev["pubsub meshtastic.receive.text<br/>on_mt_text (other thread)"] -->|call_soon_threadsafe| mt2["_mt_to_mc"] --> drop2{"should_drop?"}
        drop1 -- no --> qmt[("to_mt queue<br/>max 50")]
        drop2 -- no --> qmc[("to_mc queue<br/>max 50")]
        qmt --> smt["mt_sender<br/>sendText, then gap"]
        qmc --> smc["mc_sender<br/>send_chan_msg, then gap"]
        hl["health every 30 s<br/>get_bat + heartbeat"] -->|ok| wd["sd_notify WATCHDOG=1"]
        hl -->|2 failures| fail["fail → exit 1"]
        lost["MeshCore DISCONNECTED /<br/>meshtastic.connection.lost"] --> fail
    end
    start --> run
```

Key pieces:

| Name | Job |
|---|---|
| `DEFAULTS`, `load_config`, `validate_bridge` | settings, merging, clamping (see relay-rules §7) |
| `clean`, `split_utf8`, `_pack` | sanitising and splitting (relay-rules §3, §5) |
| `Deduper` | TTL cache, max 2000 keys, oldest evicted |
| `RateLimiter` | per-sender flood limit (`sender_limit_per_min`): sliding one-minute window per sender, max 1000 senders |
| `Bridge.detect_ports` | finds the MeshCore radio by asking each `/dev/ttyUSB*`/`ttyACM*`; the other one is Meshtastic |
| `Bridge.on_mc_channel`, `Bridge.on_mt_text` | entry points for each mesh |
| `Bridge.should_drop` | drop rules (relay-rules §2) |
| `Bridge.health` | liveness check + systemd watchdog |
| `list_channels` | `--list-channels` helper |
| `sd_notify` | tiny systemd notify client (no extra dependency) |

**Error strategy:** the bridge never tries to repair a broken connection in place. Any radio
error ends the process with exit code 1, and systemd restarts it (`Restart=always`,
`RestartSec=10`, no start limit). A clean start re-runs auto-detection, which also handles a
radio that moved to a different port after re-plugging. The udev rule restarts the service
the moment a USB serial radio appears.

### Radio connections (transports)

Each radio has a `transport` setting: `serial` (USB) or `ble` (Bluetooth LE, via the libraries'
bleak-based interfaces: `MeshCore.create_ble`, `meshtastic.ble_interface.BLEInterface`). Only
`connect_meshcore`, `connect_meshtastic`, `detect_ports` and `list_channels` look at it;
everything after the connection is transport-independent. Bluetooth radios have no serial
path, so `detect_ports` returns `""` for them and the health check skips the "device node
disappeared" test for them. See [bluetooth.md](bluetooth.md).

### Adding another radio connection (e.g. TCP)

Only the connect functions need to change; the relay logic is independent of the transport.

- Meshtastic: replace `meshtastic.serial_interface.SerialInterface(devPath=…)` with
  `meshtastic.tcp_interface.TCPInterface(hostname=…)` or `meshtastic.ble_interface.BLEInterface(address=…)`.
- MeshCore: replace `MeshCore.create_serial(…)` with `MeshCore.create_tcp(…)` or `MeshCore.create_ble(…)`.
- Add the new options to `DEFAULTS`, `config.example.toml`, the settings table in the README,
  and the systemd unit (it currently blocks all network access with `IPAddressDeny=any` and
  `RestrictAddressFamilies=AF_UNIX`; TCP needs `AF_INET`, Bluetooth needs `AF_BLUETOOTH`).
- Add a test with a fake interface, like `test_full_run_with_fake_radios`.

## Raspberry Pi image (`tools/build-image.sh` + `dietpi/`)

```mermaid
sequenceDiagram
    participant U as build-image.sh (your PC)
    participant D as dietpi.com
    participant I as image file
    participant P as Pi, first boot
    U->>D: download DietPi .img.xz + .sha256
    U->>U: verify checksum (fail closed)
    U->>I: edit dietpi.txt / dietpi-wifi.txt in the FAT partition (mtools, no root)
    U->>I: copy Automation_Custom_*.sh + meshbridge/ folder
    U->>U: xz compress + write .sha256
    P->>P: PreScript: flag weak password
    P->>P: DietPi: update, install python3-venv
    P->>P: Automation_Custom_Script.sh: run install.sh
    P->>P: force password change if flagged, delete boot copy
```

The builder edits the image's **own** `dietpi.txt` with `setkey`, so it keeps working when
DietPi adds new keys. `dietpi/dietpi.txt` in the repo is only for the manual (no build) route.

## ESP32 sketch (`esp32/meshbridge_esp32/`)

A single-threaded Arduino `loop()`. Queues and buffers are fixed-size, so memory stays flat (the sketch logs free heap every 10 minutes):

| Part | What it does |
|---|---|
| `mcPoll` / `mcHandleFrame` | MeshCore companion frames: `>` + length (LE16) + payload; handles self-info, time, message-waiting push, channel messages |
| `mtPoll` / `mtHandleFrame` | Meshtastic client API frames: `0x94 0xC3` + length (BE16) + `FromRadio` protobuf |
| `protobuf_lite.h` | ~60-line bounds-checked protobuf reader (`pbNext`) and writer (`PbWriter`) for the handful of fields used |
| `CHANNEL_PAIRS`, `mtChannelFor`, `mcChannelFor` | channel mapping |
| `shouldDrop`, `sanitize`, `truncateUtf8` | relay rules |
| `Outbox` | fixed 8-slot queue per direction, char arrays (no heap) |
| `loop()` | paced sends, 30 s keep-alive/poll, re-handshake after silence, watchdog reset, heap log every 10 min |

Protobuf field numbers come from
[meshtastic/protobufs `mesh.proto`](https://github.com/meshtastic/protobufs) and are listed in a
comment above `mtSendFrame`. If Meshtastic ever renumbers them (it hasn't so far, as that would
break every client), update that comment and the code together.

## ESP32 Bluetooth sketch (`esp32/meshbridge_ble/`)

Setup F: the ESP32-S3 (or nRF52840) is a Bluetooth central to both radios and a Bluetooth
peripheral for the phone app's remote control. Built on NimBLE-Arduino 2.x, which runs on the
ESP32 cores and, through the n-able core, on the nRF52840. User guides:
[esp32-ble.md](esp32-ble.md), [nrf52840.md](nrf52840.md).

| File | What it holds |
|---|---|
| `config.h` | compile-time settings: radio addresses and PINs, channel pairs, control options |
| `bridge.cpp` | `setup()`/`loop()`, event queue, settings (config.h vs saved values), relay rules, paced outboxes |
| `platform.h` / `platform.cpp` | the only chip-specific code, one branch per chip: settings storage (NVS / flash records), watchdog, restart reason, random numbers, pair button, chip id |
| `chacha_rng.h` | pure C++: ChaCha20-based random numbers for the nRF52840 (seeded from its hardware RNG before Bluetooth starts) |
| `radios.cpp` | `RadioLink` state machine (off → waiting → searching → connecting → pairing → setup → ready, backoff on failure), `MeshtasticLink`, `MeshCoreLink`, shared scanner, PIN handling |
| `control.cpp` | BLE control service (authenticated only), pairing window, USB serial console, the command language |
| `bridge_logic.h` | pure C++: sanitising, UTF-8 cuts, dedupe, outbox, channel pairs, Meshtastic and MeshCore message codecs |
| `settings.h` | pure C++: `Settings`, defaults from config.h, validation, command argument checks |

Two radio slots, `RADIO_MT` and `RADIO_MC`. `Settings.mode` (`MODE_MC_MT` / `MODE_MT_MT`) is
read once at start: in `MODE_MT_MT` the `RADIO_MC` slot is a second `MeshtasticLink` (radio B)
instead of the `MeshCoreLink`, and `relayFromMeshtastic` uses the slot that heard a packet to
pick the direction. Changing the mode restarts the bridge, so a link never changes kind. The
settings layout grew a `mode` byte (version 2); `settingsFromV1` converts saved version-1
settings so an update keeps radios, PINs and pairs.

NimBLE callbacks run on the Bluetooth task and only post fixed-size events to a FreeRTOS queue;
`loop()` owns all state. Everything in the relay path uses fixed buffers. `bridge_logic.h`,
`settings.h` and `chacha_rng.h` are compiled into `esp32/tests/test_ble_bridge_logic.cpp` and tested on the host
with sanitizers. The control protocol is implemented on the app side in
`mobile/lib/src/core/remote_proto.dart`; change both together.

## Phone app (`mobile/`)

A Flutter app with its own architecture notes, tests and build steps:
[mobile/README.md](../mobile/README.md), sections "How it works" and "Testing".

## CI (`.github/workflows/ci.yml`)

| Job | Runs |
|---|---|
| `python` (3.11 and 3.13) | `pytest`, `bandit` (fails on high severity) |
| `shell` | `shellcheck` on every shell script |
| `esp32` | host tests of `protobuf_lite.h` and of the BLE sketch's logic with address/UB sanitizers; check both copies of `protobuf_lite.h` match; `arduino-cli compile` of both sketches for ESP32-S3 and Heltec V3 (BLE sketch with NimBLE-Arduino 2.6.0, all warnings) |
| `nrf52840` | `tools/build-nrf52840.sh`: the BLE sketch for nRF52840 (n-able 0.4.0, all warnings), as UF2 files for S140 v6 and v7 bootloaders, uploaded as the `meshbridge-nrf52840-uf2` artifact |
| `flutter` | `flutter analyze` and `flutter test` in `mobile/` |

The Pi image build isn't in CI (it downloads ~200 MB and takes a while); run
`./tools/build-image.sh --board rpi234 --generic` locally before releasing changes to
`dietpi/` or `tools/`.
