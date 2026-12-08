"""Unit tests for meshbridge. No radios needed: both libraries are faked.

Run:  python -m pytest -q tests/
"""
import asyncio
import os
import sys
import types

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "bridge"))
import meshbridge as mb  # noqa: E402


# ------------------------------------------------------------------ pure helpers

def test_split_short_untouched():
    assert mb.split_utf8("hello", 50) == ["hello"]


def test_split_respects_byte_limit_and_numbers_parts():
    text = "word " * 100
    parts = mb.split_utf8(text.strip(), 60)
    assert len(parts) > 1
    assert all(len(p.encode()) <= 60 for p in parts)
    assert parts[0].endswith(f"(1/{len(parts)})")


def test_split_multibyte_and_long_word():
    text = "é" * 150  # 300 bytes, no spaces
    parts = mb.split_utf8(text, 50)
    assert all(len(p.encode()) <= 50 for p in parts)
    assert "".join(p.rsplit(" (", 1)[0] for p in parts) == text


def test_clean_strips_control_and_bidi():
    dirty = "hi\x1b[31m‮evil\u0000\nthere\t"
    out = mb.clean(dirty)
    assert "\x1b" not in out and "‮" not in out and "\x00" not in out
    assert out == "hi[31mevil there"


def test_clean_truncates_names():
    assert mb.clean("x" * 50, 20) == "x" * 20


def test_deduper_normalises():
    d = mb.Deduper(60)
    d.add("Hello   World")
    assert "hello world" in d
    assert "other" not in d


def test_rate_limiter():
    r = mb.RateLimiter(3)
    assert [r.allow("a") for _ in range(4)] == [True, True, True, False]
    assert r.allow("b")
    assert all(mb.RateLimiter(0).allow("a") for _ in range(100))


def test_load_config_merges(tmp_path):
    p = tmp_path / "c.toml"
    p.write_text('[bridge]\ntag_from_meshcore = "<<"\n[[channels]]\nmeshcore = 2\nmeshtastic = 1\n')
    cfg = mb.load_config(str(p))
    assert cfg["bridge"]["tag_from_meshcore"] == "<<"
    assert cfg["bridge"]["max_bytes_meshcore"] == 130  # default kept
    assert cfg["channels"] == [{"meshcore": 2, "meshtastic": 1, "direction": "both"}]


def test_load_config_rejects_bad_direction(tmp_path):
    p = tmp_path / "c.toml"
    p.write_text('[[channels]]\nmeshcore = 0\nmeshtastic = 0\ndirection = "sideways"\n')
    with pytest.raises(SystemExit):
        mb.load_config(str(p))


def test_defaults_not_mutated(tmp_path):
    p = tmp_path / "c.toml"
    p.write_text('[bridge]\nsend_gap_meshcore = 9\n')
    mb.load_config(str(p))
    assert mb.DEFAULTS["bridge"]["send_gap_meshcore"] == 3.0


# ------------------------------------------------------------------ bridge flows

def make_bridge(**bridge_over):
    cfg = mb.load_config(None)
    cfg["bridge"].update(bridge_over)
    cfg["channels"] = [{"meshcore": 0, "meshtastic": 0, "direction": "both"},
                       {"meshcore": 1, "meshtastic": 2, "direction": "mc_to_mt"}]
    b = mb.Bridge(cfg)
    b.mc_my_name = "BridgeMC"
    b.mt_my_num = 0x1234
    return b


def mc_event(text, idx=0, ts=None):
    import time
    return types.SimpleNamespace(payload={"channel_idx": idx, "text": text,
                                          "sender_timestamp": ts or int(time.time())})


def drain(q):
    out = []
    while not q.empty():
        out.append(q.get_nowait())
    return out


def run(coro):
    return asyncio.run(coro)


def test_mc_to_mt_prefixes_sender():
    async def go():
        b = make_bridge()
        await b.on_mc_channel(mc_event("Alice: hello mesh"))
        return drain(b.to_mt)
    assert run(go()) == [(0, "[MC] Alice: hello mesh")]


def test_mc_channel_mapping_and_unmapped():
    async def go():
        b = make_bridge()
        await b.on_mc_channel(mc_event("Bob: on one", idx=1))
        await b.on_mc_channel(mc_event("Bob: on five", idx=5))
        return drain(b.to_mt)
    assert run(go()) == [(2, "[MC] Bob: on one")]


def test_mc_ignores_own_node_and_tagged_text():
    async def go():
        b = make_bridge()
        await b.on_mc_channel(mc_event("BridgeMC: [MT] Carl: hi"))
        await b.on_mc_channel(mc_event("Other: [MT] Carl: hi"))  # another bridge's relay
        return drain(b.to_mt)
    assert run(go()) == []


def test_mc_drops_duplicates_from_same_sender_only():
    async def go():
        b = make_bridge()
        await b.on_mc_channel(mc_event("Ann: same"))
        await b.on_mc_channel(mc_event("Ann: same"))
        await b.on_mc_channel(mc_event("Bob: same"))  # different person, same words: relayed
        return drain(b.to_mt)
    assert run(go()) == [(0, "[MC] Ann: same"), (0, "[MC] Bob: same")]


def test_mc_long_message_is_split():
    async def go():
        b = make_bridge(max_bytes_meshtastic=60)
        await b.on_mc_channel(mc_event("Ann: " + "lorem ipsum " * 20))
        return drain(b.to_mt)
    parts = run(go())
    assert len(parts) > 1 and all(len(t.encode()) <= 60 for _, t in parts)


def test_sender_flood_limit():
    async def go():
        b = make_bridge(sender_limit_per_min=2)
        for i in range(5):
            await b.on_mc_channel(mc_event(f"Spam: msg {i}"))
        return drain(b.to_mt)
    assert len(run(go())) == 2


class FakeMT:
    def __init__(self):
        self.nodes = {"!abcd": {"user": {"shortName": "ABCD", "longName": "Alpha Bravo"}}}


def mt_packet(text, frm=0xABCD, ch=0, to="^all"):
    to_num = 0xFFFFFFFF if to == "^all" else 0x1234
    p = {"from": frm, "fromId": "!abcd", "to": to_num, "toId": to, "decoded": {"text": text}}
    if ch:
        p["channel"] = ch
    return p


