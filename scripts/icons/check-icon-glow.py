#!/usr/bin/env python3
"""Fail when a rendered cmux app icon loses the chevron's glow.

The cmux chevron carries a soft glow (a halo in the chevron's own color that fades into the
icon body). This check renders every AppIcons/*.icon with Icon Composer's ictool in each macOS
look (Default, Dark, ClearLight, ClearDark, TintedLight, TintedDark) at 1024, 128 and 32 px and
measures the halo:

1. The background is the median color of six points of the icon body away from the chevron.
2. The glyph is every pixel far from the background (more than 60% of the 95th-percentile
   distance); its mean color is the glyph color. The analysis covers the top 76% of the icon,
   above the channel band of the Debug, Nightly and RC icons.
3. A halo pixel lies above the glyph (its nearest glyph pixel is below it), within 6% of the
   icon width, and on the color line from the background toward that glyph pixel's color: a
   glow is the glyph's own color fading out, all around it. A drop shadow falls below the glyph,
   and a dark or gray one is off that color line.
4. The glow score is the summed halo strength divided by the glyph's outline length, in
   pixels. A crisp shape, with or without a drop shadow, scores almost 0.

Usage (macOS with Xcode 26 or later):
    scripts/icons/check-icon-glow.py                     # every AppIcons/*.icon, every look, 3 sizes,
                                                         # and the appiconset fallback PNGs
    scripts/icons/check-icon-glow.py --png a.png b.png   # score existing renders
Exit status 1 when any render scores below the floor for its size.
"""
from __future__ import annotations

import argparse
import pathlib
import struct
import subprocess
import sys
import tempfile
import zlib

LOOKS = ("Default", "Dark", "ClearLight", "ClearDark", "TintedLight", "TintedDark")
SIZES = (1024, 128, 32)
# Floors, measured on the original icon (manaflow-ai/cmux#1005) and a flat chevron
# (manaflow-ai/cmux#75539): see the PR that added this check.
FLOORS = {1024: 2.5, 128: 0.3, 32: 0.035}
BG_POINTS = ((0.12, 0.5), (0.5, 0.06), (0.9, 0.3), (0.9, 0.7), (0.12, 0.2), (0.12, 0.75))
REGION_BOTTOM = 0.76
HALO_REACH = 0.06


def floor_for(size: int) -> float:
    """The floor for an icon body `size` px wide. The halo grows with the size (it is a fixed share of
    the icon), so between the measured sizes the floor is interpolated linearly; past them it scales."""
    pts = sorted(FLOORS.items())
    if size <= pts[0][0]:
        return pts[0][1] * size / pts[0][0]
    if size >= pts[-1][0]:
        return pts[-1][1] * size / pts[-1][0]
    for (s0, f0), (s1, f1) in zip(pts, pts[1:]):
        if s0 <= size <= s1:
            return f0 + (size - s0) / (s1 - s0) * (f1 - f0)
    return pts[-1][1]


