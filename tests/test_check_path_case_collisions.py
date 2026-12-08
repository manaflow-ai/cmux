#!/usr/bin/env python3
"""Tests for scripts/ci/check_path_case_collisions.py."""
import importlib.util
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("cpcc", ROOT / "scripts/ci/check_path_case_collisions.py")
cpcc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cpcc)


class CaseCollisionTests(unittest.TestCase):
    def test_folder_that_differs_only_in_case_is_found(self):
        found = cpcc.collisions(["w/acpmux/autoSize/A.tsx", "w/acpmux/autosize/B.tsx"])
        self.assertEqual(found, [["w/acpmux/autoSize", "w/acpmux/autosize"]])

    def test_file_that_differs_only_in_case_is_found(self):
        self.assertEqual(cpcc.collisions(["a/README.md", "a/readme.md"]), [["a/README.md", "a/readme.md"]])

    def test_distinct_names_pass(self):
        self.assertEqual(cpcc.collisions(["a/autoSize/A.tsx", "a/autoSize/autosize.css", "b/autosize/x"]), [])


if __name__ == "__main__":
    unittest.main()
