#!/usr/bin/env python3
"""cmux_tui_channel_heal --lag-alarm: a channel past its bound goes red with no GitHub call.

2026-12-09 the heal ticks held on the GITHUB_TOKEN floor (0 of 5000 left) and stayed green while the Cloud machine
channel sat behind newer cmux-tui builds for about 2 h; 2026-12-08/10 feat-cmux-next.json sat on 50f274197 for 46 h
(no daemon-tested tree) behind the same silent green ticks. (Ported from cmux #78707, which tested a copy the
ci-stable overlay replaces.)
"""

from __future__ import annotations

import io
import os
import sys
import threading
import unittest
from contextlib import redirect_stdout
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts", "ci"))
import cmux_tui_channel_heal as heal  # noqa: E402


class LagAlarm(unittest.TestCase):
    BOUNDS = {"Cloud machine": 90.0, "acpmux": 180.0}

    def test_fresh_channels_say_nothing(self):
        self.assertEqual(heal.lag_alarm_lines({"Cloud machine": 10.0, "acpmux": 0.0}, self.BOUNDS), [])

    def test_cloud_machine_past_its_bound_is_an_error(self):
        lines = heal.lag_alarm_lines({"Cloud machine": 130.0, "acpmux": 5.0}, self.BOUNDS)
        self.assertEqual(len(lines), 1)
        self.assertTrue(lines[0].startswith("::error title=Cloud machine channel behind"))

    def test_acpmux_past_three_hours_names_the_daemon_tests(self):
        # 46 h on 50f274197: the alarm names what holds the point job.
        lines = heal.lag_alarm_lines({"Cloud machine": 0.0, "acpmux": 46 * 60.0}, self.BOUNDS)
        self.assertEqual(len(lines), 1)
        self.assertTrue(lines[0].startswith("::error title=acpmux channel behind"))
        self.assertIn("46.0 h old", lines[0])
        self.assertIn("daemon tests", lines[0])

    def test_just_under_the_bound_is_quiet(self):
        self.assertEqual(heal.lag_alarm_lines({"acpmux": 179.0}, self.BOUNDS), [])

    def test_unknown_lag_warns_not_fails(self):
        lines = heal.lag_alarm_lines({"Cloud machine": None}, self.BOUNDS)
        self.assertTrue(lines[0].startswith("::warning"))

    def test_a_channel_without_its_own_hint_names_the_next_step(self):
        lines = heal.lag_alarm_lines({"other": 200.0}, {"other": 90.0})
        self.assertTrue(lines[0].endswith(heal.LAG_ALARM_DEFAULT_HINT), lines)

    def test_a_zero_bound_turns_a_channel_off(self):
        self.assertEqual(heal.lag_alarm_lines({"acpmux": 999.0}, {"acpmux": 0.0}), [])

    def test_main_takes_the_flag_before_any_github_call(self):
        called = []
        orig_alarm, orig_gh = heal.lag_alarm_main, heal.gh
        heal.lag_alarm_main = lambda: called.append("alarm") or 1
        heal.gh = lambda *a, **k: self.fail("--lag-alarm called GitHub")
        argv = sys.argv
        try:
            sys.argv = ["x", "--lag-alarm"]
            self.assertEqual(heal.main(), 1)
        finally:
            sys.argv, heal.lag_alarm_main, heal.gh = argv, orig_alarm, orig_gh
        self.assertEqual(called, ["alarm"])

    def test_lag_alarm_main_probes_both_channels_in_parallel(self):
        barrier = threading.Barrier(2, timeout=5.0)

        def fake_commit(url: str) -> str:
            barrier.wait()
            return "a" * 40 if "cloud-machine" in url else "b" * 40

        def fake_lag(commit: str, branch: str, now: float, paths: tuple[str, ...] = ()) -> float:
            return 10.0 if commit == "a" * 40 else 20.0

        buf = io.StringIO()
        with mock.patch.object(heal, "channel_commit", side_effect=fake_commit), \
                mock.patch.object(heal, "lag_minutes", side_effect=fake_lag), \
                redirect_stdout(buf):
            rc = heal.lag_alarm_main()
        self.assertEqual(rc, 0)
        out = buf.getvalue().splitlines()
        self.assertIn("channel-lag-alarm: Cloud machine lag 10 min (alarm 90)", out[0])
        self.assertIn("channel-lag-alarm: acpmux lag 20 min (alarm 180)", out[1])

    def test_main_and_cloud_main_overlap_channel_reads_with_runs_fetch(self):
        main_barrier = threading.Barrier(3, timeout=5.0)
        cloud_barrier = threading.Barrier(2, timeout=5.0)

        def main_commit(url: str) -> str:
            main_barrier.wait()
            return "a" * 40

        def main_gh(method: str, path: str, body=None) -> dict:
            main_barrier.wait()
            return {"workflow_runs": []}

        buf = io.StringIO()
        with mock.patch.object(heal, "channel_commit", side_effect=main_commit), \
                mock.patch.object(heal, "lag_minutes", return_value=5.0), \
                mock.patch.object(heal, "gh", side_effect=main_gh), \
                mock.patch.object(sys, "argv", ["x", "--dry-run"]), \
                redirect_stdout(buf):
            self.assertEqual(heal.main(), 0)
        self.assertIn("action=fresh", buf.getvalue())

        def cloud_commit(url: str) -> str:
            cloud_barrier.wait()
            return "c" * 40

        def cloud_gh(method: str, path: str, body=None) -> dict:
            cloud_barrier.wait()
            return {"workflow_runs": []}

        buf2 = io.StringIO()
        with mock.patch.object(heal, "channel_commit", side_effect=cloud_commit), \
                mock.patch.object(heal, "lag_minutes", return_value=3.0), \
                mock.patch.object(heal, "gh", side_effect=cloud_gh), \
                redirect_stdout(buf2):
            self.assertEqual(heal.cloud_main(dry=True), 0)
        self.assertIn("action=fresh", buf2.getvalue())


if __name__ == "__main__":
    unittest.main()
