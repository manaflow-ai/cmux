#!/usr/bin/env python3
"""Unit tests for python_tests_reading_changes.py base-comparison narrowing and run_python_test_lane.py LPT order."""

from __future__ import annotations

import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
for _p in (ROOT / "tests", ROOT / "scripts" / "ci"):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))
import python_tests_reading_changes as step  # noqa: E402
import run_python_test_lane as runner  # noqa: E402


SIMPLE_LANE_TEST = """\
import os, pathlib
log = pathlib.Path(os.environ["LANE_LOG"])
name = pathlib.Path(__file__).stem
with log.open("a", encoding="utf-8") as stream:
    stream.write(f"start {name}\\nend {name}\\n")
print(f"output from {name}")
"""


class BaseComparisonNarrowingTests(unittest.TestCase):
    """During new_red_only.sh's base comparison pass, only re-run tests that failed on the head (or emitted a
    structured/test-id failure line), so workflow-touching PRs do not pay for 200+ passing tests twice."""

    def setUp(self) -> None:
        self.selected = [
            {"path": "tests/test_ok.py", "why": "reads changed workflow"},
            {"path": "tests/test_red_a.py", "why": "reads changed workflow"},
            {"path": "tests/test_red_b.py", "why": "reads changed workflow"},
        ]

    def write_head_out(self, text: str) -> Path:
        root = Path(tempfile.mkdtemp(prefix="py-reads-head-out-"))
        self.addCleanup(shutil.rmtree, root, True)
        p = root / "head.out"
        p.write_bytes(text.encode("utf-8"))
        return p

    def test_base_pass_narrows_to_failing_head_tests_only(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_ok.py ok in 1.2s\n"
            "Ran 5 tests in 1.0s\nOK\n"
            "==> tests/test_red_a.py FAILED (exit 1) in 2.3s\n"
            "FAIL: test_one (__main__.Suite.test_one)\n"
            "==> 2 tests in 3.5s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_red_a.py (exit 1)\n"
        )
        got = step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual([t["path"] for t in got], ["tests/test_red_a.py"])

    def test_signal_killed_negative_exit_code_is_retained(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_ok.py ok in 1.0s\nOK\n"
            "==> tests/test_red_a.py FAILED (exit -11) in 0.8s\n"
            "==> tests/test_red_b.py FAILED (exit 1) in 1.2s\n"
            "FAIL: test_b (__main__.Suite)\n"
            "==> 3 tests in 3.0s (jobs=8, serial=0); 2 failed\n"
            "FAILED: tests/test_red_a.py (exit -11)\n"
            "FAILED: tests/test_red_b.py (exit 1)\n"
        )
        got = step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual([t["path"] for t in got], ["tests/test_red_a.py", "tests/test_red_b.py"])

    def test_passing_test_that_emits_structured_failure_line_is_kept(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_ok.py ok in 1.2s\n"
            "FAILED \tfoo::bar\n"
            "==> tests/test_red_a.py FAILED (exit 1) in 2.3s\n"
            "FAIL: test_real (__main__.Suite)\n"
            "==> 2 tests in 3.5s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_red_a.py (exit 1)\n"
        )
        got = step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual([t["path"] for t in got], ["tests/test_ok.py", "tests/test_red_a.py"])

    def test_red_prefix_precedence_only_requires_red_emitters_and_failures(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_ok.py ok in 1.0s\n"
            "FAIL: test_fake (__main__.Fixture)\n"
            "==> tests/test_red_a.py FAILED (exit 1) in 1.0s\n"
            "red: src/a.swift: forbidden\n"
            "==> 2 tests in 2.0s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_red_a.py (exit 1)\n"
        )
        got = step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual([t["path"] for t in got], ["tests/test_red_a.py"])

    def test_brand_new_failing_head_test_returns_empty_base_list(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_brand_new.py FAILED (exit 1) in 0.4s\n"
            "FAIL: test_new (__main__.Suite)\n"
            "==> 1 tests in 0.4s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_brand_new.py (exit 1)\n"
        )
        got = step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual(got, [])

    def test_carriage_return_before_fail_falls_back_to_full_selection(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_red_a.py FAILED (exit 1) in 0.2s\n"
            "progress...\rFAIL: test_hidden (__main__.Suite)\n"
            "==> 1 tests in 0.2s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_red_a.py (exit 1)\n"
        )
        got = step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual(got, self.selected)

    def test_truncated_duplicate_header_and_unattributed_lines_fail_closed(self) -> None:
        cases = {
            "missing_summary": (
                "==> tests/test_red_a.py FAILED (exit 1) in 0.2s\n"
                "FAIL: test_one (__main__.Suite)\n"
            ),
            "duplicate_header": (
                "==> tests/test_ok.py ok in 0.2s\n"
                "==> tests/test_ok.py ok in 0.1s\n"
                "==> tests/test_red_a.py FAILED (exit 1) in 0.2s\n"
                "FAIL: test_one (__main__.Suite)\n"
                "==> 2 tests in 0.4s (jobs=8, serial=0); 1 failed\n"
                "FAILED: tests/test_red_a.py (exit 1)\n"
            ),
            "unattributed_structured_line": (
                "FAIL: stray (__main__.BeforeHeaders)\n"
                "==> tests/test_red_a.py FAILED (exit 1) in 0.2s\n"
                "FAIL: test_one (__main__.Suite)\n"
                "==> 1 tests in 0.2s (jobs=8, serial=0); 1 failed\n"
                "FAILED: tests/test_red_a.py (exit 1)\n"
            ),
            "unstructured_crash": (
                "==> tests/test_red_a.py FAILED (exit 1) in 0.2s\n"
                "SyntaxError: invalid syntax\n"
                "==> 1 tests in 0.2s (jobs=8, serial=0); 1 failed\n"
                "FAILED: tests/test_red_a.py (exit 1)\n"
            ),
        }
        for name, text in cases.items():
            with self.subTest(case=name):
                head_out = self.write_head_out(text)
                self.assertEqual(step.narrow_base_tests(self.selected, str(head_out)), self.selected)

    def test_missing_head_out_returns_full_selection(self) -> None:
        self.assertEqual(step.narrow_base_tests(self.selected, None), self.selected)
        self.assertEqual(step.narrow_base_tests(self.selected, "/nonexistent/head.out"), self.selected)

    def test_main_strips_head_out_env_from_child_runner(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_red_a.py FAILED (exit 1) in 1.0s\n"
            "FAIL: test_one (__main__.Suite)\n"
            "==> 1 tests in 1.0s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_red_a.py (exit 1)\n"
        )
        seen_env: dict[str, str] = {}

        def fake_run(cmd, cwd=None, env=None):
            seen_env.update(env or {})
            return subprocess.CompletedProcess(cmd, 0)

        with mock.patch.object(step, "changed", return_value=["changed.txt"]), \
                mock.patch.object(step, "select", return_value=self.selected), \
                mock.patch.dict(os.environ, {step.HEAD_OUT_ENV: str(head_out)}, clear=False), \
                mock.patch.object(step.subprocess, "run", side_effect=fake_run) as run_mock:
            rc = step.main([])
        self.assertEqual(rc, 0)
        self.assertIsNotNone(run_mock.call_args.kwargs.get("env"))
        self.assertNotIn(step.HEAD_OUT_ENV, seen_env)
        called_cmd = run_mock.call_args.args[0]
        self.assertIn("tests/test_red_a.py", called_cmd)
        self.assertNotIn("tests/test_ok.py", called_cmd)

    def test_worker_jobs_scales_up_to_sixteen_without_exceeding_cpus(self) -> None:
        self.assertEqual(step.worker_jobs(None), 1)
        self.assertEqual(step.worker_jobs(4), 4)
        self.assertEqual(step.worker_jobs(16), 16)
        self.assertEqual(step.worker_jobs(64), 16)