def test_mt_to_mc_flow_and_direction():
    async def go():
        b = make_bridge()
        b.loop = asyncio.get_running_loop()
        b.on_mt_text(mt_packet("hi from mt"), FakeMT())
        b.on_mt_text(mt_packet("on ch2", ch=2), FakeMT())          # mc_to_mt only: not relayed back
        b.on_mt_text(mt_packet("mine", frm=0x1234), FakeMT())      # own node
        b.on_mt_text(mt_packet("dm", to="!1234"), FakeMT())        # direct message
        b.on_mt_text(mt_packet("[MC] Alice: loop"), FakeMT())      # our own relay heard back
        await asyncio.sleep(0.05)
        return drain(b.to_mc)
    assert run(go()) == [(0, "[MT] ABCD: hi from mt")]


def test_mt_long_name_option_and_sanitising():
    async def go():
        b = make_bridge(meshtastic_name="long")
        b.loop = asyncio.get_running_loop()
        b.on_mt_text(mt_packet("x\x1b[2Jy"), FakeMT())
        await asyncio.sleep(0.05)
        return drain(b.to_mc)
    assert run(go()) == [(0, "[MT] Alpha Bravo: x[2Jy")]


def test_common_words_both_ways_are_not_blocked():
    # "ok" from a MeshCore user must not stop a Meshtastic user's "ok"
    async def go():
        b = make_bridge()
        b.loop = asyncio.get_running_loop()
        await b.on_mc_channel(mc_event("Alice: ok"))
        b.on_mt_text(mt_packet("ok"), FakeMT())
        await asyncio.sleep(0.05)
        return drain(b.to_mt), drain(b.to_mc)
    assert run(go()) == ([(0, "[MC] Alice: ok")], [(0, "[MT] ABCD: ok")])


def test_relayed_text_heard_back_is_dropped_by_tag():
    async def go():
        b = make_bridge()
        b.loop = asyncio.get_running_loop()
        await b.on_mc_channel(mc_event("Alice: ping"))
        b.on_mt_text(mt_packet("[MC] Alice: ping"), FakeMT())  # our relay repeated back
        await asyncio.sleep(0.05)
        return drain(b.to_mc)
    assert run(go()) == []


def test_queue_overflow_drops_instead_of_blocking():
    async def go():
        b = make_bridge(sender_limit_per_min=0)
        for i in range(80):
            await b.on_mc_channel(mc_event(f"S{i}: m{i}"))
        return b.to_mt.qsize()
    assert run(go()) == 50


def test_mt_lost_triggers_exit_code():
    async def go():
        b = make_bridge()
        b.loop = asyncio.get_running_loop()
        b.on_mt_lost()
        await asyncio.sleep(0.01)
        return b.stop.is_set(), b.exit_code
    assert run(go()) == (True, 1)


def test_split_caps_number_of_parts():
    parts = mb.split_utf8("word " * 500, 60)
    assert len(parts) == 9
    assert all(len(p.encode()) <= 60 for p in parts)
    assert "…" in parts[-1]


# ------------------------------------------------------------------ end-to-end with fake radios

def test_full_run_with_fake_radios(monkeypatch):
    """Starts the real Bridge.run() against fake MeshCore and Meshtastic
    objects, relays one message each way, then simulates an unplug."""
    import meshcore
    from meshcore import EventType
    import meshtastic.serial_interface
    from pubsub import pub
    import threading

    class Res:
        def __init__(self, t, payload=None):
            self.type, self.payload = t, payload or {}

    class FakeCommands:
        def __init__(self):
            self.sent = []
            self.backlog = [Res(EventType.CHANNEL_MSG_RECV, {"channel_idx": 0, "text": "Old: stale"})]

        async def get_msg(self, timeout=None):
            return self.backlog.pop() if self.backlog else Res(EventType.NO_MORE_MSGS)

        async def get_channel(self, idx):
            return Res(EventType.CHANNEL_INFO, {"channel_name": "Public"})

        async def send_chan_msg(self, ch, text):
            self.sent.append((ch, text))
            return Res(EventType.MSG_SENT)

        async def get_bat(self):
            return Res(EventType.BATTERY, {"level": 4000})

    class FakeMC:
        def __init__(self):
            self.commands = FakeCommands()
            self.self_info = {"name": "B" * 60}
            self.subs = {}

        def subscribe(self, t, fn):
            self.subs[t] = fn

        async def start_auto_message_fetching(self):
            pass

        async def disconnect(self):
            pass

    fake_mc = FakeMC()

    async def fake_create_serial(port, baud=115200, **kw):
        return fake_mc

    class FakeIface:
        def __init__(self, devPath=None):
            self.nodes = {"!abcd": {"user": {"shortName": "ABCD"}}}
            self.isConnected = threading.Event()
            self.isConnected.set()
            self.sent = []

        def getMyNodeInfo(self):
            return {"num": 0x1234, "user": {"longName": "Bridge"}}

        def sendText(self, text, channelIndex=0, wantAck=False):
            self.sent.append((channelIndex, text))

        def sendHeartbeat(self):
            pass

        def close(self):
            pass

    holder = {}

    def make_iface(devPath=None):
        holder["mt"] = FakeIface(devPath)
        return holder["mt"]

    monkeypatch.setattr(meshcore.MeshCore, "create_serial", staticmethod(fake_create_serial))
    monkeypatch.setattr(meshtastic.serial_interface, "SerialInterface", make_iface)
    monkeypatch.setattr(mb.os.path, "exists", lambda p: True)

    cfg = mb.load_config(None)
    cfg["meshcore"]["port"] = "/dev/fakeMC"
    cfg["meshtastic"]["port"] = "/dev/fakeMT"
    cfg["bridge"].update(send_gap_meshcore=0.01, send_gap_meshtastic=0.01)

    async def go():
        b = mb.Bridge(cfg)
        task = asyncio.create_task(b.run())
        for _ in range(100):
            await asyncio.sleep(0.02)
            if EventType.CHANNEL_MSG_RECV in fake_mc.subs and "mt" in holder:
                break
        # MeshCore -> Meshtastic
        await fake_mc.subs[EventType.CHANNEL_MSG_RECV](types.SimpleNamespace(
            payload={"channel_idx": 0, "text": "Alice: hello"}))
        # Meshtastic -> MeshCore, through the real pubsub topic
        pub.sendMessage("meshtastic.receive.text", packet={
            "from": 0xABCD, "fromId": "!abcd", "to": 0xFFFFFFFF, "toId": "^all",
            "decoded": {"text": "hi back"}}, interface=holder["mt"])
        await asyncio.sleep(0.3)
        # simulate unplug of the Meshtastic radio
        pub.sendMessage("meshtastic.connection.lost", interface=holder["mt"])
        code = await asyncio.wait_for(task, 5)
        pub.unsubAll()
        return code

    code = run(go())
    assert holder["mt"].sent == [(0, "[MC] Alice: hello")]
    assert fake_mc.commands.sent == [(0, "[MT] ABCD: hi back")]
    assert code == 1  # non-zero so systemd restarts us
    # MeshCore direct messages are never even subscribed to
    assert EventType.CONTACT_MSG_RECV not in fake_mc.subs
    # 60-byte node name: 160 - 60 - 2 = 98-byte budget for MeshCore text
    assert cfg["bridge"]["max_bytes_meshcore"] == 98


