#!/usr/bin/env python3
"""The full-tree checkout in changed-tests.yml must widen the first checkout's sparse set.

A second actions/checkout without a sparse-checkout input keeps the sparse config the first one wrote, so a changed
test that reads a file outside the routing paths dies with FileNotFoundError (pin PRs went red on this). This test
also reads files outside that set (.node-version), so it proves the fix on the pull request that carries it.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class ChangedTestsFullTree(unittest.TestCase):
    def test_second_checkout_widens_sparse_set(self):
        text = (ROOT / ".github/workflows/changed-tests.yml").read_text()
        m = re.search(r"- name: Checkout the full tree for changed tests\n(.*?)\n      - name:", text, re.S)
        self.assertIsNotNone(m)
        self.assertRegex(m.group(1), r"sparse-checkout-cone-mode: false")
        self.assertRegex(m.group(1), r"sparse-checkout: \|\n\s+/\*")

    def test_full_tree_is_present(self):
        for rel in (".node-version", "scripts/cmux-next/settings-exports.txt", ".github/actions/cache-restore/action.yml"):
            self.assertTrue((ROOT / rel).exists(), rel)

    def test_changed_tests_are_restored_after_the_copied_test_overlay(self):
        text = (ROOT / ".github/workflows/changed-tests.yml").read_text()
        restore = text.index("- name: Restore changed test files from the pull request")
        route = text.index("- name: Route every changed test file", restore)
        copied = text.rfind("- name: Lay ci-stable copied tests (RFD 0284)", 0, restore)
        if copied != -1:
            self.assertLess(copied, restore)
        block = text[restore:route]
        self.assertIn('steps.candidates.outputs.full == \'true\'', block)
        self.assertIn('tests/*)', block)
        self.assertIn('git checkout -- "$path"', block)
        self.assertIn('$RUNNER_TEMP/changed-tests-paths', block)


if __name__ == "__main__":
    unittest.main()
