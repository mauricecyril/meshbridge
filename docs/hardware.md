# Hardware and shopping list

Prices are rough ranges for **new parts in the US, Canada and the UK / Europe**, checked in
December 2026. They move with stock, shipping, tariffs and exchange rates, so treat them as a
guide and check the listing before buying. Sources used: Raspberry Pi's official list prices
(USD), UK and EU Raspberry Pi resellers, North American and European Meshtastic/LoRa
resellers, and electronics distributors. No retailer is endorsed; any reputable Raspberry Pi
"Approved Reseller" or LoRa shop in your country is fine.

| Currency | Meaning |
|---|---|
| **US$** | United States, before sales tax |
| **CA$** | Canada, before sales tax |
| **£** | United Kingdom, including VAT |
| **€** | European Union, including VAT |

## Pick the right radio band first

| Where you are | LoRa band to buy | Meshtastic region | MeshCore preset |
|---|---|---|---|
| USA, Canada | 902–928 MHz ("915 MHz", "US915") | `US` | `USA/Canada` |
| UK, EU | 863–870 MHz ("868 MHz", "EU868") | `EU_868` | your local EU/UK preset |
| Elsewhere | check your local rules | matching region | matching preset |

Both meshes must use the band and preset that the rest of *your* local mesh uses.

## Recommended: Raspberry Pi Zero 2 W