# ------------------------------------------------------------------ memory / soak

def test_caches_stay_bounded_under_flood():
    d = mb.Deduper(ttl=3600, max_items=500)
    r = mb.RateLimiter(5)
    for i in range(20000):
        d.add(f"unique message {i}")
        r.allow(f"sender{i}")
    assert len(d.seen) <= 500
    assert len(r.hits) <= mb.RateLimiter.MAX_KEYS


def test_soak_memory_is_stable():
    """Push 30k messages each way through the real handlers and check that
    traced Python memory does not keep growing (leak check)."""
    import gc
    import tracemalloc

    async def go():
        b = make_bridge(sender_limit_per_min=0)
        b.loop = asyncio.get_running_loop()
        fake = FakeMT()

        async def batch(start, n):
            for i in range(start, start + n):
                await b.on_mc_channel(mc_event(f"User{i % 300}: message number {i} " + "x" * (i % 150)))
                b.on_mt_text(mt_packet(f"reply {i} " + "y" * (i % 180), frm=i % 500), fake)
                if i % 50 == 0:
                    await asyncio.sleep(0)
                    drain(b.to_mt)
                    drain(b.to_mc)
            await asyncio.sleep(0.01)
            drain(b.to_mt)
            drain(b.to_mc)

        await batch(0, 5000)  # warm-up fills caches to their caps
        gc.collect()
        tracemalloc.start()
        base = tracemalloc.get_traced_memory()[0]
        await batch(5000, 25000)
        gc.collect()
        grown = tracemalloc.get_traced_memory()[0] - base
        tracemalloc.stop()
        return grown, len(b.dedupe.seen)

    mb.log.disabled = True  # pytest keeps every log record in memory; don't count that
    try:
        grown, cached = run(go())
    finally:
        mb.log.disabled = False
    assert cached <= 2000
    assert grown < 512 * 1024, f"memory grew by {grown} bytes"



# ------------------------------------------------------------------ config hardening

def test_config_clamps_unsafe_numbers(tmp_path):
    p = tmp_path / "c.toml"
    p.write_text("[bridge]\nsend_gap_meshcore = 0\nmax_bytes_meshtastic = 9999\nsender_limit_per_min = -5\n")
    b = mb.load_config(str(p))["bridge"]
    assert b["send_gap_meshcore"] == 1.0
    assert b["max_bytes_meshtastic"] == 228
    # A negative number is a typo, not "off": the default keeps flood protection on.
    assert b["sender_limit_per_min"] == 6


def test_config_sender_limit_off_and_range(tmp_path, caplog):
    p = tmp_path / "c.toml"
    p.write_text("[bridge]\nsender_limit_per_min = 0\n")
    with caplog.at_level("WARNING"):
        assert mb.load_config(str(p))["bridge"]["sender_limit_per_min"] == 0  # 0 = off, written on purpose
    assert "no per-sender limit" in caplog.text
    p.write_text("[bridge]\nsender_limit_per_min = 500\n")
    assert mb.load_config(str(p))["bridge"]["sender_limit_per_min"] == 60
    p.write_text("[bridge]\nsender_limit_per_min = 12\n")
    caplog.clear()
    with caplog.at_level("WARNING"):
        assert mb.load_config(str(p))["bridge"]["sender_limit_per_min"] == 12
    assert "sender_limit_per_min" not in caplog.text  # within the comfortable range: no warning


@pytest.mark.parametrize("val", ["true", "false", '"lots"'])
def test_config_rejects_non_numbers(tmp_path, val):
    p = tmp_path / "c.toml"
    p.write_text(f"[bridge]\nsender_limit_per_min = {val}\n")
    with pytest.raises(SystemExit):
        mb.load_config(str(p))


def test_config_queue_size_and_max_parts(tmp_path, caplog):
    p = tmp_path / "c.toml"
    p.write_text("[bridge]\nqueue_size = 1\nmax_parts = 20\ndedupe_seconds = -1\n")
    b = mb.load_config(str(p))["bridge"]
    assert b["queue_size"] == 5 and b["max_parts"] == 9 and b["dedupe_seconds"] == 600
    p.write_text("[bridge]\nmax_parts = 2\nsend_gap_meshtastic = 1\n")
    with caplog.at_level("WARNING"):
        b = mb.load_config(str(p))["bridge"]
    assert b["max_parts"] == 2 and "long messages lose their end" in caplog.text
    assert "congest a Meshtastic mesh" in caplog.text
    br = make_bridge(queue_size=7, max_parts=2)
    assert br.to_mt.maxsize == 7
    parts = mb.relay_parts("[MC]", "Al", "word " * 200, 80, 2)
    assert len(parts) == 2 and parts[-1].endswith("(2/2)") and "…" in parts[-1]


def test_config_defaults_have_no_warnings(caplog):
    with caplog.at_level("WARNING"):
        mb.validate_bridge(dict(mb.DEFAULTS["bridge"]))
    assert caplog.text == ""


def test_config_warns_about_custom_tags(tmp_path, caplog):
    p = tmp_path / "c.toml"
    p.write_text('[bridge]\ntag_from_meshcore = "{MC}"\n')
    with caplog.at_level("WARNING"):
        mb.load_config(str(p))
    assert "other bridges only recognise their own tags" in caplog.text


