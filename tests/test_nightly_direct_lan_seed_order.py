#!/usr/bin/env python3
"""The shared Nightly prebuild seeds LAN independently of GitHub artifact availability."""
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]


class NightlyDirectLanSeedOrder(unittest.TestCase):
    def test_both_build_producers_seed_before_remote_upload(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())
        for job in ("nightly-next-prebuild", "nightly-next-build"):
            with self.subTest(job=job):
                steps = workflow["jobs"][job]["steps"]
                seed = next(step for step in steps if step.get("name") == "Seed the direct LAN handoff")
                pack = next(step for step in steps if step.get("id") == "prebuild-pack")
                upload = next(step for step in steps if step.get("id") == "up_app")
                retry = next(step for step in steps if step.get("id") == "up_app_retry")
                self.assertLess(steps.index(pack), steps.index(seed))
                self.assertLess(steps.index(seed), steps.index(upload))
                self.assertLess(steps.index(upload), steps.index(retry))
                self.assertIn("steps.prebuild-pack.outcome == 'success'", seed["if"])
                self.assertIn("!env.LEFT_SLOT", seed["if"])
                self.assertTrue(seed["continue-on-error"])
                self.assertEqual(seed["env"]["ARTIFACT_ID"], "1")
                for name in ("EXPECTED_SHA256", "ARTIFACT_PROVIDER_DIGEST"):
                    self.assertEqual(seed["env"][name], "${{ steps.prebuild-pack.outputs.sha256 }}")
                self.assertNotIn("steps.up_app", str(seed))
                self.assertIn("steps.up_app.outcome == 'failure'", retry["if"])
                self.assertEqual(upload["with"], retry["with"])


if __name__ == "__main__":
    unittest.main()
