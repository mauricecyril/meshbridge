# MeshBridge mobile (Android and iOS)

A phone app that bridges a **Meshtastic** mesh and a **MeshCore** mesh. Pair
two LoRa radios with your phone over Bluetooth LE, one running Meshtastic and
one running MeshCore companion firmware, press **Start**, and channel messages
are relayed both ways while the app runs.

It can also bridge **two Meshtastic meshes** that can't hear each other, for
example one on the LongFast preset and one on LongTurbo: pick
**Meshtastic ⇄ Meshtastic** under *What to bridge* and choose two Meshtastic
radios, A and B. The same choice is step 3 of the bridge board's guided setup.
Any preset can be bridged to any other; *Channel pairs* sets which channels
cross. The *Encrypted passthrough* card (Off / Channels / Channels + DMs) lets
a channel that has the same name and key on both radios cross as the original
encrypted messages, and direct messages too; the same card controls a bridge
board.
See [docs/meshtastic-to-meshtastic.md](../docs/meshtastic-to-meshtastic.md).

> **AI-assisted project.** This app was written with the help of an AI
> assistant and may contain mistakes. It has unit tests and has been reviewed,
> but it has **not yet been tested with real radios**. Use at your own risk.
> It is an unsupported proof of concept: no issues or support requests,
> but forks are welcome.

## At a glance

```mermaid
flowchart LR
    subgraph MT["Meshtastic mesh"]
        mtnodes(("other Meshtastic<br/>nodes"))
    end
    subgraph MC["MeshCore mesh"]
        mcnodes(("other MeshCore<br/>nodes"))
    end
    mtradio["Radio A<br/>Meshtastic firmware"]
    mcradio["Radio B<br/>MeshCore BLE companion"]
    phone["Phone<br/>MeshBridge app"]
    mtnodes <-. LoRa .-> mtradio
    mtradio <-- Bluetooth LE --> phone
    phone <-- Bluetooth LE --> mcradio
    mcradio <-. LoRa .-> mcnodes
```

The phone talks to both radios over Bluetooth at the same time. A message heard
on a **paired channel** on one radio is sent out on the matching channel of the
other radio, with a tag showing where it came from:

```mermaid
sequenceDiagram
    participant A as Alice (MeshCore)
    participant B as Radio B (MeshCore)
    participant P as Phone app
    participant R as Radio A (Meshtastic)
    participant C as Carol (Meshtastic)
    A->>B: "hello" on MeshCore channel 0
    B->>P: channel message "Alice: hello"
    Note over P: paired channel? not a DM?<br/>not a repeat? not already tagged?
    P->>R: "[MC] Alice: hello" on Meshtastic channel 0
    R->>C: "[MC] Alice: hello"
```

### What is bridged, and what never is

* **Only the channel pairs you set up are bridged.** A channel that is not in
  your list of channel pairs is ignored completely, in both directions.
* **Direct messages (DMs) are never bridged**, on either radio. A private
  message sent to the bridge's Meshtastic node or to its MeshCore radio stays
  on that radio. It is not relayed and not even shown in the activity list.
* Text that already carries a bridge tag (`[MC]` / `[MT]`, or `[MTA]` /
  `[MTB]` between two Meshtastic meshes) is never relayed again, so two
  bridges, or an echo, cannot create a loop. With two Meshtastic radios,
  packets from either of the bridge's own radios are ignored on both sides.

### Quick start

