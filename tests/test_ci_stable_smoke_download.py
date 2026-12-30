#!/usr/bin/env python3
"""smoke-27 of stable-next.yml reads the signed DMG in parallel ranges before it tries download-artifact.

download-artifact reads one stream and starts over on each of its 5 retries. Two release runs spent 16 and 19 minutes
on it and had nothing (50743439410, 50989637545). scripts/ci/fetch_run_artifact.py, which nightly.yml uses for its DMG,
asks again only for the range that stalled, from where it stopped.
"""
from pathlib import Path
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
DEST = ".stable-next-smoke/stable-signed"


class StableSmokeDownload(unittest.TestCase):
    def setUp(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/stable-next.yml").read_text(encoding="utf-8"))["jobs"]
        self.job = jobs["smoke-27"]
        self.steps = self.job["steps"]

    def index(self, name):
        found = [i for i, step in enumerate(self.steps) if step.get("name") == name]
        self.assertEqual(len(found), 1, name)
        return found[0]

    def test_the_ranged_read_goes_first_and_download_artifact_is_its_fallback(self):
        ranged = self.steps[self.index("Download the signed DMG (parallel ranges)")]
        self.assertEqual(ranged["if"], "needs.plan.outputs.restored != 'true'")
        self.assertIs(ranged["continue-on-error"], True)
        self.assertTrue(ranged["uses"].startswith("actions/github-script@"))
        self.assertIn(".stable-next-smoke/scripts/ci/fetch_run_artifact.py", ranged["with"]["script"])
        self.assertEqual(ranged["env"]["ARTIFACT"], "stable-next-signed")
        self.assertEqual(ranged["env"]["FETCH_DEST"], DEST)
        fallback = self.steps[self.index("Download the signed DMG")]
        self.assertTrue(fallback["uses"].startswith("actions/download-artifact@"))
        self.assertEqual(fallback["with"], {"name": "stable-next-signed", "path": DEST})
        self.assertEqual(fallback["if"],
                         f"needs.plan.outputs.restored != 'true' && steps.{ranged['id']}.outcome != 'success'")
        self.assertLess(self.index(ranged["name"]), self.index(fallback["name"]))

    def test_the_published_scripts_are_laid_before_the_read_that_needs_them(self):
        self.assertLess(self.index("Lay ci-stable scripts/ci (RFD 0284)"),
                        self.index("Download the signed DMG (parallel ranges)"))

    def test_both_reads_and_the_smoke_fit_in_the_job(self):
        ranged = self.steps[self.index("Download the signed DMG (parallel ranges)")]
        self.assertGreater(ranged["timeout-minutes"] * 60, int(ranged["env"]["FETCH_BUDGET"]))
        self.assertGreaterEqual(self.job["timeout-minutes"], ranged["timeout-minutes"] + 20 + 10)


if __name__ == "__main__":
    unittest.main()
