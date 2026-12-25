#!/usr/bin/env python3
"""cmux_tui_channel_heal.decide: a stalled acpmux channel gets one action a tick, never a stack.

2026-11-24/25: feat-cmux-next.json held a304d6a4 for 13 h because failed point runs waited for a person
(hq docs/handbook/channel-stops-following-its-branch.md). The healer reruns the newest failed run, or
dispatches one, only when the lag passes its bound and nothing is in flight.
"""

from __future__ import annotations

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts", "ci"))
import cmux_tui_channel_heal as heal  # noqa: E402

NOW = 1_800_000_000.0


def run(i, status="completed", conclusion="success", attempt=1, age_h=1.0, event="push"):
    return heal.Run(i, status, conclusion, attempt, NOW - age_h * 3600, 0.0, event)


class Decide(unittest.TestCase):
    def test_fresh_channel_does_nothing(self):
        self.assertEqual(heal.decide(10, [run(1, conclusion="failure")], NOW)[0], "fresh")

    def test_in_flight_run_waits(self):
        a, rid, _ = heal.decide(120, [run(2, status="in_progress", conclusion=None), run(1, conclusion="failure")], NOW)
        self.assertEqual((a, rid), ("waiting", 2))

    def test_push_runs_do_not_starve_the_heal_past_the_bound(self):
        # 2026-11-29 10Z-21Z: a push run was always queued or running, so every tick said waiting for 11 h.
        a, _, _ = heal.decide(300, [run(2, status="queued", conclusion=None), run(1)], NOW)
        self.assertEqual(a, "dispatch")

    def test_a_dispatch_in_flight_still_waits_when_starved(self):
        a, rid, _ = heal.decide(300, [run(3, status="queued", conclusion=None), run(2, status="in_progress",
                                conclusion=None, event="workflow_dispatch")], NOW)
        self.assertEqual((a, rid), ("waiting", 2))

    def test_cancelled_run_with_red_daemon_tests_is_rerun_though_pushes_are_in_flight(self):
        # 2026-12-16 run 49775095675: the daemon-tests job timed out, the run ended cancelled, queued push runs held
        # every tick at "waiting", and the channel sat on 841ebf74 for 2 h until a hand rerun.
        runs = [run(5, status="queued", conclusion=None), run(4), run(3, conclusion="cancelled"),
                run(2, conclusion="cancelled")]
        a, rid, _ = heal.decide(91, runs, NOW, daemon_red=lambda i: i == 3)
        self.assertEqual((a, rid), ("rerun", 3))

    def test_cancelled_run_without_a_red_daemon_job_is_not_rerun(self):
        a, _, _ = heal.decide(91, [run(5, status="queued", conclusion=None), run(3, conclusion="cancelled")], NOW)
        self.assertEqual(a, "waiting")

    def test_a_cancelled_run_out_of_attempts_or_too_old_is_not_rerun(self):
        runs = [run(5, status="queued", conclusion=None), run(3, conclusion="cancelled", attempt=3),
                run(2, conclusion="cancelled", age_h=8)]
        self.assertEqual(heal.decide(91, runs, NOW, daemon_red=lambda i: True)[0], "waiting")

    def test_only_a_few_cancelled_runs_are_read_per_tick(self):
        seen = []
        runs = [run(i, conclusion="cancelled") for i in range(10, 0, -1)]
        heal.decide(91, [run(11, status="queued", conclusion=None)] + runs, NOW, daemon_red=lambda i: seen.append(i) or False)
        self.assertEqual(len(seen), heal.DAEMON_RED_READS)

    def test_newest_failed_run_is_rerun(self):
        a, rid, _ = heal.decide(120, [run(3, conclusion="failure"), run(2)], NOW)
        self.assertEqual((a, rid), ("rerun", 3))

    def test_compile_red_holds_instead_of_rerun_or_dispatch(self):
        # 11-27 14Z..11-28 11Z: this job's reruns of red builds were 2,942 re-run runner-min; a compile error fails
        # the same way on a rerun (same source) and on a dispatch (same tip), so the heal holds and the alarm speaks.
        a, rid, _ = heal.decide(120, [run(3, conclusion="failure"), run(2)], NOW, compile_red=lambda i: i == 3)
        self.assertEqual((a, rid), ("hold", 3))
        a, _, _ = heal.decide(120, [run(3, conclusion="failure", attempt=3)], NOW, compile_red=lambda i: True)
        self.assertEqual(a, "hold")

    def test_compile_red_is_read_only_for_a_failed_newest_run(self):
        seen = []
        a, _, _ = heal.decide(120, [run(4), run(3, conclusion="failure")], NOW,
                              compile_red=lambda i: seen.append(i) or True)
        self.assertEqual((a, seen), ("dispatch", []))

    def test_spent_attempts_dispatch_instead(self):
        self.assertEqual(heal.decide(120, [run(3, conclusion="failure", attempt=3)], NOW)[0], "dispatch")

    def test_old_failure_dispatches(self):
        self.assertEqual(heal.decide(120, [run(3, conclusion="failure", age_h=8)], NOW)[0], "dispatch")

    def test_newest_green_but_lagging_dispatches(self):
        # A green run whose point found nothing newer (or a skipped point): dispatch the tip.
        self.assertEqual(heal.decide(120, [run(4), run(3, conclusion="failure")], NOW)[0], "dispatch")

    def test_unknown_lag_acts(self):
        self.assertEqual(heal.decide(None, [], NOW)[0], "dispatch")

    def test_parse_runs_reads_utc(self):
        runs = heal.parse_runs({"workflow_runs": [{"id": 9, "status": "completed", "conclusion": "failure",
                                                   "run_attempt": 2, "created_at": "2027-01-15T08:00:00Z"}]})
        self.assertEqual((runs[0].id, runs[0].attempt, runs[0].created), (9, 2, 1800000000.0))


