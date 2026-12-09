#!/usr/bin/env python3
"""Every job of nightly.yml that lays cmux-infra's CI scripts can still read them when its CI_INFRA_READ_TOKEN is dead.

Nightly run 48409134344 (nightly-next @ 5a0083de6): retry-nightly-next, shadow-release-publisher, wake-nightly-next-tick,
report-nightly-fix-forward, report-nightly-failure and release-unadopted-nightly-next-source started 49 min into the run
and died in the overlay step on "fatal: could not read Username for 'https://github.com'". Each had the secret wired:
CI_INFRA_READ_TOKEN is a one-hour GitHub App token (re-pushed every 15 min) and a run keeps the value it started with, so
every job that starts past that hour holds a dead token. Each overlay step must (1) be given the secret, (2) never let
git prompt, and (3) fall back to cmux's public ci-infra/stable branch (cmux-infra publish_stable.py's copy of the same
scripts/ci) with no token, naming the job and the secret. RFD 0284; cmuxterm-hq docs/design/cmux-ci-live-infra-ref.md.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
import yaml  # noqa: E402

WORKFLOW = ROOT / ".github" / "workflows" / "nightly.yml"
STEP = "Run cmux-infra's CI scripts"
SECRET = "${{ secrets.CI_INFRA_READ_TOKEN }}"


def overlay_steps(doc: dict):
    for name, job in (doc.get("jobs") or {}).items():
        for step in (job or {}).get("steps") or []:
            if isinstance(step, dict) and str(step.get("name", "")).startswith(STEP):
                yield name, step


class NightlyOverlayDeadToken(unittest.TestCase):
    def setUp(self):
        self.doc = yaml.safe_load(WORKFLOW.read_text())
        self.steps = list(overlay_steps(self.doc))

    def test_the_failed_jobs_run_the_overlay(self):
        jobs = {name for name, _ in self.steps}
        for job in ("retry-nightly-next", "shadow-release-publisher", "wake-nightly-next-tick",
                    "report-nightly-fix-forward", "report-nightly-failure", "release-unadopted-nightly-next-source"):
            self.assertIn(job, jobs)

    def test_every_overlay_step_survives_a_dead_token(self):
        bad = []
        for name, step in self.steps:
            run = str(step.get("run", ""))
            missing = [what for what, ok in (
                ("CI_INFRA_TOKEN from secrets.CI_INFRA_READ_TOKEN", (step.get("env") or {}).get("CI_INFRA_TOKEN") == SECRET),
                ("GIT_TERMINAL_PROMPT=0", "GIT_TERMINAL_PROMPT=0" in run),
                ("the tokenless ci-infra/stable fallback", "refs/heads/ci-infra/stable" in run and "::warning::" in run),
                ("an ::error:: naming the secret", "secret CI_INFRA_READ_TOKEN" in run),
            ) if not ok]
            if missing:
                bad.append(f"{name}: {', '.join(missing)}")
        self.assertTrue(self.steps)
        self.assertEqual(bad, [], "\n".join(bad[:10]) + f"\n({len(bad)} of {len(self.steps)} overlay steps)")


if __name__ == "__main__":
    unittest.main()
