"""Tests for the release tools: tools/sign-firmware.py and tools/make-release.py.

The descriptor text and signature format are shared with the firmware
(esp32/meshbridge_ble/ota_logic.h) and the app (mobile/lib/src/firmware/
firmware_catalog.dart); the app's test checks a signature made here.
"""
import hashlib
import importlib.util
import json
import os
import re
import stat
import struct

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, os.path.join(ROOT, "tools", file))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


sf = load("sign_firmware", "sign-firmware.py")
mr = load("make_release", "make-release.py")


@pytest.fixture
def key_path(tmp_path):
    path = tmp_path / "key.pem"
    sf.main(["keygen", "--out", str(path)])
    return path


# --- sign-firmware.py -------------------------------------------------------

def test_descriptor_is_exact_text():
    d = sf.descriptor("M5STACK_ATOMS3", "0.2.0+g1a2b3c4", 1234, "ab" * 32)
    assert d == (b"meshbridge-ota-v1\nboard=M5STACK_ATOMS3\nversion=0.2.0+g1a2b3c4\n"
                 b"size=1234\nsha256=" + b"ab" * 32 + b"\n")


@pytest.mark.parametrize("board,version,size,digest", [
    ("BAD BOARD", "1.0", 1, "00" * 32),
    ("B\nx", "1.0", 1, "00" * 32),
    ("B", "1.0\nsize=9", 1, "00" * 32),
    ("B", "x" * 32, 1, "00" * 32),
    ("B", "1.0", 0, "00" * 32),
    ("B", "1.0", -5, "00" * 32),
    ("B", "1.0", 1, "AB" * 32),   # upper case is not the canonical form
    ("B", "1.0", 1, "00" * 31),
])
def test_descriptor_rejects_bad_fields(board, version, size, digest):
    with pytest.raises(ValueError):
        sf.descriptor(board, version, size, digest)


def test_keygen_is_owner_only_and_refuses_overwrite(key_path):
    assert stat.S_IMODE(os.stat(key_path).st_mode) == 0o600
    with pytest.raises(FileExistsError):
        sf.main(["keygen", "--out", str(key_path)])


def test_sign_and_verify_file(tmp_path, key_path, capsys):
    fw = tmp_path / "fw.bin"
    fw.write_bytes(os.urandom(5000))
    key = sf.load_private(str(key_path))
    pub = sf.public_bytes(key)
    assert len(pub) == 65 and pub[0] == 4
    sig = bytes.fromhex(sf.sign_file(key, str(fw), "ESP32S3_DEV", "0.2.0"))
    assert len(sig) == 64
    size, digest = sf.file_digest(str(fw))
    assert size == 5000 and digest == hashlib.sha256(fw.read_bytes()).hexdigest()
    msg = sf.descriptor("ESP32S3_DEV", "0.2.0", size, digest)
    assert sf.verify_bytes(pub, msg, sig)
    # Bound to board, version and content.
    assert not sf.verify_bytes(pub, sf.descriptor("ESP32C3_DEV", "0.2.0", size, digest), sig)
    assert not sf.verify_bytes(pub, sf.descriptor("ESP32S3_DEV", "0.2.1", size, digest), sig)
    assert not sf.verify_bytes(pub, sf.descriptor("ESP32S3_DEV", "0.2.0", size, "00" * 32), sig)
    assert not sf.verify_bytes(pub, msg, bytes(64))
    assert not sf.verify_bytes(pub, msg, sig[:63])
    assert not sf.verify_bytes(b"\x04" + bytes(64), msg, sig)   # not a curve point
    # The command line says the same.
    capsys.readouterr()
    assert sf.main(["verify", pub.hex(), str(fw), "--board", "ESP32S3_DEV", "--version", "0.2.0", "--sig", sig.hex()]) == 0
    assert sf.main(["verify", pub.hex(), str(fw), "--board", "ESP32S3_DEV", "--version", "9", "--sig", sig.hex()]) == 1


def test_header_holds_the_public_key(key_path):
    pub = sf.public_bytes(sf.load_private(str(key_path)))
    text = sf.header_text(pub)
    assert "OTA_PUBLIC_KEY[65]" in text
    values = bytes(int(h, 16) for h in re.findall(r"0x([0-9a-f]{2})", text))
    assert values == pub


def test_rejects_non_p256_key(tmp_path):
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    k = ec.generate_private_key(ec.SECP384R1())
    p = tmp_path / "k384.pem"
    p.write_bytes(k.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                  serialization.NoEncryption()))
    with pytest.raises(ValueError):
        sf.load_private(str(p))


# --- make-release.py --------------------------------------------------------

def partition_table(ota_slots):
    """A minimal ESP32 partition table: nvs, otadata, N OTA app slots."""
    rows = [(1, 0x02, 0x9000, 0x5000), (1, 0x00, 0xE000, 0x2000)]
    for i in range(ota_slots):
        rows.append((0, 0x10 + i, 0x10000 + i * 0x140000, 0x140000))
    out = b""
    for ptype, sub, off, size in rows:
        out += struct.pack("<HBBII16sI", 0x50AA, ptype, sub, off, size, b"part", 0)
    return out + b"\xff" * 32


def esp32_slugs():
    with open(os.path.join(ROOT, "flasher", "boards.json")) as f:
        groups = json.load(f)["groups"]
    return [b["slug"] for g in groups for b in g["boards"] if not b["slug"].startswith("nrf52840-")]


