# SPDX-License-Identifier: MIT
"""Display-free coverage of paired experiment accounting."""

import unittest

if __package__:
    from .pairing import matched_trials
else:  # Changed test files CI discovers this module directly.
    from pairing import matched_trials


class PairingTests(unittest.TestCase):
    def row(self, arm, trial, success=True, **changes):
        return dict({"arm": arm, "trial": trial, "success": success,
                     "run_id": "run1", "agent": "codex", "model": "fixture",
                     "platform": "linux", "prereg": "digest", "task": "form",
                     "split": "dev"}, **changes)

    def test_outcome_matrix(self):
        rows = [self.row(arm, i, ok) for i, pair in enumerate(
            [(True, True), (True, False), (False, True), (False, False)])
            for arm, ok in zip(("a", "b"), pair)]
        s = matched_trials(rows, "a", "b")
        self.assertEqual(s["matched"], 4)
        for field in ("both_pass", "left_only_pass", "right_only_pass", "both_fail"):
            self.assertEqual(s[field], 1)

    def test_incomplete_duplicate_invalid_and_other_arms(self):
        rows = [self.row("a", 0), self.row("b", 1), self.row("a", 2),
                self.row("a", 2), self.row("b", 2), self.row("a", 3, run_id=""),
                self.row("b", 3, success=None), self.row("c", 0)]
        s = matched_trials(rows, "a", "b")
        self.assertEqual(s["matched"], 0)
        self.assertEqual((s["left_unmatched"], s["right_unmatched"]), (1, 1))
        self.assertEqual((s["duplicate_keys"], s["duplicate_rows"], s["invalid_rows"]), (1, 3, 2))

    def test_design_fields_are_part_of_identity(self):
        for field in ("run_id", "agent", "model", "platform", "prereg", "task", "split", "trial"):
            with self.subTest(field=field):
                a = self.row("a", 0)
                b = self.row("b", 0)
                b[field] = 1 if field == "trial" else "different"
                s = matched_trials([a, b], "a", "b")
                self.assertEqual(s["matched"], 0)
                self.assertEqual((s["left_unmatched"], s["right_unmatched"]), (1, 1))

    def test_order_does_not_change_counts(self):
        rows = [self.row("a", 0), self.row("b", 0, False), self.row("b", 1)]
        self.assertEqual(matched_trials(rows, "a", "b"), matched_trials(rows[::-1], "a", "b"))
