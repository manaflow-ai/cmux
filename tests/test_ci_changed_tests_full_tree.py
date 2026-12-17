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
        routing_checkout = text.index("Checkout routing inputs")
        routing_overlay = text.index("id: routing-overlay", routing_checkout)
        candidates = text.index("Look for test paths in the complete diff", routing_overlay)
        full_checkout = text.index("Checkout the full tree for changed tests", candidates)
        full_overlay = text.index("Lay ci-stable scripts/ci", full_checkout)
        route_tests = text.index("- name: Route every changed test file", full_overlay)
        self.assertIn("path: scripts/ci", text[routing_overlay:candidates])
        self.assertIn("path: scripts/ci", text[full_overlay:route_tests])
        self.assertIn("pin: ${{ steps.routing-overlay.outputs.ref }}", text[full_overlay:route_tests])
        self.assertNotIn("Lay ci-stable copied tests", text)
        self.assertNotIn("A rerun lays ci-infra/stable as it is now", text)


if __name__ == "__main__":
    unittest.main()
