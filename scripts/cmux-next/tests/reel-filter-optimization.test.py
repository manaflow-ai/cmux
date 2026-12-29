#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/media/{publish,reel}.py ffmpeg optimizations."""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
REEL = ROOT / "scripts/cmux-next/media/reel.py"
PUBLISH = ROOT / "scripts/cmux-next/media/publish.py"


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


class ReelFilterOptimizationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.reel = load_module("reel_opt_under_test", REEL)
        cls.publish = load_module("publish_opt_under_test", PUBLISH)

    def test_matching_aspect_ratio_skips_blurred_background(self) -> None:
        vf = self.reel.normalize_filter((1920, 1200))
        self.assertIn("scale=2560:1600:flags=lanczos", vf)
        self.assertNotIn("boxblur", vf)
        self.assertNotIn("overlay", vf)

    def test_non_matching_aspect_ratio_uses_downscaled_yuv_blur(self) -> None:
        vf = self.reel.normalize_filter((1920, 1080))
        self.assertIn("scale=640:400:", vf)
        self.assertIn("boxblur=10:2", vf)
        self.assertIn("format=yuv420p,scale=2560:1600:flags=bilinear", vf)
        self.assertIn("overlay=(W-w)/2:(H-h)/2", vf)

    def test_unknown_size_falls_back_to_downscaled_fit_filter(self) -> None:
        vf = self.reel.normalize_filter(None)
        self.assertIn("boxblur=10:2", vf)
        self.assertIn("overlay=(W-w)/2:(H-h)/2", vf)

    def test_encode_uses_veryfast_preset(self) -> None:
        self.assertIn("-preset", self.reel.ENCODE)
        idx = self.reel.ENCODE.index("-preset")
        self.assertEqual(self.reel.ENCODE[idx + 1], "veryfast")

    def test_publish_fit_filter_downscales_background_blur(self) -> None:
        vf = self.publish.fit_filter(2560, 1600)
        self.assertIn("scale=640:400:", vf)
        self.assertIn("boxblur=10:2", vf)
        self.assertIn("format=yuv420p,scale=2560:1600:flags=bilinear", vf)


if __name__ == "__main__":
    unittest.main()
