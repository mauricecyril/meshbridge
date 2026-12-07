#!/usr/bin/env python3
"""Collects built firmware into one flat folder for a GitHub release and the
web flasher, with the files that describe it:

    firmware.json                   catalog for the phone app and the web flasher:
                                    every board, its files, sizes, SHA-256 and
                                    (with a key) signatures
    meshbridge_ble-<slug>.manifest.json   ESP Web Tools manifest, one per ESP32 board
    SHA256SUMS                      checksums of every file (sha256sum -c SHA256SUMS)

    python3 tools/make-release.py --esp32 build/esp32 --nrf build/nrf52840 \\
        --version 0.2.0+g1a2b3c4 --out build/release [--key signing-key.pem]

Input folders are what tools/build-esp32.sh and tools/build-nrf52840.sh write.
Board names and order come from flasher/boards.json. With --key, each update
file (ESP32 app .bin, nRF52840 DFU .zip) gets a signature from
tools/sign-firmware.py. Standard library, plus "cryptography" for --key.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SLUG_RE = re.compile(r"^[a-z0-9_-]{1,40}$")
CHIP_FAMILY = {  # build.mcu -> ESP Web Tools chipFamily
    "esp32": "ESP32",
    "esp32s3": "ESP32-S3",
    "esp32c3": "ESP32-C3",
    "esp32c6": "ESP32-C6",
    "esp32s2": "ESP32-S2",
    "esp32h2": "ESP32-H2",
}


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(65536), b""):
            h.update(block)
    return h.hexdigest()


def ota_slots(partitions_bin):
    """Number of OTA app slots (ota_0, ota_1, ...) in an ESP32 partition table."""
    with open(partitions_bin, "rb") as f:
        data = f.read()
    slots = 0
    for i in range(0, min(len(data), 0xC00), 32):
        entry = data[i:i + 32]
        if len(entry) < 32:
            break
        magic, ptype, subtype = struct.unpack_from("<HBB", entry)
        if magic != 0x50AA:  # 0xAA 0x50: an entry; anything else ends the table
            break
        if ptype == 0 and 0x10 <= subtype <= 0x1F:
            slots += 1
    return slots


def load_json(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def load_boards():
    with open(os.path.join(ROOT, "flasher", "boards.json"), encoding="utf-8") as f:
        groups = json.load(f)["groups"]
    for g in groups:
        for b in g["boards"]:
            if not SLUG_RE.match(b["slug"]):
                raise ValueError(f"bad slug in boards.json: {b['slug']!r}")
    return groups


class Release:
    def __init__(self, out, version, key):
        self.out = out
        self.version = version
        self.key = key
        self.files = {}

    def add(self, src, name=None):
        name = name or os.path.basename(src)
        dst = os.path.join(self.out, name)
        if name not in self.files:
            shutil.copyfile(src, dst)
        size = os.path.getsize(dst)
        digest = sha256_file(dst)
        self.files[name] = digest
        return {"file": name, "size": size, "sha256": digest}

    def signed(self, entry, board):
        if self.key is not None:
            entry["sig"] = load_signer().sign_file(self.key, os.path.join(self.out, entry["file"]), board, self.version)
        return entry


def load_signer():
    """tools/sign-firmware.py as a module (its file name has a dash)."""
    import importlib.util

    spec = importlib.util.spec_from_file_location("sign_firmware", os.path.join(HERE, "sign-firmware.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--esp32", required=True)
    ap.add_argument("--nrf", help="nRF52840 build folder (optional)")
    ap.add_argument("--version", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--key", help="private signing key (PEM)")
    ap.add_argument("--repo", default="", help="owner/name, recorded in firmware.json")
    a = ap.parse_args(argv)
    if not re.fullmatch(r"[A-Za-z0-9.+_-]{1,31}", a.version):
        sys.exit(f"bad version: {a.version}")

    key = pub = None
    if a.key:
        sf = load_signer()
        key = sf.load_private(a.key)
        pub = sf.public_bytes(key).hex()

    os.makedirs(a.out, exist_ok=True)
    rel = Release(a.out, a.version, key)
    catalog = {
        "schema": 1,
        "name": "meshbridge_ble",
        "version": a.version,
        "repo": a.repo,
        "signed": key is not None,
        "public_key": pub,
        "groups": [],
    }
    missing = []
    for group in load_boards():
        out_group = {"title": group["title"], "boards": []}
        for b in group["boards"]:
            slug = b["slug"]
            entry = {k: b[k] for k in ("slug", "name", "picture", "pair", "boot")}
            if slug.startswith("nrf52840-"):
                if not a.nrf:
                    continue
                facts_path = os.path.join(a.nrf, f"meshbridge_ble-{slug}.json")
                if not os.path.exists(facts_path):
                    missing.append(slug)
                    continue
                facts = load_json(facts_path)
                entry.update(board=facts["board"], chip="nrf52840", update="dfu")
                entry["uf2"] = rel.add(os.path.join(a.nrf, f"meshbridge_ble-{slug}.uf2"))
                entry["dfu"] = rel.signed(rel.add(os.path.join(a.nrf, f"meshbridge_ble-{slug}-dfu.zip")), facts["board"])
            else:
                facts_path = os.path.join(a.esp32, f"meshbridge_ble-{slug}.json")
                if not os.path.exists(facts_path):
                    missing.append(slug)
                    continue
                facts = load_json(facts_path)
                part = os.path.join(a.esp32, f"meshbridge_ble-{slug}.partitions.bin")
                if ota_slots(part) < 2:
                    sys.exit(f"{slug}: partition table has no two OTA slots; pick an OTA partition scheme")
                family = CHIP_FAMILY.get(facts["mcu"])
                if not family:
                    sys.exit(f"{slug}: unknown chip {facts['mcu']}")
                app = rel.signed(rel.add(os.path.join(a.esp32, f"meshbridge_ble-{slug}.bin")), facts["board"])
                parts = [
                    dict(rel.add(os.path.join(a.esp32, f"meshbridge_ble-{slug}.bootloader.bin")), offset=facts["bootloader_offset"]),
                    dict(rel.add(part), offset=0x8000),
                    dict(rel.add(os.path.join(a.esp32, "boot_app0.bin")), offset=0xE000),
                    dict({k: app[k] for k in ("file", "size", "sha256")}, offset=0x10000),
                ]
                entry.update(board=facts["board"], chip=facts["mcu"], family=family, update="esp",
                             app=app, flash=parts, manifest=f"meshbridge_ble-{slug}.manifest.json")
                manifest = {
                    "name": "MeshBridge (Bluetooth bridge)",
                    "version": a.version,
                    "new_install_prompt_erase": False,
                    "new_install_improv_wait_time": 0,
                    "builds": [{"chipFamily": family,
                                "parts": [{"path": p["file"], "offset": p["offset"]} for p in parts]}],
                }
                mpath = os.path.join(a.out, entry["manifest"])
                with open(mpath, "w") as f:
                    json.dump(manifest, f, indent=1)
                rel.files[entry["manifest"]] = sha256_file(mpath)
            out_group["boards"].append(entry)
        if out_group["boards"]:
            catalog["groups"].append(out_group)
    if missing:
        sys.exit("missing builds for: " + ", ".join(missing))

    cpath = os.path.join(a.out, "firmware.json")
    with open(cpath, "w") as f:
        json.dump(catalog, f, indent=1)
    rel.files["firmware.json"] = sha256_file(cpath)
    with open(os.path.join(a.out, "SHA256SUMS"), "w") as f:
        for name in sorted(rel.files):
            f.write(f"{rel.files[name]}  {name}\n")
    print(f"{len(rel.files)} files in {a.out} (signed: {key is not None})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
