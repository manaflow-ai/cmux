#!/usr/bin/env python3
"""An RC Intel dry run (cmux-tui-artifacts.yml with rc_dry=intel) never moves a production channel.

rc-intel-dry-run.yml dispatches cmux-tui-artifacts.yml on feat-cmux-next with rc_dry=intel and only
chains the nightly RC compile when that run concludes success. The channel jobs run on any
feat-cmux-next dispatch and share a concurrency group with push runs, so a dry run that reached them
both repointed the live channel and got cancelled, and the cancelled run never chained the compile.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
DRY = "inputs.rc_dry != 'intel'"

CHANNEL_JOBS = (
    "request-team-signed-tree",
    "keep-feat-channel",
    "point-feat-channel",
    "point-windows-channel",
    "point-mac-live-channel",
)
CHANNEL_STEPS = {
    "publish-tree-tested": (
        "Point the feat-cmux-next channel at this tree",
        "OpenSSL with ML-DSA-87 (signed update envelopes)",
    ),
}


class TestRcIntelDryRunTouchesNoChannel(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    def test_channel_jobs_skip_the_dry_run(self) -> None:
        for name in CHANNEL_JOBS:
            with self.subTest(job=name):
                self.assertIn(DRY, self.jobs[name]["if"])

    def test_channel_steps_skip_the_dry_run(self) -> None:
        for job, steps in CHANNEL_STEPS.items():
            by_name = {s.get("name"): s for s in self.jobs[job]["steps"]}
            for step in steps:
                with self.subTest(job=job, step=step):
                    self.assertIn(DRY, by_name[step]["if"])

    def test_every_job_that_points_a_feat_channel_on_dispatch_skips_the_dry_run(self) -> None:
        # A new channel job added later must also stay out of the dry run.
        for name, job in self.jobs.items():
            cond = str(job.get("if", ""))
            if "concurrency" not in job or "cmux-tui-point" not in str(job["concurrency"]) and "cmux-tui-keep" not in str(job["concurrency"]):
                continue
            if "github.event_name == 'push' &&" in cond and "workflow_dispatch" not in cond:
                continue  # push-only: a dispatch never reaches it
            with self.subTest(job=name):
                self.assertIn(DRY, cond)


if __name__ == "__main__":
    unittest.main()
