# Bridging two Meshtastic meshes (for example LongFast and LongTurbo)

> ⚠️ **AI-assisted, untested on real radios.** This mode was written with an AI coding
> assistant and checked with automated tests only. Watch both meshes for the first few days.
>
> 🧪 **Unsupported proof of concept.** There is no support: please don't open issues or ask
> for help. Fork it and make it your own (see [CONTRIBUTING.md](../CONTRIBUTING.md)).

meshbridge normally connects a MeshCore mesh to a Meshtastic mesh. It can also connect **two
Meshtastic meshes that can't hear each other**, for example:

- one group on the default **LongFast** preset and another on **LongTurbo** (or MediumFast,
  ShortFast, ...);
- two groups on the **same preset but different frequency slots**;
- two groups whose radios use different regions or custom modem settings.

Radios on different presets or frequencies never hear each other, even side by side. The
bridge uses **two Meshtastic radios**, "**A**" and "**B**", one set up for each mesh, and copies
channel messages between them:

```
Meshtastic app on LongFast (radio A's mesh)     Meshtastic app on LongTurbo (radio B's mesh)
───────────────────────────────────────────     ────────────────────────────────────────────
ANNA:  anyone at the trailhead?            ──►   [MTA] ANNA: anyone at the trailhead?
[MTB] BOB1: yes, by the gate               ◄──   BOB1:  yes, by the gate
```

`[MTA]` means "came from radio A's mesh", `[MTB]` "came from radio B's mesh".

## Contents

