#!/usr/bin/env python3
"""The short CI router must not queue behind the build pool.

The ``changes`` job only classifies a pull request and starts downstream jobs.
Pull requests run on GitHub-hosted Ubuntu (like pr-router.yml in #80333) so
root-of-DAG path classification never queues behind shared self-hosted pools,
while non-PR events keep the base light runner.
"""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"

EXPECTED_RUNNER = (
    "$" + "{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
    "github.event_name == 'pull_request' && 'ubuntu-24.04' || 'cmux-linux' }}"
)


class CiChangesRunnerTests(unittest.TestCase):
    def test_changes_uses_hosted_for_prs_and_light_runner_for_non_pr(self) -> None:
        with WORKFLOW.open(encoding="utf-8") as stream:
            runs_on = yaml.safe_load(stream)["jobs"]["changes"]["runs-on"]
        self.assertEqual(runs_on, EXPECTED_RUNNER)


if __name__ == "__main__":
    unittest.main()
