#!/usr/bin/env python3
"""The RC LAN pilot is opt-in and cannot bypass canonical signed-app verification."""
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]


class RCSignedAppLanWorkflow(unittest.TestCase):
    def setUp(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
        self.producer = jobs["build-sign-notarize-nightly"]["steps"]
        self.consumer = jobs["verify-signed-nightly"]["steps"]

    def step(self, steps, step_id):
        return next(step for step in steps if step.get("id") == step_id)

    def test_seed_and_receipt_are_optional_and_bulk_upload_remains(self):
        seed = self.step(self.producer, "seed-rc-signed-app-lan")
        receipt = self.step(self.producer, "upload-rc-signed-app-lan-receipt")
        bulk = self.step(self.producer, "upload-signed-app-for-the-verify-job")
        for guard in ("github.repository == 'manaflow-ai/cmux'", "runner.environment == 'self-hosted'",
                      "needs.decide.outputs.track == 'rc'", "vars.CMUX_RC_SIGNED_APP_LAN == '1'",
                      "steps.signed-app-checks.outcome == 'success'", "!env.LEFT_SLOT",
                      "needs.decide.outputs.notary_test != 'true'",
                      "needs.decide.outputs.import_paused != 'true'"):
            self.assertIn(guard, seed["if"])
        self.assertTrue(seed["continue-on-error"])
        self.assertLess(self.producer.index(seed), self.producer.index(receipt))
        self.assertLess(self.producer.index(receipt), self.producer.index(bulk))
        self.assertIn("steps.seed-rc-signed-app-lan.outcome == 'success'", receipt["if"])
        self.assertNotIn("rc-signed-app-lan", bulk["if"])
        self.assertEqual(bulk["with"]["path"], "signed-app-handoff/*")

    def test_verified_lan_hit_skips_only_bulk_transfer(self):
        receipt = self.step(self.consumer, "get-rc-signed-app-lan-receipt")
        restore = self.step(self.consumer, "restore-rc-signed-app-lan")
        ranges = self.step(self.consumer, "fetch-signed-app")
        fallback = next(step for step in self.consumer if step.get("name") == "Download signed app")
        verify = next(step for step in self.consumer if step.get("name") == "Restore signed app")
        for guard in ("github.repository == 'manaflow-ai/cmux'", "runner.environment == 'self-hosted'",
                      "needs.decide.outputs.track == 'rc'", "vars.CMUX_RC_SIGNED_APP_LAN == '1'"):
            self.assertIn(guard, receipt["if"])
        self.assertEqual(receipt["with"]["name"],
                         self.step(self.producer, "upload-rc-signed-app-lan-receipt")["with"]["name"])
        # A rerun must never pick a receipt left by an earlier signer attempt.
        # If the signer was not rerun, fall back to the existing bulk artifact.
        self.assertIn("${{ github.run_attempt }}", receipt["with"]["name"])
        self.assertEqual(restore["if"], "steps.get-rc-signed-app-lan-receipt.outcome == 'success'")
        self.assertTrue(receipt["continue-on-error"])
        self.assertTrue(restore["continue-on-error"])
        self.assertEqual(ranges["if"], "steps.restore-rc-signed-app-lan.outcome != 'success'")
        self.assertIn(ranges["if"], fallback["if"])
        self.assertIn("steps.fetch-signed-app.outcome != 'success'", fallback["if"])
        self.assertLess(self.consumer.index(receipt), self.consumer.index(restore))
        self.assertLess(self.consumer.index(restore), self.consumer.index(ranges))
        self.assertLess(self.consumer.index(fallback), self.consumer.index(verify))
        self.assertIn("inline-17-restore-signed-app.sh", verify["run"])
        self.assertNotIn("restore-rc-signed-app-lan", verify["if"])


if __name__ == "__main__":
    unittest.main()
