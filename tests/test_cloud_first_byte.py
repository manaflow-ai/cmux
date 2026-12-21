from __future__ import annotations

import json
import shlex
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import functools
import multiprocessing
import os
import threading


ROOT = Path(__file__).resolve().parents[1]
HARNESS = ROOT / "scripts" / "measure" / "cloud-first-byte.sh"


def py_command(source: str) -> str:
    return shlex.join([sys.executable, "-c", source])




_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        with open("/sys/fs/cgroup/cpu.max") as fh:
            quota, period = fh.read().split()[:2]
        if quota != "max":
            cpus = min(cpus, max(1, int(quota) // max(1, int(period))))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        @functools.wraps(fn)
        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        return wrapper

    return decorator


def _replay_fork_result(self, result):
    key = (type(self).__name__, self._testMethodName)
    if getattr(self, "_running_in_pool", False) or key not in _FORK_RESULTS:
        return None
    orig_result = result
    if result is None:
        result = self.defaultTestResult()
        start_run = getattr(result, "startTestRun", None)
        if start_run is not None:
            start_run()
    result.startTest(self)
    try:
        outcome = _FORK_RESULTS[key]
        if outcome is None:
            result.addSuccess(self)
        elif outcome[0] == "skip":
            result.addSkip(self, outcome[1])
        else:
            try:
                self.fail(outcome[1])
            except self.failureException:
                result.addFailure(self, sys.exc_info())
    finally:
        result.stopTest(self)
        if orig_result is None:
            stop_run = getattr(result, "stopTestRun", None)
            if stop_run is not None:
                stop_run()
    return result


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if res.unexpectedSuccesses:
        problems.extend(f"unexpected success: {test}" for test in res.unexpectedSuccesses)
    if problems:
        return item, ("fail", "\n".join(problems))
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    work = [item for item in _FORK_METHODS if not getattr(_FORK_CLASSES.get(item[0]), "__unittest_skip__", False)]
    workers = min(len(work), _usable_cpus(), 6)
    if workers <= 1:
        return
    _FORK_STARTED = True
    work = sorted(work, key=lambda item: (0 if item[1] in {'test_offline_duress_streams_under_parallel_git_work'} else 1))
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, work, chunksize=1)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class CloudFirstByteHarnessTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is CloudFirstByteHarnessTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    def run_harness(self, chat: str, git: str, *extra: str) -> tuple[int, dict]:
        proc = subprocess.run(
            ["bash", str(HARNESS), "--samples", "3", "--timeout", "2",
             "--chat-command", chat, "--git-command", git, "--completion-marker", "ok", *extra],
            cwd=ROOT, capture_output=True, text=True, check=False,
        )
        line = next(line for line in proc.stdout.splitlines() if line.startswith("CLOUD-FIRST-BYTE "))
        return proc.returncode, json.loads(line.split(" ", 1)[1])

    @_fork_case("CloudFirstByteHarnessTest")
    def test_records_first_byte_and_concurrent_git(self) -> None:
        chat = py_command("import sys,time; time.sleep(.02); sys.stdout.write('ok'); sys.stdout.flush()")
        git = py_command("import time; time.sleep(.3)")
        code, result = self.run_harness(chat, git, "--completion-marker", "ok")
        self.assertEqual(code, 0)
        self.assertEqual(result["samples"], 3)
        self.assertEqual(result["completed"], 3)
        self.assertEqual(result["errors"], 0)
        self.assertEqual(result["timeouts"], 0)
        self.assertTrue(result["flow_completed"])
        self.assertIsInstance(result["median_ms"], (int, float))
        self.assertIsInstance(result["p95_ms"], (int, float))
        self.assertTrue(all(row["git_concurrent"] for row in result["rows"]))

    @_fork_case("CloudFirstByteHarnessTest")
    def test_does_not_fabricate_a_timing_on_timeout(self) -> None:
        chat = py_command("import time; time.sleep(1); print('late')")
        git = py_command("pass")
        code, result = self.run_harness(chat, git, "--timeout", "0.05")
        self.assertNotEqual(code, 0)
        self.assertEqual(result["completed"], 0)
        self.assertEqual(result["median_ms"], None)
        self.assertEqual(result["p95_ms"], None)
        self.assertEqual(result["timeouts"], 3)
        self.assertFalse(result["flow_completed"])

    @_fork_case("CloudFirstByteHarnessTest")
    def test_git_failure_keeps_chat_timing_but_fails_flow(self) -> None:
        chat = py_command("print('ok')")
        git = py_command("import sys; sys.exit(7)")
        code, result = self.run_harness(chat, git, "--completion-marker", "ok")
        self.assertNotEqual(code, 0)
        self.assertEqual(result["completed"], 0)
        self.assertIsNone(result["median_ms"])
        self.assertTrue(all(row["first_byte_ms"] is not None for row in result["rows"]))
        self.assertEqual(result["errors"], 3)
        self.assertFalse(result["flow_completed"])

    @_fork_case("CloudFirstByteHarnessTest")
    def test_git_finished_before_response_is_not_overlap(self) -> None:
        code, result = self.run_harness(py_command("import time; time.sleep(.1); print('ok')"), py_command("pass"))
        self.assertNotEqual(code, 0)
        self.assertFalse(result["flow_completed"])
        self.assertFalse(any(row["git_concurrent"] for row in result["rows"]))
        self.assertIsNone(result["p95_ms"])

    @_fork_case("CloudFirstByteHarnessTest")
    def test_stderr_is_not_a_response_byte(self) -> None:
        code, result = self.run_harness(py_command("import sys; print('ok', file=sys.stderr)"),
                                        py_command("import time; time.sleep(.1)"))
        self.assertNotEqual(code, 0)
        self.assertTrue(all(row["first_byte_ms"] is None for row in result["rows"]))

    @_fork_case("CloudFirstByteHarnessTest")
    def test_launch_failure_still_emits_every_sample(self) -> None:
        code, result = self.run_harness("/nonexistent-cloud-first-byte-command", py_command("pass"))
        self.assertNotEqual(code, 0)
        self.assertEqual(len(result["rows"]), 3)
        self.assertEqual(result["errors"], 3)

    @_fork_case("CloudFirstByteHarnessTest")
    def test_closed_stdout_with_live_process_is_a_timeout_receipt(self) -> None:
        code, result = self.run_harness(py_command("import os,time; os.close(1); time.sleep(5)"),
                                        py_command("pass"), "--timeout", ".2")
        self.assertNotEqual(code, 0)
        self.assertEqual(result["timeouts"], 3)

    @_fork_case("CloudFirstByteHarnessTest")
    def test_timeout_after_first_byte_keeps_diagnostic_but_not_success(self) -> None:
        code, result = self.run_harness(py_command("import time; print('partial', flush=True); time.sleep(5)"),
                                        py_command("import time; time.sleep(5)"), "--timeout", ".2")
        self.assertNotEqual(code, 0)
        self.assertEqual(result["timeouts"], 3)
        self.assertEqual(result["completed"], 0)
        self.assertTrue(all(row["first_byte_ms"] is not None for row in result["rows"]))
        self.assertIsNone(result["median_ms"])

    @_fork_case("CloudFirstByteHarnessTest")
    def test_marker_split_across_reads_is_recognized(self) -> None:
        code, result = self.run_harness(py_command("import time; print('o', end='', flush=True); time.sleep(.02); print('k')"),
                                        py_command("import time; time.sleep(.3)"))
        self.assertEqual(code, 0)
        self.assertEqual(result["completed"], 3)

    @_fork_case("CloudFirstByteHarnessTest")
    def test_offline_duress_streams_under_parallel_git_work(self) -> None:
        code, result = self.run_harness(
            py_command("import sys; sys.stdout.write('x' * 2000000 + 'ok'); sys.stdout.flush()"),
            py_command("import time; time.sleep(.5)"), "--samples", "64", "--parallel", "8", "--timeout", "5")
        self.assertEqual(code, 0)
        self.assertEqual(result["completed"], 64)
        self.assertEqual(result["errors"], 0)
        self.assertTrue(all(row["chat_bytes"] == 2000002 for row in result["rows"]))
        print("OFFLINE-DURESS " + json.dumps({key: result[key] for key in
              ("samples", "parallel", "completed", "errors", "timeouts", "median_ms", "p95_ms")}))


class CloudFirstByteBenchTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is CloudFirstByteBenchTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("CloudFirstByteBenchTest")
    def test_timestamped_log_and_failed_rows_do_not_become_valid_metrics(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts" / "bench"))
        from benches.cloud_first_byte import BENCH, report
        from benchlib.bench import BenchError, Context
        result = {"schema": "cloud-first-byte/v2", "measurement": "command_stdout_first_byte",
                  "samples": 2, "completed": 1, "flow_completed": False, "errors": 1, "timeouts": 0,
                  "rows": [{"first_byte_ms": 10, "flow_completed": True},
                           {"first_byte_ms": 9000, "flow_completed": False}]}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "receipt.log"
            path.write_text("2026-11-27T00:00:00Z CLOUD-FIRST-BYTE " + json.dumps(result))
            self.assertEqual(report(path), result)
            ctx = Context(bench=BENCH, build={"channel": "sha", "sha": "a" * 40}, host_role="fleet")
            with self.assertRaises(BenchError):
                BENCH.ingest(ctx, path)
            self.assertEqual(ctx.rows[0]["value"], 10)

    @_fork_case("CloudFirstByteBenchTest")
    def test_fleet_requires_ref_instead_of_selecting_base_tip(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts" / "bench"))
        from benches.cloud_first_byte import BENCH
        from benchlib.bench import BenchError
        ctx = mock.Mock()
        ctx.arg.return_value = None
        with self.assertRaisesRegex(BenchError, "ref"):
            BENCH.run(ctx)
        ctx.fleet_step.assert_not_called()


_FORK_CLASSES.update({"CloudFirstByteHarnessTest": CloudFirstByteHarnessTest, "CloudFirstByteBenchTest": CloudFirstByteBenchTest})


if __name__ == "__main__":
    unittest.main()
