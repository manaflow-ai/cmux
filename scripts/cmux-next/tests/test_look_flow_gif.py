#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/look_flow.py make_gif() palette subsampling and rectangle diff mode."""
from __future__ import annotations

import importlib.util
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
LF_PATH = ROOT / "scripts/cmux-next/look_flow.py"

spec = importlib.util.spec_from_file_location("look_flow_gif_mod", LF_PATH)
assert spec is not None and spec.loader is not None
lf = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lf)


class LookFlowMakeGifTest(unittest.TestCase):
    def test_filter_subsamples_palettegen_and_uses_rectangle_diff_mode(self) -> None:
        seen_filters: list[str] = []

        def fake_run(argv, **_kw):
            idx = argv.index("-filter_complex")
            seen_filters.append(argv[idx + 1])
            Path(argv[-1]).write_bytes(b"GIF89a" + b"\x00" * 32)
            return subprocess.CompletedProcess(argv, 0, "", "")

        with tempfile.TemporaryDirectory() as td:
            mp4 = Path(td) / "in.mp4"
            gif = Path(td) / "out.gif"
            mp4.write_bytes(b"mp4")
            with mock.patch.object(lf.subprocess, "run", side_effect=fake_run):
                why = lf.make_gif(mp4, gif, ffmpeg="/usr/bin/ffmpeg")
        self.assertIsNone(why)
        self.assertEqual(len(seen_filters), 1)
        flt = seen_filters[0]
        self.assertIn("fps=50,scale=720:-2:flags=lanczos,split[a][b]", flt)
        self.assertIn("[a]fps=10,palettegen=stats_mode=diff[p]", flt)
        self.assertIn("[b][p]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle", flt)

    def test_low_fps_step_omits_redundant_palette_fps_filter(self) -> None:
        seen_filters: list[str] = []

        def fake_run(argv, **_kw):
            idx = argv.index("-filter_complex")
            seen_filters.append(argv[idx + 1])
            # Oversize every step except the final 10 fps step.
            size = lf.GIF_MAX_BYTES + 1 if len(seen_filters) < len(lf.GIF_STEPS) else 128
            Path(argv[-1]).write_bytes(b"G" * size)
            return subprocess.CompletedProcess(argv, 0, "", "")

        with tempfile.TemporaryDirectory() as td:
            mp4 = Path(td) / "in.mp4"
            gif = Path(td) / "out.gif"
            mp4.write_bytes(b"mp4")
            with mock.patch.object(lf.subprocess, "run", side_effect=fake_run):
                why = lf.make_gif(mp4, gif, ffmpeg="/usr/bin/ffmpeg")
        self.assertIsNone(why)
        self.assertIn("[a]palettegen=stats_mode=diff[p]", seen_filters[-1])
        self.assertNotIn("[a]fps=10,", seen_filters[-1])

    def test_real_ffmpeg_produces_valid_gif(self) -> None:
        ffmpeg = shutil.which("ffmpeg")
        if not ffmpeg:
            self.skipTest("ffmpeg not installed")
        with tempfile.TemporaryDirectory() as td:
            mp4 = Path(td) / "in.mp4"
            gif = Path(td) / "out.gif"
            subprocess.run([
                ffmpeg, "-y", "-v", "error",
                "-f", "lavfi", "-i", "color=c=0x1e1e2e:s=320x200:r=60:d=0.5",
                "-c:v", "libx264", "-preset", "veryfast", str(mp4),
            ], check=True)
            why = lf.make_gif(mp4, gif, ffmpeg=ffmpeg)
            self.assertIsNone(why)
            self.assertTrue(gif.is_file())
            self.assertTrue(gif.read_bytes().startswith(b"GIF89a"))


if __name__ == "__main__":
    unittest.main()
