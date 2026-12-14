"""Warm checkout clears ignored files, including the laid scripts/ci tree."""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

WF = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"


class NightlyScriptsAfterWarmCheckout(unittest.TestCase):
    def test_warm_checkouts_lay_the_overlay_again(self) -> None:
        jobs = yaml.safe_load(WF.read_text(encoding="utf-8"))["jobs"]
        warm = []
        for name, job in jobs.items():
            steps = job.get("steps", [])
            for i, step in enumerate(steps):
                if "nightly-steps/warm-checkout.sh" in step.get("run", ""):
                    warm.append(name)
                    lay = steps[i + 1]
                    self.assertTrue(lay["name"].startswith("Run cmux-infra's CI scripts at ci-stable"), name)
                    self.assertEqual(lay.get("if"), step.get("if"), name)
        self.assertGreaterEqual(len(warm), 2, "warm-checkout.sh steps not found")


if __name__ == "__main__":
    unittest.main()
