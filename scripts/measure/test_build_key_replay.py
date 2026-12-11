#!/usr/bin/env python3
"""Deterministic tests for advisory compiler graph replay."""
import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location("replay", Path(__file__).with_name("build-key-replay.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


def row(unit, sources, deps=(), seconds=1):
    return {"unit": unit, "parts": {"srcs": {p: "digest" for p in sources},
            "externs": {p: "digest" for p in deps}}, "out_paths": ["out/" + unit], "secs": seconds}


class ReplayTests(unittest.TestCase):
    def setUp(self):
        self.rows = [row("app", ["$ROOT/app"], ["out/core"], 10),
                     row("core", ["$ROOT/core"], seconds=4),
                     row("independent", ["$ROOT/other"], seconds=2)]

    def test_unchanged(self):
        r = mod.replay(self.rows, set())
        self.assertEqual(r["candidate_reuse"], {"units": 3, "prior_compile_seconds": 16})
        self.assertTrue(r["advisory_only"])

    def test_leaf_edit_propagates_independent_of_capture_order(self):
        r = mod.replay(self.rows, {"$ROOT/core"})
        self.assertEqual(r["affected"], {"units": 2, "prior_compile_seconds": 14})
        self.assertEqual(r["candidate_reuse"]["units"], 1)
        self.assertEqual(r, mod.replay(reversed(self.rows), {"$ROOT/core"}))

    def test_app_edit(self):
        r = mod.replay(self.rows, {"$ROOT/app"})
        self.assertEqual(r["affected"]["units"], 1)
        self.assertEqual(r["candidate_reuse"]["prior_compile_seconds"], 6)

    def test_unmapped_file_or_graph_change_marks_reuse_unproven(self):
        for r in (mod.replay(self.rows, {"$ROOT/Cargo.toml"}), mod.replay(self.rows, set(), graph_changed=True)):
            self.assertEqual(r["unproven"]["units"], 3)
            self.assertEqual(r["candidate_reuse"]["units"], 0)

    def test_changed_toolchain(self):
        self.assertEqual(mod.replay(self.rows, set(), toolchain_changed=True)["affected"]["units"], 3)

    def test_unknown_extern_propagates(self):
        self.rows[1]["parts"]["externs"]["unknown"] = "digest"
        self.assertEqual(mod.replay(self.rows, set())["unproven"]["units"], 2)

    def test_missing_source_and_generated_reads_are_unproven(self):
        self.rows[1]["parts"]["srcs"]["$TARGET/generated"] = "digest"
        r = mod.replay(self.rows, {"$ROOT/other"})
        self.assertEqual(r["unproven"]["units"], 2)
        self.rows[1]["parts"]["srcs"]["$ROOT/core"] = "missing"
        self.assertEqual(mod.replay(self.rows, set())["unproven"]["units"], 2)

    def test_invalid_captures(self):
        cyclic = [row("a", ["a"], ["out/b"]), row("b", ["b"], ["out/a"])]
        ambiguous = row("different", ["c"])
        ambiguous["out_paths"] = self.rows[0]["out_paths"]
        for rows in ([], self.rows + self.rows, self.rows + [ambiguous], cyclic,
                     [row("a", ["a"], seconds=float("nan"))]):
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                mod.replay(rows, set())

    def test_large_graph_does_not_need_recursion(self):
        rows = [row(str(i), [str(i)], ["out/" + str(i - 1)] if i else []) for i in range(2500)]
        self.assertEqual(mod.replay(rows, {"0"})["affected"]["units"], 2500)


if __name__ == "__main__":
    unittest.main()
