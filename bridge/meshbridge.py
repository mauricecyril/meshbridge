#!/usr/bin/env python3
"""
meshbridge: two-way text bridge between two meshes. Two modes:

  meshcore-meshtastic (default): a MeshCore mesh and a Meshtastic mesh.
      Hardware: one MeshCore companion radio and one Meshtastic radio.
      MeshCore needs the *USB Serial Companion* firmware for USB or the
      *BLE Companion* firmware for Bluetooth.
  meshtastic-meshtastic: two Meshtastic meshes that cannot hear each other,
      for example one on the LongFast preset and one on LongTurbo (or on
      different frequency slots). Hardware: two Meshtastic radios, "A" and "B".

Each radio is connected over USB serial or over Bluetooth LE (set per radio in
the config; USB and Bluetooth can be mixed).

Channel messages heard on one mesh are re-sent on the mapped channel of the
other mesh, prefixed with the original sender's name. Loops are prevented by
(1) ignoring our own nodes (both of them), (2) ignoring text that carries a
bridge tag, and (3) dropping the same sender repeating the same text within a
few minutes (in Meshtastic-to-Meshtastic mode also when the same node is heard
on both meshes).

On any radio disconnect the process exits with code 1 so systemd restarts it.
"""
from __future__ import annotations

import argparse
import asyncio
import glob
import hashlib
import logging
import os
import signal
import sys
import time
from collections import OrderedDict

try:
    import tomllib  # Python 3.11+
except ModuleNotFoundError:  # pragma: no cover
    import tomli as tomllib  # type: ignore

log = logging.getLogger("meshbridge")

MODE_MC_MT = "meshcore-meshtastic"
MODE_MT_MT = "meshtastic-meshtastic"

DEFAULTS = {
    "meshcore": {"transport": "serial", "port": "auto", "baud": 115200, "ble_address": "", "ble_pin": ""},
    "meshtastic": {"transport": "serial", "port": "auto", "ble_address": ""},
    "meshtastic_b": {"transport": "serial", "port": "auto", "ble_address": ""},  # 2nd radio, Meshtastic-to-Meshtastic
    "bridge": {
        "mode": MODE_MC_MT,             # or "meshtastic-meshtastic"
        "tag": "",                      # optional extra tag to treat as "already relayed"
        "tag_from_meshcore": "[MC]",    # added to messages going INTO Meshtastic
        "tag_from_meshtastic": "[MT]",  # added to messages going INTO MeshCore
        "tag_from_meshtastic_a": "[MTA]",  # Meshtastic-to-Meshtastic: added to messages from radio A (into B)
        "tag_from_meshtastic_b": "[MTB]",  # Meshtastic-to-Meshtastic: added to messages from radio B (into A)
        "meshtastic_name": "short",     # "short" or "long" sender name
        "max_bytes_meshcore": 130,      # MeshCore channel text limit (~160 incl. node name)
        "max_bytes_meshtastic": 200,    # Meshtastic text limit is ~228 bytes
        "send_gap_meshcore": 3.0,       # seconds between MeshCore sends (airtime)
        "send_gap_meshtastic": 2.0,     # seconds between Meshtastic sends
        "dedupe_seconds": 600,
        "relay_backlog": False,         # relay MeshCore messages queued while the bridge was offline
        "ignore_prefixes": [],          # drop texts starting with any of these (e.g. bot commands)
        "max_name_chars": 20,           # sender names are cut to this length
        "sender_limit_per_min": 6,      # per-sender flood limit (0 = off)
        "queue_size": 50,               # messages waiting per radio; more are dropped
        "max_parts": 9,                 # long text is split into at most this many parts
        "log_messages": False,          # True = log message text at INFO (ends up in the journal)
        # Meshtastic-to-Meshtastic only: forward the original encrypted packets
        # of channels that have the same name and key on both radios (and
        # direct messages), instead of re-sending their text with a tag.
        "passthrough": False,
        "passthrough_dms": True,        # with passthrough: also forward encrypted direct messages
        "passthrough_limit_per_min": 20,  # packets a minute, per direction
    },
    "channels": [{"meshcore": 0, "meshtastic": 0, "direction": "both"}],
}

# What a [[channels]] entry links, and the directions it may name, per mode.
_CHANNEL_KEYS = {MODE_MC_MT: ("meshcore", "meshtastic"), MODE_MT_MT: ("meshtastic", "meshtastic_b")}
_DIRECTIONS = {MODE_MC_MT: ("both", "mc_to_mt", "mt_to_mc"), MODE_MT_MT: ("both", "a_to_b", "b_to_a")}
_SLOT_MAX = {"meshcore": 7, "meshtastic": 7, "meshtastic_b": 7}


# --------------------------------------------------------------------------- config

def load_config(path: str | None) -> dict:
    cfg = {k: (v.copy() if isinstance(v, dict) else list(v)) for k, v in DEFAULTS.items()}
    if path and os.path.exists(path):
        with open(path, "rb") as f:
            user = tomllib.load(f)
        for key, val in user.items():
            if isinstance(val, dict) and isinstance(cfg.get(key), dict):
                cfg[key].update(val)
            else:
                cfg[key] = val
        log.info("Loaded config %s", path)
    else:
        log.warning("No config file found (%s); using defaults", path)
    if not isinstance(cfg["channels"], list) or not all(isinstance(m, dict) for m in cfg["channels"]):
        raise SystemExit("[[channels]] must be a list of tables (see config.example.toml)")
    for radio in ("meshcore", "meshtastic", "meshtastic_b", "bridge"):
        if not isinstance(cfg[radio], dict):
            raise SystemExit(f"[{radio}] must be a table")
    mode = cfg["bridge"].get("mode", MODE_MC_MT)
    if mode not in _CHANNEL_KEYS:
        raise SystemExit(f'[bridge] mode must be "{MODE_MC_MT}" or "{MODE_MT_MT}", got {mode!r}')
    if mode == MODE_MT_MT and cfg["channels"] == DEFAULTS["channels"]:
        # No [[channels]] given: primary channel to primary channel.
        cfg["channels"] = [{"meshtastic": 0, "meshtastic_b": 0, "direction": "both"}]
    cfg["channels"] = [dict(m) for m in cfg["channels"]]
    keys = _CHANNEL_KEYS[mode]
    for m in cfg["channels"]:
        m.setdefault("direction", "both")
        if m["direction"] not in _DIRECTIONS[mode]:
            raise SystemExit(f"Bad direction {m['direction']!r} in channel map "
                             f"(use {', '.join(_DIRECTIONS[mode])} in {mode} mode)")
        for side in keys:
            if not isinstance(m.get(side), int) or not 0 <= m[side] <= _SLOT_MAX[side]:
                raise SystemExit(f"Channel map needs {side} = 0..{_SLOT_MAX[side]}, got {m.get(side)!r}"
                                 + (" (in meshtastic-meshtastic mode each [[channels]] block has "
                                    "meshtastic = and meshtastic_b =)" if mode == MODE_MT_MT else ""))
    radios = ("meshtastic", "meshtastic_b") if mode == MODE_MT_MT else ("meshcore", "meshtastic")
    for radio in radios:
        r = cfg[radio]
        if r["transport"] not in ("serial", "ble"):
            raise SystemExit(f'[{radio}] transport must be "serial" or "ble"')
        if r["transport"] == "ble" and not r.get("ble_address"):
            raise SystemExit(f"[{radio}] ble_address is required for Bluetooth (run --scan-ble to find it)")
    validate_bridge(cfg["bridge"])
    return cfg


