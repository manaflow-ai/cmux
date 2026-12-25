# SPDX-License-Identifier: MIT
"""Is the agent cursor on screen? A probe outside the server under test.

cmux Computer Use draws its agent cursor, a 24 pt blue kite, in a click-through panel of the worker
process (cmux-tui/crates/cmux-computer-use/src/platform/macos/overlay.rs) with its tip on the point it acts
on. The server's own screenshots may leave it out, so this probe reads the screen the way the person sees
it: `screencapture` of a small region around the point, before and after a move, and counts the pixels that
turned kite blue. Standard library only: a minimal PNG decoder (8-bit RGB or RGBA, not interlaced, which is
what screencapture writes). The harness's Python needs Screen Recording (cu-driver-eval/tcc-grant.sh grants
it in the eval guest).
"""
from __future__ import annotations

import os
import struct
import subprocess
import tempfile
import time
import zlib

# Kite blue: the logo's sky, cmux blue and deep blue all have blue well above red.
MIN_BLUE, MIN_BLUE_OVER_RED = 140, 60
# A pixel the move changed: the sum of its RGB differences.
MIN_CHANGE = 48
# A 24 pt kite at 1x covers a few hundred pixels; a focus ring or a hover tint covers fewer kite-blue ones.
MIN_KITE_PIXELS = 40


def decode_png(data: bytes) -> tuple[int, int, int, bytes]:
    """(width, height, channels, rows): rows is width*channels bytes per row, top to bottom."""
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG")
    pos, idat, w = 8, [], None
    while pos < len(data):
        length, kind = struct.unpack(">I4s", data[pos:pos + 8])
        chunk = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            w, h, depth, ctype, _, _, interlace = struct.unpack(">IIBBBBB", chunk)
            if depth != 8 or ctype not in (2, 6) or interlace:
                raise ValueError(f"unsupported PNG: depth {depth} color type {ctype} interlace {interlace}")
            ch = 3 if ctype == 2 else 4
        elif kind == b"IDAT":
            idat.append(chunk)
        elif kind == b"IEND":
            break
    if w is None:
        raise ValueError("PNG has no IHDR")
    raw = zlib.decompress(b"".join(idat))
    stride = w * ch
    out = bytearray(stride * h)
    prev = bytearray(stride)
    for y in range(h):
        f = raw[y * (stride + 1)]
        line = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        if f == 1:
            for i in range(ch, stride):
                line[i] = (line[i] + line[i - ch]) & 0xFF
        elif f == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif f == 3:
            for i in range(stride):
                left = line[i - ch] if i >= ch else 0
                line[i] = (line[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif f == 4:
            for i in range(stride):
                a = line[i - ch] if i >= ch else 0
                b = prev[i]
                c = prev[i - ch] if i >= ch else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pred = a if pa <= pb and pa <= pc else b if pb <= pc else c
                line[i] = (line[i] + pred) & 0xFF
        elif f != 0:
            raise ValueError(f"bad PNG filter {f}")
        out[y * stride:(y + 1) * stride] = line
        prev = line
    return w, h, ch, bytes(out)


def kite_pixels(before: bytes, after: bytes) -> dict:
    """Pixels that turned kite blue between two captures of one region, with their centroid (0-1 of the image)."""
    wb, hb, cb, pb = decode_png(before)
    wa, ha, ca, pa = decode_png(after)
    if (wb, hb) != (wa, ha):
        raise ValueError(f"captures differ in size: {wb}x{hb} and {wa}x{ha}")
    count = sx = sy = changed = 0
    for y in range(ha):
        for x in range(wa):
            i, j = (y * wa + x) * ca, (y * wb + x) * cb
            r, g, b = pa[i], pa[i + 1], pa[i + 2]
            diff = abs(r - pb[j]) + abs(g - pb[j + 1]) + abs(b - pb[j + 2])
            if diff < MIN_CHANGE:
                continue
            changed += 1
            if b >= MIN_BLUE and b - r >= MIN_BLUE_OVER_RED:
                count += 1
                sx += x
                sy += y
    return {"kite_px": count, "changed_px": changed, "size": [wa, ha],
            "centroid": [round(sx / count / wa, 3), round(sy / count / ha, 3)] if count else None}


def capture(x: float, y: float, w: float, h: float) -> bytes:
    """The screen's region in global points, as the person sees it (macOS screencapture)."""
    fd, path = tempfile.mkstemp(suffix=".png")
    os.close(fd)
    try:
        subprocess.run(["screencapture", "-x", "-t", "png", f"-R{int(x)},{int(y)},{int(w)},{int(h)}", path],
                       check=True, capture_output=True, timeout=20)
        with open(path, "rb") as f:
            return f.read()
    finally:
        os.unlink(path)


def glide(base: bytes, frames: list[bytes], start: float, end: float, tol: float) -> dict:
    """Does the agent cursor animate? FRAMES are captures of one strip taken while it moves from START to END
    (0-1 of the strip's width), BASE the strip with the kite resting at START. A playing glide shows the kite
    between the two in at least one frame and ends at END; a jump shows it only at END. TOL is the kite's own
    width, 0-1 of the strip: its body hangs right of its tip."""
    xs = []
    for f in frames:
        k = kite_pixels(base, f)
        xs.append(k["centroid"][0] if k["kite_px"] >= MIN_KITE_PIXELS else None)
    lo, hi = sorted((start, end))
    between = sum(1 for x in xs if x is not None and lo + tol < x < hi - tol)
    seen = [x for x in xs if x is not None]
    toward = 1 if end >= start else -1
    backward = sum(1 for p, q in zip(seen, seen[1:]) if (q - p) * toward < -tol)
    return {"frames": len(frames), "kite_frames": len(seen), "between": between, "backward": backward,
            "ends_at_target": bool(seen) and abs(seen[-1] - end) <= 2 * tol,
            "xs": [None if x is None else round(x, 3) for x in xs]}


def capture_burst(x: float, y: float, w: float, h: float, seconds: float) -> list[bytes]:
    """Captures of one region, back to back for SECONDS (screencapture of a small region takes tens of ms)."""
    out, end = [], time.monotonic() + seconds
    while time.monotonic() < end:
        out.append(capture(x, y, w, h))
    return out