def read_png(path: pathlib.Path) -> tuple[int, int, list[tuple[float, float, float, float]]]:
    """Decode a non-interlaced 8- or 16-bit RGB or RGBA PNG into rows of (r, g, b, a) in 0..1."""
    data = path.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"{path}: not a PNG")
    pos, idat, ihdr = 8, bytearray(), None
    while pos < len(data):
        (length,) = struct.unpack(">I", data[pos:pos + 4])
        kind = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + length]
        if kind == b"IHDR":
            ihdr = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
        pos += 12 + length
    if ihdr is None:
        raise ValueError(f"{path}: no IHDR")
    width, height, depth, ctype, _, _, interlace = ihdr
    if depth not in (8, 16) or ctype not in (2, 6) or interlace:
        raise ValueError(f"{path}: unsupported PNG (depth {depth}, color type {ctype}, interlace {interlace})")
    channels = 4 if ctype == 6 else 3
    bpp = channels * depth // 8
    stride = width * bpp
    raw = zlib.decompress(bytes(idat))
    prev = bytearray(stride)
    pixels: list[tuple[float, float, float, float]] = []
    scale = 65535.0 if depth == 16 else 255.0
    fmt = ">" + "H" * (stride // 2) if depth == 16 else None
    i = 0
    for _ in range(height):
        ftype = raw[i]
        if ftype > 4:
            raise ValueError(f"{path}: unknown PNG filter type {ftype}")
        line = bytearray(raw[i + 1:i + 1 + stride])
        i += 1 + stride
        for x in range(stride):
            a = line[x - bpp] if x >= bpp else 0
            b = prev[x]
            c = prev[x - bpp] if x >= bpp else 0
            if ftype == 1:
                line[x] = (line[x] + a) & 0xFF
            elif ftype == 2:
                line[x] = (line[x] + b) & 0xFF
            elif ftype == 3:
                line[x] = (line[x] + ((a + b) >> 1)) & 0xFF
            elif ftype == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 0xFF
        prev = line
        vals = struct.unpack(fmt, bytes(line)) if fmt else line
        for x in range(width):
            v = vals[x * channels:(x + 1) * channels]
            alpha = v[3] / scale if channels == 4 else 1.0
            pixels.append((v[0] / scale, v[1] / scale, v[2] / scale, alpha))
    return width, height, pixels


def _dist(p, q) -> float:
    return ((p[0] - q[0]) ** 2 + (p[1] - q[1]) ** 2 + (p[2] - q[2]) ** 2) ** 0.5


def body_box(width: int, height: int, pixels) -> tuple[int, int, int, int]:
    """The opaque icon body's box (x0, y0, x1, y1), exclusive. ictool fills the image with the body;
    an .icns or appiconset image keeps the macOS grid's transparent margin around it."""
    x0, y0, x1, y1 = width, height, -1, -1
    for y in range(height):
        row = y * width
        for x in range(width):
            if pixels[row + x][3] > 0.9:
                x0, x1 = min(x0, x), max(x1, x)
                y0, y1 = min(y0, y), max(y1, y)
    if x1 < 0:
        return 0, 0, width, height
    return x0, y0, x1 + 1, y1 + 1


def glow_score(width: int, height: int, pixels) -> tuple[float, str, int]:
    """Halo depth in pixels around the glyph (see the module docstring), a note, and the body width."""
    def at(x, y):
        return pixels[y * width + x]

    bx0, by0, bx1, by1 = body_box(width, height, pixels)
    bw, bh = bx1 - bx0, by1 - by0
    samples = sorted(
        (at(min(bx1 - 1, bx0 + int(fx * bw)), min(by1 - 1, by0 + int(fy * bh))) for fx, fy in BG_POINTS),
        key=lambda p: p[0] + p[1] + p[2],
    )
    mid = samples[len(samples) // 2 - 1:len(samples) // 2 + 1]
    bg = tuple((mid[0][k] + mid[1][k]) / 2 for k in range(3))
    bottom = max(1, by0 + int(bh * REGION_BOTTOM))
    region = [(x, y) for y in range(by0, bottom) for x in range(bx0, bx1) if at(x, y)[3] > 0.9]
    if not region:
        return 0.0, "no opaque body", bw
    dists = sorted(_dist(at(x, y), bg) for x, y in region)
    strength = dists[int(0.95 * (len(dists) - 1))]
    if strength < 0.12:
        return 0.0, "no glyph", bw
    cut = 0.6 * strength
    glyph = [[False] * width for _ in range(height)]
    for x, y in region:
        if _dist(at(x, y), bg) > cut:
            glyph[y][x] = True

    # Chamfer distance transform to the glyph, carrying the nearest glyph pixel.
    inf = float("inf")
    dist = [[0.0 if glyph[y][x] else inf for x in range(width)] for y in range(height)]
    near = [[(x, y) if glyph[y][x] else None for x in range(width)] for y in range(height)]
    d1, d2 = 1.0, 1.41421356
    for y in range(height):
        for x in range(width):
            for dx, dy, w in ((-1, 0, d1), (0, -1, d1), (-1, -1, d2), (1, -1, d2)):
                nx, ny = x + dx, y + dy
                if 0 <= nx < width and 0 <= ny < height and dist[ny][nx] + w < dist[y][x]:
                    dist[y][x] = dist[ny][nx] + w
                    near[y][x] = near[ny][nx]
    for y in range(height - 1, -1, -1):
        for x in range(width - 1, -1, -1):
            for dx, dy, w in ((1, 0, d1), (0, 1, d1), (1, 1, d2), (-1, 1, d2)):
                nx, ny = x + dx, y + dy
                if 0 <= nx < width and 0 <= ny < height and dist[ny][nx] + w < dist[y][x]:
                    dist[y][x] = dist[ny][nx] + w
                    near[y][x] = near[ny][nx]

    reach = max(1.5, HALO_REACH * bw)
    energy = 0.0
    for x, y in region:
        if glyph[y][x] or dist[y][x] > reach or near[y][x] is None:
            continue
        gx, gy = near[y][x]
        if gy <= y:
            # Only the halo above the glyph: a glow spreads all around it, a drop shadow (even one in
            # the glyph's color) falls below it.
            continue
        g = at(gx, gy)
        axis = tuple(g[k] - bg[k] for k in range(3))
        norm2 = sum(a * a for a in axis)
        if norm2 < 1e-6:
            continue
        p = at(x, y)
        off = tuple(p[k] - bg[k] for k in range(3))
        t = sum(off[k] * axis[k] for k in range(3)) / norm2
        if t <= 0.03:
            continue
        resid = sum((off[k] - t * axis[k]) ** 2 for k in range(3)) ** 0.5
        if resid > 0.5 * t * norm2 ** 0.5 + 0.02:
            continue
        energy += min(t, 1.0)
    outline = 0
    for x, y in region:
        if glyph[y][x] and y < bottom - 1:
            if any(
                not (0 <= x + dx < width and 0 <= y + dy < height) or not glyph[y + dy][x + dx]
                for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1))
            ):
                outline += 1
    if outline == 0:
        return 0.0, "no glyph outline", bw
    return energy / outline, "", bw


