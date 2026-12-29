# ESP32 Bluetooth bridge (setup F, experimental)

A third, small board, **any ESP32 with Bluetooth LE** (no LoRa needed, e.g. an M5Stack AtomS3
Lite or an ESP32-S3 DevKit), connects to both radios over **Bluetooth LE** and bridges them by
itself. No wires to the radios, no computer, and both radios keep their **stock firmware**. You
can set it up two ways:

- **Preconfigured:** type the radios' addresses, pairing PINs and channel pairs into
  `config.h`, flash, done.
- **At runtime:** flash it as is, then set everything from the **MeshBridge phone app**
  (*Bridge board* screen) or from a **USB serial console**.

Source: [`esp32/meshbridge_ble/`](../esp32/meshbridge_ble/).

> **Two Meshtastic meshes instead?** The same firmware can bridge two Meshtastic radios on
> different presets or frequency slots (e.g. LongFast and LongTurbo): choose
> *Meshtastic ⇄ Meshtastic* in step 3 of the guided setup, or type `mode mt-mt` on the console.
> Everything below applies, with "Meshtastic A" in the Meshtastic place and "Meshtastic B" in the
> MeshCore place. See [meshtastic-to-meshtastic.md](meshtastic-to-meshtastic.md).

> **nRF52840 boards** (Heltec Mesh Node T1 or T114, Seeed XIAO nRF52840, RAK4631, T-Echo) run the
> same firmware: flash a ready-made UF2 file and set it up exactly as described here. See
> [nrf52840.md](nrf52840.md) for which file and how to build it.

> ⚠️ **Not yet tested on real radios.** This firmware compiles in CI and its rules, message
> formats and input checks are unit tested on a PC (with memory sanitizers), and the app side is
> tested against a simulated bridge. Nobody has run it against real Heltec boards yet. Expect
> rough edges and watch the serial console the first time. AI-assisted code: read it before you
> trust it on the air. This is an unsupported proof of concept, so there is no issue tracker or
> support.

---

## Contents