# Safe ranges: values outside are clamped, so a typo can't disable loop
# protection or flood the airwaves. A negative number (or true / false) is a
# mistake, not a request for "as low as possible": it is replaced by the
# default, so "-5" can't turn the flood limit off (0 = off must be written).
_LIMITS = {
    "max_bytes_meshcore": (40, 160),
    "max_bytes_meshtastic": (40, 228),
    "send_gap_meshcore": (1.0, 60.0),
    "send_gap_meshtastic": (1.0, 60.0),
    "dedupe_seconds": (0, 86400),
    "max_name_chars": (4, 40),
    "sender_limit_per_min": (0, 60),
    "passthrough_limit_per_min": (1, 120),
    "queue_size": (5, 200),
    "max_parts": (1, 9),
}

# Allowed but risky: (test, why). Logged as a warning at start-up; the same
# advice is in README.md ("Settings") and the phone app.
_RISKY = {
    "sender_limit_per_min": [
        (lambda v: v == 0, "no per-sender limit: one person (or a stuck node) can fill the queue "
                           "and the other mesh's airtime; recommended 6"),
        (lambda v: v > 20, "one sender can take most of the airtime on the other mesh; recommended 6"),
    ],
    "dedupe_seconds": [
        (lambda v: v == 0, "duplicate suppression is off: repeats and re-deliveries are relayed every time; "
                           "recommended 600"),
        (lambda v: 0 < v < 60, "repeats more than a minute apart are relayed again; recommended 600"),
    ],
    "send_gap_meshcore": [(lambda v: v < 3, "less than 3 s between transmissions can congest a MeshCore mesh")],
    "send_gap_meshtastic": [(lambda v: v < 2, "less than 2 s between transmissions can congest a Meshtastic mesh")],
    "max_bytes_meshcore": [(lambda v: v > 130, "MeshCore cuts channel text at 160 bytes including the bridge "
                                               "radio's name; the bridge lowers this when the name is long")],
    "max_bytes_meshtastic": [(lambda v: v > 200, "close to Meshtastic's limit: some apps and radios may drop it")],
    "passthrough_limit_per_min": [(lambda v: v > 40, "positions and telemetry cross too: a busy mesh can crowd "
                                                     "the other one; recommended 20")],
    "queue_size": [(lambda v: v > 100, "a long queue can keep sending for minutes after a burst")],
    "max_parts": [(lambda v: v < 3, "long messages lose their end (marked with …)")],
}


def validate_bridge(b: dict):
    for key, (lo, hi) in _LIMITS.items():
        default = DEFAULTS["bridge"][key]
        raw = b[key]
        if isinstance(raw, bool):
            raise SystemExit(f"[bridge] {key} must be a number, not {str(raw).lower()}")
        try:
            val = type(default)(raw)
        except (TypeError, ValueError):
            raise SystemExit(f"[bridge] {key} must be a number")
        if val < 0:
            log.warning("[bridge] %s=%s is negative, using the default %s", key, raw, default)
            val = default
        clamped = min(max(val, lo), hi)
        if clamped != val:
            log.warning("[bridge] %s=%s out of range (%s-%s), using %s", key, val, lo, hi, clamped)
        b[key] = clamped
        for risky, why in _RISKY.get(key, ()):
            if risky(clamped):
                log.warning("[bridge] %s=%s: %s", key, clamped, why)
    tag_keys = ("tag_from_meshcore", "tag_from_meshtastic", "tag_from_meshtastic_a", "tag_from_meshtastic_b")
    for key in tag_keys:
        b[key] = str(b[key]).strip()
        if len(b[key].encode()) > 16:
            raise SystemExit(f"{key} must be at most 16 bytes")
    # The pair of tags the chosen mode uses must be non-empty and different.
    k1, k2 = tag_keys[2:] if b.get("mode", MODE_MC_MT) == MODE_MT_MT else tag_keys[:2]
    if not b[k1] or not b[k2] or b[k1] == b[k2]:
        raise SystemExit(f"{k1} and {k2} must be non-empty and different (they are what stops relay loops)")
    standard = {"tag_from_meshcore": "[MC]", "tag_from_meshtastic": "[MT]",
                "tag_from_meshtastic_a": "[MTA]", "tag_from_meshtastic_b": "[MTB]"}
    for key in (k1, k2):
        if b[key] != standard[key]:
            log.warning("[bridge] %s=%r: other bridges only recognise their own tags; give every bridge on these "
                        "meshes the same tags, or their relays can be copied back and forth", key, b[key])
        if len(b[key]) < 2:
            log.warning("[bridge] %s=%r: a one-character tag also appears in ordinary messages, which are then "
                        "not relayed", key, b[key])
    if b["meshtastic_name"] not in ("short", "long"):
        raise SystemExit('meshtastic_name must be "short" or "long"')
    if not isinstance(b["ignore_prefixes"], list) or not all(isinstance(p, str) for p in b["ignore_prefixes"]):
        raise SystemExit("ignore_prefixes must be a list of strings")
    if not isinstance(b.get("tag", ""), str):
        raise SystemExit("tag must be a string")
    for key in ("passthrough", "passthrough_dms"):
        if not isinstance(b[key], bool):
            raise SystemExit(f"{key} must be true or false")
    if b["passthrough"] and b.get("mode", MODE_MC_MT) != MODE_MT_MT:
        log.warning("[bridge] passthrough only works in meshtastic-meshtastic mode; ignored")
        b["passthrough"] = False


# --------------------------------------------------------------------------- helpers

def _pack(text: str, budget: int) -> list[str]:
    chunks, cur = [], ""
    for word in text.split(" "):
        cand = f"{cur} {word}" if cur else word
        if len(cand.encode()) <= budget:
            cur = cand
            continue
        if cur:
            chunks.append(cur)
        while len(word.encode()) > budget:  # word longer than budget: hard-cut it
            cut = budget
            while len(word[:cut].encode()) > budget:
                cut -= 1
            chunks.append(word[:cut])
            word = word[cut:]
        cur = word
    if cur:
        chunks.append(cur)
    return chunks


def split_utf8(text: str, limit: int, max_parts: int = 9) -> list[str]:
    """Split text into chunks of at most `limit` UTF-8 bytes, on word boundaries
    where possible, with (i/n) markers. At most `max_parts` chunks are sent;
    anything beyond is cut and ends with an ellipsis (protects airtime)."""
    if len(text.encode()) <= limit:
        return [text]
    reserve = len(f" ({max_parts}/{max_parts})")
    chunks = _pack(text, max(limit - reserve, 8))
    if len(chunks) > max_parts:
        chunks = chunks[:max_parts]
        last, budget = chunks[-1], max(limit - reserve, 8)
        while last and len((last + "…").encode()) > budget:
            last = last[:-1]
        chunks[-1] = last + "…"
    n = len(chunks)
    return [f"{c} ({i}/{n})" for i, c in enumerate(chunks, 1)]


def relay_parts(tag: str, sender: str, body: str, limit: int, max_parts: int = 9) -> list[str]:
    """Formats "<tag> <sender>: <body>" in parts of at most `limit` UTF-8 bytes.
    Every part starts with the tag and sender, so a later part heard by any
    bridge is still recognised as a relay (loop protection) and readers see
    who wrote it. The header takes at most half the budget."""
    head = f"{tag} {sender}: "
    while len(head.encode()) > limit // 2 and sender:
        sender = sender[:-1]
        head = f"{tag} {sender.rstrip()}: "
    return [head + p for p in split_utf8(body, limit - len(head.encode()), max_parts)]


class Deduper:
    """Remembers normalised message keys for `ttl` seconds. Bounded: at most
    `max_items` entries, oldest evicted first, so a flood of unique messages
    cannot grow memory without limit."""

    def __init__(self, ttl: float, max_items: int = 2000):
        self.ttl = ttl
        self.max_items = max_items
        self.seen: OrderedDict[str, float] = OrderedDict()

    @staticmethod
    def _key(text: str) -> str:
        # Only a cache key, not security-relevant.
        return hashlib.sha1(" ".join(text.split()).lower().encode("utf-8", "replace"),
                            usedforsecurity=False).hexdigest()

    def _purge(self):
        now = time.monotonic()
        while self.seen:
            k, t = next(iter(self.seen.items()))
            if now - t <= self.ttl and len(self.seen) <= self.max_items:
                break
            self.seen.popitem(last=False)

    def add(self, text: str):
        k = self._key(text)
        self.seen.pop(k, None)
        self.seen[k] = time.monotonic()
        self._purge()

    def __contains__(self, text: str) -> bool:
        self._purge()
        return self._key(text) in self.seen


