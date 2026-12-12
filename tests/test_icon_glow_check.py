#!/usr/bin/env python3
"""scripts/icons/check-icon-glow.py tells a glowing chevron from a flat one.

The fixtures are real Icon Composer renders (ictool, macOS looks) of three icons:
- orig-*: the original glowing chevron (manaflow-ai/cmux#1005);
- aziz-*: a flat neutral chevron (manaflow-ai/cmux#75539, on hold for losing the glow);
- prev-*: a flat gradient chevron with a glyph-colored drop shadow (an earlier draft of #75648),
  which must not count as a glow;
plus ours-icns-256 (the .icns fallback actool built from this branch's AppIcon-Debug.icon) and
aziz-nightly-appiconset-256 (#75539's flat Nightly fallback), which keep the macOS grid's margin.
Synthetic images check the same rule without ictool.
"""
from __future__ import annotations

import importlib.util
import math
import pathlib
import struct
import sys
import tempfile
import unittest
import zlib

ROOT = pathlib.Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "tests/fixtures/icon_glow"
# sha256 of "cmux-icon-chevron 2.png" in the AppIcon.icon of manaflow-ai/cmux#1005 (3566b6ec2170).
ORIGINAL_CHEVRON_SHA256 = "a6ce2ace4330a8aff4aa47b3297acb852542b4b86cee6a339d24498d71440bff"
spec = importlib.util.spec_from_file_location("check_icon_glow", ROOT / "scripts/icons/check-icon-glow.py")
glow = importlib.util.module_from_spec(spec)
spec.loader.exec_module(glow)


def score(path: pathlib.Path) -> tuple[float, float]:
    w, h, px = glow.read_png(path)
    s, _, body = glow.glow_score(w, h, px)
    return s, glow.floor_for(body)


CHEVRON = [(320, 193), (777, 512), (320, 831), (320, 689), (567, 512), (320, 335)]


def _inside(x: float, y: float) -> bool:
    hit = False
    for (x0, y0), (x1, y1) in zip(CHEVRON, CHEVRON[1:] + CHEVRON[:1]):
        if (y0 > y) != (y1 > y) and x < x0 + (y - y0) * (x1 - x0) / (y1 - y0):
            hit = not hit
    return hit


def synthetic(size: int, halo: str) -> list[tuple[float, float, float, float]]:
    """White body, blue chevron; halo is "none", "glow" (all around) or "shadow" (below only)."""
    k = 1024 / size
    blue = (0.02, 0.6, 1.0)
    cover = [[0.0] * size for _ in range(size)]
    for y in range(size):
        for x in range(size):
            hits = sum(_inside((x + (i + 0.5) / 4) * k, (y + (j + 0.5) / 4) * k) for i in range(4) for j in range(4))
            cover[y][x] = hits / 16
    reach = max(1, round(size * 0.03))
    out = []
    for y in range(size):
        for x in range(size):
            a = cover[y][x]
            h = 0.0
            if halo != "none" and a < 1:
                best = 0.0
                for dy in range(-reach, reach + 1):
                    for dx in range(-reach, reach + 1):
                        sx, sy = x + dx, y + dy
                        if halo == "shadow" and dy > -1:
                            continue  # the shadow only falls below: its source is above
                        if 0 <= sx < size and 0 <= sy < size and cover[sy][sx] > 0.5:
                            best = max(best, math.exp(-math.hypot(dx, dy) / (reach / 2)))
                h = 0.7 * best
            m = max(a, h * (1 - a))
            out.append(tuple(1 + (blue[c] - 1) * m for c in range(3)) + (1.0,))
    return out


def write_png(path: pathlib.Path, size: int, pixels) -> None:
    raw = b"".join(
        b"\x00" + b"".join(struct.pack(">HHHH", *(round(v * 65535) for v in pixels[y * size + x])) for x in range(size))
        for y in range(size)
    )

    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    path.write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 16, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw))
        + chunk(b"IEND", b"")
    )


