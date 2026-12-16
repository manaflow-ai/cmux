#!/usr/bin/env python3
"""Tests for overlapped Sentry dSYM upload in release.yml."""

from __future__ import annotations

from pathlib import Path
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]
RELEASE_WORKFLOW = ROOT / ".github/workflows/release.yml"


class ReleasePostNotarizeOverlapTests(unittest.TestCase):
    def test_sentry_dsym_upload_starts_in_background_and_joins_after_sparkle_and_upload(self) -> None:
        doc = yaml.safe_load(RELEASE_WORKFLOW.read_text())
        steps = doc["jobs"]["build-sign-notarize"]["steps"]
        names = [step.get("name", "") for step in steps]

        notarize_idx = names.index("Notarize app")
        sentry_start_idx = names.index("Upload dSYMs to Sentry")
        syspolicy_idx = names.index("Gate distribution with syspolicy_check")
        appcast_idx = names.index("Generate Sparkle appcast")
        upload_idx = names.index("Upload signed variant bundle")
        sentry_finish_idx = names.index("Finish uploading dSYMs to Sentry")
        cleanup_idx = names.index("Cleanup keychain")

        self.assertLess(notarize_idx, sentry_start_idx)
        self.assertLess(sentry_start_idx, syspolicy_idx)
        self.assertLess(syspolicy_idx, appcast_idx)
        self.assertLess(appcast_idx, upload_idx)
        self.assertLess(upload_idx, sentry_finish_idx)
        self.assertLess(sentry_finish_idx, cleanup_idx)

        start_step = steps[sentry_start_idx]
        self.assertIn("background_build.py start", start_step["run"])
        self.assertIn("./scripts/upload-sentry-dsyms.sh", start_step["run"])
        self.assertIn("sentry-dsyms", start_step["run"])

        finish_step = steps[sentry_finish_idx]
        self.assertTrue(finish_step.get("continue-on-error"))
        self.assertIn("background_build.py join", finish_step["run"])
        self.assertIn("sentry-dsyms", finish_step["run"])

        cleanup_step = steps[cleanup_idx]
        self.assertIn("background_build.py stop", cleanup_step["run"])
        self.assertIn("sentry-dsyms", cleanup_step["run"])


if __name__ == "__main__":
    unittest.main()
