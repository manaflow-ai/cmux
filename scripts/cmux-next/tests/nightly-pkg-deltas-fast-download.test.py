#!/usr/bin/env python3
"""Verify nightly-next-pkg CDN feed download and generate-nightly-deltas parallel download."""
from __future__ import annotations

from pathlib import Path
import unittest
import yaml

ROOT = Path(__file__).resolve().parents[3]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"


class NightlyPkgAndDeltasFastDownloadTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    def test_nightly_next_pkg_tries_cdn_feed_before_artifact_download(self) -> None:
        steps = self.jobs["nightly-next-pkg"]["steps"]
        feed_idx = next(i for i, s in enumerate(steps) if s.get("id") == "variant-feed")
        dl_idx = next(i for i, s in enumerate(steps) if s.get("name") == "Download published variant")
        self.assertLess(feed_idx, dl_idx)
        feed_step = steps[feed_idx]
        self.assertTrue(feed_step.get("continue-on-error"))
        self.assertIn("deltas-variant-from-feed.sh", str(feed_step.get("run", "")))
        self.assertEqual(feed_step["env"]["DELTA_INPUT_DIR"], "nightly-pkg/input")
        self.assertEqual(steps[dl_idx].get("if"), "steps.variant-feed.outcome != \x27success\x27")

    def test_generate_nightly_deltas_tries_parallel_download_before_action_download(self) -> None:
        steps = self.jobs["generate-nightly-deltas"]["steps"]
        par_idx = next(i for i, s in enumerate(steps) if s.get("id") == "prebuilt-deltas-parallel")
        dl_idx = next(i for i, s in enumerate(steps) if s.get("id") == "prebuilt-deltas-download")
        clean_idx = next(
            i for i, s in enumerate(steps)
            if "Build every delta here when the prebuilt ones did not arrive whole" in str(s.get("name", ""))
        )
        self.assertLess(par_idx, dl_idx)
        self.assertLess(dl_idx, clean_idx)
        self.assertTrue(steps[par_idx].get("continue-on-error"))
        self.assertIn("download-run-artifact.py", str(steps[par_idx].get("run", "")))
        self.assertIn("--connections 16", str(steps[par_idx].get("run", "")))
        self.assertEqual(steps[dl_idx].get("if"), "steps.prebuilt-deltas-parallel.outcome != \x27success\x27")
        self.assertIn("steps.prebuilt-deltas-parallel.outcome != \x27success\x27", str(steps[clean_idx].get("if", "")))


if __name__ == "__main__":
    unittest.main()