# Removed from radio text: C0 controls (tab/newline become spaces), DEL, C1
# controls (incl. the 8-bit terminal escape CSI; NEL is whitespace), soft
# hyphen, zero-width, invisible and bidi-control characters. Same list as the
# phone app (mobile/lib/src/core/text.dart) and the ESP32 sanitizeText().
_CTRL = {c: None for c in range(32) if c not in (9, 10, 13)}
_CTRL.update({c: None for c in range(0x7F, 0xA0) if c != 0x85})
_CTRL.update({c: None for c in (0xAD, 0x61C, 0xFEFF)})
_CTRL.update({c: None for c in range(0x200B, 0x2010)})
_CTRL.update({c: None for c in range(0x202A, 0x202F)})
_CTRL.update({c: None for c in range(0x2060, 0x2070)})


def clean(text: str, max_chars: int | None = None) -> str:
    """Remove control / bidi-override characters and collapse whitespace.
    Radio text is untrusted: this stops terminal-escape and spoofing tricks
    in logs and on the other mesh's screens."""
    # Lone surrogates (from a library decoding bad UTF-8 leniently) would make
    # every later .encode() raise: turn them into "?" first.
    text = str(text).encode("utf-8", "replace").decode("utf-8")
    text = " ".join(text.translate(_CTRL).split())
    if max_chars is not None:
        text = text[:max_chars].rstrip()
    return text


class RateLimiter:
    """Sliding one-minute window per key. Memory is bounded: each key keeps at
    most `per_min` timestamps and idle keys are dropped once there are many."""

    MAX_KEYS = 1000

    def __init__(self, per_min: int):
        self.per_min = per_min
        self.hits: dict[str, list[float]] = {}

    def allow(self, key: str) -> bool:
        if self.per_min <= 0:
            return True
        now = time.monotonic()
        h = [t for t in self.hits.get(key, ()) if now - t < 60]
        allowed = len(h) < self.per_min
        if allowed:
            h.append(now)
        self.hits[key] = h
        if len(self.hits) > self.MAX_KEYS:
            self.hits = {k: v for k, v in self.hits.items() if v and now - v[-1] < 60}
            while len(self.hits) > self.MAX_KEYS:  # still too many active senders
                self.hits.pop(next(iter(self.hits)))
        return allowed


def list_serial_ports() -> list[str]:
    # Raw device nodes on purpose: two Heltec V3s can share the same USB serial
    # number, which makes /dev/serial/by-id links collide. Auto-detect probes
    # each port, so plug order and re-plugging do not matter.
    return sorted(glob.glob("/dev/ttyUSB*") + glob.glob("/dev/ttyACM*"))


def sd_notify(msg: str):
    """Minimal systemd notify (READY=1 / WATCHDOG=1) without extra packages."""
    addr = os.environ.get("NOTIFY_SOCKET")
    if not addr:
        return
    import socket
    if addr.startswith("@"):
        addr = "\0" + addr[1:]
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
            sock.connect(addr)
            sock.sendall(msg.encode())
    except OSError:
        pass


def lora_signature(iface) -> tuple | None:
    """The LoRa settings that decide which mesh a Meshtastic radio is on:
    region, preset (or custom modem settings), frequency slot, frequency
    override and primary channel name (which picks the slot when it is 0).
    Two radios with the same signature hear each other. None if unknown."""
    try:
        lora = iface.localNode.localConfig.lora
        chans = iface.localNode.channels or []
        primary = chans[0].settings.name if chans else ""
        modem = (lora.modem_preset,) if lora.use_preset else (lora.bandwidth, lora.spread_factor, lora.coding_rate)
        return (lora.region, bool(lora.use_preset), *modem, lora.channel_num,
                round(float(lora.override_frequency), 3), primary)
    except Exception:
        return None


def describe_lora(iface) -> str:
    """"preset LONG_FAST, region EU_868, frequency slot 0 (auto)" for the log."""
    try:
        from meshtastic.protobuf import config_pb2
        lora = iface.localNode.localConfig.lora
        lc = config_pb2.Config.LoRaConfig
        modem = (f"preset {lc.ModemPreset.Name(lora.modem_preset)}" if lora.use_preset
                 else f"custom modem (bw {lora.bandwidth}, sf {lora.spread_factor})")
        slot = f"frequency slot {lora.channel_num}" if lora.channel_num else "frequency slot auto"
        return f"{modem}, region {lc.RegionCode.Name(lora.region)}, {slot}"
    except Exception:
        return "LoRa settings unknown"


# --------------------------------------------------------------------------- encrypted passthrough
#
# Meshtastic firmware does not let a client send a packet under another node's
# number: it rewrites "from", so a re-sent encrypted packet could no longer be
# decrypted (the nonce includes the sender and packet id). What it does allow
# is MQTT through the client ("client proxy"): a radio hands the client every
# packet it hears as the original encrypted bytes in a ServiceEnvelope, and
# puts an envelope it gets back onto its mesh unchanged (same sender, packet id,
# channel hash and hop limit), marked "via MQTT". The bridge plays the MQTT
# broker for its two radios and passes envelopes from one to the other. It never
# sees the keys or the text: end devices decrypt the packets themselves.

MQTT_PROXY_ADDRESS = "127.0.0.1"  # never contacted; a private address lets every packet be uplinked
PKI_CHANNEL_ID = "PKI"            # channel id of encrypted direct messages in an envelope


# Display names the firmware gives each modem preset (DisplayFormatters.cpp).
# VERY_LONG_SLOW (2) and any preset this table does not know get "", which
# never matches a channel, so such a slot is simply not passed through.
PRESET_NAMES = {0: "LongFast", 1: "LongSlow", 3: "MediumSlow", 4: "MediumFast",
                5: "ShortSlow", 6: "ShortFast", 7: "LongMod", 8: "ShortTurbo",
                9: "LongTurbo"}


def preset_channel_name(lora) -> str:
    """The name the firmware uses for a primary channel with no name of its own:
    the preset's display name ("LongFast", "LongMod", ...), or "Custom"."""
    try:
        if not lora.use_preset:
            return "Custom"
        return PRESET_NAMES.get(int(lora.modem_preset), "")
    except Exception:
        return ""


def channel_identity(iface, slot: int) -> tuple[str, bytes] | None:
    """(channel id, key) of an enabled channel slot, or None. Two channels with
    the same id and key are the same channel to Meshtastic: same channel hash,
    so a packet sent on one is decrypted by the other."""
    try:
        from meshtastic.protobuf import channel_pb2
        node = iface.localNode
        ch = next((c for c in (node.channels or []) if c.index == slot), None)
        if ch is None or ch.role == channel_pb2.Channel.Role.DISABLED:
            return None
        name = ch.settings.name or preset_channel_name(node.localConfig.lora)
        return (name, bytes(ch.settings.psk)) if name else None
    except Exception:
        return None


def parse_envelope(topic: str, data: bytes):
    """The MeshPacket of an encrypted MQTT envelope, with its channel id and
    gateway id, or None for anything else (map reports, JSON, plaintext)."""
    if "/2/e/" not in (topic or ""):
        return None
    try:
        from meshtastic.protobuf import mqtt_pb2
        env = mqtt_pb2.ServiceEnvelope()
        env.ParseFromString(bytes(data))
    except Exception:
        return None
    if not env.HasField("packet") or env.packet.WhichOneof("payload_variant") != "encrypted":
        return None
    return env


