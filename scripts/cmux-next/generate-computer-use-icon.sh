#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Writes Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Resources/ComputerUseIcon.icns from Computer Use's tile,
# webviews/src/agent-session/acpmux/icons/computerUseTile.png (Lucas's midnight cursor, the one the composer's
# @computer-use and the Computer Use setup window's head draw). The icns is what the setup's drag row, its drag
# image, the agent permission card and the bundled helper (System Settings' Privacy & Security rows) show
# (CmuxNextDesign's ComputerUseAppIcon, bundle-screen-sharing-helper.sh), so every place shows the same tile.
#
# Each size keeps 9% of its side clear on every edge, as the setup window's head does (onboarding styles.css,
# `.onb-cu-helper[data-tile]`): the tile fills its picture, an app icon does not. The tile is 192 px, so the icns
# stops at 256 px (icon_128x128@2x -> ic13; macOS scales ic13 for 256@1x and bigger places, matching AppIcon-Nightly.icns
# without duplicating the 256 px PNG in ic08). Embedded PNG slices are then losslessly recompressed (zlib level 9,
# optimal scanline filters, non-rendering eXIf stripped).
#
# Run it on a Mac (sips, iconutil, python3) after the tile changes; ComputerUseAppIconTests fails when the two differ.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tile="$repo_root/webviews/src/agent-session/acpmux/icons/computerUseTile.png"
out="${1:-$repo_root/Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Resources/ComputerUseIcon.icns}"
[[ -f "$tile" ]] || { echo "error: no tile at $tile" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
iconset="$work/ComputerUseIcon.iconset"
mkdir -p "$iconset"
# <file name> <pixels>
for spec in icon_16x16:16 icon_16x16@2x:32 icon_32x32:32 icon_32x32@2x:64 icon_128x128:128 icon_128x128@2x:256; do
  name="${spec%%:*}"; side="${spec##*:}"
  inner=$(( (side * 82 + 50) / 100 ))   # 9% clear on each side
  sips -z "$inner" "$inner" "$tile" --out "$work/inner.png" >/dev/null
  sips --padToHeightWidth "$side" "$side" "$work/inner.png" --out "$iconset/$name.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$out"

python3 - "$out" <<'EOF'
from __future__ import annotations

import struct
import sys
import zlib
from pathlib import Path


def unfilter_rgba(png_bytes: bytes) -> tuple[int, int, bytes, bytes, list[tuple[bytes, bytes]]]:
    assert png_bytes[:8] == b"\x89PNG\r\n\x1a\n"
    p = 8
    ihdr = None
    kept_pre: list[tuple[bytes, bytes]] = []
    idat = bytearray()
    while p < len(png_bytes):
        clen = struct.unpack(">I", png_bytes[p : p + 4])[0]
        ctype = png_bytes[p + 4 : p + 8]
        cdata = png_bytes[p + 8 : p + 8 + clen]
        if ctype == b"IHDR":
            ihdr = cdata
        elif ctype == b"IDAT":
            idat.extend(cdata)
        elif ctype in (b"sRGB", b"gAMA", b"cHRM", b"iCCP", b"PLTE", b"tRNS"):
            kept_pre.append((ctype, cdata))
        p += 12 + clen
    assert ihdr is not None
    w, h, bd, ct, _comp, _flt, inter = struct.unpack(">IIBBBBB", ihdr)
    if not (bd == 8 and ct == 6 and inter == 0):
        return (w, h, ihdr, b"", kept_pre)
    raw_scan = zlib.decompress(bytes(idat))
    bpp = 4
    stride = w * bpp
    pixels = bytearray()
    pos = 0
    prev = bytearray(stride)
    for _ in range(h):
        ft = raw_scan[pos]
        pos += 1
        row = bytearray(raw_scan[pos : pos + stride])
        pos += stride
        if ft == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ft == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ft == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif ft == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        pixels.extend(row)
        prev = row
    return (w, h, ihdr, bytes(pixels), kept_pre)


def recompress_png_lossless(png_bytes: bytes) -> bytes:
    w, h, ihdr, pixels, kept_pre = unfilter_rgba(png_bytes)
    if not pixels:
        return png_bytes
    bpp = 4
    stride = w * bpp
    rows = [pixels[y * stride : (y + 1) * stride] for y in range(h)]

    def filter_row(row: bytes, prev_row: bytes, ft: int) -> bytearray:
        buf = bytearray(stride)
        if ft == 0:
            buf[:] = row
        elif ft == 1:
            for i in range(stride):
                buf[i] = (row[i] - (row[i - bpp] if i >= bpp else 0)) & 0xFF
        elif ft == 2:
            for i in range(stride):
                buf[i] = (row[i] - prev_row[i]) & 0xFF
        elif ft == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                buf[i] = (row[i] - ((a + prev_row[i]) >> 1)) & 0xFF
        elif ft == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev_row[i]
                c = prev_row[i - bpp] if i >= bpp else 0
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                buf[i] = (row[i] - pr) & 0xFF
        return buf

    def encode_filtered(mode: int | str) -> bytes:
        out = bytearray()
        prev_row = bytes(stride)
        for row in rows:
            if mode == "heur":
                best_ft, best_buf, best_score = 0, bytearray(), 1 << 30
                for ft in range(5):
                    buf = filter_row(row, prev_row, ft)
                    score = sum(x if x < 128 else 256 - x for x in buf)
                    if score < best_score:
                        best_ft, best_buf, best_score = ft, buf, score
                out.append(best_ft)
                out.extend(best_buf)
            else:
                out.append(int(mode))
                out.extend(filter_row(row, prev_row, int(mode)))
            prev_row = row
        return bytes(out)

    best_idat = None
    for mode in (0, 1, 2, 3, 4, "heur"):
        filt = encode_filtered(mode)
        for strat in (zlib.Z_DEFAULT_STRATEGY, zlib.Z_FILTERED):
            co = zlib.compressobj(9, zlib.DEFLATED, 15, 9, strat)
            z = co.compress(filt) + co.flush()
            if best_idat is None or len(z) < len(best_idat):
                best_idat = z

    def mk(ct: bytes, cd: bytes) -> bytes:
        return struct.pack(">I", len(cd)) + ct + cd + struct.pack(">I", zlib.crc32(ct + cd) & 0xFFFFFFFF)

    res = bytearray(b"\x89PNG\r\n\x1a\n")
    res += mk(b"IHDR", ihdr)
    for ct, cd in kept_pre:
        res += mk(ct, cd)
    res += mk(b"IDAT", best_idat or b"")
    res += mk(b"IEND", b"")
    opt = bytes(res)
    if len(opt) >= len(png_bytes):
        return png_bytes
    assert unfilter_rgba(opt)[3] == pixels, "lossless PNG verification failed"
    return opt


path = Path(sys.argv[1])
icns = path.read_bytes()
assert icns[:4] == b"icns"
pos = 8
body = bytearray()
while pos < len(icns):
    tag = icns[pos : pos + 4]
    sz = struct.unpack(">I", icns[pos + 4 : pos + 8])[0]
    payload = icns[pos + 8 : pos + sz]
    pos += sz
    if payload.startswith(b"\x89PNG"):
        payload = recompress_png_lossless(payload)
    body += tag + struct.pack(">I", 8 + len(payload)) + payload
path.write_bytes(b"icns" + struct.pack(">I", 8 + len(body)) + bytes(body))
EOF

echo "wrote $out from $tile"