MIN_BODY = 32  # an icon body under 32 px is too small to show a glow


def score_file(png: pathlib.Path, name: str) -> tuple[str, int, float, float, str] | None:
    """One row for an image, or None when its icon body is under MIN_BODY px."""
    w, h, px = read_png(png)
    score, note, body = glow_score(w, h, px)
    if body < MIN_BODY:
        return None
    return name, body, score, floor_for(body), note


def fallback_rows(root: pathlib.Path, icon_names: list[str], max_body: int = 0) -> list[tuple[str, int, float, float, str]]:
    """The flat fallback for macOS 14 to 26: every Assets.xcassets/<icon>.appiconset image, light and dark.
    Needs no ictool, so it also runs on Linux. max_body > 0 skips larger images (for a fast CI run)."""
    rows = []
    for name in icon_names:
        set_dir = root / "Assets.xcassets" / f"{name}.appiconset"
        if not set_dir.is_dir():
            continue
        for png in sorted(set_dir.glob("*.png")):
            if max_body:
                (w,) = struct.unpack(">I", png.read_bytes()[16:20])
                if w > max_body * 1024 // 824 + 1:
                    continue
            row = score_file(png, f"{name} {png.name}")
            if row:
                rows.append(row)
    return rows


def ictool() -> pathlib.Path:
    dev = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True, check=True).stdout.strip()
    tool = pathlib.Path(dev).parent / "Applications/Icon Composer.app/Contents/Executables/ictool"
    if not tool.exists():
        sys.exit(f"ictool not found at {tool} (needs Xcode 26 or later)")
    return tool


def render(tool: pathlib.Path, icon: pathlib.Path, look: str, size: int, out: pathlib.Path) -> None:
    subprocess.run(
        [str(tool), str(icon), "--export-image", "--output-file", str(out), "--platform", "macOS",
         "--rendition", look, "--width", str(size), "--height", str(size), "--scale", "1"],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=True,
    )


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--png", nargs="+", type=pathlib.Path, help="score these images (size = their icon body's width)")
    ap.add_argument("--icons", nargs="+", type=pathlib.Path, help="the .icon documents (default: AppIcons/*.icon)")
    ap.add_argument("--sizes", nargs="+", type=int, default=list(SIZES))
    ap.add_argument("--looks", nargs="+", default=list(LOOKS))
    args = ap.parse_args(argv)

    failures = 0
    rows: list[tuple[str, int, float, float, str]] = []
    if args.png:
        for png in args.png:
            row = score_file(png, png.name)
            if row:
                rows.append(row)
            else:
                print(f"skip {png.name:<40} icon body under {MIN_BODY}px")
    else:
        root = pathlib.Path(__file__).resolve().parents[2]
        icons = args.icons or sorted((root / "AppIcons").glob("*.icon"))
        tool = ictool()
        with tempfile.TemporaryDirectory() as td:
            for icon in icons:
                for size in args.sizes:
                    for look in args.looks:
                        out = pathlib.Path(td) / f"{icon.stem}-{size}-{look}.png"
                        render(tool, icon, look, size, out)
                        w, h, px = read_png(out)
                        score, note, body = glow_score(w, h, px)
                        rows.append((f"{icon.stem} {look}", body, score, floor_for(body), note))
        rows += fallback_rows(root, [icon.stem for icon in icons])
    for name, size, score, floor, note in rows:
        ok = score >= floor
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name:<40} {size:>5}px  glow {score:5.2f}  (floor {floor:.2f}) {note}")
    if failures:
        print(f"{failures} render(s) lost the chevron glow", file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
