#!/usr/bin/env python3
"""Unit tests for hot-verify.py sync_web_sparse() no-op fast path."""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
HV_PATH = ROOT / "scripts/cmux-next/hot-verify.py"

spec = importlib.util.spec_from_file_location("hot_verify_web_sparse_mod", HV_PATH)
assert spec is not None and spec.loader is not None
hv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hv)


class SyncWebSparseTest(unittest.TestCase):
    def test_skips_sparse_checkout_set_when_patterns_already_match(self) -> None:
        patterns = list(hv.WEB_SPARSE)
        calls: list[tuple[str, ...]] = []

        def fake_git(tree, *args, **kwargs):
            calls.append(args)
            if args == ("sparse-checkout", "list"):
                return "\n".join(patterns) + "\n"
            raise AssertionError(f"unexpected git call: {args}")

        with mock.patch.object(hv, "git", side_effect=fake_git):
            changed = hv.sync_web_sparse(Path("/tmp/web-tree"), patterns)
        self.assertFalse(changed)
        self.assertEqual(calls, [("sparse-checkout", "list")])

    def test_runs_sparse_checkout_set_when_patterns_differ_or_empty(self) -> None:
        for existing in ("", "\n".join(hv.WEB_SPARSE[:-1]) + "\n", "\n".join([*hv.WEB_SPARSE, "/extra/"]) + "\n"):
            with self.subTest(existing_len=len(existing.splitlines())):
                patterns = list(hv.WEB_SPARSE)
                calls: list[tuple[str, ...]] = []

                def fake_git(tree, *args, **kwargs):
                    calls.append(args)
                    if args == ("sparse-checkout", "list"):
                        return existing
                    return ""

                with mock.patch.object(hv, "git", side_effect=fake_git):
                    changed = hv.sync_web_sparse(Path("/tmp/web-tree"), patterns)
                self.assertTrue(changed)
                self.assertEqual(calls[0], ("sparse-checkout", "list"))
                self.assertEqual(calls[1], ("sparse-checkout", "set", "--no-cone", *patterns))


if __name__ == "__main__":
    unittest.main()
