# Installing and updating the bridge firmware

This guide covers getting the Bluetooth bridge firmware (`esp32/meshbridge_ble`) onto a board
for the first time, and updating it later without a cable. It starts with the easy paths for
beginners and ends with the details for people who build, sign and fork it.

> 🧪 Unsupported proof of concept: no support is offered, so please don't open issues. Not yet
> tested on real radios. Fork it and make it your own (see [CONTRIBUTING.md](../CONTRIBUTING.md)).

## Contents

1. [Quick start for beginners](#1-quick-start-for-beginners)
2. [Which board do I have?](#2-which-board-do-i-have)
3. [First install with the web flasher (Chrome or Edge)](#3-first-install-with-the-web-flasher-chrome-or-edge)
4. [First install from an Android phone (USB cable)](#4-first-install-from-an-android-phone-usb-cable)
5. [First install on nRF52840 boards (copy a file)](#5-first-install-on-nrf52840-boards-copy-a-file)
6. [Updating from the phone app (no cable)](#6-updating-from-the-phone-app-no-cable)
7. [When something goes wrong](#7-when-something-goes-wrong)
8. [Where the files come from (GitHub releases)](#8-where-the-files-come-from-github-releases)
9. [How updates work inside](#9-how-updates-work-inside)
10. [Security](#10-security)
11. [Signing your own builds, and forks](#11-signing-your-own-builds-and-forks)
12. [Protocol reference](#12-protocol-reference)
13. [For developers: files and tests](#13-for-developers-files-and-tests)

---

## 1. Quick start for beginners

You need the board, a USB cable that carries data (some cables only charge), and either a
computer with **Chrome or Edge**, or an **Android** phone with a USB-C/OTG adapter.

```mermaid
flowchart TD
    A[New board, nothing on it] --> B{What kind of board?}
    B -->|ESP32, ESP32-S3, C3, C6| C{What do you have?}
    C -->|Computer with Chrome or Edge| D[Web flasher: pick board, press Install<br/>section 3]
    C -->|Android phone + USB-OTG adapter| E[Phone app: Make a new bridge board<br/>section 4]
    C -->|iPhone only| F[Not possible from an iPhone:<br/>borrow a computer once]
    B -->|nRF52840| G[Double-tap reset, copy a .uf2 file<br/>section 5]
    D --> H[Note the 6-digit passkey]
    E --> H
    G --> H
    H --> I[Phone app: Bridge board, Guided setup]
    I --> J[Later updates: phone app, Update button<br/>no cable, section 6]
```

In words:

1. **Put the firmware on the board once**, with a cable:
   - ESP32 boards: open the web flasher in Chrome or Edge, click your board, click **Install**
     ([section 3](#3-first-install-with-the-web-flasher-chrome-or-edge)). Or, on Android, use
     **Make a new bridge board** in the phone app
     ([section 4](#4-first-install-from-an-android-phone-usb-cable)).
   - nRF52840 boards: double-tap reset and copy one file onto the USB drive that appears
     ([section 5](#5-first-install-on-nrf52840-boards-copy-a-file)).
2. **Note the six-digit passkey.** The web flasher and the phone's USB installer show it for
   you. The phone asks for it once, the first time it connects to the bridge.
3. **Set it up** in the phone app: **Bridge board → Guided setup** (see
   [docs/esp32-ble.md](esp32-ble.md)).
4. **Update it later from the phone**, over Bluetooth: **Bridge board → Firmware → Update**
   ([section 6](#6-updating-from-the-phone-app-no-cable)). Your radios, channel pairs and
   pairings are kept.

Nothing in this guide asks you for memory addresses, baud rates or command lines unless you
want to build the firmware yourself.

---

## 2. Which board do I have?

The web flasher and the phone show the same list, with a drawing of each board. If yours is not
listed but has the same chip, the "most plain … boards" entry for that chip usually works.

| Board | Pick | If installing does not start |
|---|---|---|
| M5Stack AtomS3 / AtomS3 Lite | M5Stack AtomS3 | Hold the side reset button 2 s until the green light shows, then try again |
| ESP32-S3 DevKit and most plain ESP32-S3 boards | ESP32-S3 DevKit | Hold BOOT, press and release RESET, release BOOT |
| Seeed XIAO ESP32S3 | Seeed XIAO ESP32S3 | Hold B (BOOT) while you plug in the cable |
| Heltec WiFi LoRa 32 V3 | Heltec WiFi LoRa 32 V3 | Hold PRG, press and release RST, release PRG |
| M5Stack M5Stick (the original, black and white screen; not the M5StickC models) | M5Stack M5Stick | Unplug and plug in again; try another cable |
| M5Stack M5StickC, C Plus, C Plus2 | the one with the same name | Unplug and plug in again; try another cable |
| LilyGO T-Display | LilyGO T-Display | Hold BOOT, press and release RST, release BOOT |
| LilyGO / TTGO LoRa32 V2.1 | LilyGO LoRa32 V2.1 | Unplug and plug in again; try another cable |
| Heltec WiFi LoRa 32 V2 | Heltec WiFi LoRa 32 V2 | Hold PRG, press and release RST, release PRG |
| M5Stack Atom Lite / Atom Matrix | M5Stack Atom | Unplug and plug in again; try another cable |
| ESP32 DevKit and most plain ESP32 boards | ESP32 DevKit | Hold BOOT, press and release EN, release BOOT |
| M5Stack Core (Basic / Gray) | M5Stack Core | Unplug and plug in again |
| ESP32-C3 DevKit, C3 SuperMini | ESP32-C3 DevKit | Hold BOOT while you plug in the cable |
| Seeed XIAO ESP32C3 | Seeed XIAO ESP32C3 | Hold B (BOOT) while you plug in the cable |
| ESP32-C6 DevKit and most plain ESP32-C6 boards | ESP32-C6 DevKit | Hold BOOT while you plug in the cable |
| Heltec Mesh Node T1, T114, MeshPocket, RAK4631, LilyGO T-Echo, nice!nano | nRF52840 (S140 v6) | Double-tap reset quickly |
| Seeed XIAO nRF52840 (and the Wio-SX1262 kit) | nRF52840 (S140 v7) | Double-tap reset quickly |

The list lives in [`flasher/boards.json`](../flasher/boards.json); the build list in
[`tools/build-esp32.sh`](../tools/build-esp32.sh).

---

## 3. First install with the web flasher (Chrome or Edge)

<img src="img/web-flasher.png" width="420" alt="The web flasher: four numbered steps, a grid of boards with drawings, and an Install button">

The web flasher is a single page that talks to the board through the browser's
[Web Serial](https://developer.mozilla.org/docs/Web/API/Web_Serial_API) support, using
[ESP Web Tools](https://esphome.github.io/esp-web-tools/). It works in **Chrome or Edge on a
computer** (Windows, macOS, Linux, ChromeOS). Firefox and Safari do not have Web Serial, and
phones can't use it.

1. **Open the flasher.**
   - If this repository has GitHub Pages turned on, it is at
     `https://<owner>.github.io/<repository>/`.
   - Otherwise download **meshbridge-web-flasher.zip** from the
     [firmware-test-build release](https://github.com/mauricecyril/meshbridge/releases/tag/firmware-test-build), unzip it, open a
     terminal in the folder and run `python3 -m http.server 8000`, then open
     `http://localhost:8000`. (Browsers only allow USB access from https pages or from your own
     computer, so double-clicking `index.html` does not work.)
2. **Pick your board** from the pictures.
3. **Plug the board in and press Install.** Choose the board in the browser's list (it usually
   says "USB JTAG", "CP210x", "CH340" or "USB Serial"). The page writes four parts
   (bootloader, partition table, boot selector, app) and checks each one. It replaces whatever
   was on the board and takes a minute or two.
4. **Press "Show my passkey".** The page reads the six-digit passkey from the board and shows it
   in large digits. Write it down: the phone asks for it once.

The page loads nothing from other servers: ESP Web Tools is a pinned copy checked against its
published hash when the site is built, and the page's Content-Security-Policy only allows its
own files.

---

## 4. First install from an Android phone (USB cable)

On Android, the phone app can put the firmware on a new ESP32 board through a USB-OTG adapter or
a USB-C to USB-C cable.

1. Home screen → **Make a new bridge board**.
2. Pick your board from the pictures (same list as above).
3. Plug the board into the phone. Android asks whether MeshBridge may use the USB device: allow
   it.
4. Press **Install**. The app downloads the newest firmware from GitHub, checks its SHA-256,
   puts the board into its download mode, writes the parts and checks each one with the chip's
   own MD5 check.
5. When it's done, the app restarts the board and shows the passkey it prints.

**iPhones and iPads can't do this.** iOS does not let apps talk to USB serial devices, so there
is no way to flash a blank board from an iPhone. Use the web flasher on any computer once; after
that, iPhones can do every update over Bluetooth ([section 6](#6-updating-from-the-phone-app-no-cable)).

How it works: [`mobile/lib/src/firmware/esp_loader.dart`](../mobile/lib/src/firmware/esp_loader.dart)
speaks the ESP32 ROM bootloader's serial protocol (the one
[esptool](https://docs.espressif.com/projects/esptool/en/latest/esp32/advanced-topics/serial-protocol.html)
uses): SLIP framing, SYNC, chip detection, SPI attach, FLASH_BEGIN/DATA/END in 1 KB blocks and
an MD5 check of every part.

```mermaid
sequenceDiagram
    participant App as Phone app
    participant ROM as ESP32 ROM bootloader
    App->>ROM: reset into download mode (DTR/RTS, or USB-JTAG sequence)
    App->>ROM: SYNC (repeated until it answers)
    App->>ROM: READ_REG / GET_SECURITY_INFO (which chip?)
    App->>ROM: SPI_ATTACH, SPI_SET_PARAMS
    loop each part: bootloader, partitions, boot_app0, app
        App->>ROM: FLASH_BEGIN (size, offset)
        loop 1 KB blocks
            App->>ROM: FLASH_DATA (block, checksum)
        end
        App->>ROM: SPI_FLASH_MD5 (offset, size)
        ROM-->>App: MD5, compared with the file
    end
    App->>ROM: FLASH_END (reboot)
```

---

## 5. First install on nRF52840 boards (copy a file)

nRF52840 boards come with a bootloader that shows up as a USB drive. No program is needed.

1. Download the `.uf2` file for your board from the
   [firmware-test-build release](https://github.com/mauricecyril/meshbridge/releases/tag/firmware-test-build):
   `meshbridge_ble-nrf52840-s140v6.uf2` (Heltec T1/T114/MeshPocket, RAK4631, T-Echo, nice!nano)
   or `meshbridge_ble-nrf52840-s140v7.uf2` (Seeed XIAO nRF52840). Not sure? Open
   `INFO_UF2.TXT` on the drive from step 2: it names the SoftDevice (S140 6.x or 7.x).
2. Plug the board in and **double-tap its reset button**. A USB drive appears.
3. Copy the file onto the drive. The board restarts by itself when the copy is done.
4. Read the passkey from the USB console (any serial terminal, or the web flasher's
   "Show my passkey" button with the board plugged in).

More about nRF52840 boards: [docs/nrf52840.md](nrf52840.md).

---

## 6. Updating from the phone app (no cable)

Once the bridge runs this firmware and the phone is paired with it (passkey), updates go over
Bluetooth from **Android and iPhone**:

1. **Bridge board** → the **Firmware** card shows the version it runs → **Update**.
2. **Newest from GitHub** (the default) downloads the newest build for exactly this board, or
   **Choose a file** uses a `.bin` (ESP32) or `.zip` (nRF52840) on the phone.
3. The app shows what it checked: size, SHA-256 and, for signed releases, the signature.
4. **Install now.** Keep the screen open and the phone near the bridge. An ESP32 takes 1 to 3
   minutes; an nRF52840 about 2 minutes.
5. The bridge restarts. The app reconnects, confirms the new version, and says
   **Done. The bridge runs version …** Wait for that, and don't switch the bridge off before it:
   until then the new firmware is on trial and any restart brings the previous one back.

Radios, channel pairs, pairings and the passkey are kept.

> **"The bridge needs you next to it"?** Firmware the bridge can't check a signature for
> (builds without a release key, and every nRF52840 update) is only accepted within 5 minutes
> of someone being at the board. Switch the bridge off and on (or hold its pair button for 1
> second), let the app reconnect, and tap **Try again**. Signed releases don't need this on
> ESP32 boards. See [Security](#10-security) for why.

**Moving an M5Stick from the *ESP32 DevKit* build to its own.** **Newest from GitHub** always gets
the build the bridge runs now, so a bridge on the plain ESP32 build stays on it. To get the screen
and button, change over once, without a cable and without losing settings:

1. On the phone's browser, download `meshbridge_ble-m5stick.bin` from the
   [firmware-test-build release](https://github.com/mauricecyril/meshbridge/releases/tag/firmware-test-build)
   (not the `bootloader` or `partitions` file).
2. Switch the M5Stick off and on, and let the app reconnect. Unplug it first (it has a battery),
   then press the reset button on its side twice quickly for off, and once for on.
3. Within 5 minutes: **Bridge board → Firmware → Update → Choose a .bin file on this phone**.

After that, **Newest from GitHub** finds the M5Stick build by itself. If the screen goes dark for good later,
check the version in the app: the bridge may have gone back to the old firmware (next table). A bridge that only installs
signed firmware refuses this step (the signature names the board): use USB instead, which erases
the settings. Only do this on an M5Stick: the app can't tell which board a plain ESP32 build runs on.

**What happens if the update fails?**

| When | What the bridge does | What you do |
|---|---|---|
| Transfer stops (phone too far, app closed, Cancel) | ESP32: keeps the current firmware; the half-written slot is never used | Move closer and try again |
| The file is damaged or not for this board | Refuses it before switching (SHA-256, signature, chip check) | Nothing; it keeps running |
| New ESP32 firmware does not start, crashes or hangs | The bootloader goes back to the previous version by itself | Nothing; the app says it rolled back |
| New ESP32 firmware starts but the phone never confirms it | Goes back to the previous version after 10 minutes, or at the next restart | Reconnect within 10 minutes (or hold the bridge's button for 1 second: [which boards](esp32-ble.md#screen-and-button)); if it went back, install again |
| nRF52840 transfer stops halfway | Stays in its update mode, waiting (it has no previous copy to go back to) | Tap **Send again** near the board, or copy the `.uf2` by USB ([section 5](#5-first-install-on-nrf52840-boards-copy-a-file)) |

---

## 7. When something goes wrong

| What you see | Why | Fix |
|---|---|---|
| Web flasher: "Your browser does not support…" | Firefox, Safari or a phone | Use Chrome or Edge on a computer |
| Web flasher: no device in the list | Charge-only cable, or a USB driver is missing (CP210x, CH340 on older Windows) | Another cable; install the driver from the board maker |
| Install starts but fails to connect | The board is not in download mode | Use the board's hint in [section 2](#2-which-board-do-i-have) |
| Phone: "Not possible on iPhone" | iOS has no USB serial access | Web flasher on a computer, once |
| Phone: "The newest release has no firmware for this board" | Your board is not in the release list | Build it yourself and use **Choose a file** |
| Phone: "This bridge only installs firmware signed with its release key" | The bridge runs a signed build; files from the phone are not signed | Use **Newest from GitHub**, or flash your own build over USB |
| Phone: "For this update, the bridge needs you next to it" | The bridge can't check a signature on this firmware (unsigned build, or an nRF52840) | Switch the bridge off and on (or hold its pair button 1 s), let the app reconnect, then tap **Try again** within 5 minutes |
| Phone: "More than one board is in update mode nearby" (iPhone, nRF52840) | iOS hides addresses, so the app won't guess | Switch the other boards off or move away, then **Send again** |
| Phone: "no spare app slot on this board" | The board was flashed with a partition table that has no second app slot (for example with "Huge APP") | Flash once with the web flasher; later updates then work |
| Phone: "The new firmware did not start, so the bridge went back" | Rollback (see above) | Nothing is lost; the firmware may not suit this board |
| Phone can't find the release (private repository) | Private releases need a GitHub token | **Firmware settings** → token (see [section 8](#8-where-the-files-come-from-github-releases)) |

The bridge's USB console also explains its state: `status` shows an `ota state=…` line, and
`ota confirm` / `ota abort` work from the console too (see [section 12](#12-protocol-reference)).

---

## 8. Where the files come from (GitHub releases)

Every push to `main` builds the firmware for every board in CI
([`.github/workflows/ci.yml`](../.github/workflows/ci.yml)) and publishes it as the
**firmware-test-build** pre-release (its tag moves to the newest commit, like the
android-test-build release of the phone app):

| File | What for |
|---|---|
| `firmware.json` | The catalog the phone app and web flasher read: boards, file names, sizes, SHA-256, signatures |
| `meshbridge_ble-<board>.bin` | ESP32 app: first install and Bluetooth updates |
| `meshbridge_ble-<board>.bootloader.bin`, `.partitions.bin`, `boot_app0.bin` | ESP32 first install only |
| `meshbridge_ble-<board>.manifest.json` | ESP Web Tools manifest for that board (parts and offsets) |
| `meshbridge_ble-nrf52840-<type>.uf2` | nRF52840 first install (copy to the USB drive) |
| `meshbridge_ble-nrf52840-<type>-dfu.zip` | nRF52840 Bluetooth updates |
| `SHA256SUMS` | Check a download: `sha256sum -c SHA256SUMS` |
| `meshbridge-web-flasher.zip` | The web flasher with all files, to run on your own computer |

Pull requests and other branches build the same files as run artifacts (Actions → the run →
Artifacts), unsigned and not published.

A shortened `firmware.json`:

```json
{
 "schema": 1,
 "name": "meshbridge_ble",
 "version": "0.2.0+g1a2b3c4",
 "repo": "owner/meshbridge",
 "signed": true,
 "public_key": "04a1b2…(130 hex digits)",
 "groups": [
  {"title": "ESP32-S3 boards (recommended)", "boards": [
   {"slug": "m5stack_atoms3", "name": "M5Stack AtomS3 / AtomS3 Lite", "board": "M5STACK_ATOMS3",
    "chip": "esp32s3", "family": "ESP32-S3", "update": "esp",
    "app": {"file": "meshbridge_ble-m5stack_atoms3.bin", "size": 912384,
            "sha256": "9f2c…", "sig": "3045…(128 hex digits)"},
    "flash": [{"file": "meshbridge_ble-m5stack_atoms3.bootloader.bin", "offset": 0, "…": "…"},
              {"file": "meshbridge_ble-m5stack_atoms3.partitions.bin", "offset": 32768},
              {"file": "boot_app0.bin", "offset": 57344},
              {"file": "meshbridge_ble-m5stack_atoms3.bin", "offset": 65536}],
    "manifest": "meshbridge_ble-m5stack_atoms3.manifest.json"}
  ]}
 ]
}
```

The phone app matches the `board` field against the name the bridge reports in its `hello`
line, so it never offers firmware for another board.

### Private repositories and GitHub Pages

- **Release downloads.** Releases of a private repository are not public. In the phone app,
  **Firmware settings** takes the repository (`owner/name`), the release tag, and an optional
  GitHub token. Use a
  [fine-grained token](https://docs.github.com/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens)
  limited to that one repository with **Contents: read-only**. The app keeps it in the phone's
  secure storage (Android Keystore / iOS Keychain), sends it only to `api.github.com`, and
  never with the redirect to the file download.
- **Hosted web flasher.** GitHub Pages is free for public repositories; for a private one it
  needs a paid plan. CI deploys the flasher to Pages only when the repository variable
  `ENABLE_PAGES` is `true` (Settings → Secrets and variables → Actions → Variables) and
  Settings → Pages → Source is **GitHub Actions**. Without Pages, use the zip from the release.

---

## 9. How updates work inside

### ESP32: two app slots and rollback

ESP32 boards use a partition table with two app slots (`ota_0`, `ota_1`) and an `otadata`
record that says which one to start. The bridge writes the new firmware into the slot it is
**not** running from, so the running firmware is untouched until the very end.

```mermaid
sequenceDiagram
    participant App as Phone app
    participant FW as Bridge firmware
    participant Flash as Spare app slot
    participant BL as Bootloader
    App->>FW: ota begin (size, sha256, version)
    FW->>Flash: erase as it goes, sequential writes
    FW-->>App: ok ota begin chunk=240 window=8
    App->>FW: ota sig (signature, signed releases only)
    loop until all bytes sent
        App->>FW: DATA [offset][up to 240 bytes] (8 in flight)
        FW->>Flash: write
        FW-->>App: ota ack (next offset, every 4 chunks)
    end
    App->>FW: ota end
    FW->>FW: SHA-256 of what was written == announced? signature valid?
    FW->>BL: image check (esp_ota_end), then select the new slot
    FW-->>App: ok ota end version=…
    FW->>FW: restart (reason "update")
    BL->>FW: start new firmware in "pending verify" state
    App->>FW: (reconnects) status → ota state=unconfirmed
    App->>FW: ota confirm
    FW->>BL: mark valid, cancel rollback
```

```mermaid
stateDiagram-v2
    [*] --> Running: old firmware
    Running --> Receiving: ota begin (paired phone)
    Receiving --> Running: abort, 30 s without data, phone gone, bad image
    Receiving --> Restarting: ota end, all checks passed
    Restarting --> Unconfirmed: bootloader starts new slot
    Restarting --> Running: new image crashes or hangs (bootloader rolls back)
    Unconfirmed --> Confirmed: ota confirm (from the phone or the USB console)
    Unconfirmed --> Running: 10 minutes without confirm (rolls back and restarts)
    Confirmed --> [*]
```

Details:

- Rollback uses ESP-IDF's app rollback, which the arduino-esp32 core enables
  (`CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE`). The firmware overrides `verifyRollbackLater()` so a
  new image stays in *pending verify* until the phone confirms it. If the image crashes or its
  watchdog fires before that, the bootloader starts the previous one. The confirm timeout is
  `OTA_CONFIRM_MINUTES` in [`config.h`](../esp32/meshbridge_ble/config.h).
- A new `ota begin` is refused while an update is still unconfirmed, so a broken image can never
  overwrite the last good one.
- The transfer is windowed: the app keeps up to 8 chunks in flight and the bridge acknowledges
  every 4. A missing chunk gets `ota nak <expected offset>` and the app resends from there;
  duplicates are ignored. The bridge gives up after 30 seconds without data.
- Settings live in their own flash area (NVS) and are not touched by updates.

### nRF52840: hand-over to the bootloader

The Adafruit nRF52 bootloader on these boards has its own Bluetooth update mode (legacy Nordic
DFU). The bridge does not write its own flash; it hands over:

```mermaid
sequenceDiagram
    participant App as Phone app
    participant FW as Bridge firmware
    participant BL as Adafruit bootloader ("AdaDFU")
    App->>FW: ota key (over the paired link)
    FW-->>App: ota key (public key, or none)
    App->>App: check the package's SHA-256 and signature against that key
    App->>FW: ota dfu
    FW-->>App: ok ota dfu
    FW->>BL: GPREGRET = 0xA8, restart
    App->>BL: scan for "AdaDFU" (bridge address + 1)
    App->>BL: Nordic DFU: init packet + application
    BL->>BL: check CRC, write, start the new app
    App->>FW: reconnect, read hello (new version)
```

- The bootloader has a single app area, so while the new app is being written there is no old
  one to go back to. If the transfer stops, the bootloader keeps waiting in update mode (it has
  no timeout): the app offers **Send again**, and copying the `.uf2` file by USB always works.
- The bootloader itself does not check signatures. The phone app checks the package against
  the key the bridge reported **before** it sends `ota dfu` (see [section 10](#10-security)).

---

## 10. Security

What protects updates, in order:

1. **Only the paired phone can start one, and for firmware the bridge can't verify, only right
   after someone was at the board** (see the first limit below). Every `ota` command that changes anything, and every
   DATA write, must come over the encrypted Bluetooth link that was paired with the bridge's
   control passkey (MITM-protected, "authenticated" pairing). The DATA characteristic requires
   it, and the firmware checks again. The USB console can only see the state, confirm or abort.
2. **Integrity.** The phone announces the SHA-256 first; the bridge hashes every byte it actually
   writes and refuses to switch if it differs. The ESP32 bootloader's own image check runs too.
   Downloads from GitHub are also checked against `firmware.json` before anything is sent.
3. **Signatures (release builds with a key).** When CI has the `FIRMWARE_SIGNING_KEY` secret,
   its public half is built into the firmware (`ota_key.h`). Each update file is signed with
   ECDSA P-256 over this text:

   ```
   meshbridge-ota-v1
   board=M5STACK_ATOMS3
   version=0.2.0+g1a2b3c4
   size=912384
   sha256=9f2c…(64 hex digits)
   ```

   So a signature only fits one file, for one kind of board, at one version. An ESP32 bridge
   with a key refuses any update without a valid signature (`hello … signed=1`). For nRF52840
   the phone app enforces the same check before handing over.
4. **Safe failure.** Anything wrong ends with the old firmware still running (ESP32), and a new
   image has to prove itself before it is kept.

What it does **not** protect against (be honest with yourself about these):

- **Unsigned builds, and every nRF52840.** When the bridge can't check a signature (a build
  without a key, or an nRF52840, whose bootloader installs anything), knowing the passkey is not
  enough: the update must start within 5 minutes of someone being at the board (switching it
  on, pressing reset, holding the pair button 1 s, or typing `ota allow` on the USB console;
  `OTA_OWNER_MINUTES` in `config.h`). Inside that window, a paired phone can still install any
  firmware, and firmware can read everything the bridge stores (radio pairings and PINs). The
  app warns when a release is not signed.
- **Physical access.** Anyone holding the board can flash anything over USB, or put an nRF52840
  into its bootloader by double-tapping reset. While an nRF52840 waits in Bluetooth update mode
  (`AdaDFU`), its bootloader accepts any package from anyone nearby. The app only starts that
  mode for a checked package and sends it right away, but do the update where you can see the
  board, and don't leave it waiting in update mode.
- **Which board gets the package (nRF52840).** On Android the app sends it only to the
  bootloader at the bridge's own address + 1. iPhones hide addresses, so there the app sends it
  only if exactly one board nearby is in update mode, and otherwise asks you to switch the
  others off.
- **Downgrades.** A signed older release is still validly signed. Version numbers are shown, not
  enforced.
- **Secure Boot / flash encryption** are not turned on; they are one-way eFuse changes and out
  of scope for a proof of concept.

Key handling in CI: the secret is only passed to jobs on pushes to `main`, written to a private
temporary file (mode 0600) for the one command that needs it, and deleted afterwards
([`tools/ci-signing-key.sh`](../tools/ci-signing-key.sh)). Pull requests (including from forks)
never see it. Never commit a private key; `.gitignore` ignores `*.pem` to help.

More: [docs/security.md](security.md).

---

## 11. Signing your own builds, and forks

### Turn on signing for this repository

```bash
pip install cryptography
python3 tools/sign-firmware.py keygen --out signing-key.pem     # prints the public key
```

Then in GitHub: Settings → Secrets and variables → Actions → **New repository secret**, name
`FIRMWARE_SIGNING_KEY`, value: the whole content of `signing-key.pem` (including the
`-----BEGIN…` lines). Keep a backup of the file somewhere safe and offline, and delete it from
the computer you made it on.

The next push to `main` builds signed firmware. **Bridges running signed firmware only accept
updates signed with that same key**, so if you lose it, those bridges need one USB flash with
the web flasher to take a build with a new key.

### Sign a build by hand

```bash
python3 tools/sign-firmware.py header signing-key.pem > esp32/meshbridge_ble/ota_key.h
tools/build-esp32.sh build/esp32 0.3.0
tools/build-nrf52840.sh build/nrf52840 0.3.0
python3 tools/make-release.py --esp32 build/esp32 --nrf build/nrf52840 \
    --version 0.3.0 --out build/release --key signing-key.pem
git checkout esp32/meshbridge_ble/ota_key.h    # back to the unsigned placeholder
```

Check one file: `python3 tools/sign-firmware.py verify <public key hex> FILE --board … --version … --sig …`.

### In a fork

1. Make your own key and secret as above (never reuse someone else's).
2. In the phone app, **Firmware settings** → repository `your-name/your-fork` (and a token if
   it's private). The app then updates from your fork's firmware-test-build release.
3. A bridge running another key's signed firmware refuses your updates until you flash it once
   over USB with your build.
4. To add a board: add a line to `BOARDS` in [`tools/build-esp32.sh`](../tools/build-esp32.sh)
   (its partition scheme must have two OTA slots; `make-release.py` refuses it otherwise) and an
   entry to [`flasher/boards.json`](../flasher/boards.json).

---

## 12. Protocol reference

Updates use the bridge's existing control service (see [docs/esp32-ble.md](esp32-ble.md)): text
commands on its command characteristic, replies on its notify characteristic, plus one more
characteristic for the firmware bytes:

| Characteristic | UUID | Properties |
|---|---|---|
| OTA data | `6f6e7be3-…` (see `RemoteUuids.ota` in [`remote_proto.dart`](../mobile/lib/src/core/remote_proto.dart)) | write (with response), encrypted + authenticated |

DATA packet: `[offset: u32 little-endian][1..240 bytes]`.

Commands (from the paired phone unless noted):

| Command | Reply | Notes |
|---|---|---|
| `ota status` | `ota state=idle\|receiving\|unconfirmed mode=esp\|dfu\|none signed=0\|1 board=… got=… size=… confirm_in=… owner_in=…` | Also part of `status`; console too. `owner_in`: seconds left in the someone-at-the-board window |
| `ota allow` | `ok ota allow` | **USB console only**: opens that window (see [Security](#10-security)) |
| `ota key` | `ota key <130 hex>` or `ota key none` | Console too |
| `ota begin <size> <sha256> <version>` | `ok ota begin chunk=240 window=8` | ESP32. Version: `[A-Za-z0-9.+_-]{1,31}` |
| `ota sig <128 hex>` | `ok ota sig` | ESP32, after begin; r‖s |
| (DATA writes) | `ota ack <next>` every 4 chunks, `ota nak <expected>` on a gap | |
| `ota end` | `ok ota end version=…`, then restart | ESP32 |
| `ota abort` | `ok ota abort` | Console too |
| `ota confirm` | `ok ota confirm` | Console too |
| `ota dfu` | `ok ota dfu`, then restart into the bootloader | nRF52840 |
| any failure | `err ota <reason in plain words>` | `err ota owner …`: nobody was at the board recently (unsigned or nRF52840 update) |

`hello` gained three fields: `board=<name> ota=esp|dfu|none signed=0|1`. A restart caused by an
update reports boot reason `update`.

---

## 13. For developers: files and tests

```
esp32/meshbridge_ble/ota_logic.h     transfer rules, parsing, descriptor (host-testable, no Arduino)
esp32/meshbridge_ble/ota.cpp, ota.h  ESP32 update, signature check, rollback confirm; nRF52840 hand-over
esp32/meshbridge_ble/ota_key.h       public release key (all zeros = unsigned; CI overwrites it)
esp32/tests/fuzz_ota.cpp             libFuzzer harness for ota_logic.h (CI runs it for 60 s)
tools/build-esp32.sh                 build every ESP32 board, collect the files
tools/build-nrf52840.sh              UF2 + DFU package for both nRF52840 bootloader types
tools/make-release.py                firmware.json, ESP Web Tools manifests, SHA256SUMS, signatures
tools/sign-firmware.py               keygen, header, sign, verify
tools/ci-signing-key.sh              CI: use the signing secret safely
tools/build-flasher-site.sh          web flasher site (+ pinned ESP Web Tools)
flasher/                             web flasher page, board list, drawings
mobile/lib/src/firmware/             catalog + signature check, GitHub download, BLE OTA,
                                     nRF DFU, ESP32 serial loader, USB link
mobile/lib/src/service/firmware_update_controller.dart   the update screen's steps
```

Tests (all run in CI):

```bash
# firmware rules under AddressSanitizer/UBSan
g++ -std=c++17 -Wall -Wextra -Werror -fsanitize=address,undefined -I esp32/meshbridge_ble \
    esp32/tests/test_ble_bridge_logic.cpp -o /tmp/bletest && /tmp/bletest
# fuzz the transfer rules and parsers (needs clang with libFuzzer)
clang++ -g -O1 -fsanitize=fuzzer,address,undefined -I esp32/meshbridge_ble \
    esp32/tests/fuzz_ota.cpp -o /tmp/fuzz_ota && /tmp/fuzz_ota -max_total_time=60
# release tools (signatures, manifests, checksums)
python3 -m pytest -q tests/test_firmware_tools.py
# app: catalog/signature, windowed transfer with dropped packets, ROM loader, GitHub download
cd mobile && flutter test
```

To try the web flasher locally: build the firmware, run `make-release.py`, then
`tools/build-flasher-site.sh build/release build/site` and
`python3 -m http.server -d build/site 8000`.
