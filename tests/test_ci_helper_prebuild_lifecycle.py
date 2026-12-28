#!/usr/bin/env python3
"""The optional prebuild cannot delay or change the authoritative build result."""
import importlib.util
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch
import multiprocessing
import os
import threading

ROOT = Path(__file__).resolve().parents[1]
_process_gone_spec = importlib.util.spec_from_file_location("process_gone", Path(__file__).resolve().parent / "process_gone.py")
process_gone = importlib.util.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)
SCRIPT = ROOT / "scripts/ci/run-with-helper-prebuild.py"


class LifecycleTests(unittest.TestCase):
    def setUp(self):
        # A runner that fails to stop a hung helper would leave it blocked on signal.pause() forever.
        process_gone.tagged(self)

    def run_case(self, helper, build, timeout=5):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "helper.log"
            code = (
                "import importlib.util; "
                f"s=importlib.util.spec_from_file_location('runner',{str(SCRIPT)!r}); "
                "m=importlib.util.module_from_spec(s); s.loader.exec_module(m); "
                f"raise SystemExit(m.run({[sys.executable, '-c', helper]!r}, "
                f"{[sys.executable, '-c', build]!r}, {str(log)!r}, {timeout}))"
            )
            result = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=8)
            return result

    def test_failed_build_does_not_wait_for_hung_helper(self):
        result = self.run_case("import signal; signal.pause()", "raise SystemExit(17)")
        self.assertEqual(result.returncode, 17, result.stderr)

    def simulated(self, helper_status, ticks):
        spec = importlib.util.spec_from_file_location("runner", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        helper = Mock(returncode=helper_status)
        helper.poll.return_value = helper_status
        build = Mock(returncode=0)
        build.poll.side_effect = [None, 0]
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(module.subprocess, "Popen", side_effect=[helper, build]), \
                 patch.object(module.time, "monotonic", side_effect=ticks), \
                 patch.object(module.time, "sleep"), \
                 patch.object(module, "stop_group") as stop:
                result = module.run(["helper"], ["build"], str(Path(tmp)/"log"), 10)
                return result, stop.call_args_list

    def test_failed_helper_does_not_fail_successful_build(self):
        result, stopped = self.simulated(23, [0])
        self.assertEqual(result, 0)
        self.assertEqual(len(stopped), 3)

    def test_completed_helper_is_not_reported_as_timed_out(self):
        # Only the initial clock read is available; a completed helper must not
        # consume the deadline check or wait for optional work.
        result, _ = self.simulated(0, [0])
        self.assertEqual(result, 0)

    def test_helper_deadline_does_not_stop_build(self):
        result, stopped = self.simulated(None, [0, 11])
        self.assertEqual(result, 0)
        self.assertEqual(len(stopped), 3)

    def load(self):
        spec = importlib.util.spec_from_file_location("runner", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def test_group_of_zombies_refusing_signal_is_already_stopped(self):
        # macOS answers killpg with EPERM when only zombies are left in the
        # group (nightly-next run 40607005697). That is "already gone", not a
        # build failure.
        module = self.load()
        process = Mock(pid=4242)
        process.poll.return_value = 0
        with patch.object(module.os, "killpg", side_effect=PermissionError(1, "Operation not permitted")):
            module.stop_group(process)
        process.wait.assert_called_once()
        process.kill.assert_not_called()

    def test_refused_group_signal_still_stops_live_leader(self):
        module = self.load()
        process = Mock(pid=4242)
        process.poll.return_value = None
        with patch.object(module.os, "killpg", side_effect=PermissionError(1, "Operation not permitted")):
            module.stop_group(process)
        process.kill.assert_called_once()
        process.wait.assert_called_once()

    def test_refused_helper_group_signal_keeps_the_build_result(self):
        module = self.load()
        helper = Mock(pid=4242, returncode=0)
        helper.poll.return_value = 0
        build = Mock(pid=4343, returncode=0)
        build.poll.side_effect = [None, 0, 0]
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(module.subprocess, "Popen", side_effect=[helper, build]), \
                 patch.object(module.os, "killpg", side_effect=PermissionError(1, "Operation not permitted")), \
                 patch.object(module.time, "monotonic", return_value=0), \
                 patch.object(module.time, "sleep"):
                self.assertEqual(module.run(["helper"], ["build"], str(Path(tmp) / "log"), 10), 0)
        build.wait.assert_called()

    def test_unreaped_exited_leader_is_stopped(self):
        # A real exited, unreaped leader: EPERM on macOS, success on Linux.
        module = self.load()
        process = subprocess.Popen([sys.executable, "-c", "pass"], start_new_session=True, stdin=subprocess.DEVNULL)
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            try:
                state = subprocess.run(["ps", "-o", "stat=", "-p", str(process.pid)],
                                       capture_output=True, text=True).stdout.strip()
            except OSError:
                break
            if not state or state.startswith("Z"):
                break
            time.sleep(.02)
        module.stop_group(process)
        self.assertEqual(process.returncode, 0)

    def test_cancellation_kills_helper_descendants(self):
        with tempfile.TemporaryDirectory() as tmp:
            marker = Path(tmp) / "escaped"
            child = f"import signal,pathlib; signal.signal(signal.SIGTERM, lambda *_: (pathlib.Path({str(marker)!r}).touch(), exit(0))); print('child ready',flush=True); signal.pause()"
            helper = f"import subprocess,sys,signal; subprocess.Popen([sys.executable,'-c',{child!r}]); signal.pause()"
            log = Path(tmp) / "helper.log"
            code = (
                "import importlib.util; "
                f"s=importlib.util.spec_from_file_location('runner',{str(SCRIPT)!r}); "
                "m=importlib.util.module_from_spec(s); s.loader.exec_module(m); "
                f"raise SystemExit(m.run({[sys.executable,'-c',helper]!r}, "
                f"{[sys.executable,'-c','import signal; signal.pause()']!r}, {str(log)!r}, 10))"
            )
            proc = subprocess.Popen([sys.executable, "-c", code], stdout=subprocess.DEVNULL, stdin=subprocess.DEVNULL)
            try:
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    if log.exists() and "child ready" in log.read_text():
                        break
                    time.sleep(.02)
                else:
                    self.fail("helper did not start")
                proc.send_signal(signal.SIGTERM)
                self.assertEqual(proc.wait(timeout=3), 143)
                self.assertTrue(marker.exists(), "helper grandchild did not receive cancellation")
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_CI_HELPER_PREBUILD_LIFECYCLE_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