1. [What you need](#1-what-you-need)
2. [Set up the two radios](#2-set-up-the-two-radios)
3. [Set up the bridge](#3-set-up-the-bridge) (bridge board, phone app, Pi/Linux)
4. [Which channels are bridged](#4-which-channels-are-bridged)
5. [Check that it works](#5-check-that-it-works)
6. [How loops and echoes are prevented](#6-how-loops-and-echoes-are-prevented)
7. [Troubleshooting](#7-troubleshooting)
8. [Encrypted passthrough: channels and direct messages](#8-encrypted-passthrough-channels-and-direct-messages) (Pi/Linux)

## 1. What you need

| Item | Notes |
|---|---|
| 2 × LoRa radios with **Meshtastic** firmware | any board Meshtastic supports; same band (e.g. both 868 MHz or both 915 MHz) |
| 2 × antennas for your band | never power a LoRa board without its antenna |
| a bridge | one of: a **bridge board** (ESP32 or nRF52840 with the meshbridge firmware), the **phone app**, or a **Raspberry Pi / Linux** computer |

Where the bridge runs:

| Bridge | How it reaches the radios | Meshtastic ⇄ Meshtastic? |
|---|---|---|
| Bridge board (ESP32 / nRF52840, Bluetooth) | Bluetooth | ✅ set it in the phone app's guided setup |
| Phone app (the phone bridges by itself) | Bluetooth | ✅ "What to bridge" on the home screen |
| Raspberry Pi / Linux / Docker | USB or Bluetooth | ✅ `mode = "meshtastic-meshtastic"` in the config |
| Wired ESP32 sketch (UART) | wires | ❌ MeshCore ⇄ Meshtastic only |

## 2. Set up the two radios

Do this in the normal **Meshtastic app**, one radio at a time, before you set up the bridge.

1. **Radio A** joins the first mesh. For the default public mesh: *Settings › LoRa › Modem
   preset › **Long Range - Fast*** (LongFast). Leave the frequency slot at 0 unless your group
   uses another one.
2. **Radio B** joins the second mesh, e.g. *Modem preset › **Long Range - Turbo*** (LongTurbo).
   Use the region, preset, frequency slot and channels that the people on that mesh use.
3. On both: keep **Bluetooth on** and **Wi-Fi off** (Wi-Fi turns Bluetooth off on ESP32
   radios). Easiest pairing: *Settings › Bluetooth › Pairing mode › **Fixed PIN*** (default
   123456).
4. Give the two radios names you can tell apart, e.g. "Bridge LF" and "Bridge LT".
5. **Disconnect both radios from your phone** (or switch the phone's Bluetooth off for a
   moment). A radio talks to only one device at a time, and from now on that is the bridge.

> ❗ The two radios must **not** be on the same preset **and** the same frequency slot (and
> primary channel). Then they are on one mesh, every message would be heard by both, and the
> bridge would only produce copies. The Pi/Linux bridge checks this and refuses to start.

## 3. Set up the bridge

### Bridge board (ESP32 or nRF52840), with the phone app

1. Flash the board as usual ([docs/esp32-ble.md](esp32-ble.md), or
   [docs/nrf52840.md](nrf52840.md)). Firmware from this version on has the new mode.
2. In the phone app: **Bridge board › Guided setup**.
3. Step 3, **What do you want to bridge?**: tap **Meshtastic ⇄ Meshtastic**. The bridge
   restarts and the app reconnects by itself (a few seconds).
4. Step 4: pair **Meshtastic A** (e.g. your LongFast radio). Step 5: pair **Meshtastic B**
   (e.g. your LongTurbo radio). The list only shows Meshtastic radios, and leaves out the one
   you already chose as A.
5. Step 6: keep the usual pair **primary ⇄ primary** (or add others). Step 7: send the test
   message.

Already set up as MeshCore ⇄ Meshtastic? **Bridge board › Bridges … › Switch** does the same.
Switching makes the bridge forget its second radio (the MeshCore one, or radio B) and resets
the channel pairs to primary ⇄ primary.

Without the app, on the USB serial console (115200 baud):

```
mode mt-mt                         switch (the bridge restarts)
scan                               lists nearby radios: "found <address> mt ..."
radio a 48:ca:43:12:34:56 123456   radio A and its PIN
radio b 48:ca:43:65:43:21 123456   radio B and its PIN
chan add 0 0 both                  B slot first, then A slot: primary <-> primary
status                             "hello ... mode=mt-mt", both radios "ready"
test                               a tagged test message into both meshes
```

On the console, `a` / `b` work wherever `mt` / `mc` do, and `a2b` / `b2a` are directions. Status
lines keep the slot names `mt` (radio A) and `mc` (radio B).

Or set it before flashing in `config.h`: `#define BRIDGE_MODE MODE_MT_MT`, with `MT_ADDRESS` /
`MT_PIN` for radio A and `MC_ADDRESS` / `MC_PIN` for radio B. In `DEFAULT_CHANNEL_PAIRS` the
first number is radio B's slot (0-7), the second radio A's.

### Phone app (the phone does the bridging)

1. Home screen › **What to bridge** › **Meshtastic ⇄ Meshtastic**.
2. **Meshtastic radio A** › Choose, then **Meshtastic radio B** › Choose.
3. Check the channel pair (primary ⇄ primary by default), then **Start bridge**.

Android keeps it running in the background. iOS stops it if the app is force-quit. For a
permanent bridge, use a bridge board or a Pi.

### Raspberry Pi / Linux / Docker

In `/etc/meshbridge/config.toml`:

```toml
[bridge]
mode = "meshtastic-meshtastic"
# tag_from_meshtastic_a = "[MTA]"   # in front of messages from radio A (sent into B's mesh)
# tag_from_meshtastic_b = "[MTB]"   # in front of messages from radio B (sent into A's mesh)

[meshtastic]          # radio A, e.g. the LongFast radio
transport = "serial"
port = "/dev/serial/by-path/platform-3f980000.usb-usb-0:1.2:1.0"   # or "auto"

[meshtastic_b]        # radio B, e.g. the LongTurbo radio
transport = "serial"
port = "/dev/serial/by-path/platform-3f980000.usb-usb-0:1.3:1.0"
# transport = "ble"
# ble_address = "Meshtastic_1a2b"   # find it with: meshbridge.py --scan-ble

[[channels]]
meshtastic = 0        # radio A's slot
meshtastic_b = 0      # radio B's slot
direction = "both"    # or "a_to_b" / "b_to_a"
```

With both ports on `"auto"`, radio A is the first USB serial device by name and B the next:
pin the ports (as above, `ls -l /dev/serial/by-path/`) so A and B don't swap after a reboot.
Bluetooth and USB can be mixed. `meshbridge.py --list-channels` shows each radio's preset,
region and channel slots. At start-up the log shows each radio's preset, e.g.
`Meshtastic A connected ... preset LONG_FAST, region EU_868, frequency slot auto`.

## 4. Which channels are bridged

Same rules as the MeshCore bridge: only the channel pairs you list, never direct messages
(unless you turn on [encrypted passthrough](#8-encrypted-passthrough-channels-and-direct-messages)).
Slot 0 is each radio's primary channel.

For a message to reach people on the other mesh, the channel it is sent on there must be one
**they** use: same channel name and key. The default primary channel ("LongFast",
"LongTurbo", ... with the default key) works out of the box: the name follows the preset. For
a private channel, add it with the same name and key on the radio of each mesh, and pair those
slots.

Directions: `both`, A → B only, or B → A only (app: "Meshtastic A → B"; Pi: `a_to_b`;
console: `a2b`).

## 5. Check that it works

1. Bridge board: **Guided setup › Send test message**, or `test` on the console. Each mesh
   gets `[MTB] meshbridge: test message from the bridge` (on A) or `[MTA] ...` (on B).
2. From a phone on radio A's mesh, write on the bridged channel. On radio B's mesh it appears
   as `[MTA] <your short name>: ...`. Then the other way round.
3. Counters: *To Meshtastic A* / *To Meshtastic B* on the bridge screen, or the log lines
   `MT-A ch0 -> MT-B ch0 (... bytes)`.

## 6. How loops and echoes are prevented

Both sides speak Meshtastic, so the bridge is careful not to copy its own output back:

| Protection | What it stops |
|---|---|
| Packets from **either** of the bridge's radios are ignored, on both sides | radio B's relays heard by radio A (or repeated into A's mesh by a node that hears both) |
| Text with any bridge tag (`[MTA]`, `[MTB]`, `[MC]`, `[MT]`) is never relayed | another bridge's relays, and chains of bridges |
| The same sender + same text is relayed once per 10 minutes, **across both radios** | where the meshes overlap (a node heard by both radios), a message is relayed once and not copied back |
| Per-sender limit (6 a minute), a pause between transmissions on each radio (2 s), long text split into at most 9 parts | floods and airtime |
| Direct messages are never relayed as text or logged (with [passthrough](#8-encrypted-passthrough-channels-and-direct-messages) they can cross still encrypted) | privacy |
| Pi/Linux: refuses to start if both radios are on the same preset, slot and primary channel | bridging a mesh to itself |

A message that already crossed one meshbridge (it carries a tag) is not relayed by a second
one. So a chain like MeshCore → LongFast → LongTurbo carries each message one hop only. If you
change the tags, use the same ones on every bridge that can hear each other's meshes.

## 7. Troubleshooting

| Problem | Try |
|---|---|
| Messages appear twice on one mesh | Both radios are on the same mesh (same preset and slot). Change radio B's preset or slot. |
| Nothing arrives on the other mesh | Is the bridged channel one people there use (same name and key)? Is the other radio connected (status / counters)? |
| The wizard has no "Meshtastic ⇄ Meshtastic" option, or says the firmware bridges MeshCore only | Update the bridge firmware (Bridge board › Firmware › Update), then run the guided setup again. |
| The bridge can't see radio B | Bluetooth on, Wi-Fi off, disconnected from every phone, within a few metres of the bridge. |
| Pi log: "Both Meshtastic radios use the same LoRa preset…" | Exactly that: set radio B to another preset or frequency slot. |
| Pi: radios A and B swapped after a reboot | Pin each `port` to a `/dev/serial/by-path/...` link. |

## 8. Encrypted passthrough: channels and direct messages

> Pi / Linux / Docker bridge only for now. ⚠️ Untested on real radios.

Say a group moved from LongFast to LongTurbo but kept their private channel "Club" (same name,
same key), and still have each other's nodes on their phones. With **passthrough** they keep
talking across the two meshes as if nothing had changed: the bridge carries the **original
encrypted packets**, so on the other mesh

- a message in "Club" shows up in "Club", from the real sender, with no `[MTA]` tag;
- a **direct message** reaches its recipient, still end-to-end encrypted;
- positions, node info and telemetry on "Club" cross too.

The bridge never decrypts anything and never needs your keys: the phones on each mesh decrypt
the packets themselves. Anyone who doesn't have the key sees nothing, as before.

### Turn it on

```toml
[bridge]
mode = "meshtastic-meshtastic"
passthrough = true
# passthrough_dms = true            # also pass direct messages (default on)
# passthrough_limit_per_min = 20    # packets a minute in each direction (1-120)

[[channels]]          # each pair that holds the same channel on both radios passes through
meshtastic = 1        # radio A's "Club" slot
meshtastic_b = 1      # radio B's "Club" slot (the slot numbers may differ)
direction = "both"
```

1. Put the shared channel on **both bridge radios** with the same name and key (e.g. share the
   channel QR code / URL from a phone), and list the pair in `[[channels]]`.
2. Start the bridge. On the first start it turns on what the radios need, and both radios
   restart once (the bridge restarts with them under systemd):
   - *MQTT* on, with **Proxy to client** (the radio uses the bridge, never the internet),
     **Encryption** on, JSON off, map reports off, server address `127.0.0.1` (never
     contacted);
   - **Uplink** / **Downlink** on the paired channel slots;
   - LoRa **Ignore MQTT** off.
   A radio whose MQTT is already set up to use its own Wi-Fi is left alone: the log says so and
   the bridge runs with text relay only.
3. The log then shows `Channels A1 / B1 (Club): same name and key on both meshes, passed
   through encrypted` and `Encrypted passthrough on (...)`.

Pairs that are **not** the same channel on both radios stay tagged text, as before. For
example the default primary channels "LongFast" and "LongTurbo" have different names (the
name follows the preset), so they cross as `[MTA] Name: text`. A pair of channels that is the
same on both sides crosses only encrypted, never also as text.

### How it works

Meshtastic doesn't let a connected app or computer send a packet under another node's number:
the radio fills in its own, and then the packet can no longer be decrypted (the sender and
packet id are part of the encryption). What the firmware does support is **MQTT through the
client**: the radio hands every packet it hears on an "uplink" channel to the connected client
as the original encrypted packet, and puts packets it receives back from the client onto its
mesh unchanged (same sender, packet id, channel and hop limit), marked "via MQTT". The bridge
acts as the MQTT server for both radios and hands each radio's packets to the other one.
Nothing goes to the internet.

### Rules

| Rule | Why |
|---|---|
| Only encrypted packets, only on paired channels that are the same channel on both radios | nothing else crosses this way |
| Packets from the bridge's own radios, and packets that already came via MQTT, never cross | loops: the "via MQTT" mark travels with the packet over the air, so a second bridge (or an MQTT gateway) won't send it back |
| A packet (sender + packet id) crosses once | where the meshes overlap, the same packet reaches both radios |
| A direct message crosses only if its recipient was heard over the air on the **other** mesh and not on this one | DMs go only where they are needed |
| 6 packets a minute per sender (`sender_limit_per_min`), 20 a minute each way (`passthrough_limit_per_min`), 2 s between transmissions | airtime: positions and telemetry cross too |

### Direct messages

A Meshtastic radio accepts a direct message from MQTT only if it knows both the sender and the
recipient. The recipient is on its own mesh; the sender is new to it. So before the first DM
from someone, the bridge gives the other radio that person's node (with their public key, from
the radio that heard them). Meshtastic marks such nodes as favourites on the bridge radio, so
they are not forgotten.

The people messaging each other need each other's public key on their phones/nodes, as for any
Meshtastic DM. If they used to be on one mesh, they still have it.

### Limits

- **Hops**: the packet keeps the hop limit it had when the bridge heard it. A message that used
  all its hops to reach the bridge is not repeated on the other mesh.
- **"Ignore MQTT"**: nodes with *LoRa › Ignore MQTT* on drop everything that came through the
  bridge. Phones show passed packets with the MQTT (cloud) mark.
- **Delivery ticks** for DMs may not come back if the acknowledgement travels on a channel that
  is not the same on both meshes; the message itself still arrives.
- **Unknown sender key**: a DM whose sender the bridge's radio has never heard (no node info,
  so no public key) is not passed.
- **Bridge board and phone app**: not yet; they relay text only.
- **To turn it off**, set `passthrough = false`. The radios keep MQTT on (harmless: nothing is
  sent anywhere); turn it off in the Meshtastic app if you use the radios for something else.
