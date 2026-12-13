"""NIGHTLY warm checkouts keep using the repository's checked-in scripts/ci tree."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

WF = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"


class NightlyScriptsAfterWarmCheckout(unittest.TestCase):
    def test_warm_checkouts_have_no_remote_overlay_step(self) -> None:
        text = WF.read_text(encoding="utf-8")
        runs = [line for line in text.splitlines()
                if re.match(r"^\s+run: (?:&warm-checkout-run )?bash .*nightly-steps/warm-checkout\.sh\s*$", line)
                or re.match(r"^\s+run: \*warm-checkout-run\s*$", line)]
        self.assertGreaterEqual(len(runs), 2, "warm-checkout.sh steps not found")
        self.assertIsNone(re.search(r"(?m)^\s*-\s*\*ci-infra-scripts\s*$", text))


if __name__ == "__main__":
    unittest.main()