def _node_by_num(iface, num):
    try:
        return (iface.nodesByNum or {}).get(num)
    except Exception:
        return None


def passthrough_changes(iface, uplink: set[int], downlink: set[int]) -> tuple[list[str], str | None]:
    """What a radio still needs for passthrough: MQTT through the client, with
    encrypted envelopes; MQTT packets not ignored; uplink / downlink on the
    given channel slots. Edits the interface's copy of the settings and
    returns (what changed, conflict). Nothing is written to the radio here."""
    node = iface.localNode
    mqtt = node.moduleConfig.mqtt
    if mqtt.enabled and not mqtt.proxy_to_client_enabled:
        return [], ("its MQTT module talks to a server over its own network connection; turn MQTT off "
                    "on that radio (or turn on \"proxy to client\")")
    changes = []
    want = {"enabled": True, "proxy_to_client_enabled": True, "encryption_enabled": True,
            "json_enabled": False, "map_reporting_enabled": False, "address": MQTT_PROXY_ADDRESS}
    for field, value in want.items():
        if getattr(mqtt, field) != value:
            setattr(mqtt, field, value)
            if "mqtt" not in changes:
                changes.append("mqtt")
    lora = node.localConfig.lora
    if lora.ignore_mqtt:
        lora.ignore_mqtt = False
        changes.append("lora")
    for slot in sorted(uplink | downlink):
        ch = next((c for c in (node.channels or []) if c.index == slot), None)
        if ch is None:
            continue
        changed = False
        if slot in uplink and not ch.settings.uplink_enabled:
            ch.settings.uplink_enabled = changed = True
        if slot in downlink and not ch.settings.downlink_enabled:
            ch.settings.downlink_enabled = changed = True
        if changed:
            changes.append(f"channel {slot}")
    return changes, None


def write_passthrough_settings(iface, changes: list[str]):
    """Writes the settings passthrough_changes() edited, in one transaction
    (the radio restarts once at the end)."""
    node = iface.localNode
    node.beginSettingsTransaction()
    for change in changes:
        if change in ("mqtt", "lora"):
            node.writeConfig(change)
        else:
            node.writeChannel(int(change.split()[1]))
    node.commitSettingsTransaction()


def send_envelope(iface, topic: str, data: bytes):
    """Gives an MQTT envelope to a radio as if from its MQTT server."""
    from meshtastic.protobuf import mesh_pb2
    msg = mesh_pb2.ToRadio()
    msg.mqttClientProxyMessage.topic = topic
    msg.mqttClientProxyMessage.data = data
    iface._sendToRadio(msg)


def add_contact(iface, num: int, user: dict) -> bool:
    """Adds a node (with its public key) to a radio's node list, so the radio
    accepts direct messages between it and its own mesh."""
    try:
        from google.protobuf import json_format
        from meshtastic.protobuf import admin_pb2, mesh_pb2
        u = json_format.ParseDict({k: v for k, v in user.items() if k != "raw"}, mesh_pb2.User(),
                                  ignore_unknown_fields=True)
        if not u.public_key:
            return False
        msg = admin_pb2.AdminMessage()
        msg.add_contact.node_num = num
        msg.add_contact.user.CopyFrom(u)
        iface.localNode._sendAdmin(msg)
        return True
    except Exception as e:
        log.warning("Could not add node !%08x to a radio's node list: %s", num, e)
        return False


# --------------------------------------------------------------------------- bridge

