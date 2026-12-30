#!/usr/bin/env python3
"""Compares two gallery shoots (cmux-ui-gallery --shoot DIR) and writes the visual diff of a UI pull request.

    scripts/ci/ui-gallery-diff.py BASE_DIR HEAD_DIR OUT_DIR [--summary FILE] [--threshold 0.001]

BASE_DIR is the base branch's shots, HEAD_DIR the pull request's. Each PNG pair is compared pixel by pixel (a pixel
counts as changed when a channel moves by more than --tolerance, 8 by default, so antialiasing noise between two Macs
is not a change); a pair differs when more than --threshold of its pixels changed. OUT_DIR gets, per changed shot,
`NAME.diff.png` (the head shot with changed pixels in magenta and the rest dimmed), and the head and base shots of
it, plus diff.json; --summary appends a Markdown table (the job summary). Added and removed shots are listed too.

Pure Python (zlib only), so the Linux runner needs no Pillow: identical files are skipped by hash, so only changed
pairs are decoded. Exit 0 always: a visual change is information for the reviewer, not a red.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import shutil
import struct
import sys
import zlib
from pathlib import Path

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


def read_png(path: Path) -> tuple[int, int, bytearray]:
    """(width, height, RGBA rows) of an 8-bit, non-interlaced RGB or RGBA PNG (what NSBitmapImageRep writes)."""
    data = path.read_bytes()
    if data[:8] != PNG_SIGNATURE:
        raise ValueError(f"{path}: not a PNG")
    pos, idat, width = 8, bytearray(), 0
    height = depth = color = interlace = 0
    while pos < len(data):
        length, kind = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            width, height, depth, color, _, _, interlace = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
    if depth != 8 or color not in (2, 6) or interlace:
        raise ValueError(f"{path}: unsupported PNG (depth {depth}, color {color}, interlace {interlace})")
    channels = 4 if color == 6 else 3
    stride = width * channels
    raw = zlib.decompress(bytes(idat))
    out = bytearray(width * height * 4)
    prev = bytearray(stride)
    src = 0
    for y in range(height):
        kind = raw[src]
        line = bytearray(raw[src + 1:src + 1 + stride])
        src += 1 + stride
        if kind == 1:
            for i in range(channels, stride):
                line[i] = (line[i] + line[i - channels]) & 0xFF
        elif kind == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif kind == 3:
            for i in range(stride):
                left = line[i - channels] if i >= channels else 0
                line[i] = (line[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif kind == 4:
            for i in range(stride):
                a = line[i - channels] if i >= channels else 0
                b = prev[i]
                c = prev[i - channels] if i >= channels else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else (b if pb <= pc else c))) & 0xFF
        prev = line
        row = y * width * 4
        if channels == 4:
            out[row:row + width * 4] = line
        else:
            for x in range(width):
                out[row + x * 4:row + x * 4 + 3] = line[x * 3:x * 3 + 3]
                out[row + x * 4 + 3] = 255
    return width, height, out


def write_png(path: Path, width: int, height: int, rgba: bytes) -> None:
    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    rows = b"".join(b"\x00" + rgba[y * width * 4:(y + 1) * width * 4] for y in range(height))
    path.write_bytes(PNG_SIGNATURE + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b""))


def compare(base: Path, head: Path, tolerance: int) -> tuple[float, int, int, bytearray | None]:
    """(changed fraction, width, height, diff image) of two shots; a size change is fraction 1 with no image."""
    bw, bh, bp = read_png(base)
    hw, hh, hp = read_png(head)
    if (bw, bh) != (hw, hh):
        return 1.0, hw, hh, None
    diff = bytearray(len(hp))
    changed = 0
    for i in range(0, len(hp), 4):
        if (abs(hp[i] - bp[i]) > tolerance or abs(hp[i + 1] - bp[i + 1]) > tolerance
                or abs(hp[i + 2] - bp[i + 2]) > tolerance):
            changed += 1
            diff[i:i + 4] = b"\xff\x00\xff\xff"
        else:
            diff[i] = (hp[i] + 2 * 255) // 3
            diff[i + 1] = (hp[i + 1] + 2 * 255) // 3
            diff[i + 2] = (hp[i + 2] + 2 * 255) // 3
            diff[i + 3] = 255
    return changed / max(1, hw * hh), hw, hh, diff


def digest(path: Path) -> str:
    with path.open("rb") as handle:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(handle, "sha256").hexdigest()
        h = hashlib.sha256()
        buf = bytearray(256 * 1024)
        view = memoryview(buf)
        while True:
            n = handle.readinto(buf)
            if not n:
                break
            h.update(view[:n])
        return h.hexdigest()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("base", type=Path)
    parser.add_argument("head", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--summary", type=Path)
    parser.add_argument("--threshold", type=float, default=0.001)
    parser.add_argument("--tolerance", type=int, default=8)
    args = parser.parse_args(argv)
    args.out.mkdir(parents=True, exist_ok=True)
    base = {p.name: p for p in args.base.glob("*.png")}
    head = {p.name: p for p in args.head.glob("*.png")}
    result = {"changed": [], "added": sorted(set(head) - set(base)), "removed": sorted(set(base) - set(head)),
              "unchanged": 0, "errors": []}
    common = sorted(set(base) & set(head))

    def _compare_one(name: str):
        if digest(base[name]) == digest(head[name]):
            return ("unchanged", None)
        try:
            fraction, width, height, diff = compare(base[name], head[name], args.tolerance)
        except (ValueError, zlib.error) as error:
            return ("error", f"{name}: {error}")
        if fraction <= args.threshold:
            return ("unchanged", None)
        stem = name.removesuffix(".png")
        if diff is not None:
            write_png(args.out / f"{stem}.diff.png", width, height, bytes(diff))
        shutil.copy(head[name], args.out / f"{stem}.head.png")
        shutil.copy(base[name], args.out / f"{stem}.base.png")
        return ("changed", {"shot": name, "changed_fraction": round(fraction, 5), "size_changed": diff is None})

    if len(common) <= 1:
        outcomes = [_compare_one(name) for name in common]
    else:
        with ThreadPoolExecutor(max_workers=min(8, len(common))) as pool:
            outcomes = list(pool.map(_compare_one, common))
    for kind, payload in outcomes:
        if kind == "unchanged":
            result["unchanged"] += 1
        elif kind == "error":
            result["errors"].append(payload)
        else:
            result["changed"].append(payload)
    for name in result["added"]:
        shutil.copy(head[name], args.out / f"{name.removesuffix('.png')}.head.png")
    (args.out / "diff.json").write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    lines = [f"### UI gallery: {len(result['changed'])} changed, {len(result['added'])} added, "
             f"{len(result['removed'])} removed, {result['unchanged']} unchanged"]
    if result["changed"] or result["added"] or result["removed"]:
        lines += ["", "| shot | change |", "|---|---|"]
        lines += [f"| `{c['shot']}` | {'size changed' if c['size_changed'] else f'{c['changed_fraction']:.2%} of pixels'} |"
                  for c in result["changed"]]
        lines += [f"| `{n}` | added |" for n in result["added"]]
        lines += [f"| `{n}` | removed |" for n in result["removed"]]
        lines += ["", "The `ui-gallery-diff` artifact has each changed shot's head, base and diff "
                  "(`*.diff.png`: changed pixels in magenta)."]
    lines += [f"- could not compare {e}" for e in result["errors"]]
    text = "\n".join(lines) + "\n"
    print(text)
    if args.summary:
        with args.summary.open("a", encoding="utf-8") as summary:
            summary.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