def fake_builds(tmp_path, slots=2):
    esp = tmp_path / "esp32"
    nrf = tmp_path / "nrf"
    esp.mkdir()
    nrf.mkdir()
    (esp / "boot_app0.bin").write_bytes(b"\x00" * 8192)
    for slug in esp32_slugs():
        mcu = "esp32" if slug in ("esp32", "m5stack_atom", "m5stack_core", "lilygo_t_display", "lilygo_lora32_v21",
                                  "heltec_wifi_lora_32_v2") or slug.startswith("m5stick") else \
              "esp32c3" if "c3" in slug else "esp32c6" if "c6" in slug else "esp32s3"
        (esp / f"meshbridge_ble-{slug}.bin").write_bytes(b"\xe9" + os.urandom(3000))
        (esp / f"meshbridge_ble-{slug}.bootloader.bin").write_bytes(os.urandom(100))
        (esp / f"meshbridge_ble-{slug}.partitions.bin").write_bytes(partition_table(slots))
        (esp / f"meshbridge_ble-{slug}.json").write_text(json.dumps({
            "slug": slug, "board": slug.upper(), "mcu": mcu,
            "bootloader_offset": 0x1000 if mcu == "esp32" else 0, "flash_size": "4MB"}))
    for name in ("s140v6", "s140v7"):
        (nrf / f"meshbridge_ble-nrf52840-{name}.uf2").write_bytes(os.urandom(512))
        (nrf / f"meshbridge_ble-nrf52840-{name}-dfu.zip").write_bytes(os.urandom(700))
        (nrf / f"meshbridge_ble-nrf52840-{name}.json").write_text(json.dumps({
            "slug": f"nrf52840-{name}", "board": f"NRF52840_{name.upper()}", "mcu": "nrf52840"}))
    return esp, nrf


def test_release_catalog_manifests_and_checksums(tmp_path, key_path):
    esp, nrf = fake_builds(tmp_path)
    out = tmp_path / "rel"
    assert mr.main(["--esp32", str(esp), "--nrf", str(nrf), "--version", "0.2.0+gabc1234",
                    "--out", str(out), "--key", str(key_path), "--repo", "o/r"]) == 0
    cat = json.loads((out / "firmware.json").read_text())
    pub = sf.public_bytes(sf.load_private(str(key_path)))
    assert cat["schema"] == 1 and cat["signed"] and cat["public_key"] == pub.hex()
    boards = [b for g in cat["groups"] for b in g["boards"]]
    assert {b["slug"] for b in boards} >= set(esp32_slugs()) | {"nrf52840-s140v6", "nrf52840-s140v7"}
    for b in boards:
        upd = b["app"] if b["update"] == "esp" else b["dfu"]
        data = (out / upd["file"]).read_bytes()
        assert upd["size"] == len(data) and upd["sha256"] == hashlib.sha256(data).hexdigest()
        msg = sf.descriptor(b["board"], "0.2.0+gabc1234", len(data), upd["sha256"])
        assert sf.verify_bytes(pub, msg, bytes.fromhex(upd["sig"]))
        if b["update"] == "esp":
            m = json.loads((out / b["manifest"]).read_text())
            parts = m["builds"][0]["parts"]
            assert [p["offset"] for p in parts] == [0x1000 if b["chip"] == "esp32" else 0, 0x8000, 0xE000, 0x10000]
            assert all((out / p["path"]).exists() for p in parts)
            assert m["builds"][0]["chipFamily"] == b["family"]
    # SHA256SUMS covers every file in the folder, and is right.
    sums = dict(reversed(line.split("  ")) for line in (out / "SHA256SUMS").read_text().splitlines())
    assert set(sums) == {p.name for p in out.iterdir()} - {"SHA256SUMS"}
    for name, digest in sums.items():
        assert hashlib.sha256((out / name).read_bytes()).hexdigest() == digest


def test_release_without_key_is_unsigned(tmp_path):
    esp, _ = fake_builds(tmp_path)
    out = tmp_path / "rel"
    assert mr.main(["--esp32", str(esp), "--version", "0.2.0", "--out", str(out)]) == 0
    cat = json.loads((out / "firmware.json").read_text())
    assert not cat["signed"] and cat["public_key"] is None
    boards = [b for g in cat["groups"] for b in g["boards"]]
    assert boards and all("sig" not in b["app"] for b in boards)
    assert not any(b["slug"].startswith("nrf52840-") for b in boards)


def test_release_refuses_partition_table_without_two_ota_slots(tmp_path):
    esp, _ = fake_builds(tmp_path, slots=1)
    with pytest.raises(SystemExit) as e:
        mr.main(["--esp32", str(esp), "--version", "0.2.0", "--out", str(tmp_path / "rel")])
    assert "OTA" in str(e.value)


def test_release_refuses_bad_version_and_missing_boards(tmp_path):
    esp, _ = fake_builds(tmp_path)
    with pytest.raises(SystemExit):
        mr.main(["--esp32", str(esp), "--version", "1.0\nx", "--out", str(tmp_path / "rel")])
    os.remove(esp / "meshbridge_ble-esp32c3.json")
    with pytest.raises(SystemExit) as e:
        mr.main(["--esp32", str(esp), "--version", "0.2.0", "--out", str(tmp_path / "rel2")])
    assert "esp32c3" in str(e.value)


