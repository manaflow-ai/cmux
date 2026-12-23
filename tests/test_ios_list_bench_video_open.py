#!/usr/bin/env python3
"""The iPhone list bench's clips hold the open: the recording starts, and says so, before the app launches.

At msb-ios-metal 69ac7ef7 (2026-12-23) list-bench-ios.sh started `simctl io recordVideo` after the relaunch. The bench
runs from the app's launch and simctl takes seconds to start recording, so the old list's n500 clip began at the fling
and showed no open, while the Metal clip of the same run held it: an old-versus-Metal clip could not show the open the
lazy rows had to be proven at. The recording now starts before the launch, the script waits for simctl's
"Recording started", and a recording that never starts is refused rather than saved without the open.
"""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios/scripts/list-bench-ios.sh"


class ListBenchVideoOpenTests(unittest.TestCase):
    def setUp(self) -> None:
        self.source = SCRIPT.read_text()

    def test_the_recording_starts_and_is_waited_for_before_the_launch(self) -> None:
        record_at = self.source.index("recordVideo --codec h264")
        started_at = self.source.index("grep -q 'Recording started'")
        launch_at = self.source.index('hostsh "relaunch ')
        self.assertLess(record_at, started_at)
        self.assertLess(started_at, launch_at)

    def test_a_recording_that_never_starts_is_refused(self) -> None:
        self.assertIn('[[ -n "$recording" ]] || die "the recording never started', self.source)

    def test_the_recording_starts_once(self) -> None:
        self.assertEqual(self.source.count("recordVideo --codec h264"), 1)


if __name__ == "__main__":
    unittest.main()
