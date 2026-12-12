#!/usr/bin/env python3
"""Deterministic tests for advisory compiler graph replay."""
import hashlib
import importlib.util
import json
import subprocess
import sys
import tempfile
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

    def test_calibration_scores_only_known_comparable_units(self):
        r = mod.replay(self.rows, {"$ROOT/app"}, verdicts={"app": "hit", "core": "miss", "new": "miss"})
        c = r["calibration"]
        self.assertEqual(c["candidate_miss"], {"units": 1, "prior_compile_seconds": 4})
        self.assertEqual(c["affected_hit"], {"units": 1, "prior_compile_seconds": 10})
        self.assertEqual((c["observed_captured_units"], c["unobserved_captured_units"],
                          c["new_observed_units"], c["scored_units"], c["agreement_fraction"]), (2, 1, 1, 2, 0))

    def test_calibration_does_not_score_uncertainty_as_success(self):
        r = mod.replay(self.rows, {"$ROOT/Cargo.toml"}, verdicts={"app": "hit", "core": "miss", "independent": "unknown"})
        c = r["calibration"]
        self.assertEqual(c["unproven_hit"]["units"], 1)
        self.assertEqual(c["unproven_miss"]["units"], 1)
        self.assertEqual(c["scored_units"], 0)
        self.assertIsNone(c["agreement_fraction"])

    def test_calibration_correct_predictions(self):
        r = mod.replay(self.rows, {"$ROOT/core"}, verdicts={"app": "miss", "core": "miss", "independent": "hit"})
        c = r["calibration"]
        self.assertEqual(c["agreement_fraction"], 1)
        self.assertEqual(c["affected_miss"]["prior_compile_seconds"], 14)
        self.assertEqual(c["candidate_hit"]["prior_compile_seconds"], 2)
        with self.assertRaises(ValueError):
            mod.replay(self.rows, set(), verdicts={"app": "probably hit"})

    def test_cli_observation_scope_binds_trace_and_scenario(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / "trace.jsonl"
            trace.write_text("".join(json.dumps(r) + "\n" for r in self.rows))
            obs = Path(tmp) / "observed.json"
            data = {"trace_sha256": hashlib.sha256(trace.read_bytes()).hexdigest(),
                    "changes": ["$ROOT/app"], "graph_changed": False, "toolchain_changed": False,
                    "verdicts": {"app": "miss", "core": "hit"}}
            obs.write_text(json.dumps(data))
            command = [sys.executable, str(Path(mod.__file__)), str(trace), "--observations", str(obs),
                       "--changed", "$ROOT/app"]
            result = subprocess.run(command, capture_output=True, text=True, check=True)
            report = json.loads(result.stdout)
            self.assertEqual(report["trace_sha256"], data["trace_sha256"])
            self.assertEqual(report["calibration"]["agreement_fraction"], 1)
            for override in ({"trace_sha256": "wrong"}, {"changes": []}, {"toolchain_changed": True},
                             {"graph_changed": True}, {"verdicts": {"app": "bad"}}):
                obs.write_text(json.dumps({**data, **override}))
                result = subprocess.run(command, capture_output=True, text=True)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")

    def test_dependency_paths_distinguish_parallel_work_from_serial_chain(self):
        rows = [row("join", ["join"], ["out/left", "out/right"], 3),
                row("left", ["left"], ["out/root"], 7),
                row("right", ["right"], ["out/root"], 11),
                row("root", ["root"], seconds=5)]
        r = mod.replay(rows, {"root"})
        self.assertEqual(r["affected"]["prior_compile_seconds"], 26)
        self.assertEqual(r["dependency_path_seconds"], {
            "all_captured": 19, "affected_only": 19, "affected_or_unproven": 19})
        self.assertEqual(r, mod.replay(reversed(rows), {"root"}))
        self.assertEqual(mod.replay(rows, {"left"})["dependency_path_seconds"], {
            "all_captured": 19, "affected_only": 10, "affected_or_unproven": 10})
        self.assertEqual(mod.replay(rows, set())["dependency_path_seconds"], {
            "all_captured": 19, "affected_only": 0, "affected_or_unproven": 0})

    def test_dependency_paths_include_uncertainty_without_double_counting(self):
        self.rows[1]["parts"]["externs"]["unknown"] = "digest"
        r = mod.replay(self.rows, {"$ROOT/app"})
        self.assertEqual(r["dependency_path_seconds"], {
            "all_captured": 14, "affected_only": 10, "affected_or_unproven": 14})
        r = mod.replay(self.rows, {"$ROOT/core"})
        self.assertEqual(r["dependency_path_seconds"], {
            "all_captured": 14, "affected_only": 14, "affected_or_unproven": 14})
        r = mod.replay(self.rows, {"unmapped"})
        self.assertEqual(r["dependency_path_seconds"], {
            "all_captured": 14, "affected_only": 0, "affected_or_unproven": 14})

    def test_large_graph_does_not_need_recursion(self):
        rows = [row(str(i), [str(i)], ["out/" + str(i - 1)] if i else []) for i in range(2500)]
        self.assertEqual(mod.replay(rows, {"0"})["affected"]["units"], 2500)


if __name__ == "__main__":
    unittest.main()