class Alarm(unittest.TestCase):
    """2026-11-25/26: every run failed the daemon tests for about 24 h and the healer stayed green."""

    def test_lag_past_the_bound_is_red_and_names_the_failed_run(self):
        line = heal.alarm(24 * 60, [run(7, conclusion="failure", attempt=3), run(6)], 180)
        self.assertIsNotNone(line)
        self.assertTrue(line.startswith("::error"))
        self.assertIn("run 7", line)

    def test_mac_live_lag_has_its_own_alarm(self):
        # 2026-12-01: mac-live.json named an 08:03Z commit at 10:30Z and nothing watched it.
        line = heal.mac_live_alarm(200, [run(5, conclusion="failure")], 180)
        self.assertIn("Mac live channel stalled", line)
        self.assertIn("mac-live.json", line)
        self.assertIsNone(heal.mac_live_alarm(100, [], 180))
        self.assertIsNone(heal.mac_live_alarm(None, [], 180))

    def test_the_tick_acts_on_the_channel_furthest_behind(self):
        self.assertEqual(heal.worst_lag(10, 150), 150)
        self.assertEqual(heal.worst_lag(None, 150), 150)
        self.assertEqual(heal.worst_lag(30, None), 30)
        self.assertIsNone(heal.worst_lag(None, None))
        # a fresh acpmux channel with a stalled Mac live file still dispatches
        self.assertEqual(heal.decide(heal.worst_lag(5, 300), [run(1)], NOW)[0], "dispatch")

    def test_lag_under_the_bound_is_quiet(self):
        self.assertIsNone(heal.alarm(120, [run(7, conclusion="failure")], 180))

    def test_unknown_lag_or_alarm_off_is_quiet(self):
        self.assertIsNone(heal.alarm(None, [], 180))
        self.assertIsNone(heal.alarm(24 * 60, [], 0))


def built(i, conclusion="failure", attempt=1, minutes=14.0, status="completed", age_h=1.0, event="push"):
    return heal.Run(i, status, conclusion, attempt, NOW - age_h * 3600, minutes, event)


