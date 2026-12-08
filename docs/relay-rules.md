# Relay rules (the spec every version follows)

meshbridge has several implementations: the Python bridge (Pi, Linux, Docker), the ESP32
sketch, and the phone app. They must behave the same, so that relayed messages are recognised
across versions and two bridges on the same meshes never loop. **This page is the reference.**
If you change a rule, change it here first, then in every implementation, and add a test.

| Version | Where the rules live |
|---|---|
| Python bridge | `bridge/meshbridge.py`: `Bridge.on_mc_channel`, `Bridge.on_mt_text`, `Bridge.should_drop`, `split_utf8`, `clean`; passthrough: `Bridge.passthrough_drop` |
| ESP32 sketch | `esp32/meshbridge_esp32/meshbridge_esp32.ino`: `onMeshCoreChannelText`, `onMeshtasticPacket`, `shouldDrop`, `sanitize` |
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
| 4 | Same source + same sender + same normalised text within `dedupe_seconds` (600) → drop | repeats and re-deliveries |
| 5 | Sender has sent `sender_limit_per_min` (6) messages in the last 60 s → drop | flood protection |
| 6 | (MeshCore, at start-up) messages queued while the bridge was offline → drop, unless `relay_backlog = true` | no replay bursts after a restart |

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
- at most **9 parts**; if more would be needed, the 9th part ends with `…` and the rest is dropped.

The ESP32 sketch **truncates** to the budget instead of splitting (on a UTF-8 character boundary).

## 6. Sending

- One transmission per `send_gap_*` seconds per radio (MeshCore 3 s, Meshtastic 2 s, minimum 1 s).
- Outgoing queues are bounded (Python 50, ESP32 8 per direction). When full, new messages are
  dropped, never blocked.
- Meshtastic: broadcast (`to = 0xFFFFFFFF`) on the paired channel slot, no ACK requested.
- MeshCore: channel message (`CMD_SEND_CHANNEL_TXT_MSG`) on the paired slot.

## 7. Configuration limits

Numbers outside these ranges are clamped (and logged). The two tags must be non-empty and
different, or the bridge refuses to start.

| Setting | Range |
|---|---|
| `max_bytes_meshcore` | 40–160 |
| `max_bytes_meshtastic` | 40–228 |
| `send_gap_meshcore`, `send_gap_meshtastic` | 1–60 s |
| `dedupe_seconds` | 0–86400 |
| `max_name_chars` | 4–40 |
| `sender_limit_per_min` | 0–60 (0 = off) |
| channel slots | 0–7 |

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
| 8 | `sender_limit_per_min` per original sender, `passthrough_limit_per_min` per direction → drop | airtime |

A passed channel pair is not also relayed as text. Before a DM goes to the other radio, that
radio is given the sender's public key with `AdminMessage.add_contact` if it doesn't know it (it
accepts a DM only if it knows both ends). The packet keeps its hop limit; the receiving radio
puts it on its mesh unchanged.
