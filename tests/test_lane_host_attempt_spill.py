#!/usr/bin/env python3
"""A credential-free job on cmux-lane-host-linux re-runs on the vendor gate, never back on the lane hosts.

Leo, 2026-12-06: "can blacksmith/namespace help? can better utilization help. never accept these waits at face
value, this goes for everybody". On 2026-12-09 the label's p95 queue wait was 18 min while Namespace and Blacksmith
had room: runs-on was the bare label, so a re-run rejoined the same queue. Now attempt 1 asks for the owned lane
hosts, and an attempt past 1 asks for vars.CI_GATE_LINUX (Namespace first, Blacksmith when the watchdog turns
Namespace off), with the 4-vCPU pool (vars.RUNNER_POOLS linux_4) when it is unset. The fleet's queue rescue cancels and re-runs a held
attempt-1 run of these jobs past 120 s. A job that reads a secret or names an environment keeps the bare label: a
vendor runner is never handed a credentialed job by a re-run.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

import yaml

WORKFLOWS = Path(__file__).resolve().parents[1] / ".github" / "workflows"
LABEL = "'cmux-lane-host-linux'"
SPILL = "github.run_attempt > 1 && (vars.CI_GATE_LINUX || fromJSON(vars.RUNNER_POOLS).linux_4) || 'cmux-lane-host-linux' }}"
SWITCH = "|| vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}"
RERUN_RUNG = "|| github.run_attempt == 1 && 'cmux-linux' || 'nscloud-ubuntu-24.04-amd64-2x4' }}"
MOVED_RERUN_JOBS = {
    ("ci-guards.yml", "workflow-guard-submodule-forward-only"),
    ("ci-guards.yml", "workflow-guard-history"),
    ("ci-guards.yml", "workflow-guard-source-lints"),
    ("ci-web.yml", "web-subarea-scope"),
    ("ci-web.yml", "react-apps-check"),
    ("ci-web.yml", "webviews-test-durations"),
    ("ci-web.yml", "web-status"),
    ("cmux-next-guards.yml", "fast-check-route"),
    ("cmux-next-hot-verify.yml", "rust"),
    ("cmux-next-hot-verify.yml", "request"),
}
MOVED_CREDENTIALED_JOBS = {
    ("cmux-next-hot-verify.yml", "plan"),
    ("cmux-next-hot-verify.yml", "target"),
    ("cmux-next-hot-verify.yml", "web"),
}
LEGACY_RERUN_JOBS = {
    ("ci-guards.yml", "guard-status"),
}
# Pending retirement in cmux#81355 (acpmux spec jobs); no other workflow may use cmux-lane-host-linux.
IN_FLIGHT_RETIREMENT = {"cmux-tui-spec.yml"}


def all_jobs():
    for path in sorted(WORKFLOWS.glob("*.yml")):
        doc = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        for name, job in (doc.get("jobs") or {}).items():
            if isinstance(job, dict):
                yield path.name, name, job, str(job.get("runs-on") or "")


def credentialed(job) -> bool:
    return "secrets." in json.dumps(job) or bool(job.get("environment"))


class LaneHostAttemptSpill(unittest.TestCase):
    def test_retired_lane_host_credential_free_jobs_use_cmux_linux_with_gate_overflow_switch(self):
        found = {(f, n): (job, r) for f, n, job, r in all_jobs() if (f, n) in MOVED_RERUN_JOBS}
        self.assertEqual(set(found), MOVED_RERUN_JOBS)
        for (f, n), (job, runs_on) in sorted(found.items()):
            with self.subTest(job=f"{f}:{n}"):
                self.assertFalse(credentialed(job))
                self.assertTrue(runs_on.rstrip().endswith(SWITCH), runs_on)

    def test_retired_lane_host_credentialed_jobs_use_cmux_linux_with_rerun_rung(self):
        found = [(f, n, job, r) for f, n, job, r in all_jobs() if (f, n) in MOVED_CREDENTIALED_JOBS]
        self.assertEqual(len(found), len(MOVED_CREDENTIALED_JOBS))
        for f, n, job, runs_on in found:
            with self.subTest(job=f"{f}:{n}"):
                self.assertTrue(credentialed(job))
                self.assertTrue(runs_on.rstrip().endswith(RERUN_RUNG), runs_on)

    def test_legacy_lane_host_jobs_keep_the_vendor_rerun_rung(self):
        found = [(f, n, r) for f, n, _, r in all_jobs() if (f, n) in LEGACY_RERUN_JOBS]
        self.assertEqual({(f, n) for f, n, _ in found}, LEGACY_RERUN_JOBS)
        for f, n, runs_on in found:
            with self.subTest(job=f"{f}:{n}"):
                self.assertTrue(runs_on.rstrip().endswith(SPILL), runs_on)

    def test_no_retired_workflow_remains_on_cmux_lane_host_linux(self):
        left = [(f, n) for f, n, _, r in all_jobs()
                if LABEL in r and f not in IN_FLIGHT_RETIREMENT and (f, n) not in LEGACY_RERUN_JOBS]
        self.assertEqual(left, [], f"jobs still naming retired {LABEL}: {left}")


if __name__ == "__main__":
    unittest.main()
