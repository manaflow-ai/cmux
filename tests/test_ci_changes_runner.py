#!/usr/bin/env python3
"""The short CI router must not queue behind the build pool.

The ``changes`` job only classifies a pull request and starts downstream jobs.
A pull request's first attempt runs on hosted Ubuntu, fork or internal: the one-job
cmux-need-secret VMs queued this 53 s router p95 1,561 s on 2026-12-15 while hosted
started jobs in 3 s. An internal re-run takes the Namespace spill; non-PR events keep
cmux-linux.
"""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"

EXPECTED_RUNNER = (
    "$" + "{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
    "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository "
    "&& 'ubuntu-24.04' || "
    "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository "
    "&& (github.run_attempt == 1 && 'ubuntu-24.04' || 'nscloud-ubuntu-24.04-amd64-2x4') || 'cmux-linux' }}"
)


class CiChangesRunnerTests(unittest.TestCase):
    def test_changes_runs_hosted_on_a_first_pr_attempt(self) -> None:
        with WORKFLOW.open(encoding="utf-8") as stream:
            runs_on = yaml.safe_load(stream)["jobs"]["changes"]["runs-on"]
        self.assertEqual(runs_on, EXPECTED_RUNNER)


if __name__ == "__main__":
    unittest.main()
