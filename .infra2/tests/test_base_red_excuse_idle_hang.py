#!/usr/bin/env python3
"""base_red_excuse: a unit that sat idle until its step budget stopped it is a re-run, never the PR's own red.

cmuxterm-hq#53580 at 892f6add (2026-12-10, run 48640030163, job 149502084160): the log lines below are that job's own."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

UNIT = "Fleet Linux VMs fill each Mac and yield to its own work"
STOP = (f"2026-12-10T21:22:01.0778996Z ##[error]{UNIT} ran past its 600 s budget and was stopped (exit -15); "
        "its log so far is in the group above")
ROW = f"2026-12-10T21:22:01.0780677Z   FAIL  600.0 s    1.2 s CPU  {UNIT}"
OK_ROW = "2026-12-10T21:22:01.0781000Z   ok    261.0 s  122.1 s CPU  Validate ci-dash's pull-based auto-deploy"


class IdleBudgetHang(unittest.TestCase):
    def test_the_hung_unit_is_named(self):
        said = bre.idle_budget_hang("\n".join([STOP, OK_ROW, ROW]))
        self.assertIn(UNIT, said)
        self.assertNotIn("(", said)

    def test_a_unit_busy_until_its_budget_is_a_verdict(self):
        busy = ROW.replace("1.2 s CPU", "590.0 s CPU")
        self.assertIsNone(bre.idle_budget_hang("\n".join([STOP, OK_ROW, busy])))

    def test_a_second_failed_unit_keeps_the_verdict(self):
        other = "2026-12-10T21:22:01.0781000Z   FAIL  5.0 s    4.0 s CPU  Another unit"
        self.assertIsNone(bre.idle_budget_hang("\n".join([STOP, ROW, other])))

    def test_no_budget_stop_is_no_hang(self):
        self.assertIsNone(bre.idle_budget_hang(ROW))
        self.assertIsNone(bre.idle_budget_hang(None))

    def test_the_land_rule_reads_the_refusal_as_a_rerun(self):
        sys.path.insert(0, str(HERE.parents[2] / "tools"))
        from land_judge.rules import base_red
        said = bre.idle_budget_hang("\n".join([STOP, ROW]))
        reason = (f"'Tooling tests' gave no verdict ({said}): nothing it summarizes was judged, so it is neither a "
                  "pass nor this PR's own red; re-run it")
        self.assertTrue(base_red.VERDICTLESS_NEED.search(reason))


if __name__ == "__main__":
    unittest.main()