class LongestFirstSubmitOrderTests(unittest.TestCase):
    def test_longest_recorded_tests_start_first_while_output_keeps_registry_order(self) -> None:
        root = Path(tempfile.mkdtemp(prefix="cmux-lane-lpt-"))
        self.addCleanup(shutil.rmtree, root, True)
        (root / "tests").mkdir()
        names = ["test_par_a", "test_par_b", "test_par_c"]
        registry = "version = 1\n" + "".join(
            f'\n[[test]]\npath = "tests/{name}.py"\nlane = "lane-a"\n' for name in names
        )
        for name in names:
            (root / "tests" / f"{name}.py").write_text(SIMPLE_LANE_TEST, encoding="utf-8")
        (root / "tests" / "test-execution.toml").write_text(registry, encoding="utf-8")
        log = root / "lane.log"
        log.touch()
        output = io.StringIO()
        recorded = {
            "tests/test_par_a.py": 1.0,
            "tests/test_par_b.py": 15.0,
            "tests/test_par_c.py": 120.0,
        }
        with mock.patch.object(runner, "ROOT", root), \
                mock.patch.object(runner, "recorded_seconds", return_value=recorded), \
                mock.patch.dict(runner.os.environ, {"LANE_LOG": str(log)}), \
                mock.patch.object(runner.sys, "stdout", output):
            code = runner.main(["--lane", "lane-a", "--jobs", "1"])
        self.assertEqual(code, 0, output.getvalue())
        starts = [line.split()[1] for line in log.read_text().splitlines() if line.startswith("start ")]
        self.assertEqual(starts, ["test_par_c", "test_par_b", "test_par_a"])
        rendered = output.getvalue()
        self.assertLess(rendered.index("==> tests/test_par_a.py"), rendered.index("==> tests/test_par_b.py"))
        self.assertLess(rendered.index("==> tests/test_par_b.py"), rendered.index("==> tests/test_par_c.py"))


if __name__ == "__main__":
    unittest.main()
