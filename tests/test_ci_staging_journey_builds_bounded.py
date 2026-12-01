#!/usr/bin/env python3
"""Detector: a staging journey's cargo build, and the web first-user journey's matrix, end inside the job's bound.

On 11-28 and 11-29 the cloud, migrate and vault journeys' `cargo build -p cmux-tui` (normally 11 to 28 min) ran
several times slower on a busy runner and was cancelled at the job's timeout-minutes (50, and 120 for the vault:
a 95-minute build), with no verdict and the whole job's runner time spent. The web first-user journey walked 57 of
83 cells in 120 minutes and was cancelled with no results written.

The rule: in these workflows every step that runs `cargo build` has its own timeout-minutes, below its job's, so
a slow runner fails that step by name; and first-user-journey-web.yml gives the runner a cell budget
(CMUX_JOURNEY_BUDGET_S) that ends well inside its job's timeout-minutes.
Run: python3 tests/test_ci_staging_journey_builds_bounded.py
"""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
BUILD_BOUNDED = ("cloud-journey-pr.yml", "migrate-journey-pr.yml", "vault-e2e.yml")


def jobs(name: str) -> dict:
    return yaml.safe_load((WORKFLOWS / name).read_text())["jobs"]


class StagingJourneyBuildsAreBounded(unittest.TestCase):
    def test_every_cargo_build_step_has_a_bound_below_its_job(self) -> None:
        seen = 0
        for name in BUILD_BOUNDED:
            for job_id, job in jobs(name).items():
                for step in job.get("steps") or []:
                    if "cargo build" not in str(step.get("run", "")):
                        continue
                    seen += 1
                    where = f"{name} {job_id} / {step.get('name')}"
                    self.assertIn("timeout-minutes", step, f"{where}: a cargo build with no step bound")
                    self.assertLess(int(step["timeout-minutes"]), int(job["timeout-minutes"]),
                                    f"{where}: the step bound must end before the job's timeout-minutes")
        self.assertGreaterEqual(seen, 4, "the detector found fewer cargo build steps than these workflows have")

    def test_web_first_user_journey_budget_ends_inside_the_job(self) -> None:
        job = jobs("first-user-journey-web.yml")["journey"]
        step = next(s for s in job["steps"] if s.get("name") == "Run the journey")
        budget_s = int(step["env"]["CMUX_JOURNEY_BUDGET_S"])
        # A cell walks in up to about 14 minutes and the upload takes a few: 20 minutes of headroom.
        self.assertLessEqual(budget_s, (int(job["timeout-minutes"]) - 20) * 60)
        runner = (ROOT / "webviews/scripts/first-user-journey/run.mjs").read_text()
        self.assertIn("CMUX_JOURNEY_BUDGET_S", runner)
        self.assertIn("Date.now() < deadline", runner)


if __name__ == "__main__":
    unittest.main()
