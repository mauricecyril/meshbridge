# Relay rules (the spec every version follows)

meshbridge has several implementations: the Python bridge (Pi, Linux, Docker), the ESP32
sketch, and the phone app. They must behave the same, so that relayed messages are recognised
across versions and two bridges on the same meshes never loop. **This page is the reference.**
If you change a rule, change it here first, then in every implementation, and add a test.

| Version | Where the rules live |
|---|---|
| Python bridge | `bridge/meshbridge.py`: `Bridge.on_mc_channel`, `Bridge.on_mt_text`, `Bridge.should_drop`, `split_utf8`, `clean`; passthrough: `Bridge.passthrough_drop` |
| Bridge board (ESP32 / nRF52840, Bluetooth) | `esp32/meshbridge_ble/bridge.cpp`: `accept`, `relayFromMeshCore`, `relayFromMeshtastic`; limits and settings: `bridge_logic.h` (`SenderLimiter`, `Deduper`), `settings.h` (`TUNABLES`) |
| ESP32 sketch (wired) | `esp32/meshbridge_esp32/meshbridge_esp32.ino`: `onMeshCoreChannelText`, `onMeshtasticPacket`, `accept`, `sanitize` |
| Phone app | `mobile/lib/` (see `mobile/README.md`, "How it works") |

