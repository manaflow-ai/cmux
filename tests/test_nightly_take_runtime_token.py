#!/usr/bin/env python3
"""Detector: NIGHTLY's "Take the prebuilt app" starts from a JavaScript action step, so it has the runtime token.

Run 48530621169 (2026-12-10) failed there after "the API stayed refused for 1503s (HTTP 403 rate limit exceeded for
installation)" while the prebuilt app sat ready in the run's artifacts. nightly_prebuild.py asks the artifact service
(ACTIONS_RUNTIME_TOKEN, no REST quota) first; a `run:` step never gets that token, so it would read REST only.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

WF = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"


class TakeHasRuntimeToken(unittest.TestCase):
    def test_every_take_step_is_a_github_script_step_that_runs_the_take(self):
        doc = yaml.safe_load(WF.read_text(encoding="utf-8"))
        takes = [(name, step) for name, job in doc["jobs"].items() for step in job.get("steps", []) or []
                 if isinstance(step, dict) and step.get("name") == "Take the prebuilt app"]
        self.assertGreaterEqual(len(takes), 1)
        for job, step in takes:
            with self.subTest(job=job):
                self.assertNotIn("run", step, "a run: step has no ACTIONS_RUNTIME_TOKEN")
                self.assertTrue(str(step.get("uses", "")).startswith("actions/github-script@"))
                self.assertIn("prebuild-take.sh", step["with"]["script"])
                self.assertIn("core.setFailed", step["with"]["script"])
                self.assertEqual(step.get("id"), "nightly-product")


if __name__ == "__main__":
    unittest.main()
