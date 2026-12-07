"""Tests for tools/hex2uf2.py (Intel HEX -> UF2 for the nRF52840 bridge)."""
import os
import struct
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "tools"))
import hex2uf2  # noqa: E402


def rec(addr, rtype, data):
    raw = bytes([len(data), (addr >> 8) & 0xFF, addr & 0xFF, rtype]) + bytes(data)
    return ":" + (raw + bytes([(-sum(raw)) & 0xFF])).hex().upper()


def sample_hex(base=0x26000, payload=b"\x01\x02\x03\x04" * 80):
    lines = [rec(0, 0x04, (base >> 16).to_bytes(2, "big"))]
    off = base & 0xFFFF
    for i in range(0, len(payload), 16):
        lines.append(rec(off + i, 0x00, payload[i:i + 16]))
    lines.append(rec(0, 0x05, b"\x00\x02\x60\x01"))
    lines.append(rec(0, 0x01, b""))
    return "\n".join(lines) + "\n"


def test_parse_and_convert():
    payload = bytes(range(256)) + b"\xAA" * 64  # 320 bytes: two UF2 blocks
    mem = hex2uf2.parse_hex(sample_hex(0x26000, payload))
    assert min(mem) == 0x26000 and max(mem) == 0x26000 + 319
    uf2 = hex2uf2.to_uf2(mem)
    assert len(uf2) == 2 * 512
    for n in range(2):
        block = uf2[n * 512:(n + 1) * 512]
        m0, m1, flags, addr, size, blockno, nblocks, family = struct.unpack("<8I", block[:32])
        assert (m0, m1) == (hex2uf2.UF2_MAGIC_START0, hex2uf2.UF2_MAGIC_START1)
        assert flags == hex2uf2.UF2_FLAG_FAMILY_ID and family == 0xADA52840
        assert addr == 0x26000 + 256 * n and size == 256 and blockno == n and nblocks == 2
        assert struct.unpack("<I", block[-4:])[0] == hex2uf2.UF2_MAGIC_END
    assert uf2[32:32 + 256] == payload[:256]
    second = uf2[512 + 32:512 + 32 + 256]
    assert second[:64] == b"\xAA" * 64 and second[64:] == b"\xFF" * 192  # gap filled


def test_bad_checksum_is_refused():
    line = rec(0, 0x00, b"\x01\x02")
    bad = line[:-2] + ("00" if line[-2:] != "00" else "01")
    with pytest.raises(ValueError):
        hex2uf2.parse_hex(bad + "\n")


def test_cli_checks_start_address(tmp_path):
    hexfile = tmp_path / "fw.hex"
    hexfile.write_text(sample_hex(0x27000))
    out = tmp_path / "fw.uf2"
    assert hex2uf2.main([str(hexfile), str(out), "--expect-start", "0x27000"]) == 0
    assert out.stat().st_size == 512 * 2
    assert hex2uf2.main([str(hexfile), str(out), "--expect-start", "0x26000"]) == 1
    hexfile.write_text(sample_hex(0x0))
    assert hex2uf2.main([str(hexfile), str(out)]) == 1  # would overwrite the MBR