@pytest.mark.parametrize("tags", ['tag_from_meshcore = ""', 'tag_from_meshcore = "[X]"\ntag_from_meshtastic = "[X]"'])
def test_config_rejects_empty_or_identical_tags(tmp_path, tags):
    p = tmp_path / "c.toml"
    p.write_text("[bridge]\n" + tags + "\n")
    with pytest.raises(SystemExit):
        mb.load_config(str(p))


def test_config_rejects_bad_channel_slot(tmp_path):
    p = tmp_path / "c.toml"
    p.write_text("[[channels]]\nmeshcore = 9\nmeshtastic = 0\n")
    with pytest.raises(SystemExit):
        mb.load_config(str(p))


def test_message_text_not_logged_by_default(caplog):
    import logging
    async def go():
        b = make_bridge()
        with caplog.at_level(logging.INFO, logger="meshbridge"):
            await b.on_mc_channel(mc_event("Alice: secret plans"))
    run(go())
    assert "secret plans" not in caplog.text
    assert "MC ch0 -> MT ch0" in caplog.text


# ------------------------------------------------------------------ Bluetooth (BLE) transport

def test_ble_requires_address(tmp_path):
    p = tmp_path / "c.toml"
    p.write_text('[meshcore]\ntransport = "ble"\n')
    with pytest.raises(SystemExit):
        mb.load_config(str(p))


def test_bad_transport_rejected(tmp_path):
    p = tmp_path / "c.toml"
    p.write_text('[meshtastic]\ntransport = "wifi"\n')
    with pytest.raises(SystemExit):
        mb.load_config(str(p))


def test_mixed_ble_and_usb_port_detection(monkeypatch):
    """MeshCore over Bluetooth + Meshtastic on USB: the one serial port is Meshtastic."""
    cfg = mb.load_config(None)
    cfg["meshcore"].update(transport="ble", ble_address="AA:BB:CC:DD:EE:FF")
    monkeypatch.setattr(mb, "list_serial_ports", lambda: ["/dev/ttyUSB0"])
    mc_port, mt_port = run(mb.Bridge(cfg).detect_ports())
    assert (mc_port, mt_port) == ("", "/dev/ttyUSB0")


def test_both_ble_needs_no_serial_ports(monkeypatch):
    cfg = mb.load_config(None)
    cfg["meshcore"].update(transport="ble", ble_address="AA:BB:CC:DD:EE:FF")
    cfg["meshtastic"].update(transport="ble", ble_address="Meshtastic_1a2b")
    monkeypatch.setattr(mb, "list_serial_ports", lambda: [])
    assert run(mb.Bridge(cfg).detect_ports()) == ("", "")


def test_ble_connect_uses_ble_apis(monkeypatch):
    """connect_* call the libraries' Bluetooth constructors with the configured address/PIN."""
    import meshcore
    from meshcore import EventType
    import meshtastic.ble_interface
    import threading
    calls = {}

    class FakeCommands:
        async def get_msg(self, timeout=None):
            return types.SimpleNamespace(type=EventType.NO_MORE_MSGS, payload={})

        async def get_channel(self, idx):
            return types.SimpleNamespace(type=EventType.CHANNEL_INFO, payload={"channel_name": "Public"})

    class FakeMC:
        self_info = {"name": "BridgeMC"}
        commands = FakeCommands()

        def subscribe(self, *a):
            pass

        async def start_auto_message_fetching(self):
            pass

    async def fake_create_ble(address=None, pin=None, **kw):
        calls["mc"] = (address, pin)
        return FakeMC()

    class FakeBLE:
        def __init__(self, address=None):
            calls["mt"] = address
            self.isConnected = threading.Event()
            self.nodes = {}

        def getMyNodeInfo(self):
            return {"num": 1, "user": {"longName": "Bridge"}}

    monkeypatch.setattr(meshcore.MeshCore, "create_ble", staticmethod(fake_create_ble))
    monkeypatch.setattr(meshtastic.ble_interface, "BLEInterface", FakeBLE)
    cfg = mb.load_config(None)
    cfg["meshcore"].update(transport="ble", ble_address="AA:BB:CC:DD:EE:FF", ble_pin=123456)
    cfg["meshtastic"].update(transport="ble", ble_address="Meshtastic_1a2b")
    b = mb.Bridge(cfg)

    async def go():
        await b.connect_meshcore("")
        b.connect_meshtastic("")
    run(go())
    from pubsub import pub
    pub.unsubAll()
    assert calls == {"mc": ("AA:BB:CC:DD:EE:FF", "123456"), "mt": "Meshtastic_1a2b"}


# ------------------------------------------------------------------ Meshtastic-to-Meshtastic mode

def write_cfg(tmp_path, text):
    p = tmp_path / "c.toml"
    p.write_text(text)
    return mb.load_config(str(p))


def test_mt_mt_config_defaults(tmp_path):
    cfg = write_cfg(tmp_path, '[bridge]\nmode = "meshtastic-meshtastic"\n')
    assert cfg["channels"] == [{"meshtastic": 0, "meshtastic_b": 0, "direction": "both"}]
    assert cfg["bridge"]["tag_from_meshtastic_a"] == "[MTA]"
    assert cfg["bridge"]["tag_from_meshtastic_b"] == "[MTB]"
    assert mb.DEFAULTS["channels"] == [{"meshcore": 0, "meshtastic": 0, "direction": "both"}]


@pytest.mark.parametrize("text", [
    '[bridge]\nmode = "meshtastic-meshcore-meshtastic"\n',                               # unknown mode
    '[bridge]\nmode = "meshtastic-meshtastic"\n[[channels]]\nmeshcore = 0\nmeshtastic = 0\n',  # wrong keys
    '[bridge]\nmode = "meshtastic-meshtastic"\n[[channels]]\nmeshtastic = 0\nmeshtastic_b = 8\n',
    '[bridge]\nmode = "meshtastic-meshtastic"\n[[channels]]\nmeshtastic = 0\nmeshtastic_b = 0\n'
    'direction = "mc_to_mt"\n',                                                           # other mode's direction
    '[bridge]\nmode = "meshtastic-meshtastic"\ntag_from_meshtastic_a = "[X]"\ntag_from_meshtastic_b = "[X]"\n',
    '[bridge]\nmode = "meshtastic-meshtastic"\ntag_from_meshtastic_b = ""\n',
    '[bridge]\nmode = "meshtastic-meshtastic"\n[meshtastic_b]\ntransport = "ble"\n',      # BLE without address
])
def test_mt_mt_config_rejects(tmp_path, text):
    with pytest.raises(SystemExit):
        write_cfg(tmp_path, text)


