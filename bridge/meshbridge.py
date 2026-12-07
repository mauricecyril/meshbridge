#!/usr/bin/env python3
"""
meshbridge: two-way text bridge between a MeshCore mesh and a Meshtastic mesh.

Hardware: one MeshCore companion radio and one Meshtastic radio. Each one is
connected over USB serial or over Bluetooth LE (set per radio in the config;
USB and Bluetooth can be mixed). MeshCore needs the *USB Serial Companion*
firmware for USB or the *BLE Companion* firmware for Bluetooth.

Channel messages heard on one mesh are re-sent on the mapped channel of the
other mesh, prefixed with the original sender's name. Loops are prevented by
(1) ignoring our own nodes, (2) ignoring text that carries a bridge tag, and
(3) dropping the same sender repeating the same text within a few minutes.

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

DEFAULTS = {
    "meshcore": {"transport": "serial", "port": "auto", "baud": 115200, "ble_address": "", "ble_pin": ""},
    "meshtastic": {"transport": "serial", "port": "auto", "ble_address": ""},
    "bridge": {
        "tag": "",                      # optional extra tag to treat as "already relayed"
        "tag_from_meshcore": "[MC]",    # added to messages going INTO Meshtastic
        "tag_from_meshtastic": "[MT]",  # added to messages going INTO MeshCore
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
        "log_messages": False,          # True = log message text at INFO (ends up in the journal)
    },
    "channels": [{"meshcore": 0, "meshtastic": 0, "direction": "both"}],
}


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
    for radio in ("meshcore", "meshtastic", "bridge"):
        if not isinstance(cfg[radio], dict):
            raise SystemExit(f"[{radio}] must be a table")
    for m in cfg["channels"]:
        m.setdefault("direction", "both")
        if m["direction"] not in ("both", "mc_to_mt", "mt_to_mc"):
            raise SystemExit(f"Bad direction {m['direction']!r} in channel map")
        for side in ("meshcore", "meshtastic"):
            if not isinstance(m.get(side), int) or not 0 <= m[side] <= 7:
                raise SystemExit(f"Channel map needs {side} = 0..7, got {m.get(side)!r}")
    for radio in ("meshcore", "meshtastic"):
        r = cfg[radio]
        if r["transport"] not in ("serial", "ble"):
            raise SystemExit(f'[{radio}] transport must be "serial" or "ble"')
        if r["transport"] == "ble" and not r.get("ble_address"):
            raise SystemExit(f"[{radio}] ble_address is required for Bluetooth (run --scan-ble to find it)")
    validate_bridge(cfg["bridge"])
    return cfg


# Safe ranges: values outside are clamped, so a typo can't disable loop
# protection or flood the airwaves.
_LIMITS = {
    "max_bytes_meshcore": (40, 160),
    "max_bytes_meshtastic": (40, 228),
    "send_gap_meshcore": (1.0, 60.0),
    "send_gap_meshtastic": (1.0, 60.0),
    "dedupe_seconds": (0, 86400),
    "max_name_chars": (4, 40),
    "sender_limit_per_min": (0, 60),
}


def validate_bridge(b: dict):
    for key, (lo, hi) in _LIMITS.items():
        try:
            val = type(DEFAULTS["bridge"][key])(b[key])
        except (TypeError, ValueError):
            raise SystemExit(f"[bridge] {key} must be a number")
        clamped = min(max(val, lo), hi)
        if clamped != val:
            log.warning("[bridge] %s=%s out of range, using %s", key, val, clamped)
        b[key] = clamped
    t1, t2 = str(b["tag_from_meshcore"]).strip(), str(b["tag_from_meshtastic"]).strip()
    if not t1 or not t2 or t1 == t2:
        raise SystemExit("tag_from_meshcore and tag_from_meshtastic must be non-empty and different "
                         "(they are what stops relay loops)")
    if len(t1.encode()) > 16 or len(t2.encode()) > 16:
        raise SystemExit("tag_from_meshcore and tag_from_meshtastic must be at most 16 bytes")
    b["tag_from_meshcore"], b["tag_from_meshtastic"] = t1, t2
    if b["meshtastic_name"] not in ("short", "long"):
        raise SystemExit('meshtastic_name must be "short" or "long"')
    if not isinstance(b["ignore_prefixes"], list) or not all(isinstance(p, str) for p in b["ignore_prefixes"]):
        raise SystemExit("ignore_prefixes must be a list of strings")
    if not isinstance(b.get("tag", ""), str):
        raise SystemExit("tag must be a string")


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


def relay_parts(tag: str, sender: str, body: str, limit: int) -> list[str]:
    """Formats "<tag> <sender>: <body>" in parts of at most `limit` UTF-8 bytes.
    Every part starts with the tag and sender, so a later part heard by any
    bridge is still recognised as a relay (loop protection) and readers see
    who wrote it. The header takes at most half the budget."""
    head = f"{tag} {sender}: "
    while len(head.encode()) > limit // 2 and sender:
        sender = sender[:-1]
        head = f"{tag} {sender.rstrip()}: "
    return [head + p for p in split_utf8(body, limit - len(head.encode()))]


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
        self.to_mc: asyncio.Queue = asyncio.Queue(maxsize=50)
        self.to_mt: asyncio.Queue = asyncio.Queue(maxsize=50)
        self.dedupe = Deduper(self.b["dedupe_seconds"])
        self.limiter = RateLimiter(int(self.b["sender_limit_per_min"]))
        self.stop = asyncio.Event()
        self._tasks: set[asyncio.Task] = set()  # strong refs so tasks aren't garbage-collected
        self.exit_code = 0
        self.mc_to_mt = {m["meshcore"]: m["meshtastic"] for m in cfg["channels"]
                         if m["direction"] in ("both", "mc_to_mt")}
        self.mt_to_mc = {m["meshtastic"]: m["meshcore"] for m in cfg["channels"]
                         if m["direction"] in ("both", "mt_to_mc")}
        tags = [self.b["tag_from_meshcore"], self.b["tag_from_meshtastic"], self.b.get("tag", "")]
        self.tags = [t for t in tags if t]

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

    def connect_meshtastic(self, port: str):
        from pubsub import pub
        c = self.cfg["meshtastic"]
        if c["transport"] == "ble":
            import meshtastic.ble_interface
            port = f"BLE {c['ble_address']}"
            self.mt = meshtastic.ble_interface.BLEInterface(address=c["ble_address"])
        else:
            import meshtastic.serial_interface
            self.mt = meshtastic.serial_interface.SerialInterface(devPath=port)
        info = self.mt.getMyNodeInfo() or {}
        self.mt_my_num = info.get("num")
        name = (info.get("user") or {}).get("longName", "?")
        log.info("Meshtastic connected on %s as %r (!%08x)", port, name, self.mt_my_num or 0)
        pub.subscribe(self.on_mt_text, "meshtastic.receive.text")
        pub.subscribe(self.on_mt_lost, "meshtastic.connection.lost")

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
        for part in relay_parts(self.b["tag_from_meshcore"], sender, body, self.b["max_bytes_meshtastic"]):
            await self._enqueue(self.to_mt, (self.mc_to_mt[idx], part))

    def on_mc_disconnect(self, event):
        log.error("MeshCore disconnected")
        self.fail()

    # ---------------------------------------------------------------- Meshtastic -> MeshCore

    def on_mt_text(self, packet, interface):  # runs in meshtastic's thread
        try:
            if packet.get("from") == self.mt_my_num:
                return
            if packet.get("to") != 0xFFFFFFFF and packet.get("toId") != "^all":
                return  # direct message to the bridge node, not a channel broadcast
            ch = packet.get("channel", 0)
            if ch not in self.mt_to_mc:
                return
            text = clean((packet.get("decoded") or {}).get("text", ""))
            node = (interface.nodes or {}).get(packet.get("fromId") or "", {})
            user = node.get("user") or {}
            if self.b["meshtastic_name"] == "long":
                sender = user.get("longName") or user.get("shortName")
            else:
                sender = user.get("shortName") or user.get("longName")
            sender = clean(sender or packet.get("fromId") or "?", self.b["max_name_chars"]) or "?"
            key = "mt:" + str(packet.get("from"))
            self.loop.call_soon_threadsafe(self._spawn, self._mt_to_mc(ch, sender, text, key))
        except Exception:
            log.exception("error handling Meshtastic packet")

    async def _mt_to_mc(self, ch: int, sender: str, text: str, key: str = ""):
        why = self.should_drop(text, key)
        if why:
            log.debug("MT ch%s <%s> dropped (%s)", ch, sender, why)
            return
        self.dedupe.add(f"{key}|{text}")
        out = f"{self.b['tag_from_meshtastic']} {sender}: {text}"
        self._log_relay(f"MT ch{ch} -> MC ch{self.mt_to_mc[ch]}", out)
        for part in relay_parts(self.b["tag_from_meshtastic"], sender, text, self.b["max_bytes_meshcore"]):
            await self._enqueue(self.to_mc, (self.mt_to_mc[ch], part))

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

    async def mt_sender(self):
        while True:
            ch, text = await self.to_mt.get()
            try:
                await asyncio.to_thread(self.mt.sendText, text, channelIndex=ch, wantAck=False)
            except Exception:
                log.exception("Meshtastic send failed")
            await asyncio.sleep(self.b["send_gap_meshtastic"])

    # ---------------------------------------------------------------- health

    async def health(self):
        """Every 30 s confirm both radios still answer; pet the systemd watchdog
        only when they do. Any failure ends the process so systemd restarts it
        and auto-detect finds the boards again (also after re-plugging)."""
        from meshcore import EventType
        misses = 0
        while not self.stop.is_set():
            ok = True
            for path in (self.mc_port, self.mt_port):
                if path and not os.path.exists(path):
                    log.error("%s disappeared (unplugged?)", path)
                    ok = False
            if ok:
                try:
                    res = await asyncio.wait_for(self.mc.commands.get_bat(), 15)
                    if res is None or res.type == EventType.ERROR:
                        raise RuntimeError(getattr(res, "payload", "no reply"))
                except Exception as e:
                    log.warning("MeshCore health check failed: %s", e)
                    ok = False
            if ok:
                try:
                    if not self.mt.isConnected.is_set():
                        raise RuntimeError("not connected")
                    await asyncio.to_thread(self.mt.sendHeartbeat)
                except Exception as e:
                    log.warning("Meshtastic health check failed: %s", e)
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
        mc_port, mt_port = await self.detect_ports()
        self.mc_port, self.mt_port = mc_port, mt_port
        await self.connect_meshcore(mc_port)
        await asyncio.to_thread(self.connect_meshtastic, mt_port)
        log.info("Bridge running. Channel map: %s", self.cfg["channels"])
        sd_notify("READY=1")
        tasks = [asyncio.create_task(self.mc_sender()), asyncio.create_task(self.mt_sender()),
                 asyncio.create_task(self.health())]
        await self.stop.wait()
        for t in tasks:
            t.cancel()
        try:
            if self.mt:
                self.mt.close()
            if self.mc:
                await self.mc.disconnect()
        except Exception:
            pass
        return self.exit_code


async def list_channels(cfg: dict) -> int:
    """Print the channel slots of both radios, to help fill in [[channels]].
    Stop the service first: only one program can use a serial port."""
    b = Bridge(cfg)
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
    from meshtastic.protobuf import channel_pb2
    if cfg["meshtastic"]["transport"] == "ble":
        import meshtastic.ble_interface
        mt_port = f"BLE {cfg['meshtastic']['ble_address']}"
        mt = await asyncio.to_thread(meshtastic.ble_interface.BLEInterface, address=cfg["meshtastic"]["ble_address"])
    else:
        import meshtastic.serial_interface
        mt = await asyncio.to_thread(meshtastic.serial_interface.SerialInterface, devPath=mt_port)
    print(f"Meshtastic ({mt_port}):")
    for ch in (mt.localNode.channels or []):
        if ch.role == channel_pb2.Channel.Role.DISABLED:
            continue
        name = clean(ch.settings.name, 40) or "(primary, preset name)"
        role = "primary" if ch.role == channel_pb2.Channel.Role.PRIMARY else "secondary"
        print(f"  meshtastic = {ch.index}   {name}  [{role}]")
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
    ap = argparse.ArgumentParser(description="MeshCore <-> Meshtastic bridge")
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
