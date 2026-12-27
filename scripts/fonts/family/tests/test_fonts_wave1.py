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
from fontTools.ttLib import TTFont  # noqa: E402

HAS_BROTLI = importlib.util.find_spec("brotli") is not None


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
        spec = json.loads((HERE / "fixture.json").read_text())
        del spec["line_box"]
        with tempfile.TemporaryDirectory(prefix="cmux-fonts-w1-") as td:
            root = Path(td)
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