def test_mc_mode_ignores_meshtastic_b_section(tmp_path):
    # [meshtastic_b] is only read in Meshtastic-to-Meshtastic mode.
    cfg = write_cfg(tmp_path, '[meshtastic_b]\ntransport = "ble"\n')
    assert cfg["bridge"]["mode"] == "meshcore-meshtastic"


class FakeIfaceMT:
    """A Meshtastic interface with its own node list (each radio knows the
    nodes of its own mesh)."""

    def __init__(self, num, nodes):
        self.num = num
        self.nodes = nodes


def make_mt_mt_bridge(**bridge_over):
    cfg = mb.load_config(None)
    cfg["bridge"].update(mode="meshtastic-meshtastic", **bridge_over)
    cfg["channels"] = [{"meshtastic": 0, "meshtastic_b": 0, "direction": "both"},
                       {"meshtastic": 1, "meshtastic_b": 3, "direction": "a_to_b"}]
    b = mb.Bridge(cfg)
    b.mt = FakeIfaceMT(0x1111, {"!abcd": {"user": {"shortName": "ABCD"}}})
    b.mt_b = FakeIfaceMT(0x2222, {"!abcd": {"user": {"shortName": "ABCD"}}})
    b.mt_my_num, b.mt_b_my_num = 0x1111, 0x2222
    return b


def test_mt_mt_relays_both_ways_with_side_tags():
    async def go():
        b = make_mt_mt_bridge()
        b.loop = asyncio.get_running_loop()
        b.on_mt_text(mt_packet("hello from A"), b.mt)
        b.on_mt_text(mt_packet("hello from B", frm=0xBEEF), b.mt_b)
        b.on_mt_text(mt_packet("A ch1", ch=1), b.mt)        # a_to_b only: A ch1 -> B ch3
        b.on_mt_text(mt_packet("B ch3", ch=3, frm=0xBEEF), b.mt_b)  # not bridged back
        await asyncio.sleep(0.05)
        return drain(b.to_mt_b), drain(b.to_mt), drain(b.to_mc)
    to_b, to_a, to_mc = run(go())
    assert to_b == [(0, "[MTA] ABCD: hello from A"), (3, "[MTA] ABCD: A ch1")]
    assert to_a == [(0, "[MTB] ABCD: hello from B")]
    assert to_mc == []


def test_mt_mt_loop_and_echo_protection():
    async def go():
        b = make_mt_mt_bridge()
        b.loop = asyncio.get_running_loop()
        b.on_mt_text(mt_packet("from bridge A", frm=0x1111), b.mt)    # our radio A
        b.on_mt_text(mt_packet("from bridge B", frm=0x2222), b.mt)    # radio B heard on A
        b.on_mt_text(mt_packet("from bridge A", frm=0x1111), b.mt_b)  # radio A heard on B
        b.on_mt_text(mt_packet("[MTA] ABCD: hi"), b.mt_b)            # our relay heard back on B
        b.on_mt_text(mt_packet("[MTB] Zed: hi"), b.mt)               # another bridge's relay
        b.on_mt_text(mt_packet("[MC] Al: hi"), b.mt)                 # a MeshCore bridge's relay
        b.on_mt_text(mt_packet("dm", to="!1111"), b.mt)              # direct message
        b.on_mt_text(mt_packet("stranger"), FakeIfaceMT(5, {}))       # not one of our radios
        await asyncio.sleep(0.05)
        return drain(b.to_mt_b), drain(b.to_mt)
    assert run(go()) == ([], [])


def test_mt_mt_same_node_heard_on_both_meshes_is_relayed_once():
    # Where the two meshes overlap, one message can reach both radios: it is
    # relayed the first time and not copied back the other way.
    async def go():
        b = make_mt_mt_bridge()
        b.loop = asyncio.get_running_loop()
        b.on_mt_text(mt_packet("overlap"), b.mt)
        await asyncio.sleep(0.02)
        b.on_mt_text(mt_packet("overlap"), b.mt_b)
        await asyncio.sleep(0.05)
        return drain(b.to_mt_b), drain(b.to_mt)
    assert run(go()) == ([(0, "[MTA] ABCD: overlap")], [])


def test_mt_mt_rate_limit_and_long_split():
    async def go():
        b = make_mt_mt_bridge(sender_limit_per_min=2, max_bytes_meshtastic=60)
        b.loop = asyncio.get_running_loop()
        for i in range(4):
            b.on_mt_text(mt_packet(f"msg {i} " + "word " * 20), b.mt)
        await asyncio.sleep(0.05)
        return drain(b.to_mt_b)
    out = run(go())
    assert all(len(t.encode()) <= 60 and t.startswith("[MTA] ABCD: ") for _, t in out)
    assert sum(1 for _, t in out if "(1/" in t) == 2  # only two messages got through


def test_mt_mt_port_detection(monkeypatch):
    cfg = mb.load_config(None)
    cfg["bridge"]["mode"] = "meshtastic-meshtastic"
    cfg["channels"] = [{"meshtastic": 0, "meshtastic_b": 0, "direction": "both"}]
    monkeypatch.setattr(mb, "list_serial_ports", lambda: ["/dev/ttyACM0", "/dev/ttyUSB0"])
    assert mb.Bridge(cfg).detect_ports_mt_mt() == ("/dev/ttyACM0", "/dev/ttyUSB0")
    cfg["meshtastic_b"]["port"] = "/dev/ttyACM0"
    assert mb.Bridge(cfg).detect_ports_mt_mt() == ("/dev/ttyUSB0", "/dev/ttyACM0")
    cfg["meshtastic"].update(transport="ble", ble_address="Meshtastic_1a2b")
    cfg["meshtastic_b"]["port"] = "auto"
    assert mb.Bridge(cfg).detect_ports_mt_mt() == ("", "/dev/ttyACM0")
    monkeypatch.setattr(mb, "list_serial_ports", lambda: [])
    with pytest.raises(RuntimeError):
        mb.Bridge(cfg).detect_ports_mt_mt()


