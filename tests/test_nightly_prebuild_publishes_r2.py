#!/usr/bin/env python3
"""Detector: the prebuild publishes its hand-off to R2 after packing it, with the keys of the bucket it names.

Run 48757528629 (2026-12-11): nothing in the workflow ran `nightly_prebuild.py publish`, so the signer found no
cmux-prebuilt-app.json in R2. Run 48805536335 (2026-12-11): the step ran in the ci-routing-agent environment, where
the CI_CACHE_R2_* secrets (scoped to ci-cache-writer) expand empty, uploaded to https://.r2.cloudflarestorage.com and
failed the build before the GitHub artifact and the direct LAN seed ran. cmux-infra's `nightly_prebuild.py publish`
now skips with a warning when no key is set and fails naming the empty ones when only some are (cmux-infra
tests/test_nightly_prebuild.py R2PublishKeys). This fails while the step is missing, runs outside pack..upload, may
fail quietly, or names keys of a different account than CI_CACHE_R2_BUCKET.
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
        self.assertIn("run: python3 scripts/ci/nightly_prebuild.py publish", step)
        self.assertNotIn("continue-on-error", step)
        for name in ("CI_CACHE_R2_ENDPOINT", "CI_CACHE_R2_BUCKET", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"):
            self.assertRegex(step, name + r": \$\{\{")

    def test_publish_step_uses_the_ci_cache_account_of_its_bucket(self) -> None:
        step = self.step()
        self.assertIn("CI_CACHE_R2_BUCKET: ${{ vars.CI_CACHE_R2_BUCKET }}", step)
        for secret in ("CI_CACHE_R2_ACCESS_KEY_ID", "CI_CACHE_R2_SECRET_ACCESS_KEY", "CI_CACHE_R2_ACCOUNT_ID"):
            self.assertIn(f"secrets.{secret}", step)
        self.assertNotIn("secrets.NIGHTLY_NEXT_R2_", step)


if __name__ == "__main__":
    unittest.main()
