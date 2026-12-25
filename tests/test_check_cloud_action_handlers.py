#!/usr/bin/env python3
"""scripts/cmux-next/check-cloud-action-handlers.py: a Cloud action without a handler fails, and its list only shrinks."""
from __future__ import annotations

import importlib.util
import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("handlers", ROOT / "scripts/cmux-next/check-cloud-action-handlers.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class Handlers(unittest.TestCase):
    def test_reads_only_the_cloud_actions(self):
        catalog = json.dumps({"actions": [{"id": "cloudExec", "category": "cloud"}, {"id": "newTab", "category": "tab"}]})
        self.assertEqual(check.cloud_actions(catalog), ["cloudExec"])

    def test_every_form_of_a_bind_counts_and_a_placeholder_does_not(self):
        source = '''
        bind("a", registry, reason: reason) { _ in }
        _ = registry.bindEffect("b", requires: nil) { _ in }
        registry.bind(
            "c", run: { _ in })
        registry.bindUnavailable("d", reason: why)
        // registry.bind("e", run: old)
        registry.perform("f")
        '''
        self.assertEqual(check.bound_ids(source), {"a", "b", "c"})

    def test_a_removed_handler_fails(self):
        self.assertEqual(check.problems(["a", "b"], {"a", "b"}, [], []), [])
        [line] = check.problems(["a", "b"], {"a"}, [], [])
        self.assertTrue(line.startswith("b: the catalog offers it"))

    def test_the_list_only_gets_shorter(self):
        self.assertEqual(check.problems(["a", "b"], {"a"}, ["b"], ["a", "b"]), [])
        [added] = check.problems(["a", "b"], {"a"}, ["b"], [])
        self.assertIn("only gets shorter", added)
        [back] = check.problems(["a", "b"], {"a", "b"}, ["b"], ["b"])
        self.assertIn("has a handler now", back)
        [gone] = check.problems(["a"], {"a"}, ["b"], ["b"])
        self.assertIn("is no Cloud action", gone)


if __name__ == "__main__":
    unittest.main()
