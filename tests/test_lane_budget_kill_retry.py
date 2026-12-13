# test-category: guard why=A test the lane budget grace killed beside its neighbours runs once more alone before it counts red
"""Budget-grace kills (exit 124) are retried once alone, after the pool drains.

cmux#81157 on a contended pool host (jobs=8): 64 tests in 360 s, 22 failed, two of them exit 124 from the budget
grace; the base comparison read their exit code as new reds. After: such a test runs once alone and a pass is a pass.
"""
from __future__ import annotations

import io
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import run_python_test_lane as runner  # noqa: E402
from python_tests_reading_changes import head_failed_paths  # noqa: E402


class LaneBudgetKillRetryTests(unittest.TestCase):
    """A test the --budget grace killed beside its neighbours runs once more alone before it counts as red."""

    def run_main(self, killed: runner.Result, alone_code: int, room=None,
                 recorded: dict[str, float] | None = None) -> tuple[int, list[str], str]:
        root = Path(tempfile.mkdtemp(prefix="cmux-lane-retry-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        (root / "tests").mkdir()
        (root / "tests" / "test_slow.py").write_text("", encoding="utf-8")
        (root / "tests" / "test-execution.toml").write_text(
            'version = 1\n\n[[test]]\npath = "tests/test_slow.py"\nlane = "lane-a"\n', encoding="utf-8")
        alone: list[str] = []

        def run_alone(path, env, log_path, timeout, extra_args=()):
            alone.append(f"{path} {timeout:.0f}")
            return runner.Result(path, alone_code, 1.0, "FAIL: test_alone (suite.Case)\n" if alone_code else "OK\n")

        output = io.StringIO()
        with mock.patch.object(runner, "ROOT", root), \
                mock.patch.object(runner, "bounded_run", return_value=killed), \
                mock.patch.object(runner, "run_one", side_effect=run_alone), \
                mock.patch.object(runner, "step_room", return_value=room), \
                mock.patch.object(runner, "recorded_seconds", return_value=recorded or {}), \
                mock.patch.object(runner.sys, "stdout", output):
            code = runner.main(["--lane", "lane-a", "--jobs", "2", "--budget", "100"])
        return code, alone, output.getvalue()

    def test_bounded_run_marks_a_grace_kill(self) -> None:
        with mock.patch.object(runner, "run_one", side_effect=lambda *a, **k: runner.Result("t.py", 124, 1.0, "")):
            cut = runner.bounded_run("t.py", {}, Path("x.log"), 900.0, runner.time.monotonic() + 5)
            plain = runner.bounded_run("t.py", {}, Path("x.log"), 30.0, runner.time.monotonic() + 500)
        self.assertTrue(cut.budget_cut)
        self.assertFalse(plain.budget_cut)

    def test_a_grace_kill_that_passes_alone_is_not_red(self) -> None:
        code, alone, output = self.run_main(
            runner.Result("tests/test_slow.py", 124, 99.0, "FAIL: test_cut (suite.Case)\n", budget_cut=True), 0)
        self.assertEqual(code, 0, output)
        self.assertEqual(alone, ["tests/test_slow.py 120"])
        self.assertEqual(output.count("==> tests/test_slow.py "), 1)
        self.assertIn("==> tests/test_slow.py ok", output)
        self.assertNotIn("FAIL: test_cut", output)

    def test_a_grace_kill_that_fails_alone_stays_red(self) -> None:
        code, alone, output = self.run_main(runner.Result("tests/test_slow.py", 124, 99.0, "", budget_cut=True), 1)
        self.assertEqual(code, 1, output)
        self.assertEqual(alone, ["tests/test_slow.py 120"])
        self.assertEqual(output.count("==> tests/test_slow.py "), 1)
        self.assertIn("FAILED: tests/test_slow.py (exit 1)", output)
        with tempfile.TemporaryDirectory() as temp:
            log = Path(temp) / "head.log"
            log.write_text(output, encoding="utf-8")
            self.assertEqual(head_failed_paths(log), {"tests/test_slow.py"})

    def test_a_grace_kill_without_retry_room_keeps_its_result(self) -> None:
        code, alone, output = self.run_main(
            runner.Result("tests/test_slow.py", 124, 99.0, "", budget_cut=True), 0, room=10)
        self.assertEqual(code, 1, output)
        self.assertEqual(alone, [])
        self.assertEqual(output.count("==> tests/test_slow.py "), 1)
        self.assertIn("FAILED: tests/test_slow.py (exit 124)", output)

    def test_a_recorded_slow_test_gets_its_record_alone(self) -> None:
        # test_app_ffi_release_workflow.py: 319.7 s recorded, killed at 120 s alone, a new red on four PRs (2026-12-12).
        killed = runner.Result("tests/test_slow.py", 124, 99.0, "", budget_cut=True)
        code, alone, output = self.run_main(killed, 0, recorded={"tests/test_slow.py": 320.0})
        self.assertEqual(code, 0, output)
        self.assertEqual(alone, ["tests/test_slow.py 480"])
        _, alone, _ = self.run_main(killed, 0, room=200, recorded={"tests/test_slow.py": 320.0})
        self.assertEqual(alone, ["tests/test_slow.py 200"])

    def test_its_own_timeout_is_not_retried(self) -> None:
        code, alone, output = self.run_main(runner.Result("tests/test_slow.py", 124, 99.0, ""), 0)
        self.assertEqual(code, 1, output)
        self.assertEqual(alone, [])


if __name__ == "__main__":
    unittest.main()