class CloudMachine(unittest.TestCase):
    """2026-11-28: the acpmux rustc was OOM-killed on both legs of runs 46151055654 and 46154021183, and the Cloud
    machine channel held f3ac175f for about 3 h with nothing rerunning the failed build."""

    def test_fresh_channel_does_nothing(self):
        self.assertEqual(heal.cloud_candidate(10, [built(1)], NOW)[0], "fresh")

    def test_newest_built_failure_is_a_candidate_even_with_pushes_in_flight(self):
        runs = [built(5, status="in_progress", conclusion=None, minutes=1), built(4, "cancelled", minutes=0.2),
                built(3, "cancelled"), built(2, "success")]
        self.assertEqual(heal.cloud_candidate(40, runs, NOW)[:2], ("candidate", 3))

    def test_a_rerun_in_flight_waits(self):
        runs = [built(3, status="in_progress", conclusion=None, attempt=2), built(2)]
        self.assertEqual(heal.cloud_candidate(40, runs, NOW)[:2], ("waiting", 3))

    def test_a_heal_dispatch_in_flight_waits(self):
        runs = [built(3, status="queued", conclusion=None, event="workflow_dispatch"), built(2)]
        self.assertEqual(heal.cloud_candidate(40, runs, NOW)[:2], ("waiting", 3))

    def test_a_rerun_once_is_enough(self):
        self.assertEqual(heal.cloud_candidate(40, [built(3, attempt=2)], NOW)[0], "none")

    def test_newest_built_green_does_nothing(self):
        self.assertEqual(heal.cloud_candidate(40, [built(3, "success"), built(2)], NOW)[0], "none")

    def test_old_runs_are_not_rerun(self):
        self.assertEqual(heal.cloud_candidate(400, [built(3, age_h=8)], NOW)[0], "none")

    def test_only_a_failed_build_job_is_rerun(self):
        jobs = {"jobs": [
            {"name": "build-machine-channel x86_64 lane 0 / build x86_64-unknown-linux-musl", "conclusion": "failure"},
            {"name": "build-machine-channel aarch64 lane 0 / build aarch64-unknown-linux-musl", "conclusion": "success"},
            {"name": "request the Cloud VM image roll for this machine build", "conclusion": "failure"}]}
        self.assertEqual(len(heal.build_failed(jobs)), 1)
        self.assertEqual(heal.build_failed({"jobs": [{"name": "twin-x86_64", "conclusion": "failure"}]}), [])

    def test_cancelled_run_without_a_failed_build_dispatches(self):
        self.assertEqual(heal.cloud_recovery_action("candidate", []), "dispatch")
        self.assertEqual(heal.cloud_recovery_action("candidate", ["build-machine-channel x86_64"]), "rerun")

    def test_parse_runs_reads_the_attempt_length(self):
        runs = heal.parse_runs({"workflow_runs": [{"id": 9, "status": "completed", "conclusion": "cancelled",
                                                   "run_attempt": 1, "created_at": "2027-01-15T08:00:00Z",
                                                   "run_started_at": "2027-01-15T08:00:00Z",
                                                   "updated_at": "2027-01-15T08:15:00Z"}]})
        self.assertEqual(runs[0].minutes, 15.0)


class Gh(unittest.TestCase):
    def test_failed_call_names_what_gh_said(self):
        # 2026-11-25: two ticks died on a bare CalledProcessError; gh's stderr was captured and dropped.
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            fake = os.path.join(d, "gh")
            with open(fake, "w") as f:
                f.write("#!/bin/sh\necho 'HTTP 403: API rate limit exceeded for installation' >&2\nexit 1\n")
            os.chmod(fake, 0o755)
            old_path, old_here = os.environ["PATH"], heal.HERE
            os.environ["PATH"] = d + os.pathsep + old_path
            os.environ["GH_BUDGET_WAIT_ATTEMPTS"] = "1"
            heal.HERE = d  # no wrapper there: plain gh
            try:
                with self.assertRaises(heal.GhError) as ctx:
                    heal.gh("GET", "repos/o/r/actions/runs")
            finally:
                os.environ["PATH"], heal.HERE = old_path, old_here
                os.environ.pop("GH_BUDGET_WAIT_ATTEMPTS", None)
        self.assertIn("rate limit exceeded", str(ctx.exception))
        self.assertIn("exited 1", str(ctx.exception))


class LagAlarm(unittest.TestCase):
    """--lag-alarm needs no GitHub call: 2026-12-09 the heal ticks held on the GITHUB_TOKEN floor (0 of 5000 left) and
    stayed green while the Cloud machine channel sat behind newer cmux-tui builds for about 2 h."""

    BOUNDS = {"Cloud machine": 90.0, "acpmux": 180.0}

    def test_fresh_channels_say_nothing(self):
        self.assertEqual(heal.lag_alarm_lines({"Cloud machine": 10.0, "acpmux": 0.0}, self.BOUNDS), [])

    def test_cloud_machine_past_its_bound_is_an_error(self):
        lines = heal.lag_alarm_lines({"Cloud machine": 130.0, "acpmux": 5.0}, self.BOUNDS)
        self.assertEqual(len(lines), 1)
        self.assertTrue(lines[0].startswith("::error title=Cloud machine channel behind"))

    def test_unknown_lag_warns_not_fails(self):
        lines = heal.lag_alarm_lines({"Cloud machine": None}, self.BOUNDS)
        self.assertTrue(lines[0].startswith("::warning"))

    def test_a_zero_bound_turns_a_channel_off(self):
        self.assertEqual(heal.lag_alarm_lines({"acpmux": 999.0}, {"acpmux": 0.0}), [])


if __name__ == "__main__":
    unittest.main()
