#!/usr/bin/env python3
"""A past deadline file in a reused runner's temp folder is an earlier job's, never this job's.

Run 47076421035 (RFD 0135 gates, 12-03): an elastic runner kept $RUNNER_TEMP/gh-budget-wait/deadline from
an earlier job (07:20Z); the gates job started at 09:30Z read min(JOB_END_EPOCH, file) and cut its move
and phone gates as "not started, the job ends at 07:20Z". Every reader of the file skips a past value.
"""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import job_deadline  # noqa: E402


JOB_IDS = ("RUNNER_TRACKING_ID", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT", "GITHUB_JOB")

class StaleLedger(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.now = int(time.time())
        self.env = {"RUNNER_TEMP": self.tmp.name, "JOB_END_EPOCH": str(self.now + 3600)}
        # The bare ledger directory (no runner job id: the CI runner's own is dropped below, or the readers would look
        # in that job's directory, job_deadline.ledger_dir): a file left from before the per-job directory.
        self.ledger = job_deadline.ledger_dir(self.env) / "deadline"
        self.ledger.parent.mkdir(parents=True)

    def sh_epoch(self) -> int:
        out = subprocess.run(["bash", "-c", "source scripts/ci/job_deadline.sh; job_deadline_epoch"], cwd=ROOT,
                             env={**{k: v for k, v in os.environ.items() if k not in JOB_IDS}, **self.env}, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL).stdout
        return int(out.strip())

    def test_past_file_is_ignored(self):
        self.ledger.write_text(str(self.now - 7200))
        self.assertEqual(job_deadline.end_epoch(self.env), self.now + 3600)
        self.assertEqual(self.sh_epoch(), self.now + 3600)

    def test_live_file_still_counts(self):
        self.ledger.write_text(str(self.now + 600))
        self.assertEqual(job_deadline.end_epoch(self.env), self.now + 600)
        self.assertEqual(self.sh_epoch(), self.now + 600)


if __name__ == "__main__":
    unittest.main()
