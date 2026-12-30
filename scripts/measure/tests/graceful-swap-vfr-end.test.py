#!/usr/bin/env python3
"""Regression tests for graceful-swap.py analyze_region on VFR captures."""
from __future__ import annotations
import importlib.util
import pathlib
import unittest
from unittest import mock

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "graceful-swap.py"
SPEC = importlib.util.spec_from_file_location("graceful_swap", SCRIPT)
GS = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
SPEC.loader.exec_module(GS)


def make_frame(val: int, w: int = 10, h: int = 10, patch: tuple[int, int] | None = None) -> bytes:
    buf = bytearray([val] * (w * h))
    if patch is not None:
        count, pval = patch
        for i in range(count):
            buf[i] = pval
    return bytes(buf)


class GracefulSwapVfrEndTests(unittest.TestCase):
    def test_vfr_two_post_trigger_frames_are_not_clipped(self):
        """A VFR capture with 45 pre-trigger frames and 2 post-trigger frames keeps both."""
        base = make_frame(20)
        changed = make_frame(20, patch=(5, 200))
        samples = [base] * 45 + [changed, changed]
        times = [i * 0.016 for i in range(45)] + [1.233, 2.700]
        with mock.patch.object(GS, "frames", return_value=(samples, times, 10, 10)):
            res = GS.analyze_region(pathlib.Path("dummy.mov"), "unfocused", (0, 0, 20, 20), 1.099, None)
        self.assertEqual(res["frames_after_trigger"], 2)
        self.assertEqual(res["first_change_ms"], 134)
        self.assertEqual(res["changed_frames"], 2)
        self.assertGreater(res["end_diff"], 0.0)

    def test_vfr_single_post_trigger_frame_is_measured(self):
        base = make_frame(20)
        changed = make_frame(20, patch=(5, 200))
        samples = [base] * 10 + [changed]
        times = [i * 0.05 for i in range(10)] + [1.150]
        with mock.patch.object(GS, "frames", return_value=(samples, times, 10, 10)):
            res = GS.analyze_region(pathlib.Path("dummy.mov"), "focused", (0, 0, 20, 20), 1.000, None)
        self.assertEqual(res["frames_after_trigger"], 1)
        self.assertEqual(res["first_change_ms"], 150)

    def test_vfr_static_pre_trigger_uses_last_frame_before_trigger(self):
        """When no frame falls in [trigger-0.6, trigger-0.1], use the latest frame <= trigger-0.1."""
        startup = make_frame(10)
        settled = make_frame(20)
        changed = make_frame(20, patch=(5, 200))
        samples = [startup, settled, changed]
        times = [0.0, 0.2, 1.25]
        with mock.patch.object(GS, "frames", return_value=(samples, times, 10, 10)):
            res = GS.analyze_region(pathlib.Path("dummy.mov"), "focused", (0, 0, 20, 20), 1.000, None)
        self.assertEqual(res["frames_after_trigger"], 1)
        self.assertEqual(res["first_change_ms"], 250)
        self.assertAlmostEqual(res["end_diff"], 0.05)

    def test_dense_cfr_still_drops_trailing_three_frames(self):
        base = make_frame(20)
        changed = make_frame(20, patch=(5, 200))
        glitch = make_frame(240)
        samples = [base] * 10 + [changed] * 8 + [glitch] * 3
        times = [0.5 + i * 0.05 for i in range(10)] + [1.05 + i * 0.05 for i in range(11)]
        with mock.patch.object(GS, "frames", return_value=(samples, times, 10, 10)):
            res = GS.analyze_region(pathlib.Path("dummy.mov"), "focused", (0, 0, 20, 20), 1.000, None)
        self.assertEqual(res["frames_after_trigger"], 8)
        self.assertEqual(res["first_change_ms"], 50)
        self.assertAlmostEqual(res["end_diff"], 0.05)

    def test_zero_post_trigger_frames_reports_zero(self):
        base = make_frame(20)
        samples = [base] * 10
        times = [i * 0.05 for i in range(10)]
        with mock.patch.object(GS, "frames", return_value=(samples, times, 10, 10)):
            res = GS.analyze_region(pathlib.Path("dummy.mov"), "focused", (0, 0, 20, 20), 1.000, None)
        self.assertEqual(res["frames_after_trigger"], 0)
        self.assertIsNone(res["first_change_ms"])


    def test_before_end_keeps_the_frames_after_the_save(self):
        """Step 180c6e4d's composer film: 87 frames before the save, 2 after. The end frame is the last one after the
        save (the window film's check in graceful-swap-fleet.py reads the same frames), never len - 4."""
        times = [i * 0.05 for i in range(87)] + [4.40, 4.60]
        before, end, post = GS.before_end(times, 4.35)
        self.assertEqual(post, [87, 88])
        self.assertEqual(end, 88)
        self.assertLessEqual(times[before], 4.25)
        dense = [i / 60 for i in range(600)]
        _, end, _ = GS.before_end(dense, 2.0)
        self.assertEqual(end, 596)

if __name__ == "__main__":
    unittest.main()