class Bridge:
    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.b = cfg["bridge"]
        self.loop: asyncio.AbstractEventLoop | None = None
        self.mc = None            # meshcore.MeshCore
        self.mt = None            # meshtastic SerialInterface
        self.mt_my_num = None
        self.mc_port = self.mt_port = ""
        self.mc_my_name = ""
        # Meshtastic-to-Meshtastic mode: self.mt is radio A, self.mt_b radio B.
        self.mode = self.b.get("mode", MODE_MC_MT)
        self.mt_mt = self.mode == MODE_MT_MT
        self.mt_b = None
        self.mt_b_my_num = None
        self.mt_b_port = ""
        qsize = int(self.b.get("queue_size", 50))
        self.to_mc: asyncio.Queue = asyncio.Queue(maxsize=qsize)
        self.to_mt: asyncio.Queue = asyncio.Queue(maxsize=qsize)
        self.to_mt_b: asyncio.Queue = asyncio.Queue(maxsize=qsize)
        self.dedupe = Deduper(self.b["dedupe_seconds"])
        self.limiter = RateLimiter(int(self.b["sender_limit_per_min"]))
        self.stop = asyncio.Event()
        self._tasks: set[asyncio.Task] = set()  # strong refs so tasks aren't garbage-collected
        self.exit_code = 0
        self.mc_to_mt: dict[int, int] = {}
        self.mt_to_mc: dict[int, int] = {}
        self.a_to_b: dict[int, int] = {}
        self.b_to_a: dict[int, int] = {}
        if self.mt_mt:
            self.a_to_b = {m["meshtastic"]: m["meshtastic_b"] for m in cfg["channels"]
                           if m["direction"] in ("both", "a_to_b")}
            self.b_to_a = {m["meshtastic_b"]: m["meshtastic"] for m in cfg["channels"]
                           if m["direction"] in ("both", "b_to_a")}
        else:
            self.mc_to_mt = {m["meshcore"]: m["meshtastic"] for m in cfg["channels"]
                             if m["direction"] in ("both", "mc_to_mt")}
            self.mt_to_mc = {m["meshtastic"]: m["meshcore"] for m in cfg["channels"]
                             if m["direction"] in ("both", "mt_to_mc")}
        # Every bridge tag counts in both modes, so text that already crossed
        # any meshbridge (of either kind) is never relayed again.
        tags = [self.b["tag_from_meshcore"], self.b["tag_from_meshtastic"], self.b["tag_from_meshtastic_a"],
                self.b["tag_from_meshtastic_b"], self.b.get("tag", "")]
        self.tags = [t for t in tags if t]
        # Encrypted passthrough (Meshtastic-to-Meshtastic): per side ("a" =
        # heard by radio A, going to B), the channel ids passed through and
        # the source slots whose text relay that replaces.
        self.passthrough = self.mt_mt and bool(self.b["passthrough"])
        self.pt_ids: dict[str, set[str]] = {"a": set(), "b": set()}
        self.pt_slots: dict[str, set[int]] = {"a": set(), "b": set()}
        self.pt_dms = False
        self.pt_seen = Deduper(max(float(self.b["dedupe_seconds"]), 600.0))
        self.pt_sender_limit = RateLimiter(int(self.b["sender_limit_per_min"]))
        self.pt_dir_limit = RateLimiter(int(self.b["passthrough_limit_per_min"]))
        self.pt_contacts: dict[str, set[int]] = {"a": set(), "b": set()}  # nodes we added to a radio's list
        self.pt_count = {"a": 0, "b": 0}

    # ---------------------------------------------------------------- startup

    async def connect_meshcore(self, port: str):
        from meshcore import MeshCore, EventType
        c = self.cfg["meshcore"]
        if c["transport"] == "ble":
            port = f"BLE {c['ble_address']}"
            mc = await asyncio.wait_for(
                MeshCore.create_ble(address=c["ble_address"], pin=str(c.get("ble_pin") or "") or None), 60)
        else:
            mc = await MeshCore.create_serial(port, int(c["baud"]))
        if mc is None:
            raise RuntimeError(f"No MeshCore companion answered on {port}")
        self.mc = mc
        self.mc_my_name = (mc.self_info or {}).get("name", "")
        log.info("MeshCore connected on %s as %r", port, self.mc_my_name)
        # The firmware sends "NodeName: text" and silently cuts the whole thing
        # at 160 bytes (MAX_TEXT_LEN), so leave room for our own node name.
        budget = max(40, min(int(self.b["max_bytes_meshcore"]), 160 - len(self.mc_my_name.encode()) - 2))
        if budget != self.b["max_bytes_meshcore"]:
            log.info("MeshCore text budget %d bytes (node name is %d bytes)", budget, len(self.mc_my_name.encode()))
        self.b["max_bytes_meshcore"] = budget
        if not self.b["relay_backlog"]:
            # Skip messages the radio queued while the bridge was down, so a
            # restart doesn't replay an old burst onto the other mesh. This is
            # done before subscribing, so the handler never sees them.
            skipped = 0
            for _ in range(500):
                res = await mc.commands.get_msg(timeout=5)
                if res is None or res.type not in (EventType.CHANNEL_MSG_RECV, EventType.CONTACT_MSG_RECV,
                                                   EventType.CHANNEL_DATA_RECV):
                    break
                skipped += 1
            if skipped:
                log.info("Skipped %d MeshCore message(s) queued while offline", skipped)
        mc.subscribe(EventType.CHANNEL_MSG_RECV, self.on_mc_channel)
        mc.subscribe(EventType.DISCONNECTED, self.on_mc_disconnect)
        await mc.start_auto_message_fetching()
        for idx in self.mc_to_mt:
            try:
                info = await mc.commands.get_channel(idx)
                log.info("MeshCore channel %s: %s", idx, getattr(info, "payload", {}).get("channel_name", "?"))
            except Exception:  # informational only
                pass

    def connect_meshtastic(self, port: str, which: str = "meshtastic"):
        """Connects the Meshtastic radio of config section `which`:
        "meshtastic" (radio A, or the only one) or "meshtastic_b" (radio B)."""
        from pubsub import pub
        # Subscribe before connecting: packets that arrive while the second
        # radio is still connecting are ignored by on_mt_text (unknown radio).
        pub.subscribe(self.on_mt_text, "meshtastic.receive.text")
        pub.subscribe(self.on_mt_lost, "meshtastic.connection.lost")
        if self.passthrough:
            pub.subscribe(self.on_mqtt_proxy, "meshtastic.mqttclientproxymessage")
        c = self.cfg[which]
        if c["transport"] == "ble":
            import meshtastic.ble_interface
            port = f"BLE {c['ble_address']}"
            iface = meshtastic.ble_interface.BLEInterface(address=c["ble_address"])
        else:
            import meshtastic.serial_interface
            iface = meshtastic.serial_interface.SerialInterface(devPath=port)
        info = iface.getMyNodeInfo() or {}
        num = info.get("num")
        if which == "meshtastic_b":
            self.mt_b, self.mt_b_my_num = iface, num
        else:
            self.mt, self.mt_my_num = iface, num
        name = (info.get("user") or {}).get("longName", "?")
        label = {"meshtastic": "Meshtastic A" if self.mt_mt else "Meshtastic", "meshtastic_b": "Meshtastic B"}[which]
        log.info("%s connected on %s as %r (!%08x)%s", label, port, name, num or 0,
                 f", {describe_lora(iface)}" if self.mt_mt else "")
        return iface

    def check_different_meshes(self):
        """Meshtastic-to-Meshtastic: refuse to bridge two radios that are on
        the same preset and frequency slot. They would both hear every
        message, and the bridge would copy each one onto the mesh it came
        from. Skipped if a radio's settings cannot be read."""
        a, b = lora_signature(self.mt), lora_signature(self.mt_b)
        if a is not None and a == b:
            raise RuntimeError("Both Meshtastic radios use the same LoRa preset, region, frequency slot and primary "
                               "channel, so they are on the same mesh and there is nothing to bridge. Set radio B "
                               "to another preset (e.g. LongTurbo) or frequency slot; see docs/meshtastic-to-meshtastic.md")

    def detect_ports_mt_mt(self) -> tuple[str, str]:
        """Meshtastic-to-Meshtastic: resolve 'auto' ports for radios A and B.
        With two auto ports, A is the first serial device in name order and B
        the next one; pin the ports in the config to choose."""
        ports_cfg = []
        for which in ("meshtastic", "meshtastic_b"):
            c = self.cfg[which]
            ports_cfg.append("" if c["transport"] == "ble" else c["port"])
        if "auto" not in ports_cfg:
            return ports_cfg[0], ports_cfg[1]
        ports = list_serial_ports()
        log.info("Auto-detecting radios on: %s", ", ".join(ports) or "(none)")
        taken = {os.path.realpath(p) for p in ports_cfg if p and p != "auto"}
        free = [p for p in ports if os.path.realpath(p) not in taken]
        for i, p in enumerate(ports_cfg):
            if p == "auto":
                if not free:
                    raise RuntimeError("Need a USB serial device for each Meshtastic radio; found %d" % len(ports))
                ports_cfg[i] = free.pop(0)
        log.info("Meshtastic A=%s  Meshtastic B=%s", ports_cfg[0] or "BLE", ports_cfg[1] or "BLE")
        return ports_cfg[0], ports_cfg[1]

    async def detect_ports(self) -> tuple[str, str]:
        """Resolve 'auto' ports: the port that answers the MeshCore companion
        protocol is MeshCore, the other one is Meshtastic."""
        mc_ble = self.cfg["meshcore"]["transport"] == "ble"
        mt_ble = self.cfg["meshtastic"]["transport"] == "ble"
        # Bluetooth radios have no serial port; use "" for them.
        mc_port = "" if mc_ble else self.cfg["meshcore"]["port"]
        mt_port = "" if mt_ble else self.cfg["meshtastic"]["port"]
        if mc_port != "auto" and mt_port != "auto":
            return mc_port, mt_port
        ports = list_serial_ports()
        log.info("Auto-detecting radios on: %s", ", ".join(ports) or "(none)")
        needed = (mc_port == "auto") + (mt_port == "auto")
        if len(ports) < needed:
            raise RuntimeError("Need %d USB serial device(s); found %d" % (needed, len(ports)))
        from meshcore import MeshCore
        if mc_port == "auto":
            for p in ports:
                if mt_port and os.path.realpath(p) == os.path.realpath(mt_port):
                    continue
                log.info("Probing %s for MeshCore…", p)
                try:
                    mc = await asyncio.wait_for(MeshCore.create_serial(p, int(self.cfg["meshcore"]["baud"])), 30)
                except Exception as e:
                    log.debug("probe %s: %s", p, e)
                    mc = None
                if mc:
                    await mc.disconnect()
                    mc_port = p
                    break
            if mc_port == "auto":
                raise RuntimeError("No MeshCore companion found. Is it flashed with 'USB Serial Companion' firmware?")
            await asyncio.sleep(2)
        if mt_port == "auto":
            others = [p for p in ports if os.path.realpath(p) != os.path.realpath(mc_port)]
            if not others:
                raise RuntimeError("No second serial device for Meshtastic")
            mt_port = others[0]
        log.info("MeshCore=%s  Meshtastic=%s", mc_port, mt_port)
        return mc_port, mt_port

    # ---------------------------------------------------------------- filters

    def should_drop(self, text: str, sender_key: str = "") -> str | None:
        if not text:
            return "empty"
        if any(t in text for t in self.tags):
            return "carries bridge tag"
        if any(text.startswith(p) for p in self.b["ignore_prefixes"]):
            return "ignored prefix"
        if f"{sender_key}|{text}" in self.dedupe:
            return "duplicate"
        if sender_key and not self.limiter.allow(sender_key):
            return "sender rate limit"
        return None

    # ---------------------------------------------------------------- MeshCore -> Meshtastic

    async def on_mc_channel(self, event):
        p = event.payload or {}
        idx, raw = p.get("channel_idx"), str(p.get("text", ""))
        if idx not in self.mc_to_mt:
            return
        # MeshCore channel text arrives as "Sender: body"
        sender, _, body = raw.partition(": ")
        if not body:
            sender, body = "?", raw
        if self.mc_my_name and sender == self.mc_my_name:
            return
        sender = clean(sender, self.b["max_name_chars"]) or "?"
        body = clean(body)
        why = self.should_drop(body, "mc:" + sender)
        if why:
            log.debug("MC ch%s <%s> dropped (%s)", idx, sender, why)
            return
        self.dedupe.add(f"mc:{sender}|{body}")
        out = f"{self.b['tag_from_meshcore']} {sender}: {body}"
        self._log_relay(f"MC ch{idx} -> MT ch{self.mc_to_mt[idx]}", out)
        for part in relay_parts(self.b["tag_from_meshcore"], sender, body, self.b["max_bytes_meshtastic"],
                                int(self.b.get("max_parts", 9))):
            await self._enqueue(self.to_mt, (self.mc_to_mt[idx], part))

    def on_mc_disconnect(self, event):
        log.error("MeshCore disconnected")
        self.fail()

    # ---------------------------------------------------------------- Meshtastic -> MeshCore

    def on_mt_text(self, packet, interface):  # runs in meshtastic's thread
        try:
            if self.mt_mt:
                # Which radio heard it decides the direction. A radio that is
                # not (yet) one of ours: ignore.
                if interface is not None and interface is self.mt_b:
                    side, targets = "b", self.b_to_a
                elif interface is not None and interface is self.mt:
                    side, targets = "a", self.a_to_b
                else:
                    return
            else:
                side, targets = "a", self.mt_to_mc
            # Our own nodes: in Meshtastic-to-Meshtastic mode, either radio.
            if packet.get("from") in (self.mt_my_num, self.mt_b_my_num) and packet.get("from") is not None:
                return
            if packet.get("to") != 0xFFFFFFFF and packet.get("toId") != "^all":
                return  # direct message to the bridge node, not a channel broadcast
            ch = packet.get("channel", 0)
            if ch not in targets:
                return
            if self.mt_mt and packet.get("viaMqtt"):
                return  # came over MQTT: another bridge's passthrough (or ours), or an MQTT gateway
            if self.passthrough and ch in self.pt_slots[side]:
                return  # this channel crosses as the original encrypted packets
            text = clean((packet.get("decoded") or {}).get("text", ""))
            node = (interface.nodes or {}).get(packet.get("fromId") or "", {})
            user = node.get("user") or {}
            if self.b["meshtastic_name"] == "long":
                sender = user.get("longName") or user.get("shortName")
            else:
                sender = user.get("shortName") or user.get("longName")
            sender = clean(sender or packet.get("fromId") or "?", self.b["max_name_chars"]) or "?"
            # The same key on both Meshtastic radios: a node heard on both
            # meshes (they overlap somewhere) is relayed once, not echoed back.
            key = "mt:" + str(packet.get("from"))
            self.loop.call_soon_threadsafe(self._spawn, self._mt_relay(side, ch, sender, text, key))
        except Exception:
            log.exception("error handling Meshtastic packet")

    async def _mt_relay(self, side: str, ch: int, sender: str, text: str, key: str = ""):
        if self.mt_mt:
            src, dst = ("MT-A", "MT-B") if side == "a" else ("MT-B", "MT-A")
            tag = self.b["tag_from_meshtastic_a" if side == "a" else "tag_from_meshtastic_b"]
            q = self.to_mt_b if side == "a" else self.to_mt
            dest = (self.a_to_b if side == "a" else self.b_to_a)[ch]
            limit = self.b["max_bytes_meshtastic"]
        else:
            src, dst, tag, q = "MT", "MC", self.b["tag_from_meshtastic"], self.to_mc
            dest, limit = self.mt_to_mc[ch], self.b["max_bytes_meshcore"]
        why = self.should_drop(text, key)
        if why:
            log.debug("%s ch%s <%s> dropped (%s)", src, ch, sender, why)
            return
        self.dedupe.add(f"{key}|{text}")
        self._log_relay(f"{src} ch{ch} -> {dst} ch{dest}", f"{tag} {sender}: {text}")
        for part in relay_parts(tag, sender, text, limit, int(self.b.get("max_parts", 9))):
            await self._enqueue(q, (dest, part))

    def _spawn(self, coro):
        task = asyncio.ensure_future(coro)
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)

    def _log_relay(self, direction: str, text: str):
        if self.b["log_messages"]:
            log.info("%s: %s", direction, text)
        else:
            log.info("%s (%d bytes)", direction, len(text.encode()))
            log.debug("%s: %s", direction, text)

    def on_mt_lost(self, interface=None):
        log.error("Meshtastic connection lost")
        if self.loop:
            self.loop.call_soon_threadsafe(self.fail)

    # ---------------------------------------------------------------- encrypted passthrough

    def plan_passthrough(self) -> dict[str, tuple[set[int], set[int]]]:
        """Decides which [[channels]] pairs pass through encrypted: those whose
        two slots hold the same channel (name and key). Fills pt_ids / pt_slots
        and returns, per radio, the slots that need uplink and downlink on."""
        need: dict[str, tuple[set[int], set[int]]] = {"a": (set(), set()), "b": (set(), set())}
        for m in self.cfg["channels"]:
            sa, sb = m["meshtastic"], m["meshtastic_b"]
            ia, ib = channel_identity(self.mt, sa), channel_identity(self.mt_b, sb)
            if ia is None or ia != ib:
                log.info("Channels A%d / B%d: not the same name and key on both radios; "
                         "their messages cross as tagged text", sa, sb)
                continue
            for side, src, dst in (("a", sa, sb), ("b", sb, sa)):
                if m["direction"] in ("both", "a_to_b" if side == "a" else "b_to_a"):
                    self.pt_ids[side].add(ia[0])
                    self.pt_slots[side].add(src)
                    need[side][0].add(src)                      # source radio: uplink
                    need["b" if side == "a" else "a"][1].add(dst)  # other radio: downlink
            log.info("Channels A%d / B%d (%s): same name and key on both meshes, passed through encrypted",
                     sa, sb, clean(ia[0], 40))
        self.pt_dms = bool(self.b["passthrough_dms"])
        if self.pt_dms:
            # The firmware hands over direct messages only if some channel has
            # uplink on, and takes them only if some channel has downlink on.
            for up, down in need.values():
                if not up:
                    up.add(0)
                if not down:
                    down.add(0)
        return need

    def _passthrough_off(self, why: str):
        log.error("Encrypted passthrough is off: %s. Text relay continues.", why)
        self.passthrough = self.pt_dms = False
        self.pt_ids = {"a": set(), "b": set()}
        self.pt_slots = {"a": set(), "b": set()}

    def setup_passthrough(self):
        """Checks both radios' settings for passthrough and writes what is
        missing (once). Writing restarts the radios, so the bridge then exits
        and systemd starts it again."""
        need = self.plan_passthrough()
        if not any(self.pt_ids.values()) and not self.pt_dms:
            self._passthrough_off("no channel pair has the same name and key on both radios")
            return
        pending = []
        for side, iface, label in (("a", self.mt, "A"), ("b", self.mt_b, "B")):
            changes, conflict = passthrough_changes(iface, *need[side])
            if conflict:
                self._passthrough_off(f"Meshtastic {label}: {conflict}")
                return
            if changes:
                pending.append((iface, label, changes))
        if not pending:
            log.info("Encrypted passthrough on (channels A -> B: %s; B -> A: %s; direct messages: %s)",
                     ", ".join(sorted(self.pt_ids["a"])) or "none", ", ".join(sorted(self.pt_ids["b"])) or "none",
                     "yes" if self.pt_dms else "no")
            return
        marker = os.path.join(os.environ.get("STATE_DIRECTORY") or os.path.expanduser("~"),
                              "passthrough-setup-%08x-%08x" % (self.mt_my_num or 0, self.mt_b_my_num or 0))
        try:
            recent = time.time() - os.path.getmtime(marker) < 900
        except OSError:
            recent = False
        if recent:
            self._passthrough_off("the radios were set up for it a few minutes ago, but their settings "
                                  "did not stick (" + "; ".join(f"{l}: {', '.join(c)}" for _, l, c in pending) + ")")
            return
        try:
            with open(marker, "w"):
                pass
        except OSError:
            log.warning("Could not write %s; a radio that refuses the settings may be set up again on every start",
                        marker)
        for iface, label, changes in pending:
            log.warning("Meshtastic %s: turning on what encrypted passthrough needs (%s)", label, ", ".join(changes))
            write_passthrough_settings(iface, changes)
        raise RuntimeError("The radios were set up for encrypted passthrough and restart now. The bridge starts "
                           "again by itself under systemd (otherwise run it again in a minute).")

    def _is_local(self, side: str, num) -> bool:
        """Whether node `num` is on the mesh of radio `side` ("a"/"b"): heard
        over the air there, not only via MQTT or added by us."""
        iface = self.mt if side == "a" else self.mt_b
        node = _node_by_num(iface, num)
        return bool(node and node.get("user") and not node.get("viaMqtt") and num not in self.pt_contacts[side])

    def passthrough_drop(self, side: str, env) -> str | None:
        """Why an envelope from radio `side` is not passed on (None = pass)."""
        p = env.packet
        frm, ours = getattr(p, "from"), (self.mt_my_num, self.mt_b_my_num)
        other = "b" if side == "a" else "a"
        if frm in ours:
            return "from one of the bridge's radios"
        if p.via_mqtt:
            return "came via MQTT"
        src_num = self.mt_my_num if side == "a" else self.mt_b_my_num
        if src_num is None or env.gateway_id != "!%08x" % src_num:
            return "not from the radio itself"
        key = f"{frm}:{p.id}"
        if key in self.pt_seen:
            return "duplicate"
        if env.channel_id == PKI_CHANNEL_ID:
            if not self.pt_dms:
                return "direct messages are not passed through"
            if p.to in ours or p.to == 0xFFFFFFFF:
                return "not a direct message to someone else"
            if not self._is_local(other, p.to) or self._is_local(side, p.to):
                return "recipient is not on the other mesh"
        elif env.channel_id not in self.pt_ids[side]:
            return "channel is not passed through"
        if not self.pt_sender_limit.allow(f"pt:{frm}"):
            return "sender rate limit"
        if not self.pt_dir_limit.allow(side):
            return "passthrough limit"
        self.pt_seen.add(key)
        return None

    def on_mqtt_proxy(self, proxymessage, interface):  # runs in meshtastic's thread
        try:
            if not self.passthrough:
                return
            if interface is not None and interface is self.mt:
                side = "a"
            elif interface is not None and interface is self.mt_b:
                side = "b"
            else:
                return
            env = parse_envelope(proxymessage.topic, proxymessage.data)
            if env is None:
                return
            p = env.packet
            why = self.passthrough_drop(side, env)
            src, dst = ("MT-A", "MT-B") if side == "a" else ("MT-B", "MT-A")
            what = "DM" if env.channel_id == PKI_CHANNEL_ID else "channel " + clean(env.channel_id, 40)
            if why:
                log.debug("PT %s %s !%08x#%08x dropped (%s)", src, what, getattr(p, "from"), p.id, why)
                return
            log.debug("PT %s -> %s %s !%08x#%08x (%d bytes)", src, dst, what, getattr(p, "from"), p.id,
                      len(p.encrypted))
            self.loop.call_soon_threadsafe(self._spawn, self._pt_forward(side, env, proxymessage.topic,
                                                                         bytes(proxymessage.data)))
        except Exception:
            log.exception("error handling a Meshtastic MQTT proxy message")

    async def _pt_forward(self, side: str, env, topic: str, data: bytes):
        other = "b" if side == "a" else "a"
        if env.channel_id == PKI_CHANNEL_ID:
            # The receiving radio takes a direct message only if it knows both
            # ends. The recipient is on its mesh; the sender may be new to it.
            frm = getattr(env.packet, "from")
            if not await asyncio.to_thread(self._ensure_contact, side, other, frm):
                log.debug("PT DM from !%08x dropped (its public key is unknown)", frm)
                return
        self.pt_count[side] += 1
        await self._enqueue(self.to_mt_b if side == "a" else self.to_mt, ("raw", topic, data))

    def _ensure_contact(self, src_side: str, dst_side: str, num: int) -> bool:
        dst = self.mt if dst_side == "a" else self.mt_b
        known = _node_by_num(dst, num)
        if num in self.pt_contacts[dst_side] or ((known or {}).get("user") or {}).get("publicKey"):
            return True
        if len(self.pt_contacts[dst_side]) >= 500:
            return False
        src = self.mt if src_side == "a" else self.mt_b
        user = (_node_by_num(src, num) or {}).get("user") or {}
        if not user.get("publicKey") or not add_contact(dst, num, user):
            return False
        self.pt_contacts[dst_side].add(num)
        log.info("Added node !%08x to Meshtastic %s's node list (for direct messages)", num, dst_side.upper())
        return True

    # ---------------------------------------------------------------- senders

    async def _enqueue(self, q: asyncio.Queue, item):
        try:
            q.put_nowait(item)
        except asyncio.QueueFull:
            log.warning("queue full, dropping message")

    async def mc_sender(self):
        from meshcore import EventType
        while True:
            ch, text = await self.to_mc.get()
            try:
                res = await self.mc.commands.send_chan_msg(ch, text)
                if res.type == EventType.ERROR:
                    log.error("MeshCore send failed: %s", res.payload)
            except Exception:
                log.exception("MeshCore send failed")
            await asyncio.sleep(self.b["send_gap_meshcore"])

    async def mt_sender(self, which: str = "a"):
        q = self.to_mt_b if which == "b" else self.to_mt
        while True:
            item = await q.get()
            iface = self.mt_b if which == "b" else self.mt
            try:
                if item[0] == "raw":  # encrypted passthrough: hand the envelope to the radio
                    await asyncio.to_thread(send_envelope, iface, item[1], item[2])
                else:
                    ch, text = item
                    await asyncio.to_thread(iface.sendText, text, channelIndex=ch, wantAck=False)
            except Exception:
                log.exception("Meshtastic send failed")
            await asyncio.sleep(self.b["send_gap_meshtastic"])

    # ---------------------------------------------------------------- health

    async def health(self):
        """Every 30 s confirm both radios still answer; pet the systemd watchdog
        only when they do. Any failure ends the process so systemd restarts it
        and auto-detect finds the boards again (also after re-plugging)."""
        misses = rounds = 0
        while not self.stop.is_set():
            rounds += 1
            if self.passthrough and rounds % 30 == 0 and any(self.pt_count.values()):
                log.info("Encrypted passthrough, last 15 min: %d packet(s) A -> B, %d B -> A",
                         self.pt_count["a"], self.pt_count["b"])
                self.pt_count = {"a": 0, "b": 0}
            ok = True
            for path in (self.mc_port, self.mt_port, self.mt_b_port):
                if path and not os.path.exists(path):
                    log.error("%s disappeared (unplugged?)", path)
                    ok = False
            if ok and not self.mt_mt:
                from meshcore import EventType
                try:
                    res = await asyncio.wait_for(self.mc.commands.get_bat(), 15)
                    if res is None or res.type == EventType.ERROR:
                        raise RuntimeError(getattr(res, "payload", "no reply"))
                except Exception as e:
                    log.warning("MeshCore health check failed: %s", e)
                    ok = False
            for name, iface in (("Meshtastic", self.mt), ("Meshtastic B", self.mt_b if self.mt_mt else None)):
                if not ok or iface is None:
                    continue
                try:
                    if not iface.isConnected.is_set():
                        raise RuntimeError("not connected")
                    await asyncio.to_thread(iface.sendHeartbeat)
                except Exception as e:
                    log.warning("%s health check failed: %s", name, e)
                    ok = False
            misses = 0 if ok else misses + 1
            if misses >= 2:
                log.error("Radio unhealthy twice in a row; restarting")
                self.fail()
                return
            if ok:
                sd_notify("WATCHDOG=1")
            await asyncio.sleep(30)

    # ---------------------------------------------------------------- lifecycle

    def fail(self):
        self.exit_code = 1
        self.stop.set()

    async def run(self) -> int:
        self.loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            self.loop.add_signal_handler(sig, self.stop.set)
        if self.mt_mt:
            self.mt_port, self.mt_b_port = self.detect_ports_mt_mt()
            await asyncio.to_thread(self.connect_meshtastic, self.mt_port, "meshtastic")
            await asyncio.to_thread(self.connect_meshtastic, self.mt_b_port, "meshtastic_b")
            if self.mt_my_num is not None and self.mt_my_num == self.mt_b_my_num:
                raise RuntimeError("[meshtastic] and [meshtastic_b] point at the same radio")
            self.check_different_meshes()
            if self.passthrough:
                await asyncio.to_thread(self.setup_passthrough)
            tasks = [asyncio.create_task(self.mt_sender("a")), asyncio.create_task(self.mt_sender("b"))]
        else:
            mc_port, mt_port = await self.detect_ports()
            self.mc_port, self.mt_port = mc_port, mt_port
            await self.connect_meshcore(mc_port)
            await asyncio.to_thread(self.connect_meshtastic, mt_port)
            tasks = [asyncio.create_task(self.mc_sender()), asyncio.create_task(self.mt_sender())]
        log.info("Bridge running (%s). Channel map: %s", self.mode, self.cfg["channels"])
        sd_notify("READY=1")
        tasks.append(asyncio.create_task(self.health()))
        await self.stop.wait()
        for t in tasks:
            t.cancel()
        for closer in (getattr(self.mt, "close", None), getattr(self.mt_b, "close", None)):
            try:
                if closer:
                    closer()
            except Exception:
                pass
        try:
            if self.mc:
                await self.mc.disconnect()
        except Exception:
            pass
        return self.exit_code


