#!/usr/bin/env python3
"""The guard group's base checkout gets ci-stable's copied tests over its tests/, like the head does.

The head lays ci-stable scripts/ci over scripts/ci and the copied tests over tests/. The base checkout
(.guard-base) laid the copied tests over .guard-base/scripts/ci, so when the base verdicts could not be read
(HTTP 403 on a rate-limited token) and the base re-ran the head's red steps, the base ran its own tests/ while
the head ran ci-stable's. 18 steps red at the head passed on the base and 57 steps were called new reds on
feat-cmux-next runs 49159009303 and 49160336776, whose only changes were Rust and TypeScript files.
"""
import re
import unittest
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-guards.yml"


def lays(text):
    """(path, what) for each ci-infra-lay step in the workflow."""
    out = []
    for block in re.split(r"\n\s*- name: ", text):
        if "/ci-infra-lay" not in block:
            continue
        path = re.search(r"^\s*path:\s*\"?([^\"\n]+)\"?\s*$", block, re.M)
        what = re.search(r"^\s*what:\s*(\S+)\s*$", block, re.M)
        if path:
            out.append((path.group(1).strip(), what.group(1) if what else "scripts"))
    return out


class GuardBaseLaysTestsOverTests(unittest.TestCase):
    def test_the_base_checkout_gets_the_copied_tests_over_its_tests(self):
        base = [(p, w) for p, w in lays(WORKFLOW.read_text()) if p.startswith(".guard-base/")]
        self.assertIn((".guard-base/scripts/ci", "scripts"), base)
        self.assertIn((".guard-base/tests", "tests"), base)
        self.assertNotIn((".guard-base/scripts/ci", "tests"), base)

    def test_the_head_and_the_base_get_the_same_lays(self):
        all_lays = set(lays(WORKFLOW.read_text()))
        for path, what in all_lays:
            if path.startswith(".guard-base/"):
                self.assertIn((path[len(".guard-base/"):], what), all_lays)


if __name__ == "__main__":
    unittest.main()