def _lora_iface(preset, slot=0, name=""):
    lora = types.SimpleNamespace(region=3, use_preset=True, modem_preset=preset, bandwidth=0, spread_factor=0,
                                 coding_rate=0, channel_num=slot, override_frequency=0.0)
    ch0 = types.SimpleNamespace(settings=types.SimpleNamespace(name=name))
    return types.SimpleNamespace(localNode=types.SimpleNamespace(
        localConfig=types.SimpleNamespace(lora=lora), channels=[ch0]))


def test_lora_signature_tells_meshes_apart():
    long_fast, long_turbo = 0, 9
    assert mb.lora_signature(_lora_iface(long_fast)) == mb.lora_signature(_lora_iface(long_fast))
    assert mb.lora_signature(_lora_iface(long_fast)) != mb.lora_signature(_lora_iface(long_turbo))
    assert mb.lora_signature(_lora_iface(long_fast)) != mb.lora_signature(_lora_iface(long_fast, slot=20))
    assert mb.lora_signature(_lora_iface(long_fast)) != mb.lora_signature(_lora_iface(long_fast, name="Club"))
    assert mb.lora_signature(object()) is None
    assert "LONG_FAST" in mb.describe_lora(_lora_iface(long_fast))


def test_mt_mt_full_run_with_fake_radios(monkeypatch):
    """Bridge.run() in Meshtastic-to-Meshtastic mode against two fake serial
    radios: one message each way through the real pubsub topic, then an unplug."""
    import meshtastic.serial_interface
    from pubsub import pub
    import threading

    class FakeIface:
        def __init__(self, devPath=None):
            self.port = devPath
            num = 0x1111 if devPath == "/dev/fakeA" else 0x2222
            self.num = num
            self.nodes = {"!abcd": {"user": {"shortName": "ABCD"}}}
            self.isConnected = threading.Event()
            self.isConnected.set()
            self.sent = []
            preset = 0 if devPath == "/dev/fakeA" else 9  # LongFast / LongTurbo
            self.localNode = _lora_iface(preset).localNode

        def getMyNodeInfo(self):
            return {"num": self.num, "user": {"longName": "Bridge"}}

        def sendText(self, text, channelIndex=0, wantAck=False):
            self.sent.append((channelIndex, text))

        def sendHeartbeat(self):
            pass

        def close(self):
            pass

    radios = {}

    def make_iface(devPath=None):
        radios[devPath] = FakeIface(devPath)
        return radios[devPath]

    monkeypatch.setattr(meshtastic.serial_interface, "SerialInterface", make_iface)
    monkeypatch.setattr(mb.os.path, "exists", lambda p: True)
    cfg = mb.load_config(None)
    cfg["bridge"].update(mode="meshtastic-meshtastic", send_gap_meshtastic=0.01)
    cfg["channels"] = [{"meshtastic": 0, "meshtastic_b": 0, "direction": "both"}]
    cfg["meshtastic"]["port"] = "/dev/fakeA"
    cfg["meshtastic_b"]["port"] = "/dev/fakeB"

    def packet(text, frm=0xABCD):
        return {"from": frm, "fromId": "!abcd", "to": 0xFFFFFFFF, "toId": "^all", "decoded": {"text": text}}

    async def go():
        b = mb.Bridge(cfg)
        task = asyncio.create_task(b.run())
        for _ in range(100):
            await asyncio.sleep(0.02)
            if b.mt_b is not None:
                break
        pub.sendMessage("meshtastic.receive.text", packet=packet("hi from LongFast"), interface=radios["/dev/fakeA"])
        pub.sendMessage("meshtastic.receive.text", packet=packet("hi from LongTurbo", frm=0xBEEF),
                        interface=radios["/dev/fakeB"])
        await asyncio.sleep(0.3)
        pub.sendMessage("meshtastic.connection.lost", interface=radios["/dev/fakeB"])
        code = await asyncio.wait_for(task, 5)
        pub.unsubAll()
        return code

    code = run(go())
    assert radios["/dev/fakeB"].sent == [(0, "[MTA] ABCD: hi from LongFast")]
    assert radios["/dev/fakeA"].sent == [(0, "[MTB] ABCD: hi from LongTurbo")]
    assert code == 1


def test_mt_mt_refuses_two_radios_on_the_same_mesh(monkeypatch):
    b = make_mt_mt_bridge()
    b.mt, b.mt_b = _lora_iface(0), _lora_iface(0)
    with pytest.raises(RuntimeError, match="same mesh"):
        b.check_different_meshes()
    b.mt_b = _lora_iface(9)
    b.check_different_meshes()


# ------------------------------------------------------------------ encrypted passthrough

def _pt_radio(num, preset, channels, nodes=None, mqtt=None):
    """A fake Meshtastic radio with real protobuf settings. channels: list of
    (slot, name, psk bytes)."""
    from meshtastic.protobuf import channel_pb2, config_pb2, localonly_pb2
    lora = config_pb2.Config.LoRaConfig(use_preset=True, modem_preset=preset)
    chans = []
    for slot, name, psk in channels:
        role = channel_pb2.Channel.Role.PRIMARY if slot == 0 else channel_pb2.Channel.Role.SECONDARY
        chans.append(channel_pb2.Channel(index=slot, role=role,
                                         settings=channel_pb2.ChannelSettings(name=name, psk=psk)))
    module = localonly_pb2.LocalModuleConfig()
    if mqtt:
        for k, v in mqtt.items():
            setattr(module.mqtt, k, v)
    written = []
    node = types.SimpleNamespace(channels=chans, localConfig=types.SimpleNamespace(lora=lora),
                                 moduleConfig=module, written=written, admin=[])
    node.beginSettingsTransaction = lambda: written.append("begin")
    node.commitSettingsTransaction = lambda: written.append("commit")
    node.writeConfig = lambda name: written.append(name)
    node.writeChannel = lambda idx: written.append(f"channel {idx}")
    node._sendAdmin = lambda msg: node.admin.append(msg)
    iface = types.SimpleNamespace(localNode=node, nodesByNum=nodes or {}, nodes={}, sent=[])
    iface._sendToRadio = lambda msg: iface.sent.append(msg)
    return iface


LONG_FAST, LONG_TURBO = 0, 9
KEY = bytes(range(32))