def _print_mt_channels(mt, label: str, key: str):
    from meshtastic.protobuf import channel_pb2
    print(f"{label}: {describe_lora(mt)}")
    for ch in (mt.localNode.channels or []):
        if ch.role == channel_pb2.Channel.Role.DISABLED:
            continue
        name = clean(ch.settings.name, 40) or "(primary, preset name)"
        role = "primary" if ch.role == channel_pb2.Channel.Role.PRIMARY else "secondary"
        print(f"  {key} = {ch.index}   {name}  [{role}]")


async def _open_meshtastic(cfg: dict, which: str, port: str):
    if cfg[which]["transport"] == "ble":
        import meshtastic.ble_interface
        port = f"BLE {cfg[which]['ble_address']}"
        mt = await asyncio.to_thread(meshtastic.ble_interface.BLEInterface, address=cfg[which]["ble_address"])
    else:
        import meshtastic.serial_interface
        mt = await asyncio.to_thread(meshtastic.serial_interface.SerialInterface, devPath=port)
    return mt, port


async def list_channels(cfg: dict) -> int:
    """Print the channel slots of both radios, to help fill in [[channels]].
    Stop the service first: only one program can use a serial port."""
    b = Bridge(cfg)
    if b.mt_mt:
        a_port, b_port = b.detect_ports_mt_mt()
        for which, port, label in (("meshtastic", a_port, "Meshtastic A"), ("meshtastic_b", b_port, "Meshtastic B")):
            mt, port = await _open_meshtastic(cfg, which, port)
            _print_mt_channels(mt, f"{label} ({port})", which)
            mt.close()
        return 0
    mc_port, mt_port = await b.detect_ports()
    from meshcore import MeshCore, EventType
    c = cfg["meshcore"]
    if c["transport"] == "ble":
        mc_port = f"BLE {c['ble_address']}"
        mc = await MeshCore.create_ble(address=c["ble_address"], pin=str(c.get("ble_pin") or "") or None)
    else:
        mc = await MeshCore.create_serial(mc_port, int(c["baud"]))
    if mc is None:
        raise RuntimeError(f"No MeshCore companion answered on {mc_port}")
    print(f"MeshCore ({mc_port}):")
    for idx in range(8):
        res = await mc.commands.get_channel(idx)
        if res is None or res.type == EventType.ERROR:
            break
        name = clean((res.payload or {}).get("channel_name", ""), 40)
        if name:
            print(f"  meshcore = {idx}   {name}")
    await mc.disconnect()
    mt, mt_port = await _open_meshtastic(cfg, "meshtastic", mt_port)
    _print_mt_channels(mt, f"Meshtastic ({mt_port})", "meshtastic")
    mt.close()
    return 0


