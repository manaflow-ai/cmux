#!/usr/bin/env python3
"""The short CI router must not queue behind the build pool.

The ``changes`` job only classifies a pull request and starts downstream jobs.
Internal pull requests can use the trusted one-job JIT runner, while fork pull
requests stay on hosted Ubuntu and non-PR events keep the shared Linux pool.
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
    "&& (github.run_attempt == 1 && 'cmux-need-secret' || 'nscloud-ubuntu-24.04-amd64-2x4') || 'cmux-linux' }}"
)


class CiChangesRunnerTests(unittest.TestCase):
    def test_changes_uses_jit_for_internal_prs_and_hosted_for_forks(self) -> None:
        with WORKFLOW.open(encoding="utf-8") as stream:
            runs_on = yaml.safe_load(stream)["jobs"]["changes"]["runs-on"]
        self.assertEqual(runs_on, EXPECTED_RUNNER)


if __name__ == "__main__":
    unittest.main()
