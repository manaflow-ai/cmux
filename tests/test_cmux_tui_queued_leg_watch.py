#!/usr/bin/env python3
"""The queued-leg watch fails a run fast only when a leg waited its bound with no runner and nothing runs."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/cmux_tui_queued_leg_watch.py"
spec = importlib.util.spec_from_file_location("queued_leg_watch", SCRIPT)
watch = importlib.util.module_from_spec(spec)
sys.modules["queued_leg_watch"] = watch
spec.loader.exec_module(watch)

NOW = watch.stamp("2026-12-10T10:00:00Z")


def leg(target, status="queued", minutes=0, runner=None):
    created = NOW - minutes * 60
    stamp = __import__("datetime").datetime.fromtimestamp(created, __import__("datetime").timezone.utc)
    return {"name": f"build / build {target}", "status": status, "runner_name": runner,
            "created_at": stamp.isoformat().replace("+00:00", "Z"), "labels": ["a-label"]}


class VerdictTests(unittest.TestCase):
    def test_a_leg_queued_past_the_bound_with_nothing_running_is_stalled(self):
        state, named = watch.verdict([leg("aarch64-apple-darwin", minutes=16),
                                      leg("x86_64-unknown-linux-musl", "completed", 30, "r1")], NOW)
        self.assertEqual(state, "stalled")
        self.assertEqual([j["name"] for j in named], ["build / build aarch64-apple-darwin"])

    def test_a_running_leg_holds_the_cancel(self):
        state, _ = watch.verdict([leg("aarch64-apple-darwin", minutes=40),
                                  leg("x86_64-unknown-linux-musl", "in_progress", 30, "r1")], NOW)
        self.assertEqual(state, "wait")

    def test_a_leg_inside_the_bound_waits(self):
        self.assertEqual(watch.verdict([leg("aarch64-apple-darwin", minutes=14)], NOW)[0], "wait")

    def test_every_leg_with_a_runner_ends_the_watch(self):
        self.assertEqual(watch.verdict([leg("aarch64-apple-darwin", "in_progress", 20, "r2")], NOW)[0], "started")

    def test_no_legs_yet_waits(self):
        self.assertEqual(watch.verdict([{"name": "cmux-tui tree preflight", "status": "completed"}], NOW)[0], "wait")

    def test_skipped_legs_alone_do_not_end_the_watch(self):
        # cmux run 49409946718 (2026-12-14 22:34:36Z): the skipped Windows legs (`build / build acpmux
        # x86_64-pc-windows-gnu (Linux)`) were the only legs listed, so the watch read "every build leg has a runner"
        # and ended; the three real legs were created a minute later and sat queued on Blacksmith for over 45 min.
        skipped = {"name": "build / build acpmux x86_64-pc-windows-gnu (Linux)", "status": "completed",
                   "conclusion": "skipped", "runner_name": None, "runner_id": None, "created_at": "2026-12-10T09:59:00Z"}
        linux = {**skipped, "name": "build-linux / build acpmux x86_64-pc-windows-gnu (Linux)"}
        self.assertEqual(watch.verdict([skipped, linux], NOW)[0], "wait")

    def test_a_skipped_leg_beside_a_stalled_one_still_stalls(self):
        skipped = {"name": "build / build acpmux x86_64-pc-windows-gnu (Linux)", "status": "completed",
                   "conclusion": "skipped", "runner_name": None, "created_at": "2026-12-10T09:30:00Z"}
        self.assertEqual(watch.verdict([skipped, leg("aarch64-apple-darwin", minutes=16)], NOW)[0], "stalled")

    def test_a_queued_job_that_had_a_runner_is_not_stalled(self):
        self.assertEqual(watch.verdict([leg("aarch64-apple-darwin", "queued", 30, "r3")], NOW)[0], "started")


class ReadJobsTests(unittest.TestCase):
    """The attempt's jobs are read one bounded `gh api` call per page (scripts/ci/gh_pages.py): the gh quota
    wrapper refuses gh's own paginate flag, and cmux's test_gh_pages.py fails on any script that passes it."""

    def fake_gh(self, calls, total=103, rc=0):
        def run(command, **_):
            calls.append(command)
            page = int(command[-1].rsplit("page=", 1)[1])
            count = min(100, total - (page - 1) * 100)
            jobs = [{"name": f"job {page}-{n}"} for n in range(max(count, 0))]
            return subprocess.CompletedProcess(command, rc, json.dumps({"total_count": total, "jobs": jobs}), "")
        return run

    def test_jobs_are_read_one_bounded_page_per_call(self):
        calls = []
        with mock.patch.object(watch, "run_bounded", self.fake_gh(calls)):
            jobs = watch.read_jobs("o/r", "7", "2")
        self.assertEqual(len(jobs), 103)
        self.assertEqual(calls, [["gh", "api", f"repos/o/r/actions/runs/7/attempts/2/jobs?per_page=100&page={n}"]
                                 for n in (1, 2)])

    def test_a_page_gh_cannot_read_is_no_answer(self):
        with mock.patch.object(watch, "run_bounded", self.fake_gh([], rc=1)):
            self.assertIsNone(watch.read_jobs("o/r", "7", "1"))


if __name__ == "__main__":
    unittest.main()