MESHTASTIC_BLE_SERVICE = "6ba1b218-15a8-461f-9fa8-5dcae273eafd"
MESHCORE_BLE_SERVICE = "6e400001-b5a3-f393-e0a9-e50e24dcca9e"  # Nordic UART service


async def scan_ble(seconds: float = 10.0) -> int:
    """List nearby Meshtastic and MeshCore radios with their Bluetooth addresses."""
    from bleak import BleakScanner
    print(f"Scanning for {seconds:.0f} s… (radios must have Bluetooth on and not be connected to a phone)")
    found = await BleakScanner.discover(timeout=seconds, return_adv=True)
    rows = []
    for addr, (dev, adv) in found.items():
        uuids = {u.lower() for u in (adv.service_uuids or [])}
        name = clean(adv.local_name or dev.name or "", 40)
        if MESHTASTIC_BLE_SERVICE in uuids:
            kind = "meshtastic"
        elif MESHCORE_BLE_SERVICE in uuids and name.startswith("MeshCore"):
            kind = "meshcore"
        else:
            continue
        rows.append((kind, addr, name, adv.rssi))
    if not rows:
        print("No Meshtastic or MeshCore radios found.")
        return 1
    for kind, addr, name, rssi in sorted(rows):
        print(f"  [{kind}]  ble_address = \"{addr}\"   # {name}, signal {rssi} dBm")
    return 0


