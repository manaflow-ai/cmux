#!/usr/bin/env python3
"""The iPhone list bench refuses a pair where the lists did not both animate.

A slot left with Reduce Motion on had the Metal list draw one frame an apply (2 frames for 2 folds, 40 for 40
inserts) while the UIKit list animated, and the closing bench compared them as alike.
cmux-next-ios/scripts/list_bench_animation_check.py compares each animated phase's `n.animatingFrames` and refuses
Metal outside 0.5-2x old's, or one list animating while the other stays still.
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios/scripts/list_bench_animation_check.py"


def run(old: dict[str, float | None], metal: dict[str, float | None],
        host: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    with tempfile.TemporaryDirectory() as tmp:
        paths = []
        for name, phases in (("old", old), ("metal", metal)):
            path = Path(tmp) / f"{name}.jsonl"
            lines = [json.dumps({"phase": "open", "counters": {}})]
            for phase, frames in phases.items():
                counters = {} if frames is None else {"n.animatingFrames": frames}
                record: dict[str, object] = {"phase": phase, "counters": counters}
                if host is not None:
                    record["host"] = host
                lines.append(json.dumps(record))
            path.write_text("\n".join(lines) + "\n")
            paths.append(str(path))
        return subprocess.run([sys.executable, "-I", str(SCRIPT), *paths], capture_output=True, text=True, timeout=30)


class ListBenchAnimationCheckTests(unittest.TestCase):
    def test_both_animating_alike_passes(self) -> None:
        result = run({"collapse": 60, "pin": 120, "insert-remove": 200}, {"collapse": 55, "pin": 140, "insert-remove": 180})
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("collapse old 60 metal 55 ratio 0.92 ok", result.stdout)

    def test_a_still_metal_list_against_an_animating_old_one_is_refused(self) -> None:
        # Reduce Motion on: Metal moved nothing between applies.
        result = run({"collapse": 70, "insert-remove": 240}, {"collapse": 0, "insert-remove": 0})
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("collapse old 70 metal 0 ratio 0.00 REFUSED", result.stdout)

    def test_far_more_or_far_fewer_frames_is_refused(self) -> None:
        self.assertEqual(run({"pin": 100}, {"pin": 30}).returncode, 1)
        self.assertEqual(run({"pin": 100}, {"pin": 260}).returncode, 1)

    def test_a_phase_that_moved_nothing_on_either_list_passes(self) -> None:
        self.assertEqual(run({"drag": 1}, {"drag": 0}).returncode, 0)

    def test_old_still_while_metal_animates_is_refused(self) -> None:
        result = run({"collapse": 0}, {"collapse": 50})
        self.assertEqual(result.returncode, 1, result.stdout)

    def test_a_run_without_the_counter_is_missing(self) -> None:
        self.assertEqual(run({"collapse": None}, {"collapse": 50}).returncode, 2)

    def test_a_counting_build_that_never_animated_reads_zero(self) -> None:
        # The app writes the counter at its first animating tick; a build that counts records host.reduceMotion.
        # Reduce Motion on, neither list animated: at c761c8b7 every pair read MISSING (exit 2).
        host = {"reduceMotion": "on"}
        result = run({"collapse": None, "pin": None}, {"collapse": None, "pin": None}, host=host)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("collapse old 0 metal 0 ratio - ok", result.stdout)
        # And one list still while the other animated is refused, not missing.
        refused = run({"collapse": 60}, {"collapse": None}, host={"reduceMotion": "off"})
        self.assertEqual(refused.returncode, 1, refused.stdout)


if __name__ == "__main__":
    unittest.main()