1. [How it fits together](#1-how-it-fits-together)
2. [What you need](#2-what-you-need)
3. [Prepare the two radios](#3-prepare-the-two-radios)
4. [Build and flash the bridge](#4-build-and-flash-the-bridge)
5. [Option 1: preconfigured (config.h)](#5-option-1-preconfigured-configh)
6. [Option 2: set up from the phone app](#6-option-2-set-up-from-the-phone-app)
7. [Option 3: set up from the USB serial console](#7-option-3-set-up-from-the-usb-serial-console)
8. [Command reference](#8-command-reference)
9. [How pairing works (radios and phone)](#9-how-pairing-works-radios-and-phone)
10. [Security](#10-security)
11. [How it recovers](#11-how-it-recovers)
12. [Troubleshooting](#12-troubleshooting)
13. [For developers and forks](#13-for-developers-and-forks)

---

## 1. How it fits together

```
 ┌────────────────────┐                                     ┌────────────────────┐
 │ Heltec V3 #1       │         ┌──────────────────┐        │ Heltec V3 #2       │
 │ Meshtastic         │◄─ BLE ─►│  ESP32 (no LoRa) │◄─ BLE ─►│ MeshCore           │
 │ (Bluetooth on)     │         │  meshbridge_ble  │        │ "BLE Companion"    │
 └────────────────────┘         └────────▲─────────┘        └────────────────────┘
                                         │ BLE, passkey-protected (optional)
                                         │ or USB serial console
                                 ┌───────┴────────┐
                                 │ 📱 MeshBridge   │  choose radios, enter PINs,
                                 │    phone app    │  set channel pairs, watch status
                                 └────────────────┘
```

The ESP32 plays the role the phone apps normally play: it is a Bluetooth **central** connected
to each radio. It holds those two connections permanently and relays channel messages between
them. The phone is only a **remote control**: you can walk away with it and the bridge keeps
working.

```mermaid
flowchart LR
    subgraph radios["Radios (stock firmware)"]
        MT["Meshtastic radio"]
        MC["MeshCore radio<br/>BLE companion"]
    end
    subgraph esp["ESP32 bridge board: meshbridge_ble"]
        L1["Meshtastic link<br/>(radios.cpp)"]
        L2["MeshCore link<br/>(radios.cpp)"]
        R["Relay rules<br/>(bridge.cpp)"]
        C["Control service +<br/>serial console<br/>(control.cpp)"]
        S[("Settings in flash<br/>(NVS)")]
    end
    MT <-->|BLE| L1
    MC <-->|BLE| L2
    L1 <--> R
    L2 <--> R
    C --> S
    S --> L1
    S --> L2
    S --> R
    P["📱 Phone app"] <-->|"BLE, paired<br/>with passkey"| C
    U["💻 Serial monitor"] <-->|USB| C
```

The relay rules are the same as every other meshbridge version
([relay-rules.md](relay-rules.md)): only channel broadcasts on the channel pairs you choose are
relayed, in the direction you choose; **direct messages are never relayed**; `[MC]`/`[MT]` tags
stop loops; the same sender saying the same thing is relayed once per 10 minutes.

### Compared with the other ESP32 option (D, wired)

| | D: ESP32 over UART wires | **F: ESP32 over Bluetooth** |
|---|---|---|
| Connection to radios | 3 wires each, Meshtastic Serial Module | Bluetooth, nothing to solder |
| MeshCore firmware | Companion – USB Serial | Companion – **BLE** |
| Settings | edit sketch, re-flash | `config.h` **or** phone app **or** serial console, kept in flash |
| Board | any ESP32 with two UARTs | any ESP32 with **Bluetooth LE**, no LoRa needed (ESP32-S3 recommended; see [section 2](#2-what-you-need)), or an **nRF52840** board ([nrf52840.md](nrf52840.md)) |
| Distance to radios | wire length | a few metres (Bluetooth range) |
| Radios usable from your phone meanwhile | yes (Bluetooth is free) | **no**: each radio accepts one Bluetooth client, the bridge |
| Status | experimental | experimental, **untested on hardware** |

---

## 2. What you need

| Item | Notes |
|---|---|
| Meshtastic radio | e.g. Heltec V3, stock Meshtastic firmware, Bluetooth **on**, Wi-Fi **off** |
| MeshCore radio | e.g. Heltec V3, MeshCore **Companion – BLE** firmware |
| Bridge board | a plain ESP32 board, **no LoRa needed**; see [Which ESP32 board](#which-esp32-board-for-the-bridge) below. Or an nRF52840 board (Heltec T1/T114/MeshPocket, XIAO nRF52840, RAK4631): see [nrf52840.md](nrf52840.md) |
| USB cable + 5 V supply | for flashing, then for power (all three boards can share one supply) |
| Arduino IDE 2.x or arduino-cli | with the *esp32 by Espressif* board package (3.x) and the *NimBLE-Arduino* library (2.x) |
| Phone (optional) | Android or iOS with the MeshBridge app from [`mobile/`](../mobile/) |

### Which ESP32 board for the bridge

The bridge only talks Bluetooth LE: it needs no LoRa radio, screen or wiring. If the board has a
screen, it shows [status and settings](#screen-and-button). It holds three
Bluetooth connections at once (two radios as a *central*, one phone as a *peripheral*), which
every Bluetooth-LE ESP32 can do with the NimBLE stack. The firmware is compiled in CI for the
boards marked ✅; the others use the same chips and should work with the matching board setting.
For board prices see [hardware.md](hardware.md#esp32-bridge-board-setups-d-and-f).

| Board | Chip | Arduino board setting (`--fqbn esp32:esp32:…`) | Pairing button | Notes |
|---|---|---|---|---|
| **M5Stack AtomS3 Lite** / AtomS3 / AtomS3R ✅ | ESP32-S3 | *M5AtomS3* (`m5stack_atoms3`) | top / screen button | **recommended**: tiny, cased, USB-C, about the price of a dev board |
| **ESP32-S3-DevKitC-1** (or any S3 dev board, Seeed XIAO ESP32S3) ✅ | ESP32-S3 | *ESP32S3 Dev Module* (`esp32s3`) | BOOT | use the port marked *UART* for the console, or set *USB CDC On Boot: Enabled* for the *USB* port |
| M5Stack CoreS3 ✅ | ESP32-S3 | *M5CoreS3* (`m5stack_cores3`) | none (touch); use the app or `pairing` | big and pricier; the screen is not used yet |
| **M5Stack M5Stick** (the original, black and white screen; not the M5StickC models) ✅ | ESP32 | *ESP32 Dev Module* (`esp32`), and remove the `//` in front of `#define ARDUINO_M5STICK` in `config.h` | front button | has a screen: status, passkey and settings without a phone or console |
| M5Stack M5StickC / C Plus / C Plus2 ✅ | ESP32 | *M5StickC*, *M5StickCPlus*, *M5StickCPlus2* (`m5stack_stickc`, `m5stack_stickc_plus`, `m5stack_stickc_plus2`); for the first two *Partition Scheme: Default* | front button (M5) | color screen, battery |
| M5Stack Atom Lite / Matrix ✅ | ESP32 | *M5Atom* (`m5stack_atom`) | top button | older chip, works; less spare memory |
| M5Stack Core / Basic / Gray ✅ | ESP32 | *M5Core* (`m5stack_core`) | button A | has a screen; buttons B and C are not used |
| ESP32 DevKitC / WROOM-32 boards ✅ | ESP32 | *ESP32 Dev Module* (`esp32`) | BOOT | the cheapest option |
| ESP32-C3 / C6 boards (M5Stamp C3, M5Stack NanoC6, C3 SuperMini) ✅ | ESP32-C3 / C6 | *ESP32C3 Dev Module* / *ESP32C6 Dev Module* (`m5stack_stamp_c3`, `m5stack_nanoc6`) | BOOT (GPIO 9) / the button | single core; fine for this job |
| LilyGO T-Display ✅ | ESP32 | *LilyGo T-Display* (`lilygo_t_display`) | BOOT (the other button steps through the screens too) | color screen; the T-Display-S3's screen is not supported |
| A spare LoRa board (Heltec V2 ✅, V3 ✅, LilyGO LoRa32 V2.1 ✅, …) | ESP32 / S3 | its own setting, e.g. `heltec_wifi_lora_32_V3` | BOOT / PRG; the LoRa32 V2.1 has none (you can [add one](#a-screen-you-wired-yourself)) | works, and its OLED screen is used, but its LoRa radio sits unused |
| ESP32-S2 | – | – | – | ❌ **no Bluetooth**, cannot work |

The pairing button is chosen automatically from the board setting (see `PAIR_BUTTON_PIN` in
`config.h`). Every board also opens the phone pairing window for 2 minutes after power-on, and
on the `pairing` command.

Place the bridge within a few metres of both radios. Keep the two **LoRa antennas** at least
50 cm apart so one radio's transmissions don't deafen the other.

---

## 3. Prepare the two radios

Do this with each radio's own phone app **before** the bridge connects, then disconnect your
phone from the radio (or switch your phone's Bluetooth off): a radio accepts only one Bluetooth
client at a time, and that client must be the bridge.

**Meshtastic radio** (Meshtastic app → *Settings → Bluetooth*):

| Setting | Value |
|---|---|
| Bluetooth enabled | on |
| Pairing mode | **Fixed PIN** (recommended), default PIN `123456`. *Random PIN* works too, but you must type the PIN shown on the radio's screen while the bridge pairs. *No PIN* needs no PIN. |
| Network → Wi-Fi | **off**: on ESP32 radios, Bluetooth is switched off while Wi-Fi is on |

Note the channel **slot numbers** you want to bridge (0 = primary, e.g. LongFast).

**MeshCore radio:** flash **Companion – BLE** firmware (flasher.meshcore.co.uk or the MeshCore
docs), set its radio preset and name in the MeshCore app, and note its **BLE PIN**. The default
is `123456`; some boards with a screen show the PIN to use on the screen, and the MeshCore app
can change it. Note the channel slot numbers too (0 = Public).

> Changing a radio's PIN later doesn't matter once the bridge has paired: they remember each
> other (a "bond"). If you factory-reset or re-flash a radio, its bond is lost; see
> [Troubleshooting](#12-troubleshooting).

---

## 4. Build and flash the bridge

> **Easiest: no build at all.** Open the web flasher in Chrome or Edge, click your board, click
> **Install**, then **Show my passkey**. On Android the phone app can do the same over a USB-OTG
> cable (**Make a new bridge board**). After that, updates come from the phone over Bluetooth.
> See **[docs/firmware-updates.md](firmware-updates.md)**. Build it yourself (below) to change
> `config.h` or the code.

> If you flash with the Arduino IDE or arduino-cli, keep a partition scheme with **two app
> (OTA) slots** (the default for every board in the table; on M5Stack Atom choose
> *Partition Scheme: Default*). A scheme such as *Huge APP* has one slot, and the phone can't
> update it until it is flashed once more with the web flasher.

### Arduino IDE 2.x

1. *File → Preferences → Additional boards manager URLs*: the Espressif URL from the
   [arduino-esp32 docs](https://docs.espressif.com/projects/arduino-esp32/en/latest/installing.html).
2. *Tools → Board → Boards Manager*: install **esp32 by Espressif Systems** (3.x).
3. *Tools → Manage Libraries*: install **NimBLE-Arduino** by h2zero (2.x) and **LovyanGFX**
   by lovyan03 (1.3.x; it draws the screen. Not needed with `#define SCREEN_TYPE SCREEN_NONE` in
   `config.h`).
4. Open `esp32/meshbridge_ble/meshbridge_ble.ino`. The other files (`config.h`, `bridge.cpp`,
   `radios.cpp`, `control.cpp`, …) open as tabs.
5. *(Option 1 only)* edit `config.h`, see section 5.
6. *Tools → Board*: your board from the [table above](#which-esp32-board-for-the-bridge), e.g.
   **M5AtomS3** or **ESP32S3 Dev Module**. Select the port, press **Upload**.
7. *Tools → Serial Monitor*, **115200 baud**, line ending **Newline**.

### arduino-cli

```bash
arduino-cli core update-index
arduino-cli core install esp32:esp32
arduino-cli lib install "NimBLE-Arduino@2.6.0" "LovyanGFX@1.3.2"
# FQBN from the board table, e.g. esp32:esp32:m5stack_atoms3 or esp32:esp32:esp32s3
arduino-cli compile --fqbn esp32:esp32:m5stack_atoms3 esp32/meshbridge_ble
arduino-cli upload  --fqbn esp32:esp32:m5stack_atoms3 -p /dev/ttyACM0 esp32/meshbridge_ble
arduino-cli monitor -p /dev/ttyACM0 -c baudrate=115200
```

After flashing, the console shows something like:

```
meshbridge_ble 0.1.0 starting after power_on (EXPERIMENTAL, AI-assisted; see README)
Using config.h settings
log phone pairing open for 120s
Control passkey for the phone app: 482913 (shown only here)
radio mt off addr=- pin=none name=- pin_wait=0
radio mc off addr=- pin=none name=- pin_wait=0
Bluetooth name MeshBridge-3FA2. Type 'help' for commands.
```

**Write down the control passkey** if you will use the phone app (or set your own, see
`CONTROL_PASSKEY` below). It is printed at every boot and by the `passkey` command, and never
sent over Bluetooth.

---

## 5. Option 1: preconfigured (`config.h`)

Best for a bridge you set up once and leave. Everything is in
[`esp32/meshbridge_ble/config.h`](../esp32/meshbridge_ble/config.h).

```mermaid
sequenceDiagram
    autonumber
    participant You
    participant ESP as ESP32 bridge
    participant MT as Meshtastic radio
    participant MC as MeshCore radio
    You->>You: find both radios' Bluetooth addresses (step 1)
    You->>ESP: edit config.h (addresses, PINs, channel pairs), flash
    ESP->>MT: scan, connect, pair with MT_PIN
    ESP->>MC: scan, connect, pair with MC_PIN
    Note over ESP,MC: bonds stored: later reconnects need no PIN
    ESP-->>You: console: "radio mt ready", "radio mc ready"
```

**Step 1: find the addresses.** Flash the bridge once unchanged (section 4) and type `scan` in
the serial monitor:

```
scan
scan started 10s
found 48:ca:43:12:34:56 mt -58 Meshtastic_3456
found d4:8a:fc:11:22:33 mc -64 MeshCore-Base
scan done
```

(You can also read the addresses from the radios' apps, or with any BLE scanner app.)

**Step 2: edit `config.h`.**

```cpp
#define MT_ADDRESS "48:CA:43:12:34:56"   // Meshtastic radio
#define MC_ADDRESS "D4:8A:FC:11:22:33"   // MeshCore radio (BLE companion firmware)

#define MT_PIN 123456    // Meshtastic "Fixed PIN"
#define MC_PIN 123456    // MeshCore BLE PIN

static const ChannelPair DEFAULT_CHANNEL_PAIRS[] = {
  {0, 0, DIR_BOTH},       // MeshCore Public  <-> Meshtastic primary (LongFast)
  {1, 2, DIR_MC_TO_MT},   // MeshCore slot 1   -> Meshtastic slot 2, one way
};

// Optional hardening for a sealed install:
#define CONTROL_PASSKEY 739104     // your own phone passkey (or -1 = random)
// #define ENABLE_BLE_CONTROL 0    // no phone control at all
// #define ENABLE_SERIAL_CONSOLE 0 // no USB commands at all
```

**Step 3: flash again.** Within about 30 seconds the console should show:

```
radio mt searching addr=48:ca:43:12:34:56 pin=set name=- pin_wait=0
radio mt connecting addr=48:ca:43:12:34:56 pin=set name=Meshtastic_3456 pin_wait=0
radio mt pairing ...
radio mt setup ...
radio mt ready addr=48:ca:43:12:34:56 pin=set name=Meshtastic_3456 pin_wait=0
radio mc ... ready ...
```

Send a test message on a bridged channel from each mesh; the console logs
`log MC ch0 -> MT ch0 (37 bytes)` (sizes only, never message text).

**Which values win?** Values you change at runtime (app or console) are saved in flash and win
over `config.h`, until you flash a build whose `config.h` radio, PIN, channel or passkey values
differ from the last ones; then `config.h` wins again. So "edit `config.h` and re-flash" always
does what you expect, and `factory-reset` returns to `config.h`.

**Keep your values out of public forks:** don't commit real addresses or PINs. A simple way is
to keep a local copy (`cp config.h config.local.h`) outside Git, or edit `config.h` only on your
machine.

---

## 6. Option 2: set up from the phone app

Best when you don't want to edit code, or the bridge is already installed somewhere. Flash the
bridge unchanged (section 4) and note the control passkey. The app has a **guided setup** that
walks you through everything in six steps; the bridge itself does all the radio work, the phone
only tells it what to do and shows you how it is going.

```mermaid
sequenceDiagram
    autonumber
    participant App as 📱 MeshBridge app (guided setup)
    participant ESP as ESP32 bridge
    participant MT as Meshtastic radio
    App->>ESP: connect (within 2 min of power-on, or after holding BOOT 1 s)
    ESP-->>App: phone asks for passkey → you type the bridge's passkey
    Note over App,ESP: phone and bridge are now bonded
    App->>ESP: scan
    ESP-->>App: found 48:ca:43:12:34:56 mt -58 Meshtastic_3456 …
    Note over App: you tap the radio and its pairing type, then "Pair"
    App->>ESP: radio mt 48:ca:43:12:34:56 123456
    App->>ESP: pair mt
    ESP->>MT: connect + pair with that PIN
    ESP-->>App: radio mt searching → connecting → pairing → setup → ready
    alt radio shows a random PIN
        ESP-->>App: pin-needed mt → app pops up "PIN needed"
        App->>ESP: pin mt 482913
    else wrong PIN or other problem
        ESP-->>App: fail mt wrong_pin … → app explains it, offers Try again / Change PIN
    end
    App->>ESP: chan add 0 0 both
    App->>ESP: test
    ESP-->>App: ok test mt=sent mtch=0 mc=sent mcch=0
```

### The guided setup, step by step

Open the app, tap the **Have a Bluetooth bridge board?** card (or the board icon in the top bar), then
**Guided setup → Start**. The card is highlighted until both radios are paired and at least one
channel pair exists; afterwards it stays available as *Open* (e.g. to swap a radio).

| Step | What you see | What you do |
|---|---|---|
| 1. Before you start | checklist: bridge powered, radios' Bluetooth on, radios disconnected from other phones | read it, tap **Start** |
| 2. Connect to the bridge | *Choose* → **MeshBridge-xxxx**; the phone asks for a passkey | type the bridge's control passkey (from its serial console or `CONTROL_PASSKEY`). New phones can pair only in the **pairing window**: 2 minutes after power-on, or after holding **BOOT** for 1 second |
| 3. What do you want to bridge? | **MeshCore ⇄ Meshtastic** or **Meshtastic ⇄ Meshtastic** | keep the first for a MeshCore and a Meshtastic radio. Pick the second for two Meshtastic radios on different presets (e.g. LongFast and LongTurbo); the bridge restarts and the app reconnects. Older firmware has only the first |
| 4. Pair the Meshtastic radio (radio A) | the bridge scans (not the phone) and lists radios with signal bars | tap your radio, pick **Fixed PIN** (type it, default `123456`), **PIN on screen** or **No PIN**, then **Pair with …**. A live checklist shows *Looking for the radio → Connecting → Pairing (PIN check) → Getting ready → Connected* |
| 5. Pair the MeshCore radio (or Meshtastic radio B) | same as step 4 | same; MeshCore needs *Companion – BLE* firmware |
| 6. Channels | your channel pairs | **Add the usual pair: Public ⇄ primary** (MeshCore 0 ⇄ Meshtastic 0, both ways), or add your own. Nothing is bridged until a pair exists. DMs are never bridged |
| 7. Send a test message | **Send test message** | the bridge sends `meshbridge: test message from the bridge` into both meshes on the first pair and shows where it went. Check it arrives in the Meshtastic and MeshCore apps on other devices |

When a radio uses **PIN on screen** (Meshtastic *Random PIN*, or a MeshCore companion with a
display), the app pops up *"… radio PIN needed"* the moment the radio asks: type the PIN shown
on the radio within about 30 seconds. Keep the app open and the radio in view: the prompt can't
appear while you are in another app. Every try shows a new PIN; the prompt closes when the radio
stops waiting and a new one opens on the next try.

If something goes wrong, the app says what happened in plain words and what usually fixes it,
with **Try again**, **Change PIN** and **Choose another radio** buttons (see the
[failure codes](#failure-codes) table). The bridge also keeps retrying by itself, with growing
pauses, so a radio that was just switched off comes back without you doing anything.

| | | |
|---|---|---|
| ![Step 1: before you start](img/setup-1-intro.png) | ![Step 2: connect to the bridge](img/setup-2-bridge.png) | ![Step 3: tap a radio, choose how it pairs](img/setup-3-choose-radio.png) |
| ![The radio asks for the PIN on its screen](img/setup-4-pin-prompt.png) | ![Paired: live progress, all green](img/setup-5-paired.png) | ![Wrong PIN: plain-language help and retry](img/setup-6-wrong-pin.png) |
| ![Step 6: the test message reached both meshes](img/setup-7-test.png) | ![The ESP32 bridge screen afterwards](img/bridge-screen.png) | |

(Screenshots are rendered from the app's code against a simulated bridge, see
`mobile/test/screenshots_test.dart`; they are not photos of real radios. They were made before
the "What do you want to bridge?" step was added, so their step numbers are one lower.)

### Without the guided setup

The **Bridge board** screen does the same things card by card: *Choose* on a radio card scans
and starts pairing straight away; **Pair now** / **Pair again** forgets the bridge's old pairing
with that radio and pairs from scratch (use it after a radio was reset); *Set PIN* changes a
stored PIN; *Forget* drops a radio and its pairing; *Reconnect radios*; *Let another phone
pair* (opens the pairing window; pairing a new phone replaces the previous one). While a radio
is not connected its card shows the same live progress and failure help as the guided setup.
You can disconnect the app at any time; the bridge carries on.

---

## 7. Option 3: set up from the USB serial console

No phone needed. Open a serial monitor at **115200 baud**, line ending **Newline**, and type
commands. A full session:

```
> scan
scan started 10s
found 48:ca:43:12:34:56 mt -58 Meshtastic_3456
found d4:8a:fc:11:22:33 mc -64 MeshCore-Base
scan done
> radio mt 48:ca:43:12:34:56 123456
ok radio
radio mt searching addr=48:ca:43:12:34:56 pin=set name=- pin_wait=0
> radio mc d4:8a:fc:11:22:33
ok radio
radio mc searching addr=d4:8a:fc:11:22:33 pin=none name=- pin_wait=0
...
pin-needed mc
MeshCore radio asks for its pairing PIN: type  pin mc 123456  (the PIN on its screen)
> pin mc 654321
ok pin
log MeshCore: PIN entered
radio mc ready addr=d4:8a:fc:11:22:33 pin=set name=MeshCore-Base pin_wait=0
> chan add 0 0 both
ok chan
chan 0 0 both
chan-end 1
> status
hello meshbridge-ble proto=1 fw=0.1.0
radio mt ready addr=48:ca:43:12:34:56 pin=set name=Meshtastic_3456 pin_wait=0
radio mc ready addr=d4:8a:fc:11:22:33 pin=set name=MeshCore-Base pin_wait=0
chan 0 0 both
chan-end 1
stats tomt=0 tomc=0 dropped=0 heap=201344 up=95 pairing=1 boot=power_on
```

(`>` marks what you type; the bridge does not echo it.) Settings are saved immediately and
survive reboots.

### Screen and button

Boards with a screen (M5Stick, M5StickC models, M5Stack Core, AtomS3, LilyGO T-Display and LoRa32,
Heltec V2 and V3) show what the bridge is doing, and so does [a screen you wire](#a-screen-you-wired-yourself)
to any other ESP32 board. One button does everything:

| Button | On the status screens | In the settings |
|---|---|---|
| **short press** | next screen | next line, or next value |
| **hold 1 second** | let a new phone pair, and show the passkey | choose, or save |

![The bridge's screens](img/bridge-screens-oled.png)

*Drawn by the firmware's own code on a computer; not a photo.*

- **Status → Messages → Channels → Phone app → About → Settings**, then round again. A radio that
  isn't connected shows why: *not found*, *wrong PIN*, *no PIN*... Message text is never shown.
- **Settings** (hold the button there): *Pair a phone*, *Relay settings* (the ones in
  [section 8](#relay-settings), in fixed steps; the app or `set` takes any value), *Screen* (turn
  off after 5 min, 15 min, never, 30 s or 1 min; brightness; upside down), *Reconnect radios*,
  *Send test message* and *Restart bridge*. The last two ask first. Left alone for 30 seconds, it
  goes back to the status and drops an unsaved change.
- The screen **turns off after 5 minutes** (OLED screens wear where they are always lit). A press
  turns it on again. It also comes on when a radio asks for its PIN or a phone starts pairing.
- After a firmware update the screen says **New firmware** until the phone app has reconnected and
  confirmed it. Holding the button keeps it too. Otherwise the bridge goes back to the previous
  firmware after 10 minutes, or as soon as it restarts.
- When a radio shows a **PIN on its screen**, the bridge's screen says so, but the PIN is still
  typed in the app or on the USB console.
- *Tries 3, code 531* on the **Phone app** screen: phones connected three times since the start, and
  the last connection ended with that Bluetooth code. Without that line no phone got as far as
  connecting. Useful when the app can't reach the bridge.
- Radios and channel pairs are chosen in the app or on the console, not with the button.

**Boards without a screen** have the same button for two things: **hold it for 1 second** to let a new
phone pair and, after a firmware update, to **keep the new firmware**. While new firmware waits for
that, the light on ESP32-S3, C3 and C6 DevKits and on the XIAO ESP32S3 blinks; it stays on for 2 seconds
once it is kept. (Other boards, such as the plain ESP32 DevKit and the Atom Lite, give no sign.)

| Board | Keep new firmware at the board |
|---|---|
| with a screen | hold the button while it says **New firmware** |
| ESP32, S3, C3, C6 without a screen | hold the pairing button (BOOT on most boards) for 1 second |
| LilyGO LoRa32 V2.1, M5Stack CoreS3 | no usable button: the phone app or `ota confirm` on the USB console, or a button you add (LoRa32) |
| nRF52840 boards | not needed: they have no trial period, an update stays |

### A screen you wired yourself

Any ESP32, S3, C3 or C6 board can use a screen and a button wired to its pins, with the normal
firmware. In the app: **Bridge board → Screen and button**. Pick a known board or module to start from,
or the display chip and the GPIO numbers. The bridge checks them, saves them and restarts with the
screen on.

<img src="img/screen-setup.png" width="300" alt="The app's Screen and button page: display chip, size and pins">

Or on the USB console:

```
> screen set ssd1306 sda=21 scl=22
> screen set st7789 mosi=19 clk=18 cs=5 dc=16 rst=23 bl=4 w=135 h=240 btn=35
> screen                      (what is set, and state=ok, not_found, no_memory or crashed)
> screen off                  (no screen)
> screen default              (what the board is sold with, SCREEN_WIRED_DEFAULT in config.h)
```

| Display chip | Usual size | Wires |
|---|---|---|
| `ssd1306` (also SSD1309, SSD1315), `sh1106` | 128x64 OLED | `sda scl` (I2C) or `mosi clk dc cs` (SPI) |
| `sh1107` | 128x128 OLED, or `w=64` | same |
| `st7735` | 128x160, or `w=80` | `mosi clk dc cs` |
| `st7789` | 240x320, or `w=135 h=240`, `h=240`, `w=170` | same; modules without CS work |
| `ili9341`, `st7796` | 240x320, 320x480 | same |

| Word | Meaning (what is left out gets the usual value) |
|---|---|
| `rst` | reset pin of the display |
| `bl`, `bllow=1` | backlight pin; lit when the pin is low |
| `pwr`, `pwrhigh=1` | pin that switches the display's power on, by going low (or high) |
| `btn` | a button between this pin and GND. Works like the board's own, except that it can't stand in for [someone at the board](#10-security) |
| `w h` | size in pixels, upright. At least 126 across and 64 down once turned; 128x32 OLEDs are too small |
| `rot` | quarter turns, 0-3 |
| `inv=1` | swap light and dark |
| `ox oy` | where the panel starts in the chip's memory, if the picture is shifted |
| `addr` | I2C address, such as `0x3d`; without it, 0x3C and 0x3D are tried |
| `mhz` | SPI clock; lower it if the picture is garbled over long wires |

Connect the display's VCC to 3.3 V and its GND to GND. The bridge refuses pins that the chip needs
itself (flash memory, USB, serial console), pins that can't drive anything (34-39 on the ESP32), and
the board's own button. On the ESP32, GPIO 12 is allowed but can stop the board from starting. If wrong
pins make the bridge crash while it starts the screen, it leaves the screen out the next time, so you
can correct them. An SPI display can't answer: if it stays dark, `state=ok` only means the bridge is
sending pictures. A factory reset forgets the screen.

Touch, e-paper, parallel displays (T-Display-S3) and nRF52840 boards are not supported. So far
only the original M5Stick's screen has been checked on a real board.

---

## 8. Command reference

The same commands work on the USB console and from the app (the app sends them for you).
Replies are `ok <command>` or `err <command> <reason>`, plus data lines.

| Command | What it does |
|---|---|
| `help` | list commands |
| `status` | `hello` (with `mode=mc-mt` or `mode=mt-mt`, `pt=off\|channels\|all`, and `set=1` on firmware with relay settings), both `radio` lines, every `chan` pair, `chan-end`, the `passthrough` line and one `ptchan` line per pair, the `setting` lines and `setting-end`, `stats` (counters, free memory, uptime, pairing window, `boot=` reason for the last start) |
| `mode` / `mode <mc-mt\|mt-mt>` | show / change what is bridged: MeshCore ⇄ Meshtastic, or two Meshtastic radios. Changing it forgets the radio in the `mc` slot, resets the pairs to `0 0 both` and restarts. In `mt-mt` the `mt` slot is Meshtastic radio A and the `mc` slot radio B; `a` / `b` and the directions `a2b` / `b2a` are accepted too, and `chan add` takes radio B's slot (0-7) first. See [meshtastic-to-meshtastic.md](meshtastic-to-meshtastic.md) |
| `scan [seconds]` | bridge scans for Meshtastic / MeshCore radios (1–30 s, default 10); prints `found <address> <mt\|mc> <rssi> <name>` then `scan done` |
| `radio <mt\|mc> <address> [pin]` | choose a radio (and its 6-digit PIN). Changing the address forgets the old radio's pairing and PIN |
| `radio <mt\|mc> none` | forget the radio |
| `pin <mt\|mc> <123456>` | store a radio's fixed PIN. While the radio is asking (`pin-needed`), it answers that request instead and is **not** stored, because a PIN shown on screen is different every time |
| `pin <mt\|mc> none` | forget a stored PIN |
| `pair <mt\|mc>` | pair with the chosen radio now: forgets the bridge's old pairing with it and starts from scratch (needs `radio` first). Progress comes as `radio` lines, problems as `fail` lines |
| `test` | send `meshbridge: test message from the bridge` into both meshes on the first channel pair; replies `ok test mt=<sent\|not_ready> mtch=<n> mc=<sent\|not_ready> mcch=<n>` |
| `chan add <mc 0-39> <mt 0-7> [both\|mc2mt\|mt2mc]` | bridge a channel pair (default both ways; same pair again changes its direction) |
| `chan del <mc> <mt>` / `chan clear` | remove one / all pairs |
| `passthrough` / `passthrough <off\|channels\|all>` | show / set encrypted passthrough (`mt-mt` mode only; saved). `channels`: pairs whose two slots hold the same channel (name and key) cross as the original encrypted packets; `all`: also direct messages. The first time, both radios get MQTT-through-the-client and channel uplink/downlink turned on and restart once. Replies with `passthrough <setting> state=<off\|waiting\|setting_up\|on\|error> why=<reason> a2b=<n> b2a=<n>`, then `ptchan <B slot> <A slot> encrypted\|text` per pair. See [meshtastic-to-meshtastic.md](meshtastic-to-meshtastic.md#8-encrypted-passthrough-channels-and-direct-messages) |
| `set` | list the relay settings: `setting <name> <value> min=<n> max=<n> rec=<n> off=<0\|1>` per number (`off=1`: 0 is also allowed and means off), `setting <name> <tag> rec=<tag> tag=1` per tag, then `setting-end <count>`. See [Relay settings](#relay-settings) |
| `set <name> <value>` | change one (saved, used at once). `off` = 0 where that is allowed. Refused outside the allowed range (`err set sender_limit must be 1-60 (or 0 = off)`); allowed but risky values are kept and followed by `log warning: …`. The new `setting` line goes to the console and the app |
| `set <name> default` / `set <name> config` / `set defaults` | one setting back to the recommended value / to the `config.h` value; every relay setting and tag back to recommended |
| `reconnect [mt\|mc]` | drop and redo the radio connection(s), keeping pairings |
| `pairing` | open the phone pairing window for 2 minutes |
| `passkey` | show the phone passkey (**USB console only**) |
| `passkey <123456>` | change the phone passkey (used for the next phone pairing) |
| `screen`, `screen set …`, `screen off`, `screen default` | [a screen wired to the board](#a-screen-you-wired-yourself); changes restart the bridge |
| `factory-reset` | back to `config.h` values, forget all radio and phone pairings, reboot |
| `reboot` | restart the bridge |
| `ota status` / `ota key` | firmware update state, and the release key this firmware accepts updates from |
| `ota confirm` / `ota abort` | keep a just-installed update / stop a transfer (console too) |
| `ota allow` | **USB console only**: "I'm at the board", allows an update the bridge can't check a signature for during the next 5 minutes (so does power-on, reset or holding the pair button) |
| `ota begin`, `ota sig`, `ota end`, `ota dfu` | used by the phone app to update the firmware (paired phone only); see [firmware-updates.md](firmware-updates.md#12-protocol-reference) |

**Lines the bridge sends on its own:** `radio …` whenever a radio's state changes,
`pin-needed <mt|mc>`, `fail <mt|mc> <code> <text>` when a connect or pairing attempt fails
(see below), `log <text>` (connection events, `MC chN -> MT chM (n bytes)`; never
message text), `chan …`/`chan-end` after a change.

`radio` line fields: state (`off`, `waiting`, `searching`, `connecting`, `pairing`, `setup`,
`ready`), `addr`, `pin=set|none` (the PIN itself is never shown), `name` (advertised name, made
safe), `pin_wait=1` while waiting for a typed PIN.

### Relay settings

How the bridge relays (flood limit, pauses, message sizes, tags...) can be changed without
re-flashing: in the app (*Bridge board* → **Relay settings**, tap a setting) or on the USB
console with `set`. Changes are saved in flash and used at once. `config.h` only gives the
values a freshly flashed or factory-reset bridge starts with (`SENDER_LIMIT_PER_MIN` and the
others in its "Relay settings" block). A firmware update keeps your values; editing `config.h`
and re-flashing makes `config.h` win again, as for every other setting (section 5).

| `set` name | What | Recommended | Allowed | Warning when |
|---|---|---|---|---|
| `sender_limit` | messages a minute relayed from one sender (applies to encrypted passthrough too) | 6 | 0-60, 0 = no limit | 0, or over 20 |
| `dedupe_min` | the same sender + text is relayed once in this many minutes | 10 | 0-1440, 0 = off | 0 |
| `gap_mt` | seconds between transmissions on a Meshtastic radio (both radios in `mt-mt`) | 2 | 1-60 | under 2, over 30 |
| `gap_mc` | seconds between transmissions on the MeshCore radio | 3 | 1-60 | under 3, over 30 |
| `bytes_mt` | longest relayed text into Meshtastic (longer is cut) | 200 | 40-228 | under 80, over 200 |
| `bytes_mc` | longest relayed text into MeshCore (longer is cut) | 130 | 40-160 | under 80, over 130 |
| `name_bytes` | sender names are cut to this many bytes | 20 | 4-40 | under 8, over 24 |
| `hop_limit` | hop limit of what the bridge sends into Meshtastic | 3 | 1-7 | under 2, over 3 |
| `pt_limit` | encrypted passthrough packets a minute, each direction | 20 | 1-120 | under 5, over 40 |
| `stuck_reboot` | restart when a chosen radio stays unreachable this many minutes | 60 | 0 or 10-1440, 0 = never | 0 |
| `tag_from_mc`, `tag_from_mt` | tags on text into Meshtastic / into MeshCore | `[MC]`, `[MT]` | 2-8 printable characters, no spaces; the two must differ | any change |
| `tag_from_mta`, `tag_from_mtb` | `mt-mt` mode: tags on text from radio A / from radio B | `[MTA]`, `[MTB]` | as above | any change |

Examples:

```
set sender_limit 10      # allow 10 messages a minute per person
set sender_limit off     # no per-sender limit (warned: one person can flood the other mesh)
set gap_mt default       # back to the recommended 2 s
set defaults             # every relay setting and tag back to recommended
```

What the warnings mean, and what the limits protect:

- **Per-sender limit.** Stops one person, a bot or a stuck node from filling the other mesh.
  Only the queue (8 messages a direction) and the send pause remain without it.
- **Send pauses** protect shared airtime; there is no 0, so the bridge can never transmit
  back to back.
- **Message sizes**: MeshCore puts the bridge radio's name in front and cuts the whole at 160
  bytes, so above 130 the end of a message can be lost if the radio's name is long.
- **Tags** are what stops relay loops: every bridge drops text that carries one of its tags or
  one of the four standard ones. Another bridge with *different* custom tags does not recognise
  yours, so two bridges on the same meshes must use the same tags.
- **Encrypted passthrough** always remembers packets for at least 10 minutes, whatever
  `dedupe_min` says, so a packet crosses once where the meshes overlap.

**Not changeable over Bluetooth, on purpose** (only in `config.h`, then re-flash): the phone
passkey's `config.h` value, `PAIRING_WINDOW_SECONDS`, `PAIR_BUTTON_PIN`, `ENABLE_BLE_CONTROL`,
`ENABLE_SERIAL_CONSOLE`, `OTA_CONFIRM_MINUTES`, `OTA_OWNER_MINUTES` and
`LOW_HEAP_REBOOT_BYTES`. Changing them from a phone could switch off a protection or lock you
out of the board (for example turning the Bluetooth control off from the app). The passkey
itself can be changed with `passkey <123456>`.

### Failure codes

`fail <mt|mc> <code> <text>` is sent once per failed attempt, just before the bridge waits and
retries. The app turns the code into a plain-language card; the text is for the serial console.

| Code | Meaning | Usual fix |
|---|---|---|
| `not_found` | the radio didn't show up in a scan | switch it on, Bluetooth on (Meshtastic: Wi-Fi off), disconnect it from phones, move closer |
| `connect_failed`, `timeout` | found, but the connection didn't come up in time | disconnect other phones; restart the radio |
| `wrong_pin`, `pair_failed` | the radio refused pairing | check the PIN, or use *PIN on screen*; if the radio was reset, `pair <mt\|mc>` to pair from scratch |
| `pin_timeout` | a PIN was asked for but not entered within ~30 s | keep the app open and type it when prompted, or set the radio to *Fixed PIN* and store that |
| `wrong_firmware` | the device doesn't speak the expected protocol | MeshCore: flash *Companion – BLE*; check you chose the right radio |
| `not_secure` | a PIN is stored, but the device at the radio's address paired without it | if the radio is set to *No PIN*, pair it again choosing *No PIN* (or `pin mt none`); otherwise something may be pretending to be your radio |
| `link_lost`, `silent` | the connection dropped or the radio stopped answering | usually recovers by itself; check power and distance |
| `rebooted` | the radio restarted | nothing; the bridge reconnects |

Unknown codes from newer firmware are shown with generic advice.

### Bluetooth control service (for app developers)

| | UUID | Properties |
|---|---|---|
| Service | `6f6e7be0-4df4-4e8f-93a3-510a85320351` | advertised |
| Command | `6f6e7be1-4df4-4e8f-93a3-510a85320351` | write; encrypted + authenticated (MITM) only |
| Output | `6f6e7be2-4df4-4e8f-93a3-510a85320351` | notify (one line per notification), read; encrypted + authenticated only |
| OTA data | `6f6e7be3-4df4-4e8f-93a3-510a85320351` | write; encrypted + authenticated only. Firmware bytes during an update ([protocol](firmware-updates.md#12-protocol-reference)) |

Write one command line per write (max 200 bytes). Lines are at most ~199 bytes, so request an
MTU of at least 203 (Android: request 512; iOS negotiates ~185, which cuts the longest lines).
The protocol version is in `hello … proto=1`; it changes only on incompatible changes.

---

## 9. How pairing works (radios and phone)

Bluetooth "passkey entry" pairing: one side has a 6-digit PIN (shown or fixed), the other side
types it in. After the first pairing both sides store a **bond** (keys) and later connections
are encrypted without any PIN.

| Link | Who has the PIN | Who "types" it | Where the PIN comes from |
|---|---|---|---|
| Bridge → Meshtastic radio | radio (fixed or on screen) | the bridge | `MT_PIN`, `radio mt … <pin>`, `pin mt …`, or typed when `pin-needed mt` appears |
| Bridge → MeshCore radio | radio | the bridge | `MC_PIN`, `radio mc … <pin>`, `pin mc …`, or typed when asked |
| Phone → bridge | the bridge (control passkey) | you, on the phone | `CONTROL_PASSKEY` or random, shown on the USB console |

So that each link uses the right method, the bridge announces itself as "keyboard only" while
it pairs with a radio and as "display only" the rest of the time; only one radio pairs at a
time. Bonds are kept in flash (up to 3: two radios + one phone).

```mermaid
stateDiagram-v2
    [*] --> off: no address
    off --> waiting: address set
    waiting --> searching: backoff over
    searching --> connecting: radio found
    searching --> waiting: not found
    connecting --> pairing: connected
    pairing --> setup: encrypted (PIN ok, or bond reused)
    pairing --> waiting: wrong PIN / no PIN in 30 s
    setup --> ready: handshake done
    ready --> waiting: link lost, radio rebooted, silent
    connecting --> waiting: failed
    setup --> waiting: wrong firmware / timeout
```

---

## 10. Security

- **Phone link is authenticated and encrypted.** Both control characteristics require an
  encrypted, MITM-authenticated link (LE Secure Connections, passkey entry). Numeric-comparison
  ("just tap OK") pairing is refused.
- **Passkey never leaves the board over the air.** It is printed on the USB console and,
  while the pairing window is open, shown on the bridge's own screen if it has one. Anyone who can
  press the button can then read it, just as anyone with a USB cable can; set `SCREEN_SHOW_PASSKEY`
  to 0 in `config.h` if strangers can reach the board. If you
  set your own (`CONTROL_PASSKEY` or `passkey 482913`), easy ones (one digit repeated, or runs
  such as `123456` / `654321`) are refused. The random passkey is picked once Bluetooth runs,
  when the ESP32's hardware random generator is truly random.
- **Pairing window.** New phones can pair only for 2 minutes after power-on, a BOOT-button press
  or the `pairing` command. Outside it the bridge uses an unguessable passkey so pairing fails.
  Already-paired phones always reconnect.
- **Failed pairings are limited, across restarts.** Each wrong try at passkey pairing tells the
  phone a few bits of the passkey (that is how Bluetooth passkey entry works), so a fixed
  passkey could be worked out in about 20 tries. The bridge counts failed phone pairings in
  flash. After 3 without a success, a **random passkey is replaced by a new one** (printed on
  the USB console: read it there before you pair again), and a passkey you **fixed** in
  `config.h` stops accepting new phones until you hold the pair button or type `pairing` on the
  USB console (then consider a new passkey). The counter goes back to 0 after a good pairing
  or a `passkey` change.
- **No pairing without the passkey.** A phone that pairs "Just Works" (no passkey) is
  disconnected and its pairing deleted at once, so it cannot fill the bond store and push out
  a radio's pairing.
- **One phone at a time.** A new phone that pairs replaces the previous one's bond. A phone that
  connects but doesn't pair within 90 s is disconnected so it can't block the slot.
- **Radio PINs are write-only.** No command prints them; status says only `pin=set`.
- **A radio with a PIN must pair with it.** If a PIN is stored for a radio, the link must be
  authenticated with it. Something at the radio's address that pairs without a PIN is refused
  (`fail ... not_secure`) and its keys deleted, so a device pretending to be your radio can't
  receive or inject messages. Radios set to "No PIN" work as before when no PIN is stored. The
  bridge also deletes its old keys for a radio only after 3 refused pairings in a row (a reset
  radio), not after one, so an impostor can't easily make it forget the real radio.
- **Input checks.** Every command argument is validated (address format, six-digit PINs, slot
  ranges, line length). The app builds commands from validated values only, so text typed into
  the app can't inject extra commands.
- **Untrusted radio data.** Messages and names are cleaned of control and bidi characters, cut
  to fixed sizes, and parsed with bounds-checked code; message text is never logged or sent to
  the app.
- **Memory.** No allocation in the relay path: fixed-size queues (events, outboxes, dedupe,
  names), one reused Bluetooth client per radio. Free heap is logged every 10 minutes; a steady
  number over days means no leak. The event queue keeps room for connect / disconnect /
  pairing events (bursts of radio data are dropped first), and a phone disconnect that was
  missed anyway is noticed within 5 s, so the phone slot can't stay blocked.
- **Tested parsers.** The radio-frame, text and command parsers are fuzzed in CI with libFuzzer
  and address / undefined-behaviour sanitizers (`esp32/tests/fuzz_parsers.cpp`).
- **Firmware updates.** Only the paired phone can send one, its SHA-256 is checked over every
  byte written, release builds with a signing key accept only updates signed for that board, and
  a new image that fails or isn't confirmed within 10 minutes is rolled back. Details and limits:
  [firmware-updates.md § Security](firmware-updates.md#10-security).
- **Physical access wins.** Anyone with a USB cable can use the console (set
  `ENABLE_SERIAL_CONSOLE 0` for sealed installs) or re-flash the board, and settings and bonds
  sit in flash unencrypted (ESP32 flash encryption is possible but not set up here).
- **What a nearby attacker can still do:** see that a MeshBridge exists (it advertises), and try
  to pair during an open window (needs the passkey; each wrong try reveals a few bits, which is
  why tries are limited as above). An attacker present *while you pair* and able to relay the
  pairing in real time (a man in the middle) is not stopped by a static passkey; keep the window
  short and pair in a quiet place. A passkey fixed in `config.h` that someone has tried to
  guess should be changed.

---

## 11. How it recovers

The bridge is meant to run unattended. Nothing below needs the phone or a button press.

```mermaid
flowchart TD
    P[ESP32 loses power, or restarts] --> B[Boots, loads radios, PINs, channel pairs<br/>and Bluetooth pairings from flash]
    B --> W
    R[Radio loses power, reboots,<br/>goes out of range or drops the link] --> D[Link loss noticed within ~4 s<br/>or by a heartbeat / 3-minute silence check]
    D --> W[Radio: waiting]
    W -->|after 2, 4, 8 … 60 s| S[Search → connect → pair or reuse pairing → set up]
    S -->|works| OK[Connected, bridging again;<br/>delay reset to 2 s]
    S -->|fails| W
    S -->|radio refused pairing 3 times<br/>in a row; we held an old pairing| F[Delete old keys,<br/>pair from scratch with stored PIN] --> W
    W -->|a radio unreachable for 60 min<br/>and no phone connected| X[Last resort: clean reboot ↺]
    X --> B
```

**When the ESP32 loses power or restarts**, it boots straight back into bridging. Radios, PINs,
channel pairs, the phone passkey and all Bluetooth pairings (radios and phone) are kept in flash
and saved the moment you change them, so nothing has to be entered again. It starts looking for
both radios immediately. Why it last started is shown in the app (*Last start: …* under the
counters), at the top of the serial console, and as `boot=` in the `stats` line:

| `boot=` | Meaning |
|---|---|
| `power_on` | switched on, or power came back after a cut |
| `power_dip` | the supply voltage dipped too low (brownout): check the USB cable / power supply |
| `watchdog` | the main loop stalled for 30 s and the hardware watchdog restarted it |
| `crash` | a firmware error; it restarted itself (keep the serial log if you want to debug it) |
| `restart` | the `reboot` or `factory-reset` command |
| `recovery` | last-resort self-restart: a radio had been unreachable for `STUCK_REBOOT_MINUTES` |
| `low_memory` | last-resort self-restart: free memory stayed under `LOW_HEAP_REBOOT_BYTES` for a minute |
| `reset_button`, `software_reset` | nRF52840 boards only: see [nrf52840.md](nrf52840.md#a6-what-is-different-from-the-esp32-s3-build). nRF52840 boards never report `power_dip`. |

**When a radio loses power, reboots, goes out of range or drops the link**:

- The link counts as lost after 4 seconds without contact (Bluetooth supervision timeout). A
  link that stays up but stops answering is caught too: Meshtastic by a heartbeat every
  60 seconds, MeshCore after 3 minutes of silence. A Meshtastic reboot is also recognised
  from the radio's own messages.
- That radio goes to *waiting* and the bridge tries again after 2, 4, 8 … up to 60 seconds
  (plus a little randomness), resetting the delay after every good connection. It keeps
  trying forever, so a radio that is switched off for a day reconnects within about a minute
  of being switched back on. The other radio is not affected.
- It reuses the existing Bluetooth pairing, so no PIN is needed again. If the radio refuses
  because it was reset and forgot the pairing, the bridge deletes its old keys and pairs from
  scratch with the stored PIN (or asks for it in the app and console if none is stored).
- Messages for a radio that is reconnecting wait in a small queue (8 per direction) and go
  out once it is back. Messages that piled up in a radio while the bridge was away are **not**
  replayed (stale).

**Last-resort self-restarts** (settings in `config.h`, both can be turned off with `0`):

- `STUCK_REBOOT_MINUTES` (default 60; also `set stuck_reboot <minutes>` or the app's Relay
  settings card, 10-1440 or 0 = never): if a chosen radio has not been connected for this long,
  the bridge restarts itself, in case its own Bluetooth stack is stuck. The timer starts again
  after the restart, so a radio that is simply off costs one restart of a few seconds per hour.
  Values under 10 minutes are refused so the bridge can't restart over and over.
- `LOW_HEAP_REBOOT_BYTES` (default 20000): restart if free memory stays below this for a minute.
- Neither happens while a phone is connected, so it never interrupts a setup.
- The hardware watchdog (`WDT_SECONDS`, 30 s) restarts the bridge if its main loop ever stalls.

Not tested on real radios yet: the timings above are what the firmware is written to do.

---

## 12. Troubleshooting

| Symptom | Fix |
|---|---|
| `fail mt not_found …` repeating (app: *The bridge can't see the … radio*) | Radio off, Bluetooth disabled, Meshtastic Wi-Fi on (turns Bluetooth off), or your phone is still connected to the radio. Disconnect other apps; `scan` should list it. |
| `fail mt wrong_pin …` (app: *The … radio refused to pair*) | Wrong PIN stored: in the app tap **Change PIN**, or on the console `pin mt 123456` with the right one. For Random PIN, clear it (`pin mt none`) and type the PIN on the screen when `pin-needed` appears. |
| Pairing worked before, now always fails | The radio was reset and forgot the bond. Tap **Pair again** in the app (or type `pair mt`): this deletes the bridge's old keys and pairs from scratch. On the radio side, forget the bridge in its Bluetooth settings if it has that option. |
| `fail mc wrong_firmware …` | MeshCore radio has USB-serial or repeater firmware: flash **Companion – BLE**. Or the address belongs to another device. |
| Phone never asks for a passkey / pairing fails | Pairing window closed: hold BOOT 1 s (or type `pairing` on the console) and retry within 2 minutes. On the phone, forget **MeshBridge-xxxx** in system Bluetooth settings first if it paired before a `factory-reset`. |
| App: *no answer over Bluetooth … (Android error 147)* | The phone could not open a connection: the bridge is off, out of range, or still starting after a reboot. The app keeps trying, at most about 15 s apart. If it goes on for more than a minute with the bridge powered and nearby, look at the USB console. |
| Phone pairs but the app says "Not paired" | Typed passkey wrong 3 times: reopen the window. |
| Test message: *Not sent … radio not connected* | That radio isn't connected yet; go back a step in the guided setup and pair it. |
| App: "different versions" warning | Update the firmware and the app from the same commit. |
| `free heap` falling steadily over days | A leak: note the console log and reboot the board (it also restarts itself on low memory). Fixes are welcome in your fork. |
| Second phone can't pair | One phone at a time: pairing the new phone (during the window) replaces the old one. |

---

## 13. For developers and forks

```
esp32/meshbridge_ble/
├── meshbridge_ble.ino   names the sketch (setup()/loop() live in bridge.cpp)
├── config.h             compile-time settings
├── bridge.h             shared declarations, event queue, output
├── bridge.cpp           settings, relay rules, setup()/loop()
├── platform.h / .cpp    the only chip-specific code: ESP32 and nRF52840 branches (storage,
│                        watchdog, restart reason, random numbers, button, chip id)
├── chacha_rng.h         pure C++: random number generator for nRF52840 (host-tested)
├── radios.cpp           RadioLink state machine; MeshtasticLink, MeshCoreLink; shared scanner
├── control.cpp          BLE control service, pairing window, serial console, commands
├── screen.cpp           the button, and the screen on boards that have one (LovyanGFX)
├── screen_logic.h       pure C++: screens, menus, what a press does (host-tested)
├── screen_config.h      pure C++: which wired screen, on which pins, and which pins are allowed (host-tested)
├── screen_draw.h        draws a page at any screen size
├── bridge_logic.h       pure C++: text hygiene, dedupe, outbox, channel pairs, message codecs
├── settings.h           pure C++: Settings struct, defaults, validation, command input checks
└── protobuf_lite.h      copy of esp32/meshbridge_esp32/protobuf_lite.h (CI checks they match)
esp32/tests/test_ble_bridge_logic.cpp   host tests for bridge_logic.h, settings.h, chacha_rng.h
esp32/tests/test_screen_logic.cpp       host tests for screen_logic.h
esp32/tests/test_screen_config.cpp      host tests for screen_config.h
tools/screen-preview/                   draws every screen on a computer (the picture above)
esp32/tests/test_ble_links.cpp          host test of radios.cpp and control.cpp on a fake Bluetooth stack
tools/build-nrf52840.sh                 builds the nRF52840 UF2 files (see nrf52840.md)
```

**Threads:** NimBLE calls our callbacks on its own task. Callbacks only copy data into a
fixed-size FreeRTOS queue (`postEvent`); `loop()` handles all events, so bridge state is
single-threaded. Exceptions, kept tiny and documented: radio PIN lookup during pairing, the
pairing-window check, and phone-bond cleanup.

**Build and test locally:**

```bash
# host tests with sanitizers (any Linux/macOS with g++ or clang++)
g++ -std=c++17 -Wall -Wextra -Werror -fsanitize=address,undefined -I esp32/meshbridge_ble \
    esp32/tests/test_ble_bridge_logic.cpp -o /tmp/bletest && /tmp/bletest

# firmware
arduino-cli lib install "NimBLE-Arduino@2.6.0" "LovyanGFX@1.3.2"
for b in esp32s3 m5stack_atoms3 esp32 esp32c3 heltec_wifi_lora_32_V3; do
  arduino-cli compile --warnings all --fqbn esp32:esp32:$b esp32/meshbridge_ble
done
tools/build-nrf52840.sh   # nRF52840 UF2 files

# app side of the control protocol
(cd mobile && flutter test test/remote_test.dart)
```

**Changing the control protocol:** update `control.cpp` (firmware),
`mobile/lib/src/core/remote_proto.dart` (app parser and command builders), the tests on both
sides, and section 8 of this file. Bump `CONTROL_PROTOCOL` and `remoteProtocolVersion` together
for incompatible changes.

**Library versions:** built and tested in CI with arduino-esp32 3.3.x and NimBLE-Arduino 2.6.0.
NimBLE-Arduino 2.x changed many callback signatures from 1.x; 1.x will not compile.

**Another screen:** for a board sold with a supported display, add its `SCREEN_WIRED_DEFAULT` to
`config.h`. For a display chip that is not in the list, follow the note at the top of
`screen_config.h`.

**Ideas:** split long messages into parts like the Pi version; more than one phone bond (needs
`CONFIG_BT_NIMBLE_MAX_BONDS` raised via build flags).
