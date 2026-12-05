#!/usr/bin/env python3
"""Compare the fuzz tour's surface screenshots across macOS releases: blank or broken renders.

The tour (fuzz.py TOUR) leaves shot-<surface>.png with the same names on every release. For each surface this
reads every release's shot and flags:
  blank      the frame is one flat color (a window that never drew, a black or white surface)
  differs    the frame is far from the same surface on the reference release (the newest one that has it,
             or --reference) after both are reduced to a 96x60 luminance grid; wallpaper and menu bar
             differ between majors, so `differs` is a candidate for a person to look at, not a verdict
Usage:
  render_diff.py ROOT [--reference 27.2] [--json OUT]
ROOT holds one folder per release (ROOT/<version>/shot-*.png), as sweep.sh's results unpack. Stdlib only:
it reads the PNGs rfb.py writes (8-bit RGB or RGBA, any filter).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import struct
import sys
import zlib

GRID_W, GRID_H = 96, 60
BLANK_STDDEV = 2.0      # luminance stddev of the grid under this: one flat color
DIFFERS_MEAN = 28.0     # mean absolute luminance difference (0-255) of the grids over this: differs


def version_key(v: str) -> tuple[int, ...]:
    return tuple(int(x) for x in re.findall(r"\d+", v)[:3]) + (0,) * (3 - len(re.findall(r"\d+", v)[:3]))


def read_png(path: str) -> tuple[int, int, int, bytes]:
    """(width, height, bytes per pixel, unfiltered pixel rows) of an 8-bit RGB or RGBA PNG."""
    data = open(path, "rb").read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG")
    pos, idat, w, h = 8, bytearray(), 0, 0
    bpp = 3
    while pos < len(data):
        (length,) = struct.unpack(">I", data[pos:pos + 4])
        kind, body = data[pos + 4:pos + 8], data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            w, h, depth, color = struct.unpack(">IIBB", body[:10])
            if depth != 8 or color not in (2, 6):
                raise ValueError(f"unsupported PNG (depth {depth}, color type {color})")
            bpp = 3 if color == 2 else 4
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    out = bytearray(h * stride)
    prev = bytearray(stride)
    for y in range(h):
        f = raw[y * (stride + 1)]
        line = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        if f == 1:
            for i in range(bpp, stride):
                line[i] = (line[i] + line[i - bpp]) & 0xFF
        elif f == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif f == 3:
            for i in range(stride):
                line[i] = (line[i] + ((line[i - bpp] if i >= bpp else 0) + prev[i]) // 2) & 0xFF
        elif f == 4:
            for i in range(stride):
                a = line[i - bpp] if i >= bpp else 0
                b, c = prev[i], prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 0xFF
        out[y * stride:(y + 1) * stride] = line
        prev = line
    return w, h, bpp, bytes(out)


def grid(path: str) -> list[float]:
    """Mean luminance of each cell of a GRID_W x GRID_H grid (sampled every 4th pixel in a cell)."""
    w, h, bpp, px = read_png(path)
    cells = []
    for gy in range(GRID_H):
        y0, y1 = gy * h // GRID_H, max(gy * h // GRID_H + 1, (gy + 1) * h // GRID_H)
        for gx in range(GRID_W):
            x0, x1 = gx * w // GRID_W, max(gx * w // GRID_W + 1, (gx + 1) * w // GRID_W)
            total = n = 0
            for y in range(y0, y1, 4):
                row = y * w * bpp
                for x in range(x0, x1, 4):
                    i = row + x * bpp
                    total += 0.2126 * px[i] + 0.7152 * px[i + 1] + 0.0722 * px[i + 2]
                    n += 1
            cells.append(total / max(n, 1))
    return cells


def stddev(v: list[float]) -> float:
    m = sum(v) / len(v)
    return (sum((x - m) ** 2 for x in v) / len(v)) ** 0.5


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("root")
    ap.add_argument("--reference", help="release to compare against (default: the newest that has the surface)")
    ap.add_argument("--json", help="write the full report here")
    o = ap.parse_args()
    shots: dict[str, dict[str, str]] = {}
    for version in os.listdir(o.root):
        d = os.path.join(o.root, version)
        if not os.path.isdir(d):
            continue
        for name in os.listdir(d):
            m = re.fullmatch(r"shot-([a-z0-9-]+)\.png", name)
            if m:
                shots.setdefault(m.group(1), {})[version] = os.path.join(d, name)
    report = {"surfaces": {}, "flags": []}
    for surface in sorted(shots):
        by_version = shots[surface]
        ref = o.reference if o.reference in by_version else max(by_version, key=version_key)
        grids = {}
        for v, path in by_version.items():
            try:
                grids[v] = grid(path)
            except (ValueError, OSError, zlib.error, struct.error) as e:
                report["flags"].append({"surface": surface, "version": v, "kind": "unreadable", "detail": str(e)})
        rows = {}
        for v, g in sorted(grids.items(), key=lambda kv: version_key(kv[0])):
            sd = stddev(g)
            diff = (sum(abs(a - b) for a, b in zip(g, grids[ref])) / len(g)) if ref in grids else None
            rows[v] = {"stddev": round(sd, 2), "diff_vs_ref": None if diff is None else round(diff, 1)}
            if sd < BLANK_STDDEV:
                report["flags"].append({"surface": surface, "version": v, "kind": "blank", "stddev": round(sd, 2),
                                        "shot": by_version[v]})
            elif diff is not None and v != ref and diff > DIFFERS_MEAN:
                report["flags"].append({"surface": surface, "version": v, "kind": "differs", "diff": round(diff, 1),
                                        "reference": ref, "shot": by_version[v], "reference_shot": by_version[ref]})
        report["surfaces"][surface] = {"reference": ref, "releases": rows}
    for f in report["flags"]:
        print("%-8s %-22s %-8s %s" % (f["kind"], f["surface"], f["version"],
                                      f.get("diff", f.get("stddev", f.get("detail", "")))))
    print("RENDER %d surfaces, %d flags (%d blank)" % (len(shots), len(report["flags"]),
                                                       sum(1 for f in report["flags"] if f["kind"] == "blank")))
    if o.json:
        json.dump(report, open(o.json, "w"), indent=1)
    return 0


if __name__ == "__main__":
    sys.exit(main())
