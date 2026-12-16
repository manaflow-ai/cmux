#!/usr/bin/env python3
"""The short CI router must not queue behind the build pool.

The ``changes`` job only classifies a pull request and starts downstream jobs.
Pull requests run on GitHub-hosted Ubuntu (like pr-router.yml in #80333) so
root-of-DAG path classification never queues behind shared self-hosted pools,
while non-PR events keep the base light runner.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"

EXPECTED_RUNNER = (
    "$" + "{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
    "github.event_name == 'pull_request' && 'ubuntu-24.04' || 'cmux-linux' }}"
)


class CiChangesRunnerTests(unittest.TestCase):
    def test_changes_uses_hosted_for_prs_and_light_runner_for_non_pr(self) -> None:
        runs_on = workflow_jobs.runs_on(workflow_jobs.jobs(WORKFLOW)["changes"])
        self.assertEqual(runs_on, EXPECTED_RUNNER)


if __name__ == "__main__":
    unittest.main()
