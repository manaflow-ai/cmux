#!/usr/bin/env python3
"""The local dev-build lookup needs a complete working-tree observation."""
from __future__ import annotations

import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("dev_build_reuse", ROOT / "scripts/dev-build-reuse.py")
assert SPEC is not None and SPEC.loader is not None
R = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = R
SPEC.loader.exec_module(R)


class ReuseIdentityTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name)

    @staticmethod
    def git_with_status(status):
        def git(_repo, *args, **kwargs):
            if args[0] == "status":
                return status
            if args[-1] == "HEAD":
                return "a" * 40
            if args[-1] == "HEAD^{tree}":
                return "b" * 40
            raise AssertionError(args)
        return git

    def assert_observation_miss(self, status, diff):
        with patch.object(R, "_git", side_effect=self.git_with_status(status)), \
                patch.object(R, "_git_bytes", return_value=diff), \
                patch.object(R, "discover_dev_bundles") as discover:
            match = R.find_reusable_build(self.repo)
        self.assertFalse(match.reusable)
        self.assertEqual(match.dedup_key, "")
        self.assertIn("observation", match.reason)
        discover.assert_not_called()

    def test_status_unavailable(self):
        self.assert_observation_miss(None, b"")

    def test_dirty_diff_unavailable(self):
        self.assert_observation_miss(" M tracked.swift\n", None)

    def test_untracked_file_disappeared(self):
        self.assert_observation_miss("?? disappeared.swift\n", b"")

    def test_observed_clean_and_dirty_keep_reusable_keys(self):
        for status, dirty in (("", False), (" M tracked.swift\n", True)):
            with self.subTest(status=status), \
                    patch.object(R, "_git", side_effect=self.git_with_status(status)), \
                    patch.object(R, "_git_bytes", return_value=b"fixture diff"):
                info = R.compute_checkout_dedup_key(self.repo)
            self.assertTrue(info["dedup_key"])
            self.assertEqual(info["dirty"], dirty)
            self.assertEqual(bool(info["dirty_fingerprint"]), dirty)


if __name__ == "__main__":
    unittest.main()