| Item | US$ | CA$ | £ | € |
|---|---|---|---|---|
| Raspberry Pi Zero 2 W board (official list US$15; often sold out) | 15–20 | 22–30 | 14–17 | 17–22 |
| …or a starter kit (board with header, power supply, microSD, case) | 40–60 | 60–140 | 30–45 | 35–55 |
| Micro-USB OTG hub, 3–4 ports (the Zero has one data port) | 8–15 | 12–20 | 8–15 | 10–15 |
| 2 × LoRa radios with antennas, in your band (Heltec V3 shown; [alternatives](#radio-boards-heltec-v3-and-alternatives)) | 18–30 each | 30–45 each | 19–25 each | 20–28 each |
| 2 × short USB-C **data** cables | 5–10 | 8–15 | 5–10 | 5–10 |

Why: the bridge uses about 30–60 MB of RAM and almost no CPU, so the Zero 2 W (512 MB) is
plenty, and the whole setup draws about 1–1.5 W. It runs the same `rpi234` image as a Pi 3/4.

## Plug-and-play alternative: Raspberry Pi 4 (or a Pi 3B+ you already own)

Four USB-A ports, so no hub and fewer loose cables, plus Ethernet.

| Item | US$ | CA$ | £ | € |
|---|---|---|---|---|
| Raspberry Pi 4, 2 GB (official list US$67.50 since Oct 2026) | 67–75 | 95–110 | 64–70 | 70–80 |
| Official USB-C 15 W power supply + case + 16 GB microSD | 25–35 | 35–50 | 20–30 | 25–35 |

A Pi 5 also works (`rpi5` image) but is more than the bridge needs: the 2 GB board lists at
US$77.50 (about CA$110–125, £74, €80–90) before you add its 27 W power supply.

## Radio boards: Heltec V3 and alternatives

The bridge needs **two LoRa radios**: one runs Meshtastic, the other MeshCore *companion*
firmware. Any board that both projects support works, as long as it matches your band. The
Heltec V3 is just the cheapest common choice. Before buying, check that the board is listed in
both the [Meshtastic flasher](https://flasher.meshtastic.org) and the
[MeshCore flasher](https://flasher.meshcore.co.uk), in the variant for your band.

| Board (maker) | Chip | Good for | US$ | CA$ | £ | € |
|---|---|---|---|---|---|---|
| WiFi LoRa 32 V3 (Heltec) | ESP32-S3 | cheapest all-rounder, USB or BLE | 18–30 | 30–45 | 19–25 | 20–28 |
| XIAO ESP32S3 + Wio-SX1262 kit (Seeed) | ESP32-S3 | tiny and cheap; USB or BLE | 10–17 | 15–25 | 11–15 | 12–18 |
| XIAO nRF52840 + Wio-SX1262 kit (Seeed) | nRF52840 | tiny, very low power; best for Bluetooth setups | 13–20 | 18–28 | 14–18 | 15–20 |
| WisBlock Meshtastic Starter Kit, RAK4631 (RAKwireless) | nRF52840 | low power, modular, solid USB; popular for fixed nodes | 30–40 | 45–60 | 28–38 | 30–42 |
| T3-S3 (LilyGO) | ESP32-S3 | Heltec-like board with SMA antenna socket | 25–35 | 35–50 | 22–32 | 25–35 |
| T-Beam / T-Beam Supreme (LilyGO) | ESP32 / ESP32-S3 | GPS and 18650 battery holder; overkill for a fixed bridge | 35–55 | 50–80 | 32–50 | 35–55 |
| T-Echo (LilyGO) | nRF52840 | e-paper, battery, low power; Bluetooth setups | 45–60 | 65–85 | 40–55 | 45–60 |
| SenseCAP T1000-E (Seeed) | nRF52840 | sealed card-sized tracker; Bluetooth setups only in practice (magnetic USB cable, no pins) | 40–50 | 55–70 | 35–45 | 40–50 |

### More boards

The [Meshtastic supported-devices list](https://meshtastic.org/docs/hardware/devices/) has many
more. Below are well-known ones that suit a bridge. Many, but not necessarily all, also have
MeshCore companion builds: **confirm your exact model and band in the MeshCore flasher before
buying** a board for the MeshCore side. Prices are rough estimates from typical listings;
CA$, £ and € are converted from US$.

| Board (maker) | Chip | Good for | US$ | CA$ | £ | € |
|---|---|---|---|---|---|---|
| WiFi LoRa 32 V4 (Heltec) | ESP32-S3 | successor to the V3, more transmit power and a solar input | 22–35 | 30–50 | 20–30 | 20–35 |
| Mesh Node T1 (Heltec) | nRF52840 | small low-power node with colour screen; Bluetooth or USB | 25–40 | 35–55 | 20–35 | 25–40 |
| Mesh Node T114 (Heltec) | nRF52840 | low-power Heltec with optional screen; Bluetooth or USB | 25–35 | 35–50 | 20–30 | 25–35 |
| MeshPocket (Heltec) | nRF52840 | power bank (5000 or 10000 mAh) with a LoRa node and screen; battery-powered Bluetooth setups; flashing and data only through its magnetic cable | 69–89 | 95–125 | 60–80 | 75–95 |
| Wireless Tracker (Heltec) | ESP32-S3 | GPS and colour screen; fine but more than a bridge needs | 30–40 | 40–55 | 25–35 | 30–40 |
| Wio Tracker L1 (Seeed) | nRF52840 | small, low power, screen and GPS options | 25–40 | 35–55 | 20–35 | 25–40 |
| WisMesh Pocket / Board ONE (RAKwireless) | nRF52840 | ready-made cased RAK4631 devices | 35–75 | 50–105 | 30–65 | 35–70 |
| ThinkNode M1 / M2 (Elecrow) | nRF52840 / ESP32-S3 | cased handhelds with battery | 30–50 | 40–70 | 25–40 | 30–50 |
| Station G2 (B&Q Consulting) | ESP32-S3 | high-power (up to 1 W) fixed station; rooftop bridges | 90–120 | 125–170 | 75–100 | 85–115 |
| Nano G2 Ultra (B&Q Consulting) | nRF52840 | compact, low power, cased | 50–65 | 70–90 | 40–55 | 50–60 |
| T-Deck / T-Deck Plus (LilyGO) | ESP32-S3 | keyboard and screen; Bluetooth setups | 50–80 | 70–110 | 40–70 | 50–75 |

Avoid boards that Meshtastic supports but MeshCore doesn't (check the MeshCore flasher), and
USB "LoRa sticks" such as Elecrow's MeshStick: they need `meshtasticd` on the host and have no
MeshCore firmware, and this bridge only talks to radios over USB serial or Bluetooth.

Notes:

- **USB setups (A–C: Pi, Linux, Docker):** any board above with a USB data port
  works. nRF52840 boards show up as `/dev/ttyACM*`, ESP32 boards usually as `/dev/ttyUSB*` or
  `/dev/ttyACM*`; the bridge auto-detects both.
- **ESP32 wired-UART bridge (setup D):** the two radios need free UART pins for jumper wires.
  Heltec V3, T3-S3, XIAO and RAK (via its base board pins) are fine; the T1000-E and T-Echo
  are not practical.
- **Bluetooth setups (E phone app, F ESP32, G Pi/Linux):** any board works; nRF52840 boards use the
  least power and are a good choice if a radio runs on battery or solar.
- You can mix makers: for example a RAK4631 on MeshCore and a Heltec V3 on Meshtastic.
- Prices for the boards above were spot-checked at radio and maker resellers in December 2026
  (for example RAK starter kit US$34.97, XIAO nRF52840 kit £14.30, XIAO ESP32S3 kit £11.40);
  the rest of each range is an estimate from typical listings and exchange rates.

## Pocket alternative: M5Stack CardputerZero

M5Stack's **CardputerZero** (model C154) is a pocket Linux computer built around the
**Raspberry Pi Compute Module 0 (CM0)**: the same RP3A0 quad-core chip and 512 MB RAM as a Pi
Zero 2 W, plus a small screen, keyboard and a 1750 mAh battery. It makes a tidy all-in-one
bridge host that keeps running through short power cuts.

| Item | US$ | CA$ | £ | € |
|---|---|---|---|---|
| M5Stack CardputerZero (Lite or full version) | 99–149 | 140–210 | 80–130 | 120–170 |

Prices are rough: M5Stack announced US$99 (Lite) and US$149 (full) after a Kickstarter that
started at US$59/US$89, and one EU reseller listed it at €169.95 as a pre-order in December
2026. Availability is still limited.

Setup notes:

- Put its **USB switch in Host mode**: an internal hub then powers its USB-A and USB-C
  ports, so both radios plug in directly, with no OTG hub. (In device mode those ports are off.)
- Use M5Stack's own Linux image for the board and run [`install.sh`](../install.sh) on it
  (setup B). The ready-made DietPi image (setup A) is built for standard Raspberry Pi boards
  and hasn't been tested on the CardputerZero.
- It has Bluetooth LE 4.2, so the Bluetooth setup (G, `install.sh --with-ble`) also works if
  you'd rather not run cables.
- The bridge uses 30–60 MB of RAM, so the 512 MB is plenty even with the screen running.

## Any old PC or laptop

Any x86_64 or arm64 Linux machine works with `install.sh`, which is the cheapest option if you
already have one running 24/7.

## ESP32 bridge board (setups D and F)

The third board only runs the bridge; it talks to the two radios over UART wires (D) or
Bluetooth (F), so it **doesn't need a LoRa radio**. A plain ESP32-S3 board or an M5Stack
ESP32-S3 device is the better choice: cheaper, no antenna to worry about, and no second
transmitter next to your radios. The wired sketch (D) is built for ESP32-S3. The Bluetooth
sketch (F) also builds for classic ESP32, ESP32-C3 and ESP32-C6 boards (for example M5Stack
Atom Lite, Core, Stamp C3 or NanoC6); the ESP32-S2 **can't** be used because it has no
Bluetooth. ESP32-S3 boards are recommended for both.

The Bluetooth bridge (F) can also run on an **nRF52840** board instead of an ESP32: a plain
Seeed XIAO nRF52840 (no LoRa needed, about US$10–15), or a Heltec Mesh Node T1 / T114 whose
radio then sits unused. See [nrf52840.md](nrf52840.md).

| Board | Why | US$ | CA$ | £ | € |
|---|---|---|---|---|---|
| M5Stack AtomS3 Lite | tiny, cased, USB-C, button and RGB LED; nothing to solder | 8–12 | 12–18 | 8–12 | 9–14 |
| M5Stack AtomS3 / AtomS3R | as above with a small screen | 14–20 | 20–30 | 13–18 | 15–22 |
| Espressif ESP32-S3-DevKitC-1 | the reference board; every pin broken out | 15–20 | 20–28 | 14–20 | 15–22 |
| Seeed XIAO ESP32S3 (board alone, no LoRa) | thumbnail-sized, cheap | 7–10 | 10–15 | 7–10 | 8–12 |
| M5Stack Cardputer / Cardputer ADV (ESP32-S3, not the CardputerZero) | pocket keyboard and screen, battery; Bluetooth version (F) | 30–45 | 40–65 | 28–40 | 30–45 |
| M5Stack Atom Lite (classic ESP32) / Stamp C3 / NanoC6 | Bluetooth version (F) only; cheapest cased option | 6–10 | 8–15 | 6–10 | 6–12 |
| M5Stack CoreS3 | cased, screen, battery; if you want a display | 50–65 | 70–90 | 45–60 | 50–65 |

For the wired version (D) pick a board with two free UARTs on reachable pins (DevKitC or
XIAO are easiest; AtomS3 exposes enough pins on its header and Grove port). For the Bluetooth
version (F) any of these works with no wiring at all. A spare LoRa board such as a Heltec V3
also works, but its radio sits unused. See [esp32.md](esp32.md) and [esp32-ble.md](esp32-ble.md).

## Antennas and placement

- Use antennas tuned for your band (915 MHz or 868 MHz); the small stock springs work for testing.
- Keep the two antennas at least 50 cm to 1 m apart, ideally one higher than the other. When
  one radio transmits at full power right next to the other, the second radio can miss packets.
- Never power a LoRa board without its antenna attached; it can damage the radio.
