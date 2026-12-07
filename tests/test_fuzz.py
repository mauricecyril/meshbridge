"""Property-based ("fuzz") tests for everything in the Python bridge that
handles text from the radios. Hypothesis generates thousands of inputs,
including control characters, bidi overrides, lone surrogates and very long
strings, and checks invariants that must hold for every one of them.

Run:  python -m pytest -q tests/
"""
import asyncio
import os
import sys
import types
import unicodedata

from hypothesis import HealthCheck, given, settings, strategies as st

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "bridge"))
import meshbridge as mb  # noqa: E402

FORBIDDEN = set(range(0, 32)) | set(range(0x7F, 0xA0)) | {0xAD, 0x61C, 0xFEFF} \
    | set(range(0x200B, 0x2010)) | set(range(0x202A, 0x202F)) | set(range(0x2060, 0x2070))

# Text weighted towards the characters that cause trouble.
nasty = st.text(alphabet=st.one_of(
    st.characters(),
    st.sampled_from("\x00\x1b\x7f\x85\x9b\u00ad\u061c\u200b\u200e\u202e\u2028\u2029\u2066\u2069\ufeff[MC][MT]: "),
), max_size=600)

SETTINGS = settings(max_examples=1500, deadline=None, suppress_health_check=[HealthCheck.too_slow])


@SETTINGS
@given(nasty, st.one_of(st.none(), st.integers(min_value=0, max_value=60)))
def test_clean_never_leaves_control_or_bidi(text, max_chars):
    out = mb.clean(text, max_chars)
    assert not any(ord(c) in FORBIDDEN for c in out)
    assert out == out.strip() and "  " not in out
    assert not any(unicodedata.category(c) == "Zl" or c in "\n\r\t" for c in out)
    if max_chars is not None:
        assert len(out) <= max_chars


@SETTINGS
@given(nasty, st.integers(min_value=40, max_value=240))
def test_split_utf8_parts_fit(text, limit):
    text = mb.clean(text)
    parts = mb.split_utf8(text, limit)
    assert 1 <= len(parts) <= 9
    for p in parts:
        # Encodable (no lone surrogates make it out) and within the byte budget.
        assert len(p.encode("utf-8")) <= limit


@SETTINGS
@given(st.lists(st.tuples(nasty, st.floats(min_value=0, max_value=5)), max_size=60))
def test_deduper_and_limiter_stay_bounded(items):
    d = mb.Deduper(ttl=1000, max_items=20)
    r = mb.RateLimiter(3)
    r.MAX_KEYS = 10
    for text, _ in items:
        d.add(text)
        _ = text in d
        r.allow(text)
        assert len(d.seen) <= 20
        assert len(r.hits) <= 10


def _bridge():
    cfg = mb.load_config(None)
    cfg["channels"] = [{"meshcore": 0, "meshtastic": 0, "direction": "both"}]
    b = mb.Bridge(cfg)
    b.mc_my_name = "BridgeMC"
    b.mt_my_num = 0x1234
    return b


def _check_queue(q, tag, limit):
    while not q.empty():
        ch, text = q.get_nowait()
        assert ch == 0
        assert text.startswith(tag + " ")
        assert len(text.encode("utf-8")) <= limit
        assert not any(ord(c) in FORBIDDEN for c in text)


@SETTINGS
@given(nasty, st.sampled_from([0, 1, 7, None, "0", -1]))
def test_meshcore_handler_any_payload(text, idx):
    async def go():
        b = _bridge()
        await b.on_mc_channel(types.SimpleNamespace(payload={"channel_idx": idx, "text": text}))
        _check_queue(b.to_mt, "[MC]", b.b["max_bytes_meshtastic"])
    asyncio.run(go())


@SETTINGS
@given(nasty, nasty, st.sampled_from([0, 2, None, "x"]), st.integers(min_value=0, max_value=2**32 - 1))
def test_meshtastic_handler_any_payload(text, name, ch, frm):
    class MT:
        nodes = {"!x": {"user": {"shortName": name, "longName": name}}}

    async def go():
        b = _bridge()
        b.loop = asyncio.get_running_loop()
        pkt = {"from": frm, "fromId": "!x", "to": 0xFFFFFFFF, "toId": "^all", "decoded": {"text": text}}
        if ch is not None:
            pkt["channel"] = ch
        b.on_mt_text(pkt, MT())
        await asyncio.sleep(0)
        await asyncio.sleep(0)
        _check_queue(b.to_mc, "[MT]", b.b["max_bytes_meshcore"])
    asyncio.run(go())


def test_config_rejects_wrong_types(tmp_path):
    import pytest
    for body in ('channels = "x"\n', 'meshcore = 3\n', '[bridge]\nignore_prefixes = [1, 2]\n',
                 '[bridge]\ntag = 5\n'):
        p = tmp_path / "c.toml"
        p.write_text(body)
        with pytest.raises(SystemExit):
            mb.load_config(str(p))
