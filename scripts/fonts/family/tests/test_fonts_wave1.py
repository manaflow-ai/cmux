#!/usr/bin/env python3
"""Parity and regression tests for scripts/fonts Wave 1 optimizations."""
from __future__ import annotations

import contextlib
import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import build  # noqa: E402
import check  # noqa: E402
import signature  # noqa: E402
import vertical  # noqa: E402
from fontTools.fontBuilder import FontBuilder  # noqa: E402
from fontTools.pens.ttGlyphPen import TTGlyphPen  # noqa: E402
from fontTools.ttLib import TTFont  # noqa: E402

HAS_BROTLI = importlib.util.find_spec("brotli") is not None


def _make_minimal_ttf(path: Path, family: str, x_height: int, asc: int, desc: int) -> None:
    fb = FontBuilder(1000, isTTF=True)
    glyph_order = [".notdef", "space", "x", "H", "p", "A"]
    fb.setupGlyphOrder(glyph_order)
    fb.setupCharacterMap({0x20: "space", ord("x"): "x", ord("H"): "H", ord("p"): "p", ord("A"): "A"})

    def box(x0: int, y0: int, x1: int, y1: int):
        pen = TTGlyphPen(None)
        pen.moveTo((x0, y0))
        pen.lineTo((x0, y1))
        pen.lineTo((x1, y1))
        pen.lineTo((x1, y0))
        pen.closePath()
        return pen.glyph()

    fb.setupGlyf({
        ".notdef": box(50, 0, 450, 700),
        "space": TTGlyphPen(None).glyph(),
        "x": box(50, 0, 450, x_height),
        "H": box(50, 0, 550, asc - 100),
        "p": box(50, desc + 40, 450, x_height),
        "A": box(50, 0, 550, asc - 100),
    })
    fb.setupHorizontalMetrics({g: (600, 50) for g in glyph_order})
    fb.setupHorizontalHeader(ascent=asc, descent=desc)
    fb.setupNameTable({"familyName": family, "styleName": "Regular"})
    fb.setupOS2(sTypoAscender=asc, sTypoDescender=desc, usWinAscent=asc, usWinDescent=abs(desc), sxHeight=x_height)
    fb.setupPost()
    fb.font.save(path)


@contextlib.contextmanager
def _allow_missing_brotli():
    if HAS_BROTLI:
        yield
        return
    orig_save = TTFont.save

    def _save_no_woff2(self, file, reorderTables=True):
        if self.flavor == "woff2":
            self.flavor = None
        return orig_save(self, file, reorderTables=reorderTables)

    with mock.patch.object(TTFont, "save", _save_no_woff2):
        yield


class FontsWave1ParityTests(unittest.TestCase):
    def test_parallel_vs_serial_auto_line_box_byte_exact(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-fonts-w1-") as td:
            root = Path(td)
            if HAS_BROTLI:
                spec = json.loads((HERE / "fixture.json").read_text())
                del spec["line_box"]
            else:
                ttf_a = root / "sans.ttf"
                ttf_b = root / "mono.ttf"
                _make_minimal_ttf(ttf_a, "SyntheticSans", 500, 900, -220)
                _make_minimal_ttf(ttf_b, "SyntheticMono", 540, 940, -240)
                spec = {
                    "family": "Synthetic Type",
                    "notice": "Modifications copyright 2026 Manaflow, Inc.",
                    "x_height": 520,
                    "faces": [
                        {"name": "Sans", "role": "sans", "base": "SyntheticSans",
                         "source": {"path": str(ttf_a)}, "match_x_height": True,
                         "copyright": "Copyright SyntheticSans"},
                        {"name": "Mono", "role": "mono", "base": "SyntheticMono",
                         "source": {"path": str(ttf_b)}, "match_x_height": True,
                         "copyright": "Copyright SyntheticMono"},
                    ],
                }
            sp = root / "auto.json"
            sp.write_text(json.dumps(spec))
            out_par = root / "par"
            out_ser = root / "ser"
            with _allow_missing_brotli():
                m_par = build.build(sp, out_par, ttf=False)
                with mock.patch.dict(os.environ, {"CMUX_FONTS_SERIAL": "1"}):
                    m_ser = build.build(sp, out_ser, ttf=False)
            self.assertEqual(m_par, m_ser)
            self.assertEqual(check.check(out_par, 8), [])
            self.assertEqual(check.check(out_ser, 8), [])

    def test_source_bytes_cache_and_signature_bounds(self) -> None:
        build._SOURCE_BYTES_CACHE.clear()
        spec = json.loads((HERE / "fixture.json").read_text())
        src = spec["faces"][0]["source"]
        b1 = build._load_source_bytes(src)
        b2 = build._load_source_bytes(src)
        self.assertIs(b1, b2)

        contour = [(10.0, 20.0, True), (-5.0, 40.0, False), (30.0, -2.0, True)]
        self.assertEqual(signature.bounds(contour), (-5.0, -2.0, 30.0, 40.0))

    def test_variation_model_cache_hit(self) -> None:
        vertical._VAR_MODEL_CACHE.clear()
        locs = [{}, {"wght": -1.0}, {"wght": 1.0}]
        m1 = vertical._variation_model(locs, ("wght",))
        m2 = vertical._variation_model(locs, ("wght",))
        self.assertIs(m1, m2)


if __name__ == "__main__":
    unittest.main()