def main():
    ap = argparse.ArgumentParser(description="MeshCore <-> Meshtastic (or Meshtastic <-> Meshtastic) bridge")
    ap.add_argument("-c", "--config", default=os.environ.get("MESHBRIDGE_CONFIG", "/etc/meshbridge/config.toml"))
    ap.add_argument("-v", "--verbose", action="store_true")
    ap.add_argument("--list-ports", action="store_true", help="show serial devices and exit")
    ap.add_argument("--scan-ble", action="store_true", help="list nearby radios with their Bluetooth addresses and exit")
    ap.add_argument("--list-channels", action="store_true",
                    help="show the channel slots on both radios and exit (stop the service first)")
    args = ap.parse_args()
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    if not args.verbose:
        logging.getLogger("meshcore").setLevel(logging.WARNING)
        logging.getLogger("meshtastic").setLevel(logging.WARNING)
    if args.list_ports:
        print("\n".join(list_serial_ports()) or "no serial devices found")
        return 0
    if args.scan_ble:
        return asyncio.run(scan_ble())
    cfg = load_config(args.config)
    try:
        if args.list_channels:
            return asyncio.run(list_channels(cfg))
        return asyncio.run(Bridge(cfg).run())
    except Exception as e:
        log.error("fatal: %s", e)
        return 1


if __name__ == "__main__":
    sys.exit(main())
