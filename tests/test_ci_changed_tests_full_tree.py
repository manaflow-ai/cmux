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

    def test_changed_tests_overlay_scripts_but_keep_the_pull_request_tests(self):
        text = (ROOT / ".github/workflows/changed-tests.yml").read_text()
        self.assertIn("ci-infra-overlay", text)
        self.assertIn("needs: ci-infra-overlay", text)
        self.assertIn("Lay ci-stable scripts/ci", text)
        self.assertNotIn("Lay ci-stable copied tests", text)
        self.assertNotIn("A rerun lays ci-infra/stable as it is now", text)
        self.assertIn("- name: Route every changed test file", text)


if __name__ == "__main__":
    unittest.main()
