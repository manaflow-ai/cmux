#!/usr/bin/env python3
"""Verify the paired Mac Screen replay accepts only a comparable measurement."""

import contextlib
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/measure/mac-screen-replay-pair.py"
ENTRY = ROOT / "scripts/measure/mac-screen-replay-pair.sh"
spec = importlib.util.spec_from_file_location("mac_screen_replay_pair", SCRIPT)
pair = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pair)

BUILD = "1234500000001"
TAB = "local-page:mac-screen:example"


def report(mode):
    frame = "{{20, 30}, {720, 500}}" if mode == "default" else {"width": 1024, "height": 768}
    return {
        "ok": True,
        "nightly_build": BUILD,
        "nightly_commit": "abcdef1",
        "tab": TAB,
        "frames_presented": 120,
        "window_on_primary_display": True,
        "window": {
            "mode": mode,
            "zoom": {"exit": 0} if mode == "zoomed" else None,
            "frames": [{"tab": TAB, "window_frame_points": frame}],
        },
        "decode_ms": {"count": 120, "p50": 2.0},
        "present_ms": {"count": 120, "p50": 19.0},
        "decode_present_ms": {"count": 120, "p50": 18.5},
    }


class ReplayPairTest(unittest.TestCase):
    def run_pair(self, default, zoomed, exit_codes=(0, 0)):
        with tempfile.TemporaryDirectory() as directory:
            movie = Path(directory) / "recording.mp4"
            movie.write_bytes(b"shared recording")
            steps = [
                subprocess.CompletedProcess([], code, f"MAC_SCREEN_REPLAY {json.dumps(result)}\n")
                for result, code in zip((default, zoomed), exit_codes)
            ]
            with mock.patch.object(pair.subprocess, "run", side_effect=steps) as run:
                with contextlib.redirect_stdout(io.StringIO()):
                    measured = pair.run_pair(BUILD, movie)
                calls = [call.args[0] for call in run.call_args_list]
                self.assertEqual([call[-1] for call in calls], ["window=default", "window=zoomed"])
                for call in calls:
                    self.assertEqual(call[2:5], [f"build={BUILD}", f"movie={movie}", "frames=120"])
            return measured

    def test_one_movie_and_both_geometry_formats(self):
        measured = self.run_pair(report("default"), report("zoomed"))
        self.assertEqual(measured["movie_sha256"], hashlib.sha256(b"shared recording").hexdigest())
        self.assertEqual(measured["default"]["window_area_points"], 720 * 500)
        self.assertEqual(measured["zoomed"]["window_area_points"], 1024 * 768)
        self.assertEqual(measured["default"]["stage_p50_ms"]["decode_present_ms"], 18.5)

    def test_measured_tab_must_have_exactly_one_frame(self):
        item = {"tab": TAB, "window_frame_points": "{{20, 30}, {720, 500}}"}
        other = {**item, "tab": "another-tab"}
        for rows in ([], [other], [item, item]):
            with self.subTest(rows=rows):
                default = report("default")
                default["window"]["frames"] = rows
                with self.assertRaisesRegex(ValueError, "no unique frame"):
                    pair.measured_side(default, BUILD, "default")

    def test_missing_or_nonpositive_window_size_is_rejected(self):
        for frame in (None, {"width": 0, "height": 500}):
            with self.subTest(frame=frame):
                default = report("default")
                default["window"]["frames"][0]["window_frame_points"] = frame
                with self.assertRaisesRegex(ValueError, "window frame"):
                    pair.measured_side(default, BUILD, "default")

    def test_requires_primary_display_and_full_present_sample(self):
        for field, value in (("window_on_primary_display", False), ("frames_presented", 119),
                             ("frames_presented", None)):
            with self.subTest(field=field, value=value):
                default = report("default")
                default[field] = value
                with self.assertRaisesRegex(ValueError, "120 frames on the primary display"):
                    pair.measured_side(default, BUILD, "default")

    def test_requires_full_finite_stage_samples(self):
        for cell in ({"count": 119, "p50": 18.5}, {"count": 120, "p50": float("nan")},
                     {"count": None, "p50": 18.5}):
            with self.subTest(cell=cell):
                default = report("default")
                default["decode_present_ms"] = cell
                with self.assertRaisesRegex(ValueError, "no valid decode_present_ms median"):
                    pair.measured_side(default, BUILD, "default")

    def test_requires_successful_zoom_and_larger_window(self):
        zoomed = report("zoomed")
        zoomed["window"]["zoom"]["exit"] = 1
        with self.assertRaisesRegex(ValueError, "did not apply"):
            pair.measured_side(zoomed, BUILD, "zoomed")
        zoomed["window"]["zoom"]["exit"] = 0
        zoomed["window"]["frames"][0]["window_frame_points"] = {"width": 720, "height": 500}
        with self.assertRaisesRegex(ValueError, "zoom did not increase"):
            self.run_pair(report("default"), zoomed)

    def test_build_and_commit_must_match(self):
        zoomed = report("zoomed")
        zoomed["nightly_build"] = "1234"
        with self.assertRaisesRegex(ValueError, "requested Nightly"):
            pair.measured_side(zoomed, BUILD, "zoomed")
        zoomed["nightly_build"] = BUILD
        zoomed["nightly_commit"] = "fedcba9"
        with self.assertRaisesRegex(ValueError, "different Nightly commits"):
            self.run_pair(report("default"), zoomed)

    def test_failed_cleanup_cannot_produce_successful_pair(self):
        with self.assertRaisesRegex(ValueError, "zoomed replay exited 1"):
            self.run_pair(report("default"), report("zoomed"), exit_codes=(0, 1))

    def test_shell_entry_requires_a_pinned_build(self):
        step = subprocess.run([str(ENTRY)], capture_output=True, text=True, check=False)
        self.assertEqual(step.returncode, 1)
        marker, payload = step.stdout.split(" ", 1)
        self.assertEqual(marker, "MAC_SCREEN_REPLAY_PAIR")
        self.assertEqual(json.loads(payload), {"ok": False, "error": "expected build=NUMBER from the signed arm64 feed"})


if __name__ == "__main__":
    unittest.main()
