#!/usr/bin/env python3
"""Detector: the prebuild publishes its hand-off to R2 after packing it, and never with an empty endpoint.

Run 48757528629 (2026-12-11): nothing in the workflow ran `nightly_prebuild.py publish`, so the signer found no
cmux-prebuilt-app.json in R2. Run 48805536335 (2026-12-11): the step ran in the ci-routing-agent environment, where
the CI_CACHE_R2_* secrets (scoped to ci-cache-writer) expand empty, uploaded to https://.r2.cloudflarestorage.com and
failed the build before the GitHub artifact and the direct LAN seed ran. This fails while the step is missing, runs
outside pack..upload, may fail quietly, stops naming the keys and bucket, or would call the uploader with an empty
account id.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
SCRIPT = ROOT / "scripts/ci/nightly-steps/prebuild-publish-r2.sh"
PUBLISH = "Publish the prebuilt app to R2"
KEYS = {"AWS_ACCESS_KEY_ID": "k", "AWS_SECRET_ACCESS_KEY": "s", "CI_CACHE_R2_ACCOUNT_ID": "acct",
        "CI_CACHE_R2_BUCKET": "cmux-ci-cache"}


class PrebuildPublishesR2(unittest.TestCase):
    def setUp(self) -> None:
        self.text = WORKFLOW.read_text()

    def step(self) -> str:
        start = self.text.index(f"- name: {PUBLISH}")
        return self.text[start:self.text.index("- name: Upload the prebuilt app", start)]

    def run_script(self, **env: str) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as tmp:
            stub = Path(tmp) / "scripts/ci/nightly_prebuild.py"
            stub.parent.mkdir(parents=True)
            stub.write_text("import os, sys\nprint('publish', sys.argv[1:], os.environ['CI_CACHE_R2_ENDPOINT'])\n")
            base = {k: v for k, v in os.environ.items() if k not in KEYS and k != "GITHUB_STEP_SUMMARY"}
            return subprocess.run(["bash", str(SCRIPT)], cwd=tmp, env={**base, **env}, text=True,
                                  capture_output=True, timeout=30)

    def test_publish_step_runs_after_pack_and_before_upload(self) -> None:
        pack = self.text.index("run: bash scripts/ci/nightly-steps/prebuild-pack.sh")
        publish = self.text.index(f"- name: {PUBLISH}")
        upload = self.text.index("- name: Upload the prebuilt app")
        self.assertTrue(pack < publish < upload)
        self.assertEqual(self.text.count(f"- name: {PUBLISH}"), 1)

    def test_publish_step_runs_the_script_with_the_ci_cache_keys(self) -> None:
        step = self.step()
        self.assertIn("run: bash scripts/ci/nightly-steps/prebuild-publish-r2.sh", step)
        self.assertNotIn("continue-on-error", step)
        self.assertNotIn("r2.cloudflarestorage.com", step, "the script builds the endpoint, never from an empty id")
        for name in KEYS:
            self.assertRegex(step, name + r": \$\{\{")
        self.assertIn("exec python3 scripts/ci/nightly_prebuild.py publish", SCRIPT.read_text())

    def test_no_keys_skips_with_a_warning(self) -> None:
        result = self.run_script(CI_CACHE_R2_BUCKET="cmux-ci-cache")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("::warning title=nightly prebuild R2 publish skipped::", result.stdout)
        self.assertNotIn("publish [", result.stdout)

    def test_partial_keys_or_no_bucket_fail_naming_what_is_missing(self) -> None:
        result = self.run_script(**{**KEYS, "CI_CACHE_R2_ACCOUNT_ID": ""})
        self.assertEqual(result.returncode, 1)
        self.assertIn("::error title=nightly prebuild R2 publish::empty: CI_CACHE_R2_ACCOUNT_ID", result.stdout)
        result = self.run_script(**{**KEYS, "CI_CACHE_R2_BUCKET": ""})
        self.assertEqual(result.returncode, 1)
        self.assertIn("vars.CI_CACHE_R2_BUCKET", result.stdout)

    def test_all_keys_publish_to_the_account_endpoint(self) -> None:
        result = self.run_script(**KEYS)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("publish ['publish'] https://acct.r2.cloudflarestorage.com", result.stdout)


if __name__ == "__main__":
    unittest.main()
