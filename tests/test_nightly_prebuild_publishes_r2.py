#!/usr/bin/env python3
"""Detector: the prebuild publishes its hand-off to R2 after packing it, and a failed publish fails the build.

Run 48757528629 (2026-12-11): nothing in the workflow ran `nightly_prebuild.py publish`, so the signer found no
cmux-prebuilt-app.json in R2, read the 723 MB archive from the GitHub artifact service at about 1 MB/s and timed
out. This fails while the step is missing, runs outside pack..upload, may fail quietly, or stops naming the R2
endpoint, bucket and keys.
"""
from __future__ import annotations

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
        self.assertEqual(self.text.count(f"- name: {PUBLISH}"), 1)

    def test_publish_step_runs_the_command_and_fails_loudly(self) -> None:
        step = self.step()
        self.assertIn("python3 scripts/ci/nightly_prebuild.py publish", step)
        self.assertNotIn("continue-on-error", step)
        for name in ("CI_CACHE_R2_ENDPOINT", "CI_CACHE_R2_BUCKET", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"):
            self.assertRegex(step, name + r": \$\{\{")

    def test_the_take_requires_r2(self) -> None:
        start = self.text.index("name: Take the prebuilt app")
        step = self.text[start:self.text.index("run: bash scripts/ci/nightly-steps/prebuild-take.sh", start)]
        self.assertIn("NIGHTLY_PREBUILD_R2_REQUIRED: '1'", step)


if __name__ == "__main__":
    unittest.main()
