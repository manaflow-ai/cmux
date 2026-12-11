#!/usr/bin/env python3
"""Detector: nightly-next-prebuild publishes its hand-off to R2 after packing it.

Run 48725806355 (2026-12-11): nothing in the workflow ran `nightly_prebuild.py publish`, so the signer found no
cmux-prebuilt-app.json in R2 and read the 723 MB archive from the GitHub artifact service at 0.7-0.8 MB/s. This
fails while the step is missing, runs outside pack..upload, or stops naming the R2 endpoint, bucket and keys.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
PUBLISH = "Publish the prebuilt app to R2"


class PrebuildPublishesR2(unittest.TestCase):
    def setUp(self) -> None:
        self.text = WORKFLOW.read_text()

    def step(self) -> str:
        start = self.text.index(f"- name: {PUBLISH}")
        return self.text[start:self.text.index("- name: Upload the prebuilt app", start)]

    def test_publish_step_runs_after_pack_and_before_upload(self) -> None:
        pack = self.text.index("run: bash scripts/ci/nightly-steps/prebuild-pack.sh")
        publish = self.text.index(f"- name: {PUBLISH}")
        upload = self.text.index("- name: Upload the prebuilt app")
        self.assertTrue(pack < publish < upload)

    def test_publish_step_runs_the_command_and_cannot_fail_the_job(self) -> None:
        step = self.step()
        self.assertIn("python3 scripts/ci/nightly_prebuild.py publish", step)
        self.assertIn("continue-on-error: true", step)
        for name in ("CI_CACHE_R2_ENDPOINT", "CI_CACHE_R2_BUCKET", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"):
            self.assertRegex(step, name + r": \$\{\{")

    def test_the_publish_command_exists(self) -> None:
        self.assertIn('args.command == "publish"', (ROOT / "scripts/ci/nightly_prebuild.py").read_text())


if __name__ == "__main__":
    unittest.main()