1. Flash radio A with **Meshtastic** and radio B with **MeshCore Companion
   Radio (BLE)** firmware ([details](#what-you-need)).
2. Install the app on your phone ([Android](#android) or [iOS](#building-for-ios)).
3. Open it. On the main screen, tap **Choose** on the *Meshtastic radio* card
   and pick radio A, then on the *MeshCore radio (BLE companion)* card and pick
   radio B.
4. On the **Channel pairs** card, check the pairs (one is there by default:
   MeshCore 0 ⇄ Meshtastic 0). Add more with **+** ([example](#example-channel-pairs)).
5. Tap **Start bridge** and enter each radio's Bluetooth PIN when asked.
6. Watch the **Activity** card. On Android a notification shows the bridge is
   running; its **Stop** button ends it.

## Remote control for the ESP32 Bluetooth bridge

The app has a second job: the **Bridge board** screen (board icon in the top bar, or the card at
the top of the main screen) is a remote control for an ESP32 board (no LoRa needed, e.g. M5Stack AtomS3 Lite) or an nRF52840 board running
[`esp32/meshbridge_ble`](../esp32/meshbridge_ble/) (setup F). There the **ESP32** holds the
Bluetooth connections to both radios and does the bridging around the clock; the phone only
sets it up and shows its status, so you can walk away with it.

```
 Meshtastic radio ◄── BLE ──► ESP32 bridge ◄── BLE ──► MeshCore radio
                                    ▲
                                    │ BLE, paired with the bridge's passkey
                              📱 this app: Bridge board screen
```

1. Flash the bridge and note the **control passkey** it prints on its USB serial console.
2. In the app open **Bridge board → Guided setup → Start**. Six short steps:
   connect to the bridge (your phone asks for the passkey once), **pair the Meshtastic radio**,
   **pair the MeshCore radio**, choose channel pairs, send a test message, done.
3. To pair a radio, the bridge scans and lists the radios near it. Tap yours, choose how it
   pairs (**Fixed PIN**, default `123456`; **PIN on screen**; or **No PIN**) and tap
   **Pair**. A live checklist shows the bridge looking for, connecting to and pairing with the
   radio. If the radio shows a PIN on its screen, the app pops up a box to type it.
4. If pairing fails, the app says why in plain words (wrong PIN, radio not found, wrong
   firmware, …) with **Try again**, **Change PIN** and **Choose another radio**.

<img src="../docs/img/setup-3-choose-radio.png" width="200" alt="Tap a radio and choose how it pairs">
<img src="../docs/img/setup-6-wrong-pin.png" width="200" alt="A refused pairing, explained, with Try again">
<img src="../docs/img/setup-7-test.png" width="200" alt="The test message reached both meshes">

Everything is also on the **Bridge board** screen card by card (*Choose*, *Pair now* / *Pair
again*, *Set PIN*, *Forget*, channel pairs, counters) for later changes.

PINs are sent to the bridge and never stored on the phone. The standalone phone bridge
(below) and the remote control are independent; don't connect the same radios to both.
Walk-through with diagrams, every command and troubleshooting:
[docs/esp32-ble.md](../docs/esp32-ble.md).

Code: `lib/src/core/remote_proto.dart` (text protocol, command builders with input checks),
`lib/src/ble/remote_bridge_link.dart` (pairing, line I/O, reconnect),
`lib/src/service/remote_controller.dart` (state), `lib/src/ui/remote_bridge_page.dart`
(screen), `lib/src/ui/remote_setup_wizard.dart` (guided setup), `lib/src/ui/remote_widgets.dart`
(pairing progress, failure help, PIN box). Tests: `test/remote_test.dart` against a simulated
bridge, including a walk through the whole guided setup. The screenshots in `docs/img/` are
rendered by `test/screenshots_test.dart`
(`MESHBRIDGE_SCREENSHOTS=1 flutter test test/screenshots_test.dart --update-goldens`).

### Install and update the bridge firmware

* **Update over Bluetooth (Android and iPhone).** **Bridge board → Firmware → Update**. The app
  downloads the newest build for exactly this board from the project's
  `firmware-test-build` GitHub release (or takes a `.bin` / `.zip` you pick), checks its
  SHA-256 and signature, sends it, waits for the bridge to restart and confirms the new version.
  ESP32 bridges roll back by themselves if the new firmware fails; nRF52840 bridges hand over to
  their bootloader's Bluetooth update mode.
* **First install on a new ESP32 board (Android only).** Home screen → **Make a new bridge
  board**: pick the board from the pictures, plug it in with a USB-OTG adapter, press
  **Install**. The app writes the firmware with the ESP32's own serial bootloader protocol and
  shows the pairing passkey afterwards. iPhones and iPads can't: iOS gives apps no USB serial
  access, so use the web flasher on a computer once.
* **Firmware settings** (from the update screen): the repository and release tag to update from,
  and an optional read-only GitHub token for a private repository (kept in the phone's secure
  storage).

Guide with diagrams, the protocol and the security model:
[docs/firmware-updates.md](../docs/firmware-updates.md).

Code: `lib/src/firmware/` (`firmware_catalog.dart` catalog and signature check,
`firmware_source.dart` GitHub download, `esp_ota.dart` Bluetooth transfer, `nrf_dfu.dart`
nRF52840 DFU, `esp_loader.dart` + `usb_serial_link.dart` USB installer),
`lib/src/service/firmware_update_controller.dart` (the update steps),
`lib/src/ui/firmware_update_page.dart`, `usb_flash_page.dart`, `firmware_settings_page.dart`.
Tests: `test/firmware_catalog_test.dart`, `esp_ota_test.dart` (transfer with dropped packets
against a fake bridge), `esp_loader_test.dart` (fake ROM bootloader), `firmware_source_test.dart`.

## How this differs from the other MeshBridge variants

The rest of this repository bridges with a Raspberry Pi (or any Linux box) or
an ESP32 wired to the radios. The phone app follows the same relay rules but
works differently underneath:

| | Pi / Linux bridge | ESP32 bridge | **Phone app** |
|---|---|---|---|
| Link to radios | USB serial | UART wires | **Bluetooth LE** (no cables) |
| Radio firmware | Meshtastic + MeshCore *USB* companion | Meshtastic + MeshCore | Meshtastic + MeshCore ***BLE*** companion |
| Runs | 24/7 as a systemd service | 24/7 | While the phone is on and the app is running |
| Keeps going in background | n/a | n/a | Android: foreground service. iOS: Bluetooth background mode, with limits (below) |
| Best for | Permanent installs | Low power, permanent | Portable / temporary bridging, events, testing |

The relay behaviour matches the Linux bridge (`bridge/meshbridge.py`): same
`[MC]` / `[MT]` tags, same `Sender: message` format, duplicate filter, per-sender
rate limit, message splitting and text sanitising. Messages relayed by one
variant are therefore recognised (and not looped back) by another.

### Android approach

* The bridge runs in Dart inside a Flutter engine that is created and cached by
  the `Application` (`MeshBridgeApp.kt`), not by the screen. Closing or swiping
  away the app's screen does not stop the bridge.
* A small **foreground service** (`BridgeService.kt`, type `connectedDevice`)
  shows a persistent notification ("MeshBridge is relaying") with a **Stop**
  button. This is what keeps Android from killing the app in the background.
* If Android does kill the process anyway, the service is restarted and the
  app resumes bridging because it remembers it was running.
* Some phone makers (Samsung, Xiaomi, Huawei, OnePlus…) are aggressive about
  background apps. If bridging stops with the screen off, open
  **Settings → Battery optimisation** in the app and exempt MeshBridge.

### iOS approach and limits

* iOS has no foreground services. The app declares the `bluetooth-central`
  background mode, so iOS keeps the two Bluetooth connections alive and wakes
  the app when a radio sends data, even with the screen locked.
* **iOS stops the bridge if you force-quit the app** (swipe it away in the app
  switcher), and after a phone restart until you open the app again. iOS may
  also end background apps under memory pressure.
* Building for iOS needs a Mac with Xcode and an Apple developer account (a
  free account works for your own phone, but the app must be re-signed every 7
  days). See [Building for iOS](#building-for-ios).

## What you need

* An Android phone (Android 8.0 or newer) or an iPhone (iOS 15 or newer).
* Two LoRa radios with Bluetooth, for example two **Heltec WiFi LoRa 32 V3**:
  * Radio A: **Meshtastic** firmware with Bluetooth enabled.
  * Radio B: **MeshCore "Companion Radio (BLE)"** firmware. The *USB* companion
    firmware used by the Pi bridge has no Bluetooth; flash the BLE build from
    the MeshCore web flasher (https://flasher.meshcore.co.uk).
* Both radios set for your region. In the US and Canada use 915 MHz settings: Meshtastic
  region **US**, and MeshCore's USA/Canada radio preset (match whatever your
  local MeshCore mesh uses).

Each radio accepts **one** Bluetooth client at a time. While the bridge is
connected, the radios cannot also be connected to the regular Meshtastic or
MeshCore apps; disconnect those apps first.

## Install

### Android

There is no store release. Either download a test build or build the APK yourself (below),
then install it with `adb install meshbridge-mobile.apk`, or copy it to the phone and open it
(allow "install unknown apps" for your file manager when asked).

**Test builds:** every CI run builds the app. The build of the latest `main` is attached to the
**Android test build** pre-release (GitHub → *Releases* → `android-test-build` →
`meshbridge-mobile.apk`), which you can open straight from the phone's browser. Builds of
other branches and pull requests are under **Actions → CI → that run → Artifacts**
(`meshbridge-mobile-apk`, a zip, kept 30 days; you must be signed in). It is signed with a debug key, so uninstall it before installing a build signed
with another key. Forks get the same builds in their own Actions tab.

### Building for Android

Requirements: Flutter 3.50 or newer, JDK 17+, and the Android SDK.

```sh
cd mobile
flutter pub get
flutter test                 # unit tests, no phone needed
flutter build apk --release  # -> build/app/outputs/flutter-apk/app-release.apk
```

The release build is signed with Flutter's debug key so it installs for
personal use without extra setup. Before sharing the APK with others, create
your own signing key (never commit it) and configure it in
`android/app/build.gradle.kts`; see
https://docs.flutter.dev/deployment/android#signing-the-app. Also change
`applicationId` to your own reverse-domain name.

### Building for iOS

On a Mac with Xcode and CocoaPods / Swift Package Manager:

```sh
cd mobile
flutter create --platforms ios .   # only adds missing generated files
open ios/Runner.xcworkspace        # set your Team and a unique bundle ID under Signing
flutter run --release              # with the iPhone connected
```

## Using the app

1. Turn on both radios. Make sure neither is connected to another app.
   Under **What to bridge**, keep *MeshCore ⇄ Meshtastic*, or pick
   *Meshtastic ⇄ Meshtastic* for two Meshtastic radios on different presets
   or frequency slots (set each radio's preset in the Meshtastic app first).
2. Tap **Choose** next to *Meshtastic radio* and pick your Meshtastic node,
   then do the same for *MeshCore radio* (or *Meshtastic radio B*).
3. Under **Channel pairs**, set which channels to bridge. The default bridges
   MeshCore channel slot 0 (*Public*) with Meshtastic slot 0 (the primary
   channel, e.g. *LongFast*) in both directions. Add more pairs with **+**.
   Directions can be both ways or one way.
4. Tap **Start bridge**. The first time, the phone asks for Bluetooth (and on
   Android, notification) permission, and each radio asks for its Bluetooth
   **pairing PIN** (Meshtastic shows it on the radio's screen or uses the PIN
   set in its Bluetooth settings; MeshCore's default is `123456` unless you
   changed it).
5. Watch the **Activity** list: each relayed or skipped message is shown with
   the reason.

### Example channel pairs

Each channel pair links one **MeshCore channel slot** to one **Meshtastic
channel slot**, with a direction. Slot numbers are the positions of the
channels in each radio's own channel list (slot 0 is the primary channel:
*Public* on MeshCore, usually *LongFast* on Meshtastic). The channels must
already exist on the radios; the app does not create channels or read their
keys.

Say your radios have these channels:

| Slot | MeshCore radio | Meshtastic radio |
|---|---|---|
| 0 | Public | LongFast |
| 1 | Hiking | Admin (private) |
| 2 | | Hiking |

A setup that bridges the public channels both ways, and copies the MeshCore
hiking channel into the Meshtastic hiking channel one way, is two pairs:

| Channel pair (as shown in the app) | Effect |
|---|---|
| `MeshCore 0  ⇄  Meshtastic 0` (both ways) | Public and LongFast talk to each other. |
| `MeshCore 1  →  Meshtastic 2` (MeshCore → Meshtastic) | Hiking messages from MeshCore appear on Meshtastic *Hiking*. Replies on Meshtastic *Hiking* are **not** sent back. |

Meshtastic slot 1 (*Admin*) is in no pair, so nothing on it is ever bridged.

To add the second pair: tap **+** on the *Channel pairs* card, set
*MeshCore channel slot* to `1`, *Meshtastic channel slot* to `2`, *Direction*
to **MeshCore → Meshtastic**, and tap **Add**. Remove a pair with its bin icon.
Pairs can only be changed while the bridge is stopped.

```mermaid
flowchart LR
    mc0["MeshCore 0<br/>Public"] <--> mt0["Meshtastic 0<br/>LongFast"]
    mc1["MeshCore 1<br/>Hiking"] --> mt2["Meshtastic 2<br/>Hiking"]
    mt1["Meshtastic 1<br/>Admin"] -.-x none(("not bridged"))
```

### What relayed messages look like

Relayed messages look like this:

* Into Meshtastic: `[MC] Alice: hello from MeshCore`
* Into MeshCore: `[MT] ABCD: hello from Meshtastic` (MeshCore then shows it as
  sent by your MeshCore radio's name)

Long messages are split into numbered parts, `(1/3)`, `(2/3)`… (at most 9).

### Settings

Open **Settings** (gear icon). Every number shows its recommended value and allowed range;
a value outside the range is refused (Save tells you which one), and an allowed value that can
cause trouble shows an orange warning. The reset icon puts every field back to recommended.
Changes apply as soon as you save, also while bridging.

| Setting | Recommended | Allowed | Warning when | Meaning |
|---|---|---|---|---|
| Per-sender limit | 6 a minute | 0-60 (0 = off) | off, or over 20 | Most messages relayed from one person in a minute (encrypted passthrough too). Stops one person or a stuck node from flooding the other mesh. |
| Ignore repeats for | 10 min | 0-1440 min (0 = off) | off | The same sender sending the same text is relayed once in this window. |
| Passthrough limit (Meshtastic ⇄ Meshtastic) | 20 a minute | 1-120 | under 5, over 40 | Encrypted passthrough packets a minute each way. |
| Tags on messages from MeshCore / Meshtastic (A / B) | `[MC]` / `[MT]` (`[MTA]` / `[MTB]`) | 2-8 characters, no spaces, the two different | any change | Added in front of relayed text, and used to recognise text that was already relayed so it is never relayed back (loop prevention). Other bridges on the same meshes must use the same tags. |
| Pause between Meshtastic / MeshCore sends | 2 s / 3 s | 1-60 s | under 2 s / 3 s, over 30 s | Protects shared airtime. |
| Longest message into Meshtastic | 200 bytes | 40-228 | under 80, over 200 | Longer text is split into numbered parts (at most 9). |
| Longest message into MeshCore | 130 bytes | 40-160 | under 80, over 130 | Lowered automatically if your MeshCore radio has a long name (MeshCore counts the name it adds against its 160-byte limit). |
| Longest sender name | 20 | 4-40 | under 8, over 24 | Names are cut to this. |
| Use Meshtastic long names | off | | | Long node name instead of the 4-character short name. |
| Do not relay messages starting with | (none) | | | E.g. `! /` to keep bot commands local. |
| Relay messages stored while disconnected | off | | | Radios store messages heard while no phone is connected. Off: these are skipped so old messages are not suddenly re-broadcast. |

Fixed: at most 50 messages waiting per radio, and anything waiting longer than 5 minutes is
dropped; Meshtastic messages use the radio's own hop limit.

The **Bridge board** screen has a **Relay settings** card for the board's own settings (the
same ones, plus the board's hop limit and self-restart time): tap one to change it. The board
checks the value again and keeps it in flash. See
[docs/esp32-ble.md](../docs/esp32-ble.md#relay-settings).

Its **Screen and button** card sets up a screen and a button that you wired to an ESP32 board:
[docs/esp32-ble.md](../docs/esp32-ble.md#a-screen-you-wired-yourself).

### Android and iOS in the background

| | Android | iOS |
|---|---|---|
| Screen off / phone locked | Keeps bridging (foreground service with a notification). | Keeps bridging (Bluetooth background mode). |
| App swiped away | Keeps bridging. Use **Stop** in the notification or the app to end it. | **Stops.** iOS ends force-quit apps. Open the app again. |
| Phone restarted | Resumes when you next open the app. | Resumes when you next open the app. |
| Aggressive battery savers | Exempt MeshBridge (app **Settings → Battery optimisation**). | Not applicable. |

## How it works

```
 Meshtastic mesh                                            MeshCore mesh
      )))                                                        (((
 [Meshtastic radio] <--BLE--> [ phone: MeshBridge ] <--BLE--> [MeshCore radio]
   protobuf API                bridge rules + queues            companion protocol
```

* **Meshtastic** (`lib/src/ble/meshtastic_link.dart`): the official phone API.
  The app writes `ToRadio` messages and reads `FromRadio` messages, waking up
  on `FromNum` notifications. Only the handful of protobuf fields the bridge
  needs are encoded and decoded by hand (`lib/src/core/meshtastic_proto.dart`);
  the tests check them against the official Meshtastic protobufs.
* **MeshCore** (`lib/src/ble/meshcore_link.dart`): the companion protocol over
  the Nordic UART service. Commands are sent one at a time; incoming channel
  messages are fetched with `SYNC_NEXT_MESSAGE` whenever the radio signals
  `MSG_WAITING` (and every 60 s as a safety net).
* **Bridge rules** (`lib/src/core/bridge_core.dart`): pure Dart, no Bluetooth,
  fully unit tested.
* **Reconnects** (`lib/src/ble/radio_link.dart`): if a radio goes out of range,
  reboots or stops answering, the link is torn down and retried with
  exponential backoff (2 s up to 60 s). Each connection attempt has its own
  generation number so late events from an old connection are ignored.

## Security and privacy

* **Internet only for firmware downloads.** The app uses the network for one
  thing: downloading bridge firmware from GitHub when you tap *Newest from
  GitHub* or *Make a new bridge board*. Those are HTTPS requests to GitHub
  hosts only (anything else is refused, see `lib/src/firmware/firmware_source.dart`).
  Bridging never uses the network, and the app sends nothing about you or your
  messages anywhere. It contains no analytics, ads or crash reporting.
* **Minimal permissions.** Android: Bluetooth scan (declared as *not* used for
  location) and connect, foreground service (connected device),
  notifications, internet (firmware downloads, above) and optional USB host
  (installing on a new board). Location is only declared for Android 11 and older, where the
  system requires it for Bluetooth scanning. iOS: Bluetooth only.
* **Nothing sensitive is stored.** The app stores the two radios' Bluetooth
  identifiers and names and your settings. It never reads or stores channel
  keys/PSKs, and message text is kept only in a 300-line in-memory activity
  list. Android backups are disabled.
* **Untrusted input.** Everything received over the air is treated as hostile:
  parsers are bounds-checked and fuzz-tested, control and bidirectional
  override characters are stripped, names are length-limited, and all caches
  and queues have fixed upper bounds.
* **Private messages stay private.** Only channel broadcasts are relayed. Direct
  messages to either radio are never relayed (or logged).
* **Pairing.** Use the radios' Bluetooth PIN pairing. Change MeshCore's default
  PIN (`123456`) and use a random or custom PIN on Meshtastic.
* Remember that a bridge makes messages from one mesh visible on another. Only
  bridge channels whose users expect it, and never bridge a private channel
  into a public one.

## Testing

```sh
cd mobile
flutter analyze
flutter test
```

The tests (50+) cover the protobuf and companion-protocol codecs (including
fuzzing with random bytes and vectors generated by the official Meshtastic
protobufs), text splitting and sanitising, the duplicate filter and rate
limiter, the bridge rules and loop prevention, the paced send queue, and the
radio links and controller against fake radios: handshakes, relaying both
ways, reconnect with backoff, a radio that stops answering, a 6,000-message
soak test, and checks that stopping the bridge leaves no timers or
subscriptions behind (leak checks).

## Troubleshooting

| Problem | What to try |
|---|---|
| Radio not found when choosing | Turn Bluetooth on in the radio's firmware settings; disconnect it from other apps; move closer; tap refresh. |
| Keeps saying "reconnecting" | Check the pairing PIN; on Android remove the radio under system Bluetooth settings and pair again. For MeshCore make sure it runs the **BLE** companion firmware. |
| "device does not offer the … service" | You picked the wrong device, or the radio runs different firmware. |
| Bridging stops with the screen off (Android) | Exempt MeshBridge from battery optimisation (Settings in the app). |
| Bridging stops on iPhone | iOS ends the app when it is force-quit or after a restart: open it again. |
| Messages relayed one way only | Check the channel pair's direction and slot numbers on both radios. |

## Project layout

```
mobile/
  lib/main.dart                  app entry
  lib/src/core/                  protocols and bridge rules (pure Dart)
  lib/src/ble/                   Bluetooth links with reconnect logic
  lib/src/firmware/              firmware catalog, signatures, downloads, Bluetooth and USB flashing
  lib/src/service/               controller, settings, background service glue
  lib/src/ui/                    screens
  android/app/src/main/kotlin/   Application (cached engine), activity, foreground service
  ios/Runner/Info.plist          Bluetooth usage text and background mode
  test/                          unit tests and fake radios
```

## Credits

This app was built on the work of these projects. Thank you!

| Project | Used for | License |
|---|---|---|
| [Meshtastic protobufs](https://github.com/meshtastic/protobufs) and [client API docs](https://meshtastic.org/docs/development/device/client-api/) | Message field numbers, BLE UUIDs and connection flow (no code copied) | GPL-3.0 |
| [Meshtastic firmware](https://github.com/meshtastic/firmware) | Checked how phone-sent packets get their hop limit | GPL-3.0 |
| [Meshtastic Python](https://github.com/meshtastic/python) | Generating reference test vectors (test time only) | GPL-3.0 |
| [MeshCore](https://github.com/meshcore-dev/MeshCore) companion protocol docs and firmware | Command/response formats, BLE UUIDs, text limits | MIT |
| [meshcore.js](https://github.com/meshcore-dev/meshcore.js), [meshcore_py](https://github.com/meshcore-dev/meshcore_py) | Reference client libraries consulted | MIT |
| [universal_ble](https://github.com/Navideck/universal_ble) | Bluetooth LE on Android and iOS | BSD-3-Clause |
| [shared_preferences](https://github.com/flutter/packages/tree/main/packages/shared_preferences) | Saving settings | BSD-3-Clause |
| [Flutter](https://github.com/flutter/flutter) and Material UI | App framework | BSD-3-Clause |
| [fake_async](https://github.com/dart-lang/test/tree/master/pkgs/fake_async) | Tests | BSD-3-Clause |
| [AndroidX Core](https://developer.android.com/jetpack/androidx/releases/core) | Notification and service helpers | Apache-2.0 |

The app's **About** screen lists these too, and "All open-source licences" shows
the full license texts of every bundled package.

Why not flutter_blue_plus? It is the best-known Flutter BLE library, but its
current license requires a paid license for for-profit use and it sends
telemetry at build time, which does not suit an open hobby project.

## License

Same as the rest of this repository (see `../LICENSE`).
