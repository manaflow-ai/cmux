"""A merge that changes the weekly R2 census reruns it, so its fix closes its own red (Retro rdf676ed6).

Run 46370356259 (2026-11-30 06:59Z) failed Census (binaries) on a dropped R2 read; the retry fix (#70708)
merged 2026-12-01 03:10Z, but the census is weekly, so the red stayed the latest result until the next
Monday. The push trigger reruns only the read-only census jobs; a push must never reach a prune job.
"""
from __future__ import annotations

from pathlib import Path
import re
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/storage-maintenance.yml"
CENSUS_JOBS = {"r2-census-binaries", "r2-census-cef", "r2-census-ci-cache"}


class StorageCensusRerunTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        self.on = self.workflow.get("on", self.workflow.get(True))

    def test_push_to_main_on_census_sources_triggers(self) -> None:
        push = self.on["push"]
        self.assertEqual(push["branches"], ["main"])
        paths = set(push["paths"])
        for job in CENSUS_JOBS:
            run = "\n".join(step.get("run", "") for step in self.workflow["jobs"][job]["steps"])
            for script in re.findall(r"scripts/ci/[\w.-]+\.py", run):
                self.assertIn(script, paths, f"{job} runs {script}; a change to it must rerun the census")
        self.assertIn("scripts/ci/r2_cache_census.py", paths)  # r2_storage_census imports it

    def test_only_census_jobs_accept_push(self) -> None:
        for name, job in self.workflow["jobs"].items():
            accepts_push = "github.event_name == 'push'" in str(job.get("if", ""))
            self.assertEqual(accepts_push, name in CENSUS_JOBS, f"{name}: push reaches only the census")

    def test_census_jobs_stay_main_only(self) -> None:
        for name in CENSUS_JOBS:
            self.assertIn("github.ref == 'refs/heads/main'", self.workflow["jobs"][name]["if"])


if __name__ == "__main__":
    unittest.main()
