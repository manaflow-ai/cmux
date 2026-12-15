#!/usr/bin/env python3
"""Ensure large DMG/signed-app artifact uploads in nightly.yml use concurrency=32 and compression-level=0."""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
NIGHTLY = ROOT / ".github" / "workflows" / "nightly.yml"


class NightlyVariantUploadSpeedTest(unittest.TestCase):
    def test_large_dmg_and_signed_app_uploads_skip_zlib_and_use_concurrency_32(self) -> None:
        wf = yaml.safe_load(NIGHTLY.read_text(encoding="utf-8"))
        jobs = wf["jobs"]
        targets = [
            ("nightly-next-one", "Upload nightly variant artifacts"),
            ("nightly-next-one", "Upload nightly variant artifacts (retry)"),
            ("build-sign-notarize-nightly", "Upload nightly variant artifacts"),
            ("build-sign-notarize-nightly", "Upload nightly variant artifacts (retry)"),
            ("build-sign-notarize-nightly", "Upload signed app for the verify job"),
            ("build-sign-notarize-nightly", "Upload signed app for the verify job (retry)"),
        ]
        for job_name, step_name in targets:
            with self.subTest(job=job_name, step=step_name):
                step = next(
                    s for s in jobs[job_name]["steps"] if s.get("name") == step_name
                )
                self.assertEqual(
                    str(step.get("env", {}).get("ACTIONS_ARTIFACT_UPLOAD_CONCURRENCY")),
                    "32",
                )
                self.assertEqual(step.get("with", {}).get("compression-level"), 0)


if __name__ == "__main__":
    unittest.main()
