#!/usr/bin/env python3
"""The queued-leg watch fails a run fast only when a leg waited its bound with no runner and nothing runs."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import unittest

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

    def test_a_queued_job_that_had_a_runner_is_not_stalled(self):
        self.assertEqual(watch.verdict([leg("aarch64-apple-darwin", "queued", 30, "r3")], NOW)[0], "started")


if __name__ == "__main__":
    unittest.main()
