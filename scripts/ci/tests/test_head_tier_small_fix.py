#!/usr/bin/env python3
"""Small-fix rule: a small pull request is handed off to land at open and at every later push.

Leo, 2026-12-14, on cmux#82704: "shouldn't take THIS FUCKING LONG". Before: only the head at open or ready was handed
off; a push after open fell back to the cheap tier and waited on the ready-to-land label. After: every head of a small
pull request is handed off; a large one is never."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import head_tier  # noqa: E402


def event(action, adds=40, dels=33):
    return {"action": action, "pull_request": {"additions": adds, "deletions": dels}}


class SmallFixEveryHead(unittest.TestCase):
    def test_every_head_of_a_small_pr_is_handed_off(self):
        for action in ("opened", "reopened", "ready_for_review", "synchronize"):
            self.assertTrue(head_tier.small_fix(event(action), switch="300"), action)

    def test_a_large_pr_an_empty_one_other_actions_and_the_switch_are_not(self):
        self.assertFalse(head_tier.small_fix(event("synchronize", 300, 1), switch="300"))
        self.assertFalse(head_tier.small_fix(event("synchronize", 0, 0), switch="300"))
        self.assertFalse(head_tier.small_fix(event("labeled"), switch="300"))
        self.assertFalse(head_tier.small_fix(event("synchronize"), switch="0"))


if __name__ == "__main__":
    unittest.main()
