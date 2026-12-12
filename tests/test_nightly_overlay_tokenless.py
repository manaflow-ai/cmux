"""NIGHTLY uses the repository's checked-in CI scripts without a remote overlay."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"
STALE_REMOTE_ANCHOR = re.compile(r"(?m)^\s*-\s*[*&]ci-infra-scripts\s*$")
STALE_REMOTE_NAME = "Run cmux-infra's CI scripts at ci-stable"


class NightlyScripts(unittest.TestCase):
    def test_nightly_has_no_remote_ci_script_overlay(self) -> None:
        text = WF.read_text(encoding="utf-8")
        self.assertNotIn(STALE_REMOTE_NAME, text)
        self.assertIsNone(STALE_REMOTE_ANCHOR.search(text))

    def test_nightly_jobs_use_checked_in_scripts(self) -> None:
        doc = yaml.safe_load(WF.read_text(encoding="utf-8"))
        jobs = doc["jobs"]
        self.assertTrue(jobs)
        scripts_jobs = [job for job in jobs.values() if "scripts/ci/" in str(job.get("steps", []))]
        self.assertGreaterEqual(len(scripts_jobs), 9)


if __name__ == "__main__":
    unittest.main()
