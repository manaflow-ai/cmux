#!/usr/bin/env python3
"""Verify GitHub-Zero Wave 17 *_GHA_OFF schedule cutover switches across 10 cmux scheduled workflows."""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]

WAVE17_CMUX_GATES = {
    "nightly-next-launch-smoke.yml": ("NIGHTLY_NEXT_LAUNCH_SMOKE_GHA_OFF", ["pick", "crashed", "record"]),
    "cmux-next-ios-verify-auto.yml": ("CMUX_NEXT_IOS_VERIFY_AUTO_GHA_OFF", ["verify-fleet", "requeue"]),
    "merge-freeze.yml": ("MERGE_FREEZE_GHA_OFF", ["check", "expire"]),
    "stable-next.yml": ("STABLE_NEXT_GHA_OFF", ["tick"]),
    "nightly-next-update-e2e.yml": ("NIGHTLY_NEXT_UPDATE_E2E_GHA_OFF", ["update"]),
    "required-checks-drift.yml": ("REQUIRED_CHECKS_DRIFT_GHA_OFF", ["reconcile"]),
    "stable-next-update-e2e.yml": ("STABLE_NEXT_UPDATE_E2E_GHA_OFF", ["update"]),
    "ios-reliability-matrix.yml": ("IOS_RELIABILITY_MATRIX_GHA_OFF", ["scope", "ios", "report"]),
    "rfd0135-gates.yml": ("RFD0135_GATES_GHA_OFF", ["unit"]),
    "nightly-next-rollback-drill.yml": ("NIGHTLY_NEXT_ROLLBACK_DRILL_GHA_OFF", ["start"]),
}


class Wave17CmuxGhaOffTests(unittest.TestCase):
    def test_all_wave17_cmux_workflows_gate_schedule_with_gha_off(self) -> None:
        for wf_name, (var_name, job_names) in WAVE17_CMUX_GATES.items():
            doc = yaml.safe_load((ROOT / ".github/workflows" / wf_name).read_text(encoding="utf-8"))
            expected = f"(github.event_name != 'schedule' || vars.{var_name} != 'true')"
            for jn in job_names:
                with self.subTest(workflow=wf_name, job=jn):
                    cond = str(doc["jobs"][jn].get("if", ""))
                    self.assertIn(expected, cond)


if __name__ == "__main__":
    unittest.main()
