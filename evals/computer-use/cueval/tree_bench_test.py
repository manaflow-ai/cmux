# SPDX-License-Identifier: MIT
import unittest

if __package__:
    from .tree_bench import snapshot
else:  # Changed test files CI discovers this module directly.
    from tree_bench import snapshot


class SnapshotTests(unittest.TestCase):
    def setUp(self):
        self.data = {
            "truncated": False,
            "root": {"id": "1", "children": [
                {"id": "2", "name": "marker 1"},
                {"id": "3", "name": "marker 2"},
            ]},
        }

    def test_full_tree(self):
        self.assertEqual(snapshot(self.data, "marker ", 3, 2, False),
                         (3, {"marker 1": "2", "marker 2": "3"}))

    def test_truncation_is_explicit(self):
        self.data["truncated"] = True
        with self.assertRaises(ValueError):
            snapshot(self.data, "marker ", 3, 2, False)
        self.assertEqual(snapshot(self.data, "marker ", 3, 2, True)[0], 3)

    def test_coverage_and_duplicate_ids(self):
        with self.assertRaises(ValueError):
            snapshot(self.data, "marker ", 4, 2, False)
        with self.assertRaises(ValueError):
            snapshot(self.data, "marker ", 3, 3, False)
        self.data["root"]["children"][1]["id"] = "2"
        with self.assertRaises(ValueError):
            snapshot(self.data, "marker ", 3, 2, False)

    def test_ambiguous_markers(self):
        self.data["root"]["children"][1]["name"] = "marker 1"
        with self.assertRaises(ValueError):
            snapshot(self.data, "marker ", 3, 1, False)
