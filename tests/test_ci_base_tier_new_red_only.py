#!/usr/bin/env python3
"""cmux-next-base-linux.yml runs scripts/ci/new_red_only.sh with NEW_RED_ONLY_BASE_TIER=1.

On a feat-cmux-next tip HEAD^1 is the previous tip, so without it the wrapper excuses every base red after the
first tip that broke it ("red on the base too"), the tip records itself green, and the red stays unseen.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github/workflows/cmux-next-base-linux.yml"


class BaseTierSetsNewRedOnly(unittest.TestCase):
    def test_the_routed_steps_run_with_base_tier_set(self):
        text = WORKFLOW.read_text()
        step = text.split("- name: Run the routed ", 1)
        self.assertEqual(len(step), 2, "the routed steps step is gone from cmux-next-base-linux.yml")
        env = step[1].split("run: |", 1)[0]
        self.assertRegex(env, r'\n\s+NEW_RED_ONLY_BASE_TIER: "1"\n')


if __name__ == "__main__":
    unittest.main()
