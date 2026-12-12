"""Detector: every nightly.yml step that runs warm-checkout.sh is followed by the ci-stable overlay step.

The warm checkout puts the build commit's tree in the workspace after the job's earlier overlay steps ran, so
without another `*ci-infra-scripts` the job runs cmux's in-tree copy of scripts/ci, not cmux-infra ci-stable's.
NIGHTLY run 48409134344 (2026-12-09) bundled the cmux-tui client with cmux's copy of
app-bundle-cmux-tui-client.sh, which lacks ci-stable's tree-miss fallback (RFD 0021 option 4), waited 1798 s
for a tree an owned build slot was still compiling, and failed instead of shipping the newest published tree.
#78727 added the overlay after each warm checkout; this test keeps it there.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

WF = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"


class OverlayAfterWarmCheckout(unittest.TestCase):
    def test_each_warm_checkout_is_followed_by_the_overlay(self) -> None:
        lines = WF.read_text(encoding="utf-8").splitlines()
        runs = [i for i, l in enumerate(lines)
                if re.match(r"^\s+run: (?:&warm-checkout-run )?bash .*nightly-steps/warm-checkout\.sh\s*$", l)
                or re.match(r"^\s+run: \*warm-checkout-run\s*$", l)]
        self.assertGreaterEqual(len(runs), 2, "warm-checkout.sh steps not found")
        for i in runs:
            nxt = next(l for l in lines[i + 1:] if l.strip() and not l.strip().startswith("#"))
            self.assertEqual(nxt.strip(), "- *ci-infra-scripts",
                             f"nightly.yml:{i + 1}: the step after warm-checkout.sh must be *ci-infra-scripts, got {nxt.strip()!r}")


if __name__ == "__main__":
    unittest.main()
