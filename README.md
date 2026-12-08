# meshbridge

**Two-way text bridge between a [MeshCore](https://github.com/meshcore-dev/MeshCore) mesh and a [Meshtastic](https://meshtastic.org) mesh.**

**Web flasher:** [mauricecyril.github.io/meshbridge](https://mauricecyril.github.io/meshbridge/) puts the bridge firmware on
an ESP32 board from Chrome or Edge on a computer, with no install.

Someone types on MeshCore, and people on Meshtastic see it, and the other way round:

```
MeshCore app (Public channel)            Meshtastic app (LongFast channel)
──────────────────────────────           ─────────────────────────────────
Alice:  anyone at the trailhead?   ──►   [MC] Alice: anyone at the trailhead?
[MT] BOB1: yes, by the gate        ◄──   BOB1:  yes, by the gate
```

**New: it can also bridge two Meshtastic meshes** that can't hear each other, such as a
LongFast mesh and a LongTurbo mesh, with two Meshtastic radios. See
**[docs/meshtastic-to-meshtastic.md](docs/meshtastic-to-meshtastic.md)**.

> ⚠️ **Disclaimer: AI-assisted ("vibe-coded") project.** Most of this code and documentation
> was written with an AI coding assistant and then reviewed and tested with automated tests.
> It has had limited testing on real radios and may contain mistakes. Read the code before you
> rely on it and watch the log for the first few days. Provided as is, without warranty (see
> [LICENSE](LICENSE)).
>
> 🧪 **Unsupported proof of concept (POC).** There is no support: please don't open issues or
> ask for help. You're welcome to fork it and make it your own (see
> [CONTRIBUTING.md](CONTRIBUTING.md)).

---

> 🚀 **Beginner quick start (no code, no command line):**
>
> 1. Flash your two radios with stock Meshtastic and MeshCore (*Companion – BLE*) firmware
>    ([section 4](#4-flash-the-two-radios)).
> 2. Get a small ESP32 board (an M5Stack AtomS3 Lite is a good pick) and put the bridge on it:
>    open the **[web flasher](https://mauricecyril.github.io/meshbridge/)** in Chrome or Edge, click your board, click **Install**, and write
>    down the six-digit passkey it shows. On Android the phone app can do this too, over a
>    USB-OTG cable (**Make a new bridge board**).
> 3. In the phone app, open **Bridge board → Guided setup** and follow the steps. (For two
>    Meshtastic meshes, e.g. LongFast and LongTurbo, pick **Meshtastic ⇄ Meshtastic** in step 3
>    and use two Meshtastic radios: [docs/meshtastic-to-meshtastic.md](docs/meshtastic-to-meshtastic.md).)
> 4. Later, update the bridge from the phone over Bluetooth: **Bridge board → Firmware →
>    Update**. No cable needed.
>
> Where to get everything: [Downloads](#downloads). Step by step with pictures:
> **[docs/firmware-updates.md](docs/firmware-updates.md)** and
> [docs/esp32-ble.md](docs/esp32-ble.md).

### Downloads

Built automatically from the latest `main` by GitHub Actions. These are test builds of an
unsupported proof of concept, not tested on real radios.

| What | Where | For |
|---|---|---|
| Bridge firmware for every supported board, `firmware.json`, `SHA256SUMS` | [firmware-test-build release](https://github.com/mauricecyril/meshbridge/releases/tag/firmware-test-build) | First install and updates (the phone app reads this release by itself) |
| Web flasher | [mauricecyril.github.io/meshbridge](https://mauricecyril.github.io/meshbridge/) | First install of an ESP32 from Chrome or Edge on a computer |
| Web flasher (offline copy) | `meshbridge-web-flasher.zip` on the same release | First install of an ESP32 from Chrome or Edge on a computer; unzip, run `python3 -m http.server 8000` in it, open `http://localhost:8000` |
| nRF52840 bridge | `meshbridge_ble-nrf52840-s140v6.uf2` / `…-s140v7.uf2` on the same release | First install by copying to the board's USB drive ([which file](docs/nrf52840.md)) |
| Android app | `meshbridge-mobile.apk` on the [android-test-build release](https://github.com/mauricecyril/meshbridge/releases/tag/android-test-build) | Install on the phone ("allow unknown apps") |
| iPhone app | build it yourself ([mobile/README.md](mobile/README.md)) | No store release |
| Raspberry Pi image | build it yourself ([section 5A](#5a-raspberry-pi-image)) | |

Check a download with `sha256sum -c SHA256SUMS`. If this repository has GitHub Pages turned
on, the web flasher is also hosted at `https://<owner>.github.io/<repository>/` (for this repository: https://mauricecyril.github.io/meshbridge/).

## Contents

New here? Start with the beginner quick start above and the [Downloads](#downloads).

1. [How it works](#1-how-it-works)
2. [Choose your setup](#2-choose-your-setup)
3. [What you need](#3-what-you-need)
4. [Flash the two radios](#4-flash-the-two-radios) (every setup)
5. Set up the bridge:
   [A. Raspberry Pi image](#5a-raspberry-pi-image) ·
   [B. Any Linux computer](#5b-any-linux-computer) ·
   [C. Docker](#5c-docker) ·
   [D. ESP32 board](#5d-esp32-board) ·
   [E. Phone app](#5e-phone-app) ·
   [F. ESP32 over Bluetooth](#5f-esp32-over-bluetooth) ·
   [G. Pi/Linux over Bluetooth](#5g-pilinux-over-bluetooth)
6. [Choose which channels are bridged](#6-choose-which-channels-are-bridged) (with examples)
7. [Check that it works](#7-check-that-it-works)
8. [All settings](#8-all-settings)
9. [Reliability, security and privacy](#9-reliability-security-and-privacy)
10. [Troubleshooting](#10-troubleshooting)
11. [For developers](#11-for-developers)
12. [Credits and licence](#12-credits-and-licence)

Bridging two Meshtastic meshes (LongFast ⇄ LongTurbo and similar) instead:
[docs/meshtastic-to-meshtastic.md](docs/meshtastic-to-meshtastic.md).

---

## 1. How it works

MeshCore and Meshtastic use different radio protocols, and one LoRa radio can only listen to
one of them. So the bridge uses **two radios**, one on each mesh, and a small **bridge device**
in the middle that copies text between them.

```mermaid
flowchart LR
    subgraph MC["MeshCore mesh"]
        mcn1(("📱 Alice")) -.LoRa.- mcr["Heltec V3<br/>MeshCore firmware"]
    end
    subgraph BR["Bridge device"]
        b["meshbridge<br/>Pi · Linux · ESP32 · nRF52840 · phone"]
    end
    subgraph MT["Meshtastic mesh"]
        mtr["Heltec V3<br/>Meshtastic firmware"] -.LoRa.- mtn1(("📱 Bob"))
    end
    mcr <-->|"USB, UART<br/>or Bluetooth"| b
    b <-->|"USB, UART<br/>or Bluetooth"| mtr
```

### What gets relayed, and what doesn't

| Relayed | Never relayed |
|---|---|
| Channel (group) messages on the channel pairs **you** choose | Direct messages (DMs) on either mesh |
| The sender's name, added in front: `[MC] Alice: …` | Channels you didn't list |
| | Positions, telemetry, node info |
| | Messages the bridge itself relayed (loop protection) |

### What happens to one message

```mermaid
sequenceDiagram
    participant A as Alice (MeshCore)
    participant R1 as MeshCore radio
    participant B as meshbridge
    participant R2 as Meshtastic radio
    participant P as Bob (Meshtastic)
    A->>R1: "anyone at the trailhead?" on Public
    R1->>B: channel 0, from Alice
    Note over B: DM? → drop<br/>channel not in your list? → drop<br/>already has a [MC]/[MT] tag? → drop<br/>same sender + text in last 10 min? → drop<br/>sender over 6 msgs/min? → drop<br/>clean text, add tag + name, split if long
    B->>R2: "[MC] Alice: anyone at the trailhead?" on channel 0
    R2->>P: delivered on LongFast
```

**Why the `[MC]` / `[MT]` tag?** It tells people the message came through the bridge, and it
stops loops: the bridge never relays a message that already carries a tag, so its own relays
(or another bridge's) can't bounce back and forth.

**Two Meshtastic meshes instead?** Radios on different presets or frequency slots (say
LongFast and LongTurbo) never hear each other. In *Meshtastic-to-Meshtastic* mode the bridge
uses two Meshtastic radios, A and B, with the same rules; relayed text carries `[MTA]` or
`[MTB]`. Works on the Pi/Linux bridge, the bridge board (ESP32 / nRF52840) and the phone app,
not on the wired ESP32 sketch (D). Any preset can be bridged to any other, and you choose which
channel pairs cross. Optional **encrypted passthrough** (all three bridges) also lets encrypted
channels and direct messages cross unchanged, for people who share the channel key (or each
other's node) on both meshes. Guide:
[docs/meshtastic-to-meshtastic.md](docs/meshtastic-to-meshtastic.md).

---

## 2. Choose your setup

All setups use the same relay rules. They differ in **what the bridge device is** and **how
it connects to the two radios**.

| | Bridge device | Connects to radios by | Channel pairs | Best for | Status |
|---|---|---|---|---|---|
| **A** | Raspberry Pi (Zero 2 W, 3, 4, 5), ready image | USB | many | a permanent, unattended bridge | ✅ ready |
| **B** | Any Linux PC, x86_64 or arm64 | USB | many | reusing a PC that is always on | ✅ ready |
| **C** | Docker on any host | USB | many | people who run everything in containers | ✅ ready |
| **D** | A third ESP32 board | UART wires | many (set in code) | lowest power, no operating system | 🧪 experimental |
| **E** | Android or iOS phone | Bluetooth LE | many | portable or temporary bridging | 🧪 experimental |
| **F** | A third ESP32-S3 or nRF52840 board | Bluetooth LE | many (config file, phone app or USB console) | a cable-free, low-power box | 🧪 new, untested on hardware ([docs/esp32-ble.md](docs/esp32-ble.md)) |
| **G** | Pi / Linux | Bluetooth LE (or mix USB + Bluetooth) | many | radios placed away from the Pi, no cables | 🧪 new ([docs/bluetooth.md](docs/bluetooth.md)) |
| H | Pi / Linux | USB + Meshtastic over Wi-Fi | – | radio far from the Pi | 💡 idea, not built |

```mermaid
flowchart TD
    q1{"Should it run 24/7<br/>without you?"}
    q1 -- yes --> q2{"Do you already have<br/>an always-on Linux PC?"}
    q1 -- "no, just sometimes" --> E["E · Phone app"]
    q2 -- yes --> B["B · Linux installer<br/>(or C · Docker)"]
    q2 -- no --> q3{"OK to solder a few<br/>wires and flash code?"}
    q3 -- "no, keep it simple" --> A["A · Raspberry Pi image ⭐"]
    q3 -- "yes, lowest power" --> q4{"Wires to the radios OK?"}
    q4 -- "yes" --> D["D · ESP32 board (UART)"]
    q4 -- "no, Bluetooth" --> F["F · ESP32 over Bluetooth"]
```

**Can two Heltec boards do it on their own?** No, not with stock firmware. Each board's
firmware takes over its radio and can't talk to the other firmware, so you always need a
third "brain": a Pi, a PC, a phone, or a third ESP32.

### How the approaches differ

- **A, B, C (Pi, Linux, Docker)** run the same Python program, `bridge/meshbridge.py`. It talks
  to both radios over **USB serial** using the official `meshtastic` and `meshcore` Python
  libraries. It's the most complete version: many channel pairs, long messages split into
  parts, health checks and automatic restarts. A, B and C differ only in packaging.
- **D (ESP32)** is a small C++ sketch with no operating system. It speaks MeshCore's companion
  protocol on one UART and the Meshtastic client API (*Serial Module, PROTO mode*) on another,
  so both radios keep stock firmware. Lowest power (about 0.5 W). Long messages are cut short
  rather than split, and changing settings means re-flashing.
- **E (phone app)**, in [`mobile/`](mobile/), connects to both radios over **Bluetooth LE**.
  It needs Meshtastic with Bluetooth on and the MeshCore *BLE* companion firmware. Android keeps
  it running in the background with a notification; iOS stops it if the app is force-quit or
  the phone restarts. Great at events or on a hike; use a Pi for a permanent install.
  See [mobile/README.md](mobile/README.md).
- **F (ESP32 over Bluetooth)**, in [`esp32/meshbridge_ble/`](esp32/meshbridge_ble/), is an
  ESP32-S3 that connects to both radios over **Bluetooth LE**, like the phone app, but runs
  24/7 on its own. Set the radios' addresses, pairing PINs and channel pairs in `config.h`
  before flashing, or later from the phone app's *Bridge board* screen or a USB serial console.
  See [docs/esp32-ble.md](docs/esp32-ble.md). The same firmware also runs on **nRF52840** boards
  (Heltec Mesh Node T1, T114 or MeshPocket, Seeed XIAO nRF52840, RAK4631, T-Echo): flash a ready-made UF2
  file, see [docs/nrf52840.md](docs/nrf52840.md).

---

## 3. What you need

| Item | Notes |
|---|---|
| 2 × **LoRa radios**, e.g. Heltec WiFi LoRa 32 V3, RAK4631, LilyGO T3-S3 or Seeed XIAO + Wio-SX1262 | any board both MeshCore and Meshtastic support; buy the band for your region (915 MHz North America, 868 MHz UK/EU). See [docs/hardware.md](docs/hardware.md#radio-boards-heltec-v3-and-alternatives) |
| 2 × **antennas for your band** | **never power a LoRa board without its antenna** |
| The bridge device | Pi Zero 2 W (+ micro-USB OTG hub), Pi 3B+/4/5, a Pi-based handheld such as the M5Stack CardputerZero, a Linux PC, a third ESP32-S3 without LoRa (e.g. M5Stack AtomS3 or an ESP32-S3 DevKit), or a phone |
| 2 × USB **data** cables | charge-only cables don't work |

Shopping list with typical prices in the US, Canada and the UK / Europe: [docs/hardware.md](docs/hardware.md).

**Placement:** keep the two antennas **at least 50 cm to 1 m apart**. When one radio transmits
right next to the other, the second one can miss messages.

**Legal (Canada and USA):** use the 902–928 MHz band on both meshes: Meshtastic region `US`,
MeshCore preset `USA/Canada`. Elsewhere, use your local band (e.g. 868 MHz in Europe) and
matching hardware.

---

## 4. Flash the two radios

Do this once, for every setup. Use Chrome or Edge (the web flashers need Web Serial).

```mermaid
flowchart LR
    R1["Heltec #1"] -->|flasher.meshtastic.org| F1["Meshtastic firmware<br/>Region US · name 'Bridge'"]
    R2["Heltec #2"] -->|flasher.meshcore.co.uk| F2["MeshCore Companion firmware<br/>USB Serial (A–D) or BLE (E)<br/>Preset USA/Canada · name 'Bridge'"]
```

**Meshtastic radio**

1. Open [flasher.meshtastic.org](https://flasher.meshtastic.org), pick **Heltec V3**, install the latest stable firmware.
2. In the Meshtastic app: *Region* = `US`, give the node a name (for example `Bridge`).
3. Check the channel you want bridged; slot 0 is the primary channel (`LongFast` by default).

**MeshCore radio**

1. Open [flasher.meshcore.co.uk](https://flasher.meshcore.co.uk), pick **Heltec V3**, then:
   - **Companion – USB Serial** for setups A, B, C and D;
   - **Companion – BLE** for setup E (phone app).
2. Connect once with the MeshCore app: preset `USA/Canada`, node name (for example `Bridge`).
3. Slot 0 is `Public`. Add any private channels you want to bridge.

Label the boards so you know which is which (setups A–C find them automatically anyway).

**nRF52840 radios** (Heltec Mesh Node T1, T114 or MeshPocket, XIAO nRF52840 & Wio-SX1262 kit,
RAK4631, T-Echo) work too: pick your board in the same flashers. They work as either radio in every
setup except one: setup D (UART wires) can't reach a **MeshCore** nRF52840 radio, because its
companion firmware only talks over USB or Bluetooth. Details and Bluetooth PINs:
[docs/nrf52840.md, part B](docs/nrf52840.md#b-nrf52840-radios-in-every-setup).

---

## 5A. Raspberry Pi image

Works on **Pi Zero 2 W, Pi 3B, 3B+, 4, 400** (`rpi234`) and **Pi 5, 500** (`rpi5`). The image
is the official [DietPi](https://dietpi.com) image plus meshbridge; on first boot it updates
itself, installs the bridge and starts it at every boot.

```
                    ┌──────────────── Raspberry Pi ────────────────┐
 Heltec #2 ──USB──► │ USB  ┌───────────────────────────────┐       │
 (MeshCore)         │      │ meshbridge service (systemd)  │       │
                    │      │ starts at boot, restarts on   │       │
 Heltec #1 ──USB──► │ USB  │ errors and when a radio is    │       │
 (Meshtastic)       │      │ unplugged and plugged back in │       │
                    │      └───────────────────────────────┘       │
                    └──────────────────────────────────────────────┘
   Pi Zero 2 W: it has one data port, so use a small micro-USB OTG hub.
```

### Option 1: build your own image (recommended)

On any Linux computer:

```bash
sudo apt install curl xz-utils mtools fdisk git
git clone https://github.com/YOUR_GITHUB_USER/meshbridge.git
cd meshbridge

# Example: Pi Zero 2 W / 3 / 4 on Wi-Fi (put your own country code, time zone and locale)
./tools/build-image.sh --board rpi234 \
    --wifi-ssid "MyWiFi" \
    --country XX --timezone Area/City --locale xx_XX.UTF-8
#  → asks for a login password and the Wi-Fi password (never put them on the command line)
#  → writes build/meshbridge-rpi234.img.xz
```

More examples:

```bash
# Pi 5 on Ethernet, log in with your SSH key only (password SSH turned off)
./tools/build-image.sh --board rpi5 --ssh-key ~/.ssh/id_ed25519.pub

# Bake in your own channel pairs (see section 6)
./tools/build-image.sh --board rpi234 --wifi-ssid "MyWiFi" --config my-config.toml

# Generic image with no Wi-Fi and no personal settings, safe to share
./tools/build-image.sh --board rpi234 --generic
```

Flash the `.img.xz` with [Raspberry Pi Imager](https://www.raspberrypi.com/software/)
(*Choose OS → Use custom*, and skip Imager's own OS customisation) or balenaEtcher.

> 🔒 An image built with `--wifi-ssid` contains your Wi-Fi password. Don't share it.

### Option 2: stock DietPi + a few files (no build step)

1. Download the DietPi image for your Pi from [dietpi.com](https://dietpi.com/#download) and flash it.
2. Re-insert the card and open its `boot` partition:
   - replace `dietpi.txt` with [`dietpi/dietpi.txt`](dietpi/dietpi.txt), then set
     `AUTO_SETUP_GLOBAL_PASSWORD`, `AUTO_SETUP_TIMEZONE` and `AUTO_SETUP_NET_WIFI_COUNTRY_CODE`;
   - Wi-Fi: fill in `aWIFI_SSID[0]` and `aWIFI_KEY[0]` in the card's own `dietpi-wifi.txt`
     (or set `AUTO_SETUP_NET_WIFI_ENABLED=0` and use Ethernet);
   - copy [`dietpi/Automation_Custom_Script.sh`](dietpi/Automation_Custom_Script.sh) and
     [`dietpi/Automation_Custom_PreScript.sh`](dietpi/Automation_Custom_PreScript.sh);
   - make a folder `meshbridge` and copy `install.sh`, `bridge/` and `deploy/` into it.

### First boot

1. Plug both radios into the Pi, then power it on.
2. Wait **10–20 minutes** (a Pi Zero 2 W is slow on first boot). Don't unplug it.
3. Log in and watch it work:

```bash
ssh root@meshbridge.local
journalctl -u meshbridge -f
```

More detail: [docs/dietpi.md](docs/dietpi.md).

---

## 5B. Any Linux computer

Debian, Ubuntu, Raspberry Pi OS, DietPi, Fedora or Arch, on x86_64 or arm64, with systemd:

```bash
git clone https://github.com/YOUR_GITHUB_USER/meshbridge.git
cd meshbridge
sudo ./install.sh
journalctl -u meshbridge -f
```

What `install.sh` sets up:

```
/opt/meshbridge/                 program + its own Python environment
/etc/meshbridge/config.toml      your settings (kept on upgrade)
/etc/systemd/system/meshbridge.service   starts at boot, locked down, auto-restart
/etc/udev/rules.d/99-meshbridge.rules    restarts the bridge when a radio is plugged in
user "meshbridge"                no login, no network, serial ports only
```

| Task | Command |
|---|---|
| Upgrade | `git pull && sudo ./install.sh` |
| Change settings | `sudo nano /etc/meshbridge/config.toml && sudo systemctl restart meshbridge` |
| Stop / start | `sudo systemctl stop meshbridge` / `sudo systemctl start meshbridge` |
| Uninstall | `sudo ./install.sh --uninstall` (keeps your config) |

Try it without installing:

```bash
sudo usermod -aG dialout $USER     # then log out and back in
python3 -m venv .venv && .venv/bin/pip install -r bridge/requirements.txt
.venv/bin/python bridge/meshbridge.py --config bridge/config.example.toml
```

---

## 5C. Docker

```bash
git clone https://github.com/YOUR_GITHUB_USER/meshbridge.git
cd meshbridge
cp bridge/config.example.toml bridge/config.toml    # edit channel pairs if needed
docker compose up -d --build
docker compose logs -f
```

The container has no network, no Linux capabilities and a read-only filesystem. It sees
`/dev` so radios that are unplugged and plugged back in are found again. To use your own
config, point the volume in `docker-compose.yml` at it.

---

## 5D. ESP32 board

A third ESP32 sits between the two radios, connected by wires. No computer needed.

```
 Heltec #1 (Meshtastic)          ESP32 bridge              Heltec #2 (MeshCore)
 ┌──────────────────┐        ┌──────────────────┐        ┌──────────────────┐
 │ Serial Module TX ├───────►│ GPIO 6  (MT_RX)  │        │                  │
 │ Serial Module RX │◄───────┤ GPIO 7  (MT_TX)  │        │                  │
 │                  │        │ GPIO 5  (MC_TX)  ├───────►│ GPIO 44 (RX)     │
 │                  │        │ GPIO 4  (MC_RX)  │◄───────┤ GPIO 43 (TX)     │
 │ GND              ├────────┤ GND              ├────────┤ GND              │
 │ 5V               │◄───────┤ 5V  (one supply) ├───────►│ 5V   (USB unplugged!)
 └──────────────────┘        └──────────────────┘        └──────────────────┘
```

1. **Meshtastic radio:** in the app, *Module configuration → Serial*: enabled, mode **`PROTO`**,
   baud `38400`, RX/TX = the two GPIOs you wired, echo off.
2. **MeshCore radio:** USB Serial Companion firmware, configured *before* you wire it. Keep its
   USB cable unplugged while it's wired to the bridge.
3. **Choose channels** at the top of `esp32/meshbridge_esp32/meshbridge_esp32.ino`:

   ```cpp
   static const ChannelPair CHANNEL_PAIRS[] = {
     {0, 0, BOTH},        // MeshCore Public  <-> Meshtastic primary
     // {1, 2, MC_TO_MT}, // MeshCore slot 1   -> Meshtastic slot 2 (one way)
   };
   ```

4. **Flash** it with Arduino IDE 2 (board package *esp32 by Espressif*) or:

   ```bash
   arduino-cli core install esp32:esp32
   arduino-cli compile --fqbn esp32:esp32:esp32s3 esp32/meshbridge_esp32
   arduino-cli upload  --fqbn esp32:esp32:esp32s3 -p /dev/ttyACM0 esp32/meshbridge_esp32
   ```

5. Open the serial monitor at 115200 baud: you should see `MC -> MT (… bytes)` lines.

Details, pin notes and comparison with the Pi: [docs/esp32.md](docs/esp32.md).

---

## 5E. Phone app

```
  Heltec #2 (MeshCore, BLE companion)  ◄── Bluetooth ──┐
                                                       📱 meshbridge app
  Heltec #1 (Meshtastic, Bluetooth on) ◄── Bluetooth ──┘   (Android / iOS)
```

Install and setup steps are in [mobile/README.md](mobile/README.md). In short: flash the
MeshCore radio with the **BLE** companion firmware, pair both radios in the app, add your
channel pairs on the *Channel pairs* screen, and press start.

The same app is also the remote control, installer and updater for a bridge board
([setup F](#5f-esp32-over-bluetooth)).

---

## 5F. ESP32 over Bluetooth

A third board (a plain ESP32-S3 such as an M5Stack AtomS3 or ESP32-S3 DevKit; no LoRa needed) pairs with both radios over Bluetooth and bridges
them by itself. Nothing to solder, both radios keep stock firmware. The phone app can act as its
remote control, but the bridge doesn't need the phone to keep running.

```
  Meshtastic radio (Bluetooth on) ◄── BLE ──┐                ┌── BLE ──► MeshCore radio (BLE Companion)
                                            ESP32-S3 bridge
                                                  ▲  BLE, passkey-protected (optional)
                                            📱 app: choose radios, enter PINs, channel pairs
```

**Put the firmware on the board** (no build needed):

- **Web flasher** in Chrome or Edge on a computer: pick your board from the pictures, press
  **Install**, then **Show my passkey**. It's hosted on GitHub Pages if this repository has
  Pages turned on; otherwise download `meshbridge-web-flasher.zip` from the
  [firmware-test-build release](https://github.com/mauricecyril/meshbridge/releases/tag/firmware-test-build)
  and run it on your computer (instructions inside).
- **Android phone** with a USB-OTG adapter: **Make a new bridge board** in the app. (iPhones
  can't flash over USB; use the web flasher once.)
- **Updates** later: **Bridge board → Firmware → Update** in the app, over Bluetooth, on
  Android and iPhone. A failed ESP32 update rolls back by itself.
- **The button rule.** If the bridge can't check a signature on the new firmware (builds
  without a release key, and every nRF52840), it accepts an update only within 5 minutes of
  someone being at the board: switch it off and on, or hold its pair button for 1 second,
  then tap Install. That way a passkey alone can't replace the firmware. Once the project's
  releases are signed (see [section 11](#11-for-developers)), ESP32 bridges don't need it.

Everything about installing, updating, signing and recovering:
**[docs/firmware-updates.md](docs/firmware-updates.md)**.

**Option 1, preconfigured:** edit `esp32/meshbridge_ble/config.h`, then flash.

```cpp
#define MT_ADDRESS "48:CA:43:12:34:56"   // from the console's "scan" command
#define MC_ADDRESS "D4:8A:FC:11:22:33"
#define MT_PIN 123456                    // Meshtastic "Fixed PIN"
#define MC_PIN 123456                    // MeshCore BLE PIN
static const ChannelPair DEFAULT_CHANNEL_PAIRS[] = {
  {0, 0, DIR_BOTH},                      // MeshCore Public <-> Meshtastic primary
};
```

```bash
arduino-cli core install esp32:esp32
arduino-cli lib install "NimBLE-Arduino@2.6.0"
arduino-cli compile --fqbn esp32:esp32:esp32s3 esp32/meshbridge_ble
arduino-cli upload  --fqbn esp32:esp32:esp32s3 -p /dev/ttyACM0 esp32/meshbridge_ble
```

**Option 2, from the phone app:** flash it unchanged, note the *control passkey* it prints on
the USB serial console, then in the app open **Bridge board → Guided setup**. It walks you
through connecting to the bridge (type the passkey once), tapping each radio the bridge finds
and pressing **Pair** (the bridge does the pairing and the app shows its progress and asks for
a PIN if the radio displays one), choosing channel pairs and sending a test message. Failures
are explained in plain words with *Try again* / *Change PIN*.

<img src="docs/img/setup-3-choose-radio.png" width="180" alt="Tap a radio and choose how it pairs">
<img src="docs/img/setup-5-paired.png" width="180" alt="Live pairing progress">
<img src="docs/img/setup-7-test.png" width="180" alt="Test message sent into both meshes">

**Option 3, from a serial console** (115200 baud):

```
scan
radio mt 48:ca:43:12:34:56 123456
radio mc d4:8a:fc:11:22:33 123456
chan add 0 0 both
test
status
```

Full guide with diagrams, every command, pairing details, security and troubleshooting:
**[docs/esp32-ble.md](docs/esp32-ble.md)**. Not yet tested on real radios.

**On an nRF52840 board instead of an ESP32-S3** (for example a Heltec Mesh Node T1 or a Seeed
XIAO nRF52840): same firmware, same three options, but you flash it by copying a UF2 file:

```bash
tools/build-nrf52840.sh    # or download the .uf2 from the firmware-test-build release
# double-tap the board's reset button, then copy the file that matches its bootloader:
#   …-s140v6.uf2  Heltec T1 / T114 / MeshPocket, RAK4631, T-Echo      …-s140v7.uf2  XIAO nRF52840
```

Which file, building from source, and the differences: **[docs/nrf52840.md](docs/nrf52840.md)**.

---

## 5G. Pi/Linux over Bluetooth

Same bridge as A/B, but one or both radios connect over **Bluetooth LE** instead of USB, so the
radios can sit a few metres away (window, mast) with no cables to the Pi. USB and Bluetooth can
be mixed.

```
   MeshCore radio (BLE Companion)  ◄─ Bluetooth ─┐
                                                 Pi / Linux PC: meshbridge
   Meshtastic radio (Bluetooth on) ◄─ Bluetooth ─┘   (or keep this one on USB)
```

```bash
sudo ./install.sh --with-ble                       # installs and enables Bluetooth
/opt/meshbridge/venv/bin/python /opt/meshbridge/bridge/meshbridge.py --scan-ble   # find addresses
sudo bluetoothctl                                  # pair + trust each radio once
```

```toml
# /etc/meshbridge/config.toml
[meshcore]
transport = "ble"
ble_address = "D4:8A:FC:11:22:33"

[meshtastic]
transport = "ble"                  # or "serial" to keep it on USB
ble_address = "E8:31:CD:44:55:66"
```

Full step-by-step guide with pairing and troubleshooting: **[docs/bluetooth.md](docs/bluetooth.md)**.

---

## 6. Choose which channels are bridged

You decide which MeshCore channel links to which Meshtastic channel, and in which direction.
**Only the pairs you list are bridged**; everything else stays on its own mesh.

```mermaid
flowchart LR
    subgraph MeshCore
        c0["slot 0 · Public"]
        c1["slot 1 · Hikers"]
        c2["slot 2 · Family"]
    end
    subgraph Meshtastic
        t0["slot 0 · LongFast"]
        t2["slot 2 · Trail"]
        t3["slot 3 · Private"]
    end
    c0 <-->|both| t0
    c1 -->|mc_to_mt| t2
    c2 -. "not listed: stays local" .- t3
```

### Find your slot numbers

```bash
sudo systemctl stop meshbridge
sudo -u meshbridge /opt/meshbridge/venv/bin/python /opt/meshbridge/bridge/meshbridge.py --list-channels
sudo systemctl start meshbridge
```

Example output:

```
MeshCore (/dev/ttyUSB0):
  meshcore = 0   Public
  meshcore = 1   Hikers
Meshtastic (/dev/ttyUSB1):
  meshtastic = 0   (primary, preset name)  [primary]
  meshtastic = 2   Trail  [secondary]
```

### Example configs

Edit `/etc/meshbridge/config.toml` (Pi, Linux) or your Docker config, then
`sudo systemctl restart meshbridge`.

**Example 1: the default.** Public ↔ primary, both ways.

```toml
[[channels]]
meshcore = 0       # MeshCore "Public"
meshtastic = 0     # Meshtastic primary (LongFast)
direction = "both"
```

**Example 2: two pairs, one of them one-way.**

```toml
[[channels]]
meshcore = 0
meshtastic = 0
direction = "both"

[[channels]]
meshcore = 1        # MeshCore "Hikers"
meshtastic = 2      # Meshtastic "Trail"
direction = "mc_to_mt"   # Hikers' messages show on Trail, but not the other way
```

**Example 3: announcements only.** Meshtastic can hear MeshCore's Public channel but can't post into it.

```toml
[[channels]]
meshcore = 0
meshtastic = 0
direction = "mc_to_mt"
```

**Example 4: keep bot commands local, and use long Meshtastic names.**

```toml
[bridge]
ignore_prefixes = ["!", "/"]   # "!weather", "/ping" stay on their own mesh
meshtastic_name = "long"       # "[MT] Bob Smith: hi" instead of "[MT] BOB1: hi"

[[channels]]
meshcore = 0
meshtastic = 0
direction = "both"
```

> **Private channels:** the bridge relays whatever its radios can read. Relaying a private
> channel copies its messages onto the other mesh's channel, so only pair it with a channel
> that has the same audience.

Directions: `both`, `mc_to_mt` (MeshCore → Meshtastic only) or `mt_to_mc` (Meshtastic → MeshCore
only). Slots are 0–7.

---

## 7. Check that it works

```bash
systemctl status meshbridge         # should say "active (running)"
journalctl -u meshbridge -f         # live log
```

A healthy start looks like this:

```
INFO meshbridge: Loaded config /etc/meshbridge/config.toml
INFO meshbridge: Auto-detecting radios on: /dev/ttyUSB0, /dev/ttyUSB1
INFO meshbridge: MeshCore=/dev/ttyUSB0  Meshtastic=/dev/ttyUSB1
INFO meshbridge: MeshCore connected on /dev/ttyUSB0 as 'Bridge'
INFO meshbridge: MeshCore channel 0: Public
INFO meshbridge: Meshtastic connected on /dev/ttyUSB1 as 'Bridge' (!a1b2c3d4)
INFO meshbridge: Bridge running. Channel map: [{'meshcore': 0, 'meshtastic': 0, 'direction': 'both'}]
INFO meshbridge: MC ch0 -> MT ch0 (42 bytes)
INFO meshbridge: MT ch0 -> MC ch0 (25 bytes)
```

Message text is not logged by default, only its size (set `log_messages = true` to see it).

**Test it:** from a phone on MeshCore, post on Public. Within a few seconds a phone on
Meshtastic should see `[MC] YourName: …` on LongFast. Then reply from Meshtastic.

Long messages are split into numbered parts so each fits the radio:

```
[MC] Alice: The trail closes at sunset tonight because of the storm warning, so (1/2)
please be back at the parking lot by 6 pm. Bring a headlamp just in case. (2/2)
```

---

## 8. All settings

Every bridge (Pi / Linux, the Bluetooth bridge board, the phone app) has the same relay
settings. Where you change them:

| Bridge | How |
|---|---|
| Pi / Linux / Docker | `/etc/meshbridge/config.toml` ([`bridge/config.example.toml`](bridge/config.example.toml)), then `sudo systemctl restart meshbridge` |
| Bluetooth bridge board (ESP32 / nRF52840) | phone app: *Bridge board* → **Relay settings** card; or `set <name> <value>` on the USB console ([list](docs/esp32-ble.md#relay-settings)); starting values in `config.h` |
| Phone app (bridging on the phone) | **Settings** (gear icon) |
| Wired ESP32 sketch | constants at the top of `meshbridge_esp32.ino`, then re-flash |

### Relay settings: recommended values, limits and warnings

The **recommended** values suit most meshes; start with them. Values outside the **allowed**
range are refused (the app and the board) or clamped (Pi, with a log line), so no setting can
switch off loop protection or let the bridge transmit without a pause. Values that are allowed
but can cause trouble show a **warning** in the app, on the board's console and in the Pi's log.

| Setting | Pi `config.toml` | Board `set` | Recommended | Allowed | Warning when | Why |
|---|---|---|---|---|---|---|
| **Per-sender limit**: messages a minute relayed from one person | `sender_limit_per_min` | `sender_limit` | 6 | 0-60 (0 = off) | 0 (off), or above 20 | off: one person or a stuck node can fill the queue and the other mesh's airtime; high: one sender takes most of it |
| Ignore repeats: the same person + same text is relayed once in | `dedupe_seconds` | `dedupe_min` (minutes) | 600 s / 10 min | 0-86400 s / 0-1440 min (0 = off) | 0 (off), or under 60 s | re-deliveries and repeats are relayed again |
| Pause between Meshtastic transmissions | `send_gap_meshtastic` | `gap_mt` | 2 s | 1-60 s | under 2 s, or over 30 s | short: congests the mesh; long: bursts wait and the queue fills |
| Pause between MeshCore transmissions | `send_gap_meshcore` | `gap_mc` | 3 s | 1-60 s | under 3 s, or over 30 s | as above |
| Longest message into Meshtastic | `max_bytes_meshtastic` | `bytes_mt` | 200 bytes | 40-228 | under 80, or over 200 | near 228 some apps and radios drop the message |
| Longest message into MeshCore | `max_bytes_meshcore` | `bytes_mc` | 130 bytes | 40-160 | under 80, or over 130 | MeshCore cuts at 160 bytes *including* the bridge radio's name |
| Longest sender name | `max_name_chars` | `name_bytes` | 20 | 4-40 | under 8, or over 24 | short names are hard to tell apart; long ones leave less room for text |
| Passthrough limit (Meshtastic ⇄ Meshtastic): packets a minute each way | `passthrough_limit_per_min` | `pt_limit` | 20 | 1-120 | under 5, or over 40 | positions and telemetry cross too |
| Tags in front of relayed text | `tag_from_meshcore`, `tag_from_meshtastic`, `tag_from_meshtastic_a`, `tag_from_meshtastic_b` | `tag_from_mc`, `tag_from_mt`, `tag_from_mta`, `tag_from_mtb` | `[MC]` `[MT]` `[MTA]` `[MTB]` | non-empty, the two of a mode different (board and app: 2-8 characters, no spaces) | any change | **tags are what stops relay loops**: every bridge on the same meshes must use the same tags |
| Meshtastic hop limit of what the bridge sends | – (the radio's own setting) | `hop_limit` | 3 | 1-7 | under 2, or over 3 | more hops = more airtime on the whole mesh |
| Restart when a radio is unreachable for | – (systemd restarts it) | `stuck_reboot` (minutes) | 60 | 0 or 10-1440 (0 = never) | 0 | the board then never restarts itself |
| Queue: messages waiting per radio | `queue_size` | – (8, fixed) | 50 | 5-200 | over 100 | a long queue keeps sending for minutes after a burst |
| Parts a long message is split into | `max_parts` | – (the board cuts instead) | 9 | 1-9 | under 3 | the end of long messages is lost (marked `…`) |

The board's encrypted passthrough always remembers packets for at least 10 minutes, even with
`dedupe_min` lower or off, so a packet never crosses twice where the meshes overlap.

Settings that stay in `config.h` on the bridge board on purpose (changing them over Bluetooth
could weaken its protections or lock you out): the phone passkey, the pairing window, the pair
button, the USB console and Bluetooth control switches, and the firmware-update timers. See
[docs/esp32-ble.md](docs/esp32-ble.md#relay-settings).

### Other Pi / Linux settings

Every key is optional. Full commented file: [`bridge/config.example.toml`](bridge/config.example.toml).

| Key | Default | Meaning |
|---|---|---|
| `[bridge] mode` | `"meshcore-meshtastic"` | or `"meshtastic-meshtastic"`: two Meshtastic radios, `[meshtastic]` = A and `[meshtastic_b]` = B ([guide](docs/meshtastic-to-meshtastic.md)) |
| `[meshcore] transport`, `[meshtastic] transport` | `"serial"` | `"serial"` (USB) or `"ble"` (Bluetooth); can be mixed |
| `[meshcore] port`, `[meshtastic] port` | `"auto"` | serial ports; `auto` finds the MeshCore radio by asking each port |
| `ble_address` (each radio), `[meshcore] ble_pin` | – | Bluetooth address or name (`--scan-ble`), optional MeshCore PIN |
| `[[channels]] meshcore / meshtastic / direction` | `0 / 0 / "both"` | channel pairs to bridge (section 6) |
| `[[channels]] meshtastic / meshtastic_b / direction` | `0 / 0 / "both"` | Meshtastic-to-Meshtastic mode: radio A's slot, radio B's slot, `"both"`, `"a_to_b"` or `"b_to_a"` |
| `passthrough` | `false` | Meshtastic-to-Meshtastic mode: channels with the same name and key on both radios cross as the original encrypted packets, not tagged text ([guide](docs/meshtastic-to-meshtastic.md#8-encrypted-passthrough-channels-and-direct-messages)) |
| `passthrough_dms` | `true` | with `passthrough`: also pass encrypted direct messages |
| `meshtastic_name` | `"short"` | show Meshtastic senders by short or long name |
| `ignore_prefixes` | `[]` | e.g. `["!", "/"]` keeps bot commands on their own mesh |
| `relay_backlog` | `false` | `true` also relays MeshCore messages queued while the bridge was off (can arrive as a burst) |
| `log_messages` | `false` | `true` writes message text to the log (journald keeps it on disk) |

Out-of-range numbers are clamped to the allowed range and logged. A negative number, or `true` /
`false` where a number belongs, is a mistake rather than a request for "off": a negative number
is replaced by the default (so `sender_limit_per_min = -5` keeps the limit at 6), and `true` /
`false` stops the bridge with an error. To turn the per-sender limit or duplicate suppression off,
write `0`.

---

## 9. Reliability, security and privacy

**It recovers by itself**

```mermaid
flowchart LR
    A["Radio unplugged<br/>or stops answering"] --> B["health check fails<br/>(every 30 s)"]
    B --> C["bridge exits"]
    C --> D["systemd restarts it<br/>after 10 s, forever"]
    D --> E["auto-detect finds<br/>both radios again"]
    F["Radio plugged back in"] --> G["udev rule restarts<br/>the bridge at once"] --> E
    H["Bridge hangs"] --> I["systemd watchdog<br/>kills it after 3 min"] --> D
```

**Security and privacy, in short** (details in [docs/security.md](docs/security.md)):

- The service runs as a locked-down user: no network access at all, no root, USB serial ports
  only, read-only system, 200 MB memory cap.
- No network ports are opened. On the Pi image, the only service listening is SSH.
- Incoming radio text is treated as untrusted: control and hidden Unicode characters are
  removed, names and messages are length-limited, and each sender is rate-limited (6 messages a
  minute by default; [adjustable](#8-all-settings) on every bridge).
- DMs are never relayed, and message text isn't logged unless you turn it on.
- Every buffer has a fixed limit; a test relays 50,000 messages to check memory doesn't grow.
- No passwords, Wi-Fi details, keys or personal data are stored in this repository.

**Bluetooth bridge board (setup F)** (details in [docs/esp32-ble.md](docs/esp32-ble.md#10-security)
and [docs/firmware-updates.md](docs/firmware-updates.md#10-security)):

- The phone talks to the bridge only over an encrypted link paired with a six-digit passkey,
  shown only on the board's USB console. New phones can pair only for 2 minutes after a
  start, a button press or a console command. After 3 failed attempts a random passkey is
  replaced (a fixed one locks until someone at the board reopens pairing), and guessable
  passkeys like `123456` are refused.
- Radio PINs are never shown again once stored, and a radio with a stored PIN must prove it.
- Firmware updates: only the paired phone can send one; the SHA-256 is checked over every
  byte; signed releases are accepted only if signed for that board; a new ESP32 firmware that
  fails or isn't confirmed within 10 minutes is rolled back; updates the bridge can't verify
  need someone at the board (the button rule in [5F](#5f-esp32-over-bluetooth)).
- Every parser that reads radio data or update packets is fuzzed in CI with sanitizers, and
  the wired ESP32 firmware runs a simulated multi-week soak test.

---

## 10. Troubleshooting

| Symptom | Fix |
|---|---|
| `No MeshCore companion found` | The MeshCore radio has BLE or Repeater firmware. Flash **Companion – USB Serial**. |
| `Need two USB serial devices; found 1` | Charge-only cable, or a Pi Zero without an OTG hub. `meshbridge.py --list-ports` should show two. |
| Messages go one way only | Check `direction` in `[[channels]]` and the slot numbers (`--list-channels`). |
| Nothing arrives from MeshCore | The MeshCore preset must match the rest of your MeshCore mesh (`USA/Canada`). |
| Second radio misses messages | Antennas too close; move them 50 cm to 1 m apart. |
| Pi Zero resets when transmitting | Weak power supply; use 2.5 A and short cables. |
| Can't connect a radio's app over USB | Stop the bridge first (`sudo systemctl stop meshbridge`); only one program can use a port. |
| Web flasher finds no board | Use Chrome or Edge on a computer and a data (not charge-only) cable; if it still isn't found, hold the board's BOOT button (if it has one) while plugging it in. |
| App: "the bridge needs you next to it" | The button rule: switch the bridge off and on (or hold its pair button 1 s), then tap Try again within 5 minutes. |
| App: phone won't pair with the bridge | Pairing is open only 2 minutes after a start; press the pair button (or reset) and retry with the passkey from the USB console. |

More: [docs/troubleshooting.md](docs/troubleshooting.md).

---

## 11. For developers

Want to build it yourself or fork it? Start with **[CONTRIBUTING.md](CONTRIBUTING.md)**
(build and test every part from source), then [docs/architecture.md](docs/architecture.md)
(how the code fits together) and [docs/relay-rules.md](docs/relay-rules.md) (the exact rules
every version follows). Security notes: [SECURITY.md](SECURITY.md). Changes: [CHANGELOG.md](CHANGELOG.md).

Quick test run:

```bash
python3 -m venv .venv && .venv/bin/pip install -r bridge/requirements.txt pytest
.venv/bin/python -m pytest -q tests/
```

The tests fake both radios, so no hardware is needed. On every push GitHub Actions runs:

- the Python tests (including Hypothesis fuzz tests), bandit, `pip-audit`, shellcheck;
- sanitizer tests of the ESP32 C++ code, libFuzzer runs of the radio, text, command and
  firmware-update parsers, and a host soak test of the wired ESP32 sketch;
- builds of the Bluetooth bridge for 10 ESP32 boards and both nRF52840 bootloader types, and
  of the web flasher;
- the phone app's analyzer, tests, OSV-Scanner check of its dependencies, and APK.

On `main` it publishes the firmware and the web flasher as the `firmware-test-build`
pre-release and the APK as `android-test-build` (see [Downloads](#downloads)).

**Signed firmware (maintainers and forks).** Until the repository has a release key, firmware
builds are unsigned and bridges follow the button rule. To sign them:

```bash
pip install cryptography
python3 tools/sign-firmware.py keygen --out signing-key.pem   # keep this file secret, back it up offline
```

Then on GitHub: *Settings → Secrets and variables → Actions → New repository secret*, name
`FIRMWARE_SIGNING_KEY`, value: the whole file. The next push to `main` builds signed firmware;
bridges running it accept only updates signed with that key, so don't lose it. Details:
[docs/firmware-updates.md, section 11](docs/firmware-updates.md#11-signing-your-own-builds-and-forks).

```
bridge/meshbridge.py          the Linux/Pi bridge (one commented file)
bridge/config.example.toml    every setting, with defaults
install.sh, deploy/           installer, systemd service, udev rule
dietpi/, tools/build-image.sh Raspberry Pi image (DietPi first-boot automation)
tools/build-nrf52840.sh       nRF52840 UF2 files of the Bluetooth bridge (+ tools/hex2uf2.py)
tools/build-esp32.sh          the Bluetooth bridge for every ESP32 board
tools/make-release.py, tools/sign-firmware.py   firmware.json, manifests, checksums, signatures
tools/ci-signing-key.sh       CI: uses the FIRMWARE_SIGNING_KEY secret without exposing it
flasher/, tools/build-flasher-site.sh           web flasher (ESP Web Tools)
Dockerfile, docker-compose.yml container option
esp32/meshbridge_esp32/       ESP32 sketch over UART wires (+ protobuf_lite.h)
esp32/meshbridge_ble/         Bluetooth bridge sketch (any ESP32 with BLE, or nRF52840), phone/console control
esp32/tests/                  host tests (sanitizers), fuzzers and the soak test for both sketches
mobile/                       Flutter phone app (Bluetooth LE), own README
tests/                        pytest suite
docs/                         architecture, relay rules, hardware, DietPi, ESP32, nRF52840, firmware updates, security, troubleshooting
```

Ideas for your fork: setup H from section 2 (Wi-Fi radio connection), hardware test reports for setup F,
optional direct-message relaying between named users, a small status display, MQTT output.

---

## 12. Credits and licence

Built on the official [Meshtastic Python](https://github.com/meshtastic/python) and
[MeshCore Python](https://github.com/meshcore-dev/meshcore_py) libraries and the
[DietPi](https://dietpi.com) image, and inspired by existing bridges such as
[Akita Meshtastic-MeshCore Bridge](https://github.com/AkitaEngineering/Akita-Meshtastic-Meshcore-Bridge),
[mesh-api](https://github.com/mr-tbot/mesh-api) and [MTMC-Bridge](https://sourceforge.net/projects/mtmc-bridge/).
Full list with licences: [CREDITS.md](CREDITS.md).

Licence: [GPL-3.0](LICENSE), the same as the Meshtastic Python library it uses.
