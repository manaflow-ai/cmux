#!/usr/bin/env python3
"""Dispatchable callers fetch the public overlay without a key.
The private fetch still requires its own environment.
"""
import unittest
from pathlib import Path

import yaml

FETCH = Path(__file__).resolve().parent.parent / ".github/workflows/ci-infra-overlay.yml"


class FetchEnvironment(unittest.TestCase):
    def test_dispatchable_callers_use_the_public_overlay_without_secrets(self) -> None:
        callers = []
        for path in FETCH.parent.glob("*.y*ml"):
            text = path.read_text(encoding="utf-8")
            if "workflow_dispatch" not in text or FETCH.name not in text:
                continue
            workflow = yaml.load(text, Loader=getattr(yaml, "CBaseLoader", yaml.BaseLoader))
            if "workflow_dispatch" not in (workflow.get("on") or {}):
                continue
            for name, job in workflow["jobs"].items():
                if job.get("uses") != f"./.github/workflows/{FETCH.name}":
                    continue
                callers.append(path.name)
                with self.subTest(workflow=path.name, job=name):
                    self.assertNotIn("secrets", job)
                    self.assertEqual(job["with"]["public"], "true")
        self.assertTrue(callers)

    def test_the_fetch_job_names_an_environment(self) -> None:
        fetch = yaml.safe_load(FETCH.read_text())["jobs"]["fetch"]
        self.assertEqual(fetch.get("environment"), {"name": "ci-routing-agent", "deployment": False},
                         fetch.get("environment"))


if __name__ == "__main__":
    unittest.main()
