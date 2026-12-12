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

    def test_worker_jobs_respects_shard_cap_without_exceeding_cpus(self) -> None:
        # Each shard shares its runner with three others; the copied runner caps each at eight.
        for cpus, expected in ((None, 1), (-1, 1), (0, 1), (1, 1), (4, 4),
                               (7, 7), (8, 8), (9, 8), (16, 8), (64, 8)):
            with self.subTest(cpus=cpus):
                self.assertEqual(step.worker_jobs(cpus), expected)

    def test_worker_jobs_takes_the_step_share_ci_steps_gives_it(self) -> None:
        for cpus, share, expected in ((8, "2", 2), (8, 2, 2), (8, "", 8), (8, None, 8), (8, "x", 8), (8, "0", 8),
                                      (4, "16", 4), (64, "24", 8)):
            with self.subTest(cpus=cpus, share=share):
                self.assertEqual(step.worker_jobs(cpus, share), expected)

    def test_ci_steps_shares_the_machine_among_the_steps_it_runs_at_once(self) -> None:
        import ci_steps
        for cpus, concurrent, expected in ((8, 8, 2), (8, 4, 4), (8, 1, 16), (96, 8, 24), (2, 8, 2), (8, 0, 16)):
            with self.subTest(cpus=cpus, concurrent=concurrent):
                self.assertEqual(ci_steps.step_cpu_share(concurrent, cpus), expected)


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


SHARDED_LANE_TEST = """\
import os, pathlib, sys
import unittest_shard
log = pathlib.Path(os.environ["LANE_LOG"])
shard_arg = next((sys.argv[i + 1] for i, a in enumerate(sys.argv[:-1]) if a == "--shard"), "none")
with log.open("a", encoding="utf-8") as stream:
    stream.write(f"shard {shard_arg}\\n")
print(f"ran shard {shard_arg}", end="")
if shard_arg == os.environ.get("FAIL_SHARD"):
    print("\\nFAIL: test_boom (__main__.Suite)")
    raise SystemExit(1)
if __name__ == "__main__":
    unittest_shard.main()
"""

HELPER_ONLY_SHARD_TEST = """\
\"\"\"Mentions unittest_shard.main() in a docstring and inside a helper, not under __main__.\"\"\"
import sys
def _helper():
    unittest_shard.main()
assert "--shard" not in sys.argv, f"unexpected --shard: {sys.argv}"
print("plain test ok")
"""


