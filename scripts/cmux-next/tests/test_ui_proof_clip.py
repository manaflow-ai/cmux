#!/usr/bin/env python3
"""Unit and end-to-end 120 Hz clip/filmstrip/viewer verification tests for ui_proof_clip.py."""
from __future__ import annotations

import json
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS_DIR))

import ui_proof_clip as upc  # noqa: E402


class TestFrameBudgetAnalyzer(unittest.TestCase):
    def test_120hz_smooth_passes(self) -> None:
        deltas = [8.33] * 119
        res = upc.analyze_frame_timings(deltas, fps_target=120)
        self.assertEqual(res["verdict"], "pass")
        self.assertEqual(res["dropped_frames"], 0)
        self.assertEqual(res["jank_events"], 0)
        self.assertAlmostEqual(res["p95_ms"], 8.33, places=2)
        self.assertGreater(res["fps_achieved"], 119.0)

    def test_120hz_jank_fails_budget(self) -> None:
        deltas = [8.3] * 50 + [24.0, 26.5, 19.0, 14.0, 15.0]
        res = upc.analyze_frame_timings(
            deltas,
            fps_target=120,
            budgets={"p95_frame_ms": 8.5, "p99_frame_ms": 11.5, "max_dropped_frames": 2, "max_dropped_pct": 2.0},
        )
        self.assertEqual(res["verdict"], "fail")
        self.assertEqual(res["dropped_frames"], 5)
        self.assertEqual(res["jank_events"], 3)
        self.assertTrue(len(res["violations"]) >= 2)


class TestPurePythonPNGAndFilmstrip(unittest.TestCase):
    def test_encode_decode_roundtrip_and_filmstrip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frames = root / "frames"
            ts_path = upc.generate_synthetic_frames(frames, count=8, fps=60, width=160, height=90)
            self.assertTrue(ts_path.is_file())
            png0 = frames / "frame-0000.png"
            w, h, rgb = upc.decode_png_rgb(png0)
            self.assertEqual((w, h), (160, 90))
            self.assertEqual(len(rgb), 160 * 90 * 3)

            kfs = [
                {"path": str(frames / f"frame-000{i}.png"), "frame_index": i, "label": f"Step {i}", "t_ms": i * 16.67, "status": "ok"}
                for i in (0, 3, 7)
            ]
            strip_path = root / "filmstrip.png"
            meta = upc.build_keyframe_filmstrip(kfs, strip_path, tile_w=120)
            self.assertTrue(strip_path.is_file())
            sw, sh, _ = upc.decode_png_rgb(strip_path)
            self.assertEqual((sw, sh), (meta["width"], meta["height"]))
            self.assertEqual(meta["count"], 3)


class TestEndToEndHighFPSClipAndViewer(unittest.TestCase):
    @unittest.skipUnless(
        (platform.system() == "Darwin" and shutil.which("swiftc")) or shutil.which("ffmpeg"),
        "requires macOS swiftc/AVFoundation or ffmpeg",
    )
    def test_end_to_end_120hz_playable_clip_filmstrip_viewer_and_pr_card(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "proof"
            script = str(SCRIPTS_DIR / "ui_proof_clip.py")
            done = subprocess.run(
                [sys.executable, "-I", script, "demo", "--out", str(out), "--fps", "120", "--frames", "60", "--json"],
                check=True, capture_output=True, text=True, timeout=180,
            )
            proof = json.loads(done.stdout)
            self.assertEqual(proof["schema"], upc.CLIP_PROOF_SCHEMA)
            self.assertEqual(proof["frame_budget"]["verdict"], "pass")
            self.assertEqual(proof["frame_budget"]["fps_target"], 120)

            clip_file = Path(proof["clip"]["path"])
            self.assertTrue(clip_file.is_file())
            self.assertGreater(clip_file.stat().st_size, 1000)
            self.assertTrue(proof["clip"]["playable"])
            self.assertGreaterEqual(proof["clip"].get("nominal_fps", 0), 115.0)
            self.assertEqual(proof["clip"].get("width"), 320)
            self.assertEqual(proof["clip"].get("height"), 180)

            strip_file = Path(proof["filmstrip"]["path"])
            self.assertTrue(strip_file.is_file())
            self.assertEqual(proof["filmstrip"]["count"], 4)

            viewer = Path(proof["viewer_html"]).read_text(encoding="utf-8")
            self.assertIn("clip.mp4", viewer)
            self.assertIn("filmstrip.png", viewer)
            self.assertIn("const FPS = 120;", viewer)
            self.assertIn("+1 Frame", viewer)

            card = Path(proof["proof_card_md"]).read_text(encoding="utf-8")
            self.assertIn("<!-- cmux-ui-proof-clip transcript-scroll-120hz 120hz -->", card)
            self.assertIn("Playable 120 Hz Clip", card)
            self.assertIn("Interactive Frame-Step Scrubber", card)
            self.assertIn("**PASS**", card)


if __name__ == "__main__":
    unittest.main()
