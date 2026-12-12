#!/usr/bin/env python3
"""A credential-free job on cmux-lane-host-linux re-runs on the vendor gate, never back on the agent hosts.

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


def lane_host_jobs():
    for path in sorted(WORKFLOWS.glob("*.yml")):
        doc = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        for name, job in (doc.get("jobs") or {}).items():
            runs_on = str(job.get("runs-on") or "")
            if LABEL in runs_on:
                yield path.name, name, job, runs_on


def credentialed(job) -> bool:
    return "secrets." in json.dumps(job) or bool(job.get("environment"))


class LaneHostAttemptSpill(unittest.TestCase):
    def test_every_credential_free_lane_host_job_reruns_on_the_vendor_gate(self):
        free = [(f, n, r) for f, n, job, r in lane_host_jobs() if not credentialed(job)]
        self.assertGreaterEqual(len(free), 11)
        for f, n, runs_on in free:
            with self.subTest(job=f"{f}:{n}"):
                self.assertTrue(runs_on.rstrip().endswith(SPILL), runs_on)

    def test_a_credentialed_lane_host_job_never_spills(self):
        held = [(f, n, r) for f, n, job, r in lane_host_jobs() if credentialed(job)]
        self.assertTrue(held)
        for f, n, runs_on in held:
            with self.subTest(job=f"{f}:{n}"):
                self.assertNotIn("run_attempt", runs_on)


if __name__ == "__main__":
    unittest.main()
