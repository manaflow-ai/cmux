#!/usr/bin/env python3
"""Check the optional RC final-DMG LAN path preserves the publication gates."""
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]


class RCFinalDMGLanWorkflow(unittest.TestCase):
    def setUp(self):
        self.jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
        self.producer = self.jobs["build-sign-notarize-nightly"]["steps"]
        self.consumer = self.jobs["verify-final-dmg-nightly"]["steps"]

    def step(self, steps, step_id):
        return next(step for step in steps if step.get("id") == step_id)

    def named(self, steps, name):
        return next(step for step in steps if step.get("name") == name)

    def test_seed_only_after_notarization_and_keep_bulk_artifact(self):
        seed = self.step(self.producer, "seed-rc-final-dmg-lan")
        receipt = self.step(self.producer, "upload-rc-final-dmg-lan-receipt")
        bulk = self.step(self.producer, "upload-nightly-variant-artifacts")
        for guard in ("github.repository == 'manaflow-ai/cmux'", "runner.environment == 'self-hosted'",
                      "needs.decide.outputs.track == 'rc'", "vars.CMUX_RC_FINAL_DMG_LAN == '1'",
                      "steps.notarize-nightly.outcome == 'success'", "!env.LEFT_SLOT",
                      "steps.notarize-nightly.outputs.submission_pending != 'true'",
                      "needs.decide.outputs.notary_test != 'true'"):
            self.assertIn(guard, seed["if"])
        self.assertTrue(seed["continue-on-error"])
        self.assertLess(self.producer.index(seed), self.producer.index(receipt))
        self.assertLess(self.producer.index(receipt), self.producer.index(bulk))
        self.assertIn("steps.seed-rc-final-dmg-lan.outcome == 'success'", receipt["if"])
        self.assertNotIn("rc-final-dmg-lan", bulk["if"])
        self.assertIn("appcast*.xml", bulk["with"]["path"])
        self.assertIn("*.delta", bulk["with"]["path"])

    def test_only_transfer_is_skipped_and_digest_gate_is_unchanged(self):
        receipt = self.step(self.consumer, "get-rc-final-dmg-lan-receipt")
        restore = self.step(self.consumer, "restore-rc-final-dmg-lan")
        ranges = self.step(self.consumer, "fetch-final-dmg")
        fallback = self.named(self.consumer, "Download final DMG")
        alias = self.named(self.consumer, "Restore RC DMG alias for verification")
        verify = self.named(self.consumer, "Verify final DMG artifact")
        tested = self.step(self.consumer, "upload-tested-dmg-digests")
        self.assertEqual(receipt["with"]["name"],
                         self.step(self.producer, "upload-rc-final-dmg-lan-receipt")["with"]["name"])
        self.assertIn("${{ github.run_attempt }}", receipt["with"]["name"])
        self.assertIn("vars.CMUX_RC_FINAL_DMG_LAN == '1'", receipt["if"])
        self.assertEqual(restore["if"], "steps.get-rc-final-dmg-lan-receipt.outcome == 'success'")
        self.assertTrue(receipt["continue-on-error"])
        self.assertTrue(restore["continue-on-error"])
        miss = "steps.restore-rc-final-dmg-lan.outcome != 'success'"
        self.assertIn(miss, ranges["if"])
        self.assertIn(miss, fallback["if"])
        self.assertIn("steps.fetch-final-dmg.outcome != 'success'", fallback["if"])
        for step in (alias, verify, tested):
            self.assertNotIn("restore-rc-final-dmg-lan", step["if"])
        self.assertEqual(verify["if"], tested["if"])
        for first, second in ((receipt, restore), (restore, ranges), (fallback, alias),
                              (alias, verify), (verify, tested)):
            self.assertLess(self.consumer.index(first), self.consumer.index(second))
        self.assertIn("verify-final-dmg.sh", verify["run"])


if __name__ == "__main__":
    unittest.main()
