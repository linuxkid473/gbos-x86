#!/usr/bin/env python3
"""Extract and verify STMicroelectronics VD55G0 firmware patch blobs.

Supports extracting patch arrays from STMicroelectronics/vd55g0-linux-driver
`vd55g0_patches.h` (GPL-2.0) or verifying pre-extracted `vd55g0-cut1.bin` /
`vd55g0-cut2.bin` binaries against the `struct vd55g_patch_header` format
expected by `drivers/media/i2c/vd55g.c`.
"""
import argparse
import hashlib
import re
import struct
import sys
from pathlib import Path

EXPECTED_SHA256 = {
    "vd55g0-cut1.bin": "c55328e33f3c98d82fe2fd0b981bd64309b897afe713c3e06783fe5b98e31e4c",
    "vd55g0-cut2.bin": "4feb9ccb05601d395dff578355cc031b77d248a7dc0ba5ebfd831f08303decc7",
}

def parse_c_array(text: str, symbol: str) -> bytes:
    m = re.search(rf"{re.escape(symbol)}\s*\[\]\s*=\s*\{{([^}}]+)\}}", text, re.S)
    if not m:
        raise ValueError(f"Array {symbol!r} not found")
    vals = [int(x, 0) for x in re.findall(r"0x[0-9a-fA-F]+|\b\d+\b", m.group(1))]
    return bytes(vals)

def verify_blob(path: Path) -> None:
    data = path.read_bytes()
    if len(data) < 4:
        raise ValueError(f"{path}: too small ({len(data)} bytes)")
    patch_size, minor, major = struct.unpack_from("<HBB", data, 0)
    sha = hashlib.sha256(data).hexdigest()
    exp = EXPECTED_SHA256.get(path.name)
    status = "OK" if (exp is None or sha == exp) else f"MISMATCH (expected {exp})"
    print(f"{path.name}: len={len(data)} hdr.patch_size={patch_size} ver={major}.{minor} sha256={sha} [{status}]")
    if patch_size > len(data):
        raise ValueError(f"{path}: header patch_size {patch_size} > file len {len(data)}")
    if exp and sha != exp:
        sys.exit(1)

def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--header", type=Path, help="Path to vd55g0_patches.h from STMicroelectronics/vd55g0-linux-driver")
    ap.add_argument("--out-dir", type=Path, default=Path("."))
    ap.add_argument("--verify", nargs="+", type=Path, help="Verify existing vd55g0-*.bin files")
    args = ap.parse_args()

    if args.verify:
        for p in args.verify:
            verify_blob(p)
        return

    if not args.header:
        ap.error("Provide --header <vd55g0_patches.h> or --verify <bin...>")

    text = args.header.read_text(encoding="utf-8")
    args.out_dir.mkdir(parents=True, exist_ok=True)
    for out_name, sym in [
        ("vd55g0-cut1.bin", "vd55g0_patch_cut1"),
        ("vd55g0-cut2.bin", "vd55g0_patch_cut2"),
    ]:
        try:
            blob = parse_c_array(text, sym)
        except ValueError as e:
            print(f"skip {out_name}: {e}", file=sys.stderr)
            continue
        out = args.out_dir / out_name
        out.write_bytes(blob)
        verify_blob(out)

if __name__ == "__main__":
    main()