Two modes use the same rules: **MeshCore ⇄ Meshtastic** (the default, described below) and
**Meshtastic ⇄ Meshtastic** (two Meshtastic radios "A" and "B" on meshes that can't hear each
other; see [section 9](#9-meshtastic-to-meshtastic-mode)). The wired ESP32 sketch has only the
first.

## 1. What is eligible

A message is relayed only if **all** of these are true:

1. It is a **text message on a channel** (a broadcast).
   - MeshCore: a channel message event (`CHANNEL_MSG_RECV`, frame codes `0x08` / `0x11`).
     Contact (direct) messages are never relayed.
   - Meshtastic: `portnum == TEXT_MESSAGE_APP (1)` and `to == 0xFFFFFFFF` (broadcast).
     Anything addressed to a single node is a DM and is never relayed.
2. Its channel slot is listed in a **channel pair** for that direction
   (`both`, `mc_to_mt` or `mt_to_mc`). Unlisted channels are never relayed.
3. It was **not sent by the bridge's own radio** (MeshCore: the sender name equals our node
   name; Meshtastic: `from` equals our node number).

## 2. Drop rules (checked in this order)

| # | Rule | Why |
|---|---|---|
| 1 | Empty after cleaning → drop | nothing to say |
| 2 | Text contains either tag (`[MC]` or `[MT]` by default) → drop | it was already relayed by a bridge: loop protection |
| 3 | Text starts with an `ignore_prefixes` entry → drop | keep bot commands local |
| 4 | Same source + same sender + same normalised text within `dedupe_seconds` (600; 0 = off) → drop | repeats and re-deliveries |
| 5 | Sender has had `sender_limit_per_min` (6; 0 = off) messages relayed in the last minute → drop. A message dropped here is not remembered by rule 4, so it can be sent again later | flood protection |
| 6 | (MeshCore, at start-up) messages queued while the bridge was offline → drop, unless `relay_backlog = true` | no replay bursts after a restart |

The per-sender limit counts per source mesh and sender (MeshCore: the sender name; Meshtastic:
the node number). The Python bridge and the app use a sliding 60 s window; the firmware uses a
fixed one-minute window per sender (32 senders tracked; a new sender takes the slot whose minute
started longest ago), which can let through up to twice the limit across a window boundary.

"Normalised" means: whitespace collapsed to single spaces, lower-cased. The dedupe key includes
the source mesh and the sender, so two different people both saying "ok" are both relayed.

## 3. Cleaning (before the drop rules)

- Remove ASCII control characters except tab, newline and carriage return, DEL, and the C1
  controls U+0080–U+009F (except NEL U+0085, a line break); then collapse all whitespace
  (including line breaks) to single spaces and trim.
- Remove Unicode bidi controls U+202A–U+202E and U+2066–U+2069, zero-width and direction marks
  U+200B–U+200F, U+2060–U+206F (word joiner, invisible operators, deprecated format
  characters), the soft hyphen U+00AD, the Arabic letter mark U+061C and the BOM U+FEFF.
- Invalid UTF-8 never survives: the ESP32 code turns each invalid byte into `?` (and drops a
  character cut off at the end); the Python bridge and app replace lone surrogates.
- Cut sender names to `max_name_chars` (20) characters.

## 4. Output format

```
<tag> <sender>: <text>
```

- Tag: `[MC]` on messages going **into Meshtastic** (they came from MeshCore), `[MT]` on
  messages going **into MeshCore**.
- Sender:
  - from MeshCore: the part of the channel text before the first `": "` (MeshCore puts the
    node name there); if there is no `": "`, the sender is `?` and the whole text is the body;
  - from Meshtastic: the node's short name (or long name if `meshtastic_name = "long"`), else
    its node ID like `!a1b2c3d4`.

## 5. Length limits and splitting

| Destination | Budget |
|---|---|
| Meshtastic | `max_bytes_meshtastic` (200, max 228) UTF-8 bytes |
| MeshCore | `min(max_bytes_meshcore (130), 160 − len(our node name in bytes) − 2)`, never below 40 |

The MeshCore firmware sends `"<our node name>: <text>"` and cuts the total at 160 bytes, which
is why our own name length is subtracted.

Python bridge and phone app **split** long text:

- every part starts with the full `<tag> <sender>: ` header (so each part is recognised as a
  relay by any bridge that hears it); the sender is shortened if the header would take more
  than half the budget;
- reserve `len(" (9/9)")` = 6 bytes for the part marker;
- pack whole words into each part; hard-cut a word only if it alone is longer than a part,
  never inside a UTF-8 character;
- append ` (i/n)` to every part;
- at most **9 parts** (Python: `max_parts`, 1–9); if more would be needed, the last part ends
  with `…` and the rest is dropped.

The ESP32 sketch **truncates** to the budget instead of splitting (on a UTF-8 character boundary).

## 6. Sending

- One transmission per `send_gap_*` seconds per radio (MeshCore 3 s, Meshtastic 2 s, minimum 1 s;
  bridge board `gap_mc` / `gap_mt`).
- Outgoing queues are bounded (Python `queue_size`, default 50; app 50; ESP32 8 per direction).
  When full, new messages are dropped, never blocked.
- Meshtastic: broadcast (`to = 0xFFFFFFFF`) on the paired channel slot, no ACK requested.
- MeshCore: channel message (`CMD_SEND_CHANNEL_TXT_MSG`) on the paired slot.

## 7. Configuration limits

Every bridge enforces the same ranges, so no setting can switch off loop protection or remove
the pause between transmissions. Python: numbers outside the range are clamped and logged, a
negative number is replaced by the default (it is a typo, not "off"), and `true`/`false` where a
number belongs stops the bridge. Bridge board and app: out-of-range values are refused when
typed and replaced by the recommended value if found in storage. The two tags of a mode must be
non-empty and different, or the Python bridge refuses to start (board and app refuse the change).
Recommended values and the warnings each bridge shows: [README, section 8](../README.md#8-all-settings).

| Setting (Python / board `set` name) | Range | Recommended |
|---|---|---|
| `max_bytes_meshcore` / `bytes_mc` | 40–160 | 130 |
| `max_bytes_meshtastic` / `bytes_mt` | 40–228 | 200 |
| `send_gap_meshcore` / `gap_mc`, `send_gap_meshtastic` / `gap_mt` | 1–60 s | 3 s, 2 s |
| `dedupe_seconds` / `dedupe_min` | 0–86400 s / 0–1440 min (0 = off) | 600 s |
| `max_name_chars` / `name_bytes` | 4–40 | 20 |
| `sender_limit_per_min` / `sender_limit` | 0–60 (0 = off) | 6 |
| `passthrough_limit_per_min` / `pt_limit` | 1–120 | 20 |
| `queue_size` (Python only; board 8, app 50) | 5–200 | 50 |
| `max_parts` (Python only; app 9, board cuts) | 1–9 | 9 |
| `hop_limit` (board only; others use the radio's own) | 1–7 | 3 |
| tags (board and app: 2–8 printable characters, no spaces) | the two of a mode different | `[MC]` `[MT]` `[MTA]` `[MTB]` |
| channel slots | 0–7 (MeshCore 0–39) | |

Encrypted passthrough remembers packets for `max(dedupe, 600 s)` on every bridge, whatever the
dedupe setting, so a packet crosses once where the meshes overlap.

## 8. Privacy

- Message text is not logged unless `log_messages = true` (Python) or a debug build (ESP32).
- Nothing is stored between restarts except the configuration.

## 9. Meshtastic-to-Meshtastic mode

Python: `[bridge] mode = "meshtastic-meshtastic"`; bridge board: `mode mt-mt` (or
`BRIDGE_MODE MODE_MT_MT`); phone app: *Meshtastic ⇄ Meshtastic*. Everything above applies, with
these differences:

| | MeshCore ⇄ Meshtastic | Meshtastic ⇄ Meshtastic |
|---|---|---|
| Radios | MeshCore + Meshtastic | Meshtastic A + Meshtastic B |
| Eligible packets | as above | Meshtastic rules (text, broadcast) on **both** radios |
| Own radio (rule 1.3) | MeshCore name / Meshtastic node number | the node number of **either** radio, on both sides |
| Tag into the other mesh | `[MC]` (into Meshtastic), `[MT]` (into MeshCore) | `[MTA]` (from A, into B), `[MTB]` (from B, into A) |
| Tags that cause a drop (rule 2.2) | every bridge tag: `[MC]`, `[MT]`, `[MTA]`, `[MTB]` (and `tag`) | the same |
| Dedupe key (rule 2.4) | source mesh + sender + text | `mt` + sender node number + text, **shared by both radios**: one node heard on both meshes (where they overlap) is relayed once and not copied back |
| Length budget | per destination (above) | `max_bytes_meshtastic` both ways |
| Send gap | 3 s MeshCore / 2 s Meshtastic | `send_gap_meshtastic` on each radio |
| Channel pairs | `meshcore`, `meshtastic` | Python: `meshtastic` (A), `meshtastic_b` (B), directions `a_to_b` / `b_to_a`. Firmware and app store B's slot where the MeshCore slot goes (0-7) and A's in the Meshtastic place; A → B is `mt2mc` (`a2b`), B → A is `mc2mt` (`b2a`) |
| Same mesh twice | – | Python refuses to start when both radios have the same region, preset (or modem settings), frequency slot, frequency override and primary channel name |

Text that already crossed any meshbridge is never relayed again, in either mode, so a chain of
bridges (e.g. MeshCore → LongFast → LongTurbo) carries a message one hop only.

In this mode a text packet that arrived **via MQTT** (`via_mqtt` set) is not relayed as text:
it was put on the mesh by an MQTT gateway or by a bridge's encrypted passthrough (section 10).

## 10. Encrypted passthrough (Meshtastic ⇄ Meshtastic)

Same rules on every bridge that can run Meshtastic ⇄ Meshtastic:

| Bridge | Setting | Code |
|---|---|---|
| Pi / Linux / Docker | `[bridge] passthrough = true`, `passthrough_dms`, `passthrough_limit_per_min` | `bridge/meshbridge.py` |
| Bridge board (ESP32 / nRF52840) | `passthrough off\|channels\|all`, `PASSTHROUGH` in `config.h` | `esp32/meshbridge_ble/bridge_logic.h` (rules), `bridge.cpp` (setup) |
| Phone app (bridging, and remote control of the board) | *Encrypted passthrough* card | `mobile/lib/src/core/passthrough.dart`, `bridge_controller.dart` |

The wired ESP32 sketch is MeshCore ⇄ Meshtastic only and has no passthrough. Instead of re-sending text, the bridge moves the original
encrypted packets between the radios through their MQTT client proxy (`ServiceEnvelope` in
`FromRadio.mqttClientProxyMessage` from one radio, the same bytes in
`ToRadio.mqttClientProxyMessage` to the other). Rules, in order:

| # | Rule | Why |
|---|---|---|
| 1 | Only topics with `/2/e/` and an envelope whose packet is `encrypted` | the bridge never handles plaintext |
| 2 | `from` is either bridge radio → drop | the bridge's own text relays and node info |
| 3 | `via_mqtt` set → drop | already crossed a bridge or a gateway (the firmware also never uplinks these, and the flag travels over the air, so two bridges can't loop) |
| 4 | `gateway_id` is not the radio that sent the envelope → drop | only the radio's own uplink |
| 5 | Same `from` + packet `id` already passed (either direction, `max(dedupe_seconds, 600)` s) → drop | where the meshes overlap, a packet crosses once |
| 6 | Channel id `PKI` (direct message): only if `passthrough_dms`, `to` is a single node that is not a bridge radio, heard over the air on the **other** radio and not on this one | a DM crosses only towards its recipient |
| 7 | Other channel ids: only those of a channel pair (in that direction) whose two slots have the same name and key | the same channel on both meshes; other pairs stay tagged text |
| 8 | `sender_limit_per_min` per original sender, `passthrough_limit_per_min` per direction (board: `sender_limit`, `pt_limit`) → drop | airtime |

A passed channel pair is not also relayed as text. Before a DM goes to the other radio, that
radio is given the sender's public key with `AdminMessage.add_contact` if it doesn't know it (it
accepts a DM only if it knows both ends). The packet keeps its hop limit; the receiving radio
puts it on its mesh unchanged.