def make_pt_bridge(channels=None, **bridge_over):
    cfg = mb.load_config(None)
    cfg["bridge"].update(mode="meshtastic-meshtastic", passthrough=True, **bridge_over)
    cfg["channels"] = channels or [{"meshtastic": 0, "meshtastic_b": 0, "direction": "both"},
                                   {"meshtastic": 1, "meshtastic_b": 2, "direction": "both"}]
    b = mb.Bridge(cfg)
    sender_a = {"user": {"id": "!0000abcd", "shortName": "ANNA", "publicKey": "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA="}}
    b.mt = _pt_radio(0x1111, LONG_FAST, [(0, "", b"\x01"), (1, "Club", KEY)],
                     nodes={0xABCD: sender_a, 0x5555: {"user": {"id": "!00005555"}}})
    b.mt_b = _pt_radio(0x2222, LONG_TURBO, [(0, "", b"\x01"), (2, "Club", KEY)],
                       nodes={0xBEEF: {"user": {"id": "!0000beef", "publicKey": "AAAA"}},
                              0x7777: {"user": {"id": "!00007777"}, "viaMqtt": True}})
    b.mt_my_num, b.mt_b_my_num = 0x1111, 0x2222
    return b


def envelope(frm=0xABCD, pid=1, channel_id="Club", gateway=0x1111, to=0xFFFFFFFF, via_mqtt=False,
             plain=False, topic=None):
    from meshtastic.protobuf import mqtt_pb2
    env = mqtt_pb2.ServiceEnvelope(channel_id=channel_id, gateway_id="!%08x" % gateway)
    setattr(env.packet, "from", frm)
    env.packet.to, env.packet.id, env.packet.hop_limit, env.packet.via_mqtt = to, pid, 3, via_mqtt
    if plain:
        env.packet.decoded.payload = b"hi"
    else:
        env.packet.encrypted = b"\x99" * 20
    topic = topic or f"msh/2/e/{channel_id}/!{gateway:08x}"
    return types.SimpleNamespace(topic=topic, data=env.SerializeToString())


def test_preset_channel_name_matches_firmware():
    from meshtastic.protobuf import config_pb2
    lc = config_pb2.Config.LoRaConfig
    assert mb.preset_channel_name(lc(use_preset=True, modem_preset=lc.LONG_FAST)) == "LongFast"
    assert mb.preset_channel_name(lc(use_preset=True, modem_preset=lc.LONG_MODERATE)) == "LongMod"
    assert mb.preset_channel_name(lc(use_preset=True, modem_preset=lc.SHORT_TURBO)) == "ShortTurbo"
    assert mb.preset_channel_name(lc(use_preset=False)) == "Custom"


def test_passthrough_plan_only_same_name_and_key():
    b = make_pt_bridge()
    need = b.plan_passthrough()
    # Primary channels differ (LongFast vs LongTurbo); "Club" is the same channel on both.
    assert b.pt_ids == {"a": {"Club"}, "b": {"Club"}}
    assert b.pt_slots == {"a": {1}, "b": {2}}
    assert need == {"a": ({1}, {1}), "b": ({2}, {2})}
    b = make_pt_bridge(channels=[{"meshtastic": 1, "meshtastic_b": 2, "direction": "a_to_b"}],
                       passthrough_dms=False)
    assert b.plan_passthrough() == {"a": ({1}, set()), "b": (set(), {2})}
    assert b.pt_ids == {"a": {"Club"}, "b": set()}
    # Same name, different key: not the same channel.
    b = make_pt_bridge()
    b.mt_b.localNode.channels[1].settings.psk = bytes(32)
    b.plan_passthrough()
    assert b.pt_ids == {"a": set(), "b": set()}


def test_passthrough_dms_need_some_uplink_and_downlink():
    b = make_pt_bridge(channels=[{"meshtastic": 0, "meshtastic_b": 0, "direction": "both"}])
    assert b.plan_passthrough() == {"a": ({0}, {0}), "b": ({0}, {0})}
    assert b.pt_dms and b.pt_ids == {"a": set(), "b": set()}


def test_passthrough_changes_and_conflict():
    b = make_pt_bridge()
    changes, conflict = mb.passthrough_changes(b.mt, {1}, {1})
    assert conflict is None and changes == ["mqtt", "channel 1"]
    m = b.mt.localNode.moduleConfig.mqtt
    assert m.enabled and m.proxy_to_client_enabled and m.encryption_enabled and not m.json_enabled
    assert m.address == "127.0.0.1"
    assert mb.passthrough_changes(b.mt, {1}, {1}) == ([], None)  # now nothing left to do
    b.mt.localNode.localConfig.lora.ignore_mqtt = True
    assert mb.passthrough_changes(b.mt, {1}, {1}) == (["lora"], None)
    own_server = _pt_radio(1, LONG_FAST, [(0, "", b"\x01")], mqtt={"enabled": True, "address": "mqtt.example"})
    changes, conflict = mb.passthrough_changes(own_server, {0}, {0})
    assert changes == [] and "own network" in conflict


def test_setup_passthrough_writes_once_then_gives_up(tmp_path, monkeypatch):
    monkeypatch.setenv("STATE_DIRECTORY", str(tmp_path))
    b = make_pt_bridge()
    with pytest.raises(RuntimeError, match="restart"):
        b.setup_passthrough()
    assert b.mt.localNode.written == ["begin", "mqtt", "channel 1", "commit"]
    assert b.mt_b.localNode.written == ["begin", "mqtt", "channel 2", "commit"]
    # Started again and the settings did not stick: no second write, text relay only.
    b = make_pt_bridge()
    b.setup_passthrough()
    assert b.mt.localNode.written == [] and not b.passthrough and b.pt_slots == {"a": set(), "b": set()}


def test_setup_passthrough_ready_radios_start_without_writing(tmp_path, monkeypatch):
    monkeypatch.setenv("STATE_DIRECTORY", str(tmp_path))
    b = make_pt_bridge()
    mb.passthrough_changes(b.mt, {1}, {1})
    mb.passthrough_changes(b.mt_b, {2}, {2})
    b.setup_passthrough()
    assert b.passthrough and b.mt.localNode.written == [] and b.pt_ids["a"] == {"Club"}


def test_setup_passthrough_off_when_no_channel_matches(tmp_path, monkeypatch):
    monkeypatch.setenv("STATE_DIRECTORY", str(tmp_path))
    b = make_pt_bridge(channels=[{"meshtastic": 0, "meshtastic_b": 0, "direction": "both"}],
                       passthrough_dms=False)
    b.setup_passthrough()
    assert not b.passthrough and b.mt.localNode.written == []


