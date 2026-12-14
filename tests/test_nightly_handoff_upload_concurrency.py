#!/usr/bin/env python3
"""The nightly's critical-path artifact uploads send blocks in parallel, not the action's default of five.

Leo, 2026-12-13: "continue improving our ci... make it faster and faster!!!! <15 minute nightlies!!!"
The prebuilt app upload (compile job to signer) and the final DMG hand (signer to the macOS matrix job)
sit on the path from landing to a published nightly. Both use the shared upload-concurrency env anchor
that the other large uploads in this workflow already carry; without it they upload at the default
block concurrency and add minutes to every nightly.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"

STEPS = {
    "nightly-next-prebuild": ("Upload the prebuilt app", "Upload the prebuilt app (retry)"),
    "nightly-next-build": ("Upload the prebuilt app", "Upload the prebuilt app (retry)"),
    "nightly-next-one": ("Hand the final DMG to the macOS matrix job",
                         "Hand the final DMG to the macOS matrix job (retry)"),
}


class NightlyHandoffUploadConcurrencyTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = yaml.safe_load(WORKFLOW.read_text())["jobs"]

    def test_critical_path_uploads_raise_block_concurrency(self) -> None:
        checked = 0
        for job, names in STEPS.items():
            steps = {step.get("name"): step for step in self.jobs[job]["steps"]}
            for name in names:
                with self.subTest(job=job, step=name):
                    self.assertIn(name, steps)
                    step = steps[name]
                    self.assertIn("upload-artifact", str(step.get("uses", "")))
                    env = step.get("env") or {}
                    self.assertEqual(env.get("ACTIONS_ARTIFACT_UPLOAD_CONCURRENCY"), "32")
                    checked += 1
        self.assertEqual(checked, 6)


if __name__ == "__main__":
    unittest.main()
