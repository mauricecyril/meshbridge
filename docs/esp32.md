# ESP32-only bridge (experimental)

> Prefer no wires? [esp32-ble.md](esp32-ble.md) describes setup F: any Bluetooth ESP32 (no LoRa needed, e.g. M5Stack AtomS3) that connects to
> both radios over Bluetooth instead, configurable from `config.h`, the phone app or a USB
> console.

> This wired sketch bridges MeshCore and Meshtastic only. To bridge two Meshtastic meshes
> (e.g. LongFast and LongTurbo), use the Bluetooth bridge board, the phone app or the Pi:
> [meshtastic-to-meshtastic.md](meshtastic-to-meshtastic.md).

No computer: a third ESP32 runs [`esp32/meshbridge_esp32`](../esp32/meshbridge_esp32/meshbridge_esp32.ino)
and talks to both Heltec boards over UART wires. Both Heltecs keep their **stock** firmware.

## Why three boards and not two?

Each Heltec has one LoRa radio, and each firmware (MeshCore or Meshtastic) owns its radio
completely. Neither stock firmware can pass messages to the other firmware. A custom firmware
that runs both protocols on one radio is not practical: the radio can only listen with one
set of LoRa settings at a time, so it would miss most of both meshes' traffic.

Two Heltecs wired directly could work only if one of them ran a custom MeshCore build that
speaks plain text on a UART. That means maintaining a fork of the MeshCore firmware; the
third-board approach avoids that and survives firmware updates on both radios.

## Pi vs ESP32

| | Pi / Linux (recommended) | ESP32-only |
|---|---|---|
| Channels | any number of pairs (config file) | any number of pairs (`CHANNEL_PAIRS` in the sketch) |
| Sender name on Meshtastic → MeshCore | short name | short name |
| Long messages | split into parts | truncated |
| Direct messages | never relayed | never relayed |
| Logs | journal, detailed | USB serial monitor only |
| Updates | `git pull && sudo ./install.sh` | re-flash with Arduino |
| Power | ~1–1.5 W | ~0.5–0.8 W |
| Recovery | watchdog + auto-detect | hardware watchdog + re-handshake |

## Wiring

```
 Heltec V3 #1 (Meshtastic)        ESP32 bridge            Heltec V3 #2 (MeshCore)
 serial.txd (e.g. GPIO 47) ────►  GPIO 6 (MT_RX)
 serial.rxd (e.g. GPIO 48) ◄────  GPIO 7 (MT_TX)
                                  GPIO 5 (MC_TX)  ────►   GPIO 44 / U0RXD ("RX")
                                  GPIO 4 (MC_RX)  ◄────   GPIO 43 / U0TXD ("TX")
 GND ───────────────────────────  GND  ───────────────    GND
 5V  ◄──────────────────────────  5V   ───────────────►   5V     (power all three from one supply)
```

All three boards are 3.3 V logic, so no level shifters are needed. Pins 4–7 are free on both an
ESP32-S3 DevKit and a Heltec V3; change them at the top of the sketch if needed.

**Check the Heltec V3 pinout for your board revision** before choosing the Meshtastic serial
pins: pick two GPIOs that are on the header and not used by the radio, OLED or button.

**MeshCore board:** its companion protocol runs on UART0 (GPIO 43/44), the same pins the
on-board USB chip uses. Leave its USB cable **unplugged** while it is wired to the bridge,
and power it through the 5V pin.

## Radio settings

**Meshtastic board** (app → Settings → Module configuration → Serial):

- Enabled: on
- Mode: `PROTO` (the normal client API, the same one the phone app uses)
- Baud: `38400` (must match `MT_BAUD`)
- RX / TX pins: the two GPIOs you wired
- Echo: off

In PROTO mode every packet tells the bridge who sent it, who it is for and which channel it
is on, so the sketch drops direct messages and only relays the channel pairs you choose.

## Choosing channels

Edit `CHANNEL_PAIRS` near the top of the sketch, one line per pair, then re-flash:

```cpp
static const ChannelPair CHANNEL_PAIRS[] = {
  {0, 0, BOTH},       // MeshCore Public <-> Meshtastic primary
  {1, 2, MC_TO_MT},   // MeshCore slot 1 -> Meshtastic slot 2, one way
};
```

Direct messages on either mesh are never relayed, and unlisted channels stay local.

### Other settings

The relay settings are constants a few lines below `CHANNEL_PAIRS`; change one and re-flash.
Recommended values, limits and warnings are the same as on the other bridges
([README, section 8](../README.md#8-all-settings)):

| Constant | Recommended | Allowed | Meaning |
|---|---|---|---|
| `SENDER_LIMIT_PER_MIN` | 6 | 0-60 (0 = off; the build fails above 60) | messages a minute relayed from one sender. Above about 20 one person can take most of the other mesh's airtime; 0 removes the limit |
| `DEDUPE_MS` | 10 minutes | | the same sender + text is relayed once in this time |
| `GAP_MT_MS` / `GAP_MC_MS` | 2000 / 3000 ms | at least 1000 | pause between transmissions; shorter congests the mesh |
| `MAX_BYTES_MT` / `MAX_BYTES_MC` | 200 / 130 | at most 228 / 160 | longer text is cut |
| `TAG_FROM_MC` / `TAG_FROM_MT` | `[MC]` / `[MT]` | different | loop protection: use the same tags on every bridge on these meshes |

**MeshCore board:** flash *Companion – USB Serial* firmware. Set its radio preset and name with
the MeshCore app over USB **before** wiring it to the bridge.

## Build and flash

Arduino IDE 2.x: install the *esp32 by Espressif Systems* board package, open
`esp32/meshbridge_esp32/meshbridge_esp32.ino`, choose your bridge board, Upload.

arduino-cli:

```bash
arduino-cli core install esp32:esp32
arduino-cli compile --fqbn esp32:esp32:esp32s3 esp32/meshbridge_esp32
arduino-cli upload  --fqbn esp32:esp32:esp32s3 -p /dev/ttyACM0 esp32/meshbridge_esp32
```

Open the serial monitor at 115200 baud to see `MC -> MT` / `MT -> MC` lines.

## How it recovers

- Hardware watchdog reboots the bridge ESP32 if its loop stalls for 30 s.
- Every 30 s it asks MeshCore for queued messages; if MeshCore has been silent for 2 minutes it
  redoes the handshake (covers a MeshCore reboot). Messages that queued up meanwhile are skipped,
  not replayed.
- The Meshtastic side is plain text, so a Meshtastic reboot needs no action.