def _pt_run(b, *msgs):
    async def go():
        b.loop = asyncio.get_running_loop()
        for iface, msg in msgs:
            b.on_mqtt_proxy(msg, iface)
        await asyncio.sleep(0.05)
        return drain(b.to_mt_b), drain(b.to_mt)
    return run(go())


def test_passthrough_forwards_original_bytes_both_ways():
    b = make_pt_bridge()
    b.plan_passthrough()
    e1, e2 = envelope(), envelope(frm=0xBEEF, gateway=0x2222)
    to_b, to_a = _pt_run(b, (b.mt, e1), (b.mt_b, e2))
    assert to_b == [("raw", e1.topic, e1.data)]
    assert to_a == [("raw", e2.topic, e2.data)]


def test_passthrough_drops():
    b = make_pt_bridge()
    b.plan_passthrough()
    to_b, to_a = _pt_run(
        b,
        (b.mt, envelope(frm=0x1111)),                    # our radio A's own packet
        (b.mt, envelope(frm=0x2222)),                    # radio B heard on A
        (b.mt, envelope(via_mqtt=True)),                 # already crossed a bridge
        (b.mt, envelope(gateway=0x9999)),                # not radio A's own envelope
        (b.mt, envelope(channel_id="LongFast")),         # not a passed-through channel
        (b.mt, envelope(plain=True)),                    # not encrypted
        (b.mt, envelope(topic="msh/2/map/")),            # map report
        (b.mt, types.SimpleNamespace(topic="msh/2/e/Club/!00001111", data=b"\xff\xff")),  # garbage
        (types.SimpleNamespace(), envelope()),           # not one of our radios
    )
    assert to_b == [] and to_a == []


def test_passthrough_dedupes_across_both_radios():
    # Where the meshes overlap, the same packet reaches both radios: passed once.
    b = make_pt_bridge()
    b.plan_passthrough()
    to_b, to_a = _pt_run(b, (b.mt, envelope(pid=7)), (b.mt, envelope(pid=7)),
                         (b.mt_b, envelope(pid=7, gateway=0x2222)))
    assert len(to_b) == 1 and to_a == []


def test_passthrough_rate_limits():
    b = make_pt_bridge(sender_limit_per_min=2, passthrough_limit_per_min=3)
    b.plan_passthrough()
    msgs = [(b.mt, envelope(pid=i)) for i in range(5)] + [(b.mt, envelope(frm=0xCAFE, pid=i)) for i in range(5)]
    to_b, _ = _pt_run(b, *msgs)
    assert len(to_b) == 3  # 2 from the first sender (its limit), 1 more until the direction cap


def test_passthrough_direct_messages():
    b = make_pt_bridge()
    b.plan_passthrough()
    dm_to_b = envelope(channel_id="PKI", to=0xBEEF, pid=1)       # recipient lives on B's mesh
    to_b, to_a = _pt_run(
        b,
        (b.mt, dm_to_b),
        (b.mt, envelope(channel_id="PKI", to=0x5555, pid=2)),    # recipient is on A's own mesh
        (b.mt, envelope(channel_id="PKI", to=0x7777, pid=3)),    # B knows it only via MQTT
        (b.mt, envelope(channel_id="PKI", to=0x2222, pid=4)),    # to the bridge radio itself
    )
    assert to_b == [("raw", dm_to_b.topic, dm_to_b.data)] and to_a == []
    # Radio B was told the sender's public key, so it accepts the message.
    (admin,) = b.mt_b.localNode.admin
    assert admin.add_contact.node_num == 0xABCD and admin.add_contact.user.short_name == "ANNA"
    assert len(admin.add_contact.user.public_key) == 32
    # Off: no direct messages.
    b = make_pt_bridge(passthrough_dms=False)
    b.plan_passthrough()
    assert _pt_run(b, (b.mt, envelope(channel_id="PKI", to=0xBEEF))) == ([], [])


def test_passthrough_dm_with_unknown_sender_key_is_dropped():
    b = make_pt_bridge()
    b.plan_passthrough()
    b.mt.nodesByNum[0xABCD]["user"].pop("publicKey")
    assert _pt_run(b, (b.mt, envelope(channel_id="PKI", to=0xBEEF))) == ([], [])


def test_passthrough_replaces_text_relay_on_its_channels_only():
    async def go():
        b = make_pt_bridge()
        b.plan_passthrough()
        b.mt.nodes = b.mt_b.nodes = {"!abcd": {"user": {"shortName": "ABCD"}}}
        b.loop = asyncio.get_running_loop()
        b.on_mt_text(mt_packet("primary"), b.mt)               # LongFast/LongTurbo: text relay
        b.on_mt_text(mt_packet("club", ch=1), b.mt)            # passed through encrypted instead
        b.on_mt_text(dict(mt_packet("came via mqtt"), viaMqtt=True), b.mt)
        await asyncio.sleep(0.05)
        return drain(b.to_mt_b)
    assert run(go()) == [(0, "[MTA] ABCD: primary")]


def test_raw_items_are_sent_as_mqtt_proxy_messages():
    async def go():
        b = make_pt_bridge(send_gap_meshtastic=1.0)
        e = envelope()
        await b.to_mt_b.put(("raw", e.topic, e.data))
        task = asyncio.create_task(b.mt_sender("b"))
        await asyncio.sleep(0.1)
        task.cancel()
        return b.mt_b.sent, e
    sent, e = run(go())
    assert len(sent) == 1
    assert sent[0].mqttClientProxyMessage.topic == e.topic and sent[0].mqttClientProxyMessage.data == e.data


def test_passthrough_config(tmp_path):
    p = tmp_path / "c.toml"
    p.write_text('[bridge]\npassthrough = true\n')
    assert mb.load_config(str(p))["bridge"]["passthrough"] is False  # MeshCore mode: ignored
    p.write_text('[bridge]\nmode = "meshtastic-meshtastic"\npassthrough = "yes"\n')
    with pytest.raises(SystemExit):
        mb.load_config(str(p))
    p.write_text('[bridge]\nmode = "meshtastic-meshtastic"\npassthrough = true\npassthrough_limit_per_min = 0\n')
    b = mb.load_config(str(p))["bridge"]
    assert b["passthrough"] is True and b["passthrough_limit_per_min"] == 1 and b["passthrough_dms"] is True
