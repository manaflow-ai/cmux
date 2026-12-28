#!/usr/bin/env python3
"""Parity and regression tests for scripts/icons Wave 1 optimizations."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent


def _load(name: str):
    spec = importlib.util.spec_from_file_location(f"icons_w1_{name}", HERE / f"{name}.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[f"icons_w1_{name}"] = mod
    spec.loader.exec_module(mod)
    return mod


bp = _load("build_pack")
ci = _load("chromium_icons")
cns = _load("check_native_symbols")
ni = _load("neko_inventory")
dg = _load("device_glyph_paths")
sf = _load("sf_pdf_paths")


class BuildPackWave1Tests(unittest.TestCase):
    def test_fmt_transforms_tokens_length_and_layers(self):
        self.assertEqual(bp.fmt(-0.0001), "0")
        self.assertEqual(bp.fmt(12.500), "12.5")
        self.assertEqual(bp.fmt(3.1234), "3.123")
        self.assertEqual(bp.multiply(bp.IDENTITY, (2, 0, 0, 2, 1, 2)), (2, 0, 0, 2, 1, 2))
        self.assertEqual(bp.parse_transform(None), bp.IDENTITY)
        self.assertEqual(bp.parse_transform("translate(2 3) scale(2)"), (2.0, 0.0, 0.0, 2.0, 2.0, 3.0))

        # Packed arc flags ('a1 1 0 011.5 2')
        toks = bp.tokens("M0 0a1 1 0 011.5 2Z")
        self.assertEqual(toks, ["M", 0.0, 0.0, "a", 1.0, 1.0, 0.0, 0.0, 1.0, 1.5, 2.0, "Z"])
        segs = bp.parse_path("M0 0L3 4C4 4 5 5 6 8Z")
        self.assertIs(bp.transformed(segs, bp.IDENTITY), segs)
        self.assertGreater(bp.length(segs), 10.0)

        svg = (
            "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='currentColor' stroke-width='1.5'>"
            "<defs><mask id='m1' stroke='none'><rect width='24' height='24' fill='white'/><circle cx='12' cy='12' r='3' fill='black'/></mask></defs>"
            "<g mask='url(#m1)' opacity='0.5'><path d='M2 2L22 22' stroke-linecap='round' stroke-linejoin='round'/></g>"
            "</svg>"
        )
        out = bp.layers(svg)
        self.assertEqual(len(out), 2)
        self.assertEqual(out[0]["op"], "stroke")
        self.assertEqual(out[0]["alpha"], 0.5)
        self.assertEqual(out[1]["op"], "clearFill")

    def test_swift_member_and_sf_fallback(self):
        self.assertEqual(bp.swift_member("action.copy"), "actionCopy")
        self.assertEqual(bp.swift_member("default"), "`default`")
        self.assertEqual(bp.sf_fallback({"replaces": ["bad name", "arrow.left"]}), "arrow.left")


class ChromiumIconsWave1Tests(unittest.TestCase):
    def test_build_pack_cache_and_ink_box(self):
        m1 = ci._build_pack()
        m2 = ci._build_pack()
        self.assertIs(m1, m2)

        icon_src = """
        // comment
        CANVAS_DIMENSIONS, 20,
        MOVE_TO, 4, 5,
        LINE_TO, 16, 5,
        CUBIC_TO, 18, 5, 18, 15, 16, 15,
        LINE_TO, 4, 15,
        CLOSE
        """
        reps = ci.representations(icon_src)
        self.assertIn(20, reps)
        paths = ci.to_svg_paths(reps[20])
        x0, y0, x1, y1 = ci.ink_box(paths)
        self.assertAlmostEqual(x0, 4.0)
        self.assertAlmostEqual(y0, 5.0)
        self.assertGreater(x1, 16.0)
        self.assertAlmostEqual(y1, 15.0)
        rendered = ci.svg(paths, 20, fit=14.4)
        self.assertIn("matrix(", rendered)


class CheckNativeSymbolsWave1Tests(unittest.TestCase):
    def test_counts_scandir_prefilter_and_exempt(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / "Packages" / "macOS" / "CmuxNext" / "Sources" / "App"
            exempt = root / "Packages" / "macOS" / "CmuxNext" / "Sources" / "CmuxNextIcons"
            src.mkdir(parents=True)
            exempt.mkdir(parents=True)
            (src / "Clean.swift").write_text("struct Clean { let x = 1 }\n", encoding="utf-8")
            (src / "Uses.swift").write_text(
                'let a = Image(systemName: "star")\n'
                '// Image(systemName: "commented")\n'
                'let b = NSImage.systemSymbol("gear") // systemImage: "ignored"\n'
                'Button("Go", systemImage: "play")\n',
                encoding="utf-8",
            )
            (exempt / "Fallback.swift").write_text('let x = Image(systemName: "star")\n', encoding="utf-8")
            with mock.patch.object(cns, "REPO", root), mock.patch.object(cns, "ROOT", root / "Packages" / "macOS"):
                found = cns.counts()
            self.assertEqual(found, {"Packages/macOS/CmuxNext/Sources/App/Uses.swift": 3})


class NekoInventoryWave1Tests(unittest.TestCase):
    def test_inventory_local_and_git_cat_file_batch(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            cand_dir = repo / "design" / "icons" / "neko-candidates"
            cand_dir.mkdir(parents=True)
            payload_a = b"<svg>a</svg>\n"
            payload_b = b"<svg>b</svg>\n"
            (cand_dir / "a.svg").write_bytes(payload_a)
            (cand_dir / "b.svg").write_bytes(payload_b)
            manifest = {
                "candidates": [
                    {
                        "id": "c1",
                        "files": {
                            "a": {"path": "a.svg", "sha256": hashlib.sha256(payload_a).hexdigest()},
                            "b": {"path": "b.svg", "sha256": hashlib.sha256(payload_b).hexdigest()},
                        },
                    }
                ]
            }
            (cand_dir / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.email=t@e.com", "-c", "user.name=T", "commit", "-q", "-m", "init"],
                check=True,
            )
            sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()

            with mock.patch.object(ni, "ROOT", repo):
                self.assertEqual(ni.inventory(None), {"licensed_gallery_candidates": 1})
                self.assertEqual(ni.inventory(sha), {"licensed_gallery_candidates": 1})
                # Mutate local file -> must raise ValueError
                (cand_dir / "b.svg").write_bytes(b"corrupted")
                with self.assertRaises(ValueError):
                    ni.inventory(None)
                # Committed tree still matches!
                self.assertEqual(ni.inventory(sha), {"licensed_gallery_candidates": 1})


class DeviceGlyphAndPdfWave1Tests(unittest.TestCase):
    def test_device_glyph_ink_box_and_transform(self):
        layers = [{"d": "M2 4 L10 4 C12 4 12 12 10 12 L2 12 Z", "rule": "nonzero"}]
        self.assertEqual(dg.ink_box(layers), (2.0, 4.0, 12.0, 12.0))
        self.assertEqual(dg.transform("M2 4 L10 12 Z", 0.5, 1.0, 2.0), "M2 4 L6 8 Z")

    def test_sf_pdf_paths_run_and_svg(self):
        stream = b"q 1 0 0 1 2 3 cm 0 0 m 4 0 l 4 4 2 4 0 4 c h f* Q"
        fills = sf.run({}, stream, b"", (1, 0, 0, 1, 0, 0), [])
        self.assertEqual(len(fills), 1)
        self.assertEqual(fills[0]["rule"], "evenodd")
        svg_d = sf.svg(fills[0]["path"], 10.0)
        self.assertTrue(svg_d.startswith("M2.000 7.000 L6.000 7.000 C"))
        self.assertTrue(svg_d.endswith(" Z"))


if __name__ == "__main__":
    unittest.main()