class RealRenders(unittest.TestCase):
    def test_the_original_glow_passes_in_every_fixture_look(self):
        for name in ("orig-128-TintedDark", "orig-128-ClearLight", "orig-32-ClearLight", "orig-32-Default"):
            s, floor = score(FIXTURES / f"{name}.png")
            self.assertGreaterEqual(s, floor, name)

    def test_a_flat_chevron_fails(self):
        for name in ("aziz-128-Dark", "aziz-128-Default", "aziz-32-Dark"):
            s, floor = score(FIXTURES / f"{name}.png")
            self.assertLess(s, floor, name)

    def test_a_glyph_colored_drop_shadow_is_not_a_glow(self):
        for name in ("prev-128-TintedDark", "prev-128-Default", "prev-32-Default"):
            s, floor = score(FIXTURES / f"{name}.png")
            self.assertLess(s, floor, name)


class CommittedIcons(unittest.TestCase):
    """The icons this repository ships keep the glow. The .icon documents need ictool (macOS); their
    rendered fallback (Assets.xcassets/<icon>.appiconset) and their glyph image do not."""

    NAMES = ["AppIcon", "AppIcon-Debug", "AppIcon-Nightly", "AppIcon-RC"]

    def test_the_appiconset_fallback_keeps_the_glow(self):
        rows = glow.fallback_rows(ROOT, self.NAMES, max_body=420)
        self.assertGreaterEqual(len(rows), 4 * 4, "expected the 64 to 512 px images of four icons")
        for name, body, s, floor, note in rows:
            self.assertGreaterEqual(s, floor, f"{name} ({body}px): {note}")

    def test_every_icon_uses_the_original_glowing_chevron_under_its_glass(self):
        import hashlib
        import json
        for name in self.NAMES:
            icon = ROOT / "AppIcons" / f"{name}.icon"
            digest = hashlib.sha256((icon / "Assets/chevron-glow.png").read_bytes()).hexdigest()
            self.assertEqual(digest, ORIGINAL_CHEVRON_SHA256, f"{name}: chevron-glow.png is not #1005's image")
            layers = [l for g in json.loads((icon / "icon.json").read_text())["groups"] for l in g["layers"]]
            glows = [l for l in layers if l.get("image-name") == "chevron-glow.png"]
            self.assertTrue(any(l.get("glass") for l in glows), f"{name}: no glass chevron")
            self.assertTrue(any(not l.get("glass") for l in glows), f"{name}: no plain glow layer under the glass")


class PaddedImages(unittest.TestCase):
    """An .icns or appiconset image keeps the macOS grid's transparent margin: the check measures the body."""

    def test_the_built_icns_keeps_the_glow(self):
        s, floor = score(FIXTURES / "ours-icns-256.png")
        self.assertGreaterEqual(s, floor)

    def test_a_flat_appiconset_image_fails(self):
        s, floor = score(FIXTURES / "aziz-nightly-appiconset-256.png")
        self.assertLess(s, floor)


class Synthetic(unittest.TestCase):
    def _score(self, halo: str, size: int = 64) -> float:
        with tempfile.TemporaryDirectory() as td:
            p = pathlib.Path(td) / "i.png"
            write_png(p, size, synthetic(size, halo))
            return score(p)[0]

    def test_glow_beats_crisp_and_shadow(self):
        crisp, shadow, lit = self._score("none"), self._score("shadow"), self._score("glow")
        self.assertLess(crisp, 0.05)
        self.assertLess(shadow, 0.05)
        self.assertGreater(lit, 3 * max(crisp, shadow, 0.02))

    def test_png_reader_round_trips_16_bit_rgba(self):
        with tempfile.TemporaryDirectory() as td:
            p = pathlib.Path(td) / "i.png"
            px = [(0.0, 0.5, 1.0, 1.0), (1.0, 0.25, 0.0, 0.5), (0.2, 0.2, 0.2, 1.0), (1.0, 1.0, 1.0, 0.0)]
            write_png(p, 2, px)
            w, h, got = glow.read_png(p)
            self.assertEqual((w, h), (2, 2))
            for a, b in zip(px, got):
                for u, v in zip(a, b):
                    self.assertAlmostEqual(u, v, places=4)


if __name__ == "__main__":
    unittest.main()
