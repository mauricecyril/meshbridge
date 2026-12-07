#!/usr/bin/env python3
"""Convert an Intel HEX firmware file to UF2, for boards with a UF2 bootloader.

Used by CI and tools/build-nrf52840.sh to turn the nRF52840 bridge build
(meshbridge_ble.ino.hex) into a file you can drag onto the board's USB drive.

    python3 tools/hex2uf2.py firmware.hex firmware.uf2 [--family 0xADA52840]

UF2 format: https://github.com/microsoft/uf2 (512-byte blocks, 256 bytes of
payload each). 0xADA52840 is the family id the Adafruit nRF52840 UF2
bootloader accepts (RAK4631, Heltec T1/T114, XIAO nRF52840, T-Echo, ...).
Standard library only.
"""
import argparse
import struct
import sys

UF2_MAGIC_START0 = 0x0A324655  # "UF2\n"
UF2_MAGIC_START1 = 0x9E5D5157
UF2_MAGIC_END = 0x0AB16F30
UF2_FLAG_FAMILY_ID = 0x00002000
NRF52840_FAMILY = 0xADA52840
PAYLOAD = 256


def parse_hex(text):
    """Intel HEX text -> {address: byte}. Raises ValueError on bad input."""
    mem = {}
    base = 0
    for lineno, line in enumerate(text.splitlines(), 1):
        line = line.strip()
        if not line:
            continue
        if not line.startswith(":"):
            raise ValueError(f"line {lineno}: does not start with ':'")
        try:
            raw = bytes.fromhex(line[1:])
        except ValueError as e:
            raise ValueError(f"line {lineno}: not hex") from e
        if len(raw) < 5 or len(raw) != raw[0] + 5:
            raise ValueError(f"line {lineno}: bad length")
        if sum(raw) & 0xFF:
            raise ValueError(f"line {lineno}: bad checksum")
        count, addr, rtype = raw[0], (raw[1] << 8) | raw[2], raw[3]
        data = raw[4:4 + count]
        if rtype == 0x00:  # data
            for i, b in enumerate(data):
                mem[base + addr + i] = b
        elif rtype == 0x01:  # end of file
            break
        elif rtype == 0x02:  # extended segment address
            base = int.from_bytes(data, "big") << 4
        elif rtype == 0x04:  # extended linear address
            base = int.from_bytes(data, "big") << 16
        elif rtype in (0x03, 0x05):  # start address: not needed for UF2
            pass
        else:
            raise ValueError(f"line {lineno}: unknown record type {rtype:#x}")
    return mem


def to_uf2(mem, family=NRF52840_FAMILY):
    """{address: byte} -> UF2 bytes. Gaps inside a 256-byte block are 0xFF."""
    if not mem:
        raise ValueError("no data in the hex file")
    starts = sorted({a & ~(PAYLOAD - 1) for a in mem})
    blocks = []
    for n, start in enumerate(starts):
        payload = bytes(mem.get(start + i, 0xFF) for i in range(PAYLOAD))
        header = struct.pack("<8I", UF2_MAGIC_START0, UF2_MAGIC_START1, UF2_FLAG_FAMILY_ID,
                             start, PAYLOAD, n, len(starts), family)
        block = header + payload + bytes(476 - PAYLOAD) + struct.pack("<I", UF2_MAGIC_END)
        assert len(block) == 512
        blocks.append(block)
    return b"".join(blocks)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("hex")
    ap.add_argument("uf2")
    ap.add_argument("--family", default=hex(NRF52840_FAMILY), help="UF2 family id (default 0xADA52840)")
    ap.add_argument("--min-address", default="0x1000",
                    help="refuse data below this address (protects the MBR; default 0x1000)")
    ap.add_argument("--expect-start", help="fail unless the firmware starts exactly here "
                    "(0x26000 for S140 v6 bootloaders, 0x27000 for S140 v7)")
    a = ap.parse_args(argv)
    with open(a.hex, encoding="ascii") as f:
        mem = parse_hex(f.read())
    lowest = min(mem) if mem else 0
    if lowest < int(a.min_address, 0):
        print(f"refusing: data at {lowest:#x}, below {a.min_address} (wrong linker script?)", file=sys.stderr)
        return 1
    if a.expect_start and lowest != int(a.expect_start, 0):
        print(f"refusing: firmware starts at {lowest:#x}, expected {a.expect_start}", file=sys.stderr)
        return 1
    data = to_uf2(mem, int(a.family, 0))
    with open(a.uf2, "wb") as f:
        f.write(data)
    print(f"{a.uf2}: {len(data) // 512} blocks, {lowest:#x}..{max(mem):#x}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