class ShardedFileFanoutTests(unittest.TestCase):
    """Tests using unittest_shard.main() fan out across parallel --shard K/N workers when --jobs > 1."""

    def _make_lane(self, entries: dict[str, tuple[str, bool]]) -> Path:
        root = Path(tempfile.mkdtemp(prefix="cmux-lane-shard-fanout-"))
        self.addCleanup(shutil.rmtree, root, True)
        (root / "tests").mkdir()
        (root / "tests" / "unittest_shard.py").write_text("def main(): pass\n", encoding="utf-8")
        reg_lines = ["version = 1\n"]
        for name, (source, is_serial) in entries.items():
            (root / "tests" / f"{name}.py").write_text(source, encoding="utf-8")
            reg_lines.append(f'\n[[test]]\npath = "tests/{name}.py"\nlane = "lane-a"\n')
            if is_serial:
                reg_lines.append("serial = true\n")
        (root / "tests" / "test-execution.toml").write_text("".join(reg_lines), encoding="utf-8")
        return root

    def test_sharded_file_fans_out_under_parallel_jobs_and_emits_single_header(self) -> None:
        root = self._make_lane({
            "test_a_plain": (HELPER_ONLY_SHARD_TEST, False),
            "test_b_sharded": (SHARDED_LANE_TEST, False),
        })
        log = root / "lane.log"
        log.touch()
        output = io.StringIO()
        with mock.patch.object(runner, "ROOT", root), \
                mock.patch.object(runner, "recorded_seconds", return_value={}), \
                mock.patch.dict(runner.os.environ, {"LANE_LOG": str(log), "PYTHONPATH": str(root / "tests")}), \
                mock.patch.object(runner.sys, "stdout", output):
            code = runner.main(["--lane", "lane-a", "--jobs", "4"])
        self.assertEqual(code, 0, output.getvalue())
        shards = sorted(line.split()[1] for line in log.read_text().splitlines() if line.startswith("shard "))
        self.assertEqual(shards, ["1/4", "2/4", "3/4", "4/4"])
        rendered = output.getvalue()
        self.assertEqual(rendered.count("==> tests/test_b_sharded.py "), 1, rendered)
        self.assertIn("ran shard 1/4\nran shard 2/4\nran shard 3/4\nran shard 4/4\n", rendered)

    def test_sharded_file_failure_propagates_and_parses_in_base_narrowing(self) -> None:
        root = self._make_lane({"test_sharded_fail": (SHARDED_LANE_TEST, False)})
        log = root / "lane.log"
        log.touch()
        output = io.StringIO()
        with mock.patch.object(runner, "ROOT", root), \
                mock.patch.object(runner, "recorded_seconds", return_value={}), \
                mock.patch.dict(runner.os.environ, {"LANE_LOG": str(log), "FAIL_SHARD": "3/3",
                                                    "PYTHONPATH": str(root / "tests")}), \
                mock.patch.object(runner.sys, "stdout", output):
            code = runner.main(["--lane", "lane-a", "--jobs", "3"])
        self.assertEqual(code, 1, output.getvalue())
        rendered = output.getvalue()
        self.assertEqual(rendered.count("==> tests/test_sharded_fail.py FAILED (exit 1)"), 1, rendered)
        head_out = root / "head.out"
        head_out.write_text(rendered, encoding="utf-8")
        self.assertEqual(step.head_failed_paths(head_out), {"tests/test_sharded_fail.py"})

    def test_jobs_one_does_not_fan_out(self) -> None:
        root = self._make_lane({
            "test_serial_sharded": (SHARDED_LANE_TEST, True),
            "test_conc_sharded": (SHARDED_LANE_TEST, False),
        })
        log = root / "lane.log"
        log.touch()
        output = io.StringIO()
        with mock.patch.object(runner, "ROOT", root), \
                mock.patch.object(runner, "recorded_seconds", return_value={}), \
                mock.patch.dict(runner.os.environ, {"LANE_LOG": str(log), "PYTHONPATH": str(root / "tests")}), \
                mock.patch.object(runner.sys, "stdout", output):
            code = runner.main(["--lane", "lane-a", "--jobs", "1"])
        self.assertEqual(code, 0, output.getvalue())
        shards = [line.split()[1] for line in log.read_text().splitlines() if line.startswith("shard ")]
        self.assertEqual(shards, ["none", "none"])

    def test_serial_entry_does_not_fan_out_even_under_parallel_jobs(self) -> None:
        root = self._make_lane({
            "test_serial_sharded": (SHARDED_LANE_TEST, True),
            "test_conc_sharded": (SHARDED_LANE_TEST, False),
        })
        log = root / "lane.log"
        log.touch()
        output = io.StringIO()
        with mock.patch.object(runner, "ROOT", root), \
                mock.patch.object(runner, "recorded_seconds", return_value={}), \
                mock.patch.dict(runner.os.environ, {"LANE_LOG": str(log), "PYTHONPATH": str(root / "tests")}), \
                mock.patch.object(runner.sys, "stdout", output):
            code = runner.main(["--lane", "lane-a", "--jobs", "4"])
        self.assertEqual(code, 0, output.getvalue())
        lines = [line.split()[1] for line in log.read_text().splitlines() if line.startswith("shard ")]
        self.assertEqual(lines[0], "none", lines)
        self.assertEqual(sorted(lines[1:]), ["1/4", "2/4", "3/4", "4/4"])

    def test_real_unittest_shard_single_case_file_passes_under_four_shards(self) -> None:
        root = Path(tempfile.mkdtemp(prefix="cmux-lane-real-shard-"))
        self.addCleanup(shutil.rmtree, root, True)
        (root / "tests").mkdir()
        shutil.copy2(ROOT / "tests" / "unittest_shard.py", root / "tests" / "unittest_shard.py")
        (root / "tests" / "test_single.py").write_text(
            "import importlib.util, unittest\n"
            "from pathlib import Path\n"
            "class Only(unittest.TestCase):\n"
            "    def test_one(self):\n"
            "        self.assertTrue(True)\n"
            "if __name__ == '__main__':\n"
            "    _s = importlib.util.spec_from_file_location('unittest_shard', Path(__file__).resolve().parent / 'unittest_shard.py')\n"
            "    unittest_shard = importlib.util.module_from_spec(_s)\n"
            "    _s.loader.exec_module(unittest_shard)\n"
            "    unittest_shard.main()\n",
            encoding="utf-8",
        )
        (root / "tests" / "test-execution.toml").write_text(
            'version = 1\n\n[[test]]\npath = "tests/test_single.py"\nlane = "lane-a"\n',
            encoding="utf-8",
        )
        output = io.StringIO()
        with mock.patch.object(runner, "ROOT", root), \
                mock.patch.object(runner, "recorded_seconds", return_value={}), \
                mock.patch.object(runner.sys, "stdout", output):
            code = runner.main(["--lane", "lane-a", "--jobs", "4"])
        self.assertEqual(code, 0, output.getvalue())
        self.assertIn("==> tests/test_single.py ok", output.getvalue())

    def test_supports_unittest_shard_detects_main_guard_and_rejects_helpers_or_docstrings(self) -> None:
        root = Path(tempfile.mkdtemp(prefix="cmux-shard-detect-"))
        self.addCleanup(shutil.rmtree, root, True)
        real_shape = root / "test_real_shape.py"
        real_shape.write_text(
            "import importlib.util\n"
            "from pathlib import Path\n"
            "if __name__ == '__main__':\n"
            "    _spec = importlib.util.spec_from_file_location('unittest_shard', Path('unittest_shard.py'))\n"
            "    unittest_shard = importlib.util.module_from_spec(_spec)\n"
            "    _spec.loader.exec_module(unittest_shard)\n"
            "    unittest_shard.main()\n",
            encoding="utf-8",
        )
        orelse_only = root / "test_orelse_only.py"
        orelse_only.write_text(
            "if __name__ == '__main__':\n"
            "    pass\n"
            "else:\n"
            "    unittest_shard.main()\n",
            encoding="utf-8",
        )
        helper_only = root / "test_helper_only.py"
        helper_only.write_text(HELPER_ONLY_SHARD_TEST, encoding="utf-8")
        plain = root / "test_plain.py"
        plain.write_text("import unittest\nif __name__ == '__main__':\n    unittest.main()\n", encoding="utf-8")
        self.assertTrue(runner.supports_unittest_shard(real_shape))
        self.assertFalse(runner.supports_unittest_shard(orelse_only))
        self.assertFalse(runner.supports_unittest_shard(helper_only))
        self.assertFalse(runner.supports_unittest_shard(plain))
        self.assertFalse(runner.supports_unittest_shard(root / "missing.py"))

    def test_combine_shard_results_prefers_timeout_and_preserves_newlines(self) -> None:
        combined = runner.combine_shard_results("tests/test_x.py", [
            runner.Result("tests/test_x.py", 0, 1.5, "shard 1 ok"),
            runner.Result("tests/test_x.py", 1, 2.0, "FAIL: a"),
            runner.Result("tests/test_x.py", runner.TIMEOUT_EXIT, 900.0, "timed out\n"),
            runner.Result("tests/test_x.py", 0, 0.5, ""),
        ])
        self.assertEqual(combined.returncode, runner.TIMEOUT_EXIT)
        self.assertEqual(combined.seconds, 900.0)
        self.assertEqual(combined.output, "shard 1 ok\nFAIL: a\ntimed out\n")

    def test_sharded_files_submit_before_unsharded_files(self) -> None:
        paths = ["tests/test_a.py", "tests/test_b.py", "tests/test_c.py"]
        seconds = {"tests/test_a.py": 200.0, "tests/test_b.py": 5.0, "tests/test_c.py": 50.0}
        self.assertEqual(
            runner.concurrent_submit_order(paths, seconds, sharded={"tests/test_b.py"}),
            [1, 0, 2],
        )


if __name__ == "__main__":
    unittest.main()
