#!/usr/bin/env python3
"""Exercise the contributor preflight through subprocesses and temporary Git fixtures."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
import functools
import multiprocessing
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
spec = importlib.util.spec_from_file_location("verify_local", ROOT / "scripts/verify-local.py")
verify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify)


@contextlib.contextmanager
def repo_fixture():
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp)
        (repo / "scripts").mkdir()
        (repo / "tests").mkdir()
        for name in ("verify-local.py", "verification_receipt.py"):
            shutil.copyfile(ROOT / "scripts" / name, repo / "scripts" / name)
        (repo / "tracked").write_text("before")
        subprocess.run(["git", "init", "-q", tmp], check=True)
        subprocess.run(["git", "-C", tmp, "add", "."], check=True)
        subprocess.run(["git", "-C", tmp, "-c", "user.name=fixture", "-c",
                        "user.email=fixture@example.invalid", "commit", "-qm", "fixture"], check=True)
        yield repo


def cli(repo, *args):
    return subprocess.run(["python3", str(repo / "scripts/verify-local.py"), *args],
                          cwd=repo.parent, capture_output=True, text=True)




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
    workers = min(len(work), _usable_cpus(), 8)
    if workers <= 1:
        return
    _FORK_STARTED = True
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


@patch.dict(os.environ, {"CMUX_VERIFY_NO_PRISM_CACHE": "0"})
class CacheIsolationTests(unittest.TestCase):
    def test_unavailable_caches_do_not_delay_each_component_or_its_receipt(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-xcstrings.py").write_text("print('ok')\n")
            tests = repo / "tests/test_normalize_pbxproj.py"
            for jobs, summary, expected in ((1, "Ran 1 test in 0s", "passed"), (2, "Ran 0 tests in 0s", "failed")):
                tests.write_text(f"print({summary!r})\nprint('OK')\n")
                with patch.object(verify, "_prism_resolve_socket", return_value="fixture"), \
                     patch.object(verify, "_prism_resolve_https_ac", return_value={"url": "https://cache.invalid", "token": "fixture"}), \
                     patch.object(verify, "_PrismUnixHTTP") as local, \
                     patch.object(verify, "urlopen", side_effect=TimeoutError("private-error")) as remote:
                    local.return_value.request.side_effect = ConnectionResetError("private-error")
                    result = verify.run(repo, ["xcstrings", "project-tests"], 5, io.StringIO(), jobs=jobs)
                self.assertEqual(local.return_value.request.call_count, 1)
                self.assertEqual(remote.call_count, 1)
                self.assertEqual(result["evidence"]["unavailable_caches"], ["prismd", "prism-https"])
                self.assertNotIn("private-error", json.dumps(result))
                executions = result["evidence"]["executions"]
                self.assertEqual([(e["id"], e["status"]) for e in executions],
                                 [("xcstrings", "passed"), ("project-tests", expected)])
                self.assertTrue(all(e["executed"] and "cache" not in e for e in executions))
                self.assertEqual(result["outcome"]["status"], expected)

    def test_cli_rejects_pass_for_previous_helper_contents(self):
        for tier in ("prismd", "prism-https"):
            for jobs in (1, 2):
                with self.subTest(tier=tier, jobs=jobs), repo_fixture() as repo:
                    self._check_verdict_binding(repo, tier, jobs)

    def _check_verdict_binding(self, repo, tier, jobs):
        helper = repo / "scripts/normalize-pbxproj.py"
        helper.write_text("ok = True\n")
        (repo / "tests/test_normalize_pbxproj.py").write_text(
            "import runpy, unittest\n"
            "class TestHelper(unittest.TestCase):\n"
            "    def test_helper(self):\n"
            "        self.assertTrue(runpy.run_path('scripts/normalize-pbxproj.py')['ok'])\n"
            "unittest.main()\n")
        (repo / "scripts/lint-xcstrings.py").write_text("print('ok')\n")
        argv = ["verify-local.py", "--repo", str(repo), "--only", "project-tests",
                "--only", "xcstrings", "--jobs", str(jobs), "--receipt", "-"]
        remote = tier == "prism-https"
        prefix = "_prism_https_ac" if remote else "_prism_ac"
        stored = {}
        requested = set()

        def invoke(replay=None):
            requested.clear()

            def get(config, key):
                requested.add(key)
                return stored.get(key, replay)

            def put(config, key, value):
                stored[key] = value
                return True

            with patch.object(sys, "argv", argv), contextlib.redirect_stdout(io.StringIO()) as out, \
                 contextlib.redirect_stderr(io.StringIO()), \
                 patch.object(verify, "_prism_resolve_socket", return_value="fixture"), \
                 patch.object(verify, "_prism_resolve_https_ac", return_value={"read_only": False} if remote else None), \
                 patch.object(verify, "_prism_ac_has_batch", return_value=None,
                              side_effect=TimeoutError if remote else None), \
                 patch.object(verify, "_prism_https_ac_has_batch", return_value=None), \
                 patch.object(verify, prefix + "_get", side_effect=get), \
                 patch.object(verify, prefix + "_put", side_effect=put):
                code = verify.main()
            result = json.loads(out.getvalue())
            self.assertEqual(result["authority"], "evidence_only")
            execution = next(e for e in result["evidence"]["executions"] if e["id"] == "project-tests")
            return code, execution["status"], execution.get("cache"), execution["exit_code"]

        self.assertEqual(invoke(), (0, "passed", None, 0))
        old_key, verdict = next((k, v) for k, v in stored.items() if v["id"] == "project-tests")
        self.assertEqual(invoke(), (0, "passed", tier, 0))
        helper.write_text("ok = False\n")
        unbound = {k: v for k, v in verdict.items() if k != "cache_key"}
        for binding, payload in (("old", verdict), ("absent", unbound)):
            with self.subTest(binding=binding):
                observed = invoke(payload)
                self.assertNotIn(old_key, requested)
                self.assertEqual(len(requested - stored.keys()), 1)
                self.assertEqual(observed, (1, "failed", None, 1))

    def test_secondary_cache_must_supply_real_test_counts_or_run_the_check(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-xcstrings.py").write_text("print('ok')\n")
            tests = repo / "tests/test_normalize_pbxproj.py"
            item = next(item for item in verify.CHECKS if item[0] == "project-tests")
            valid = {"executed": 1, "runner_reported": 1, "skipped": 0}
            for change in ({"tests": None}, {"tests": {}}, {"tests": dict(valid, executed=0, skipped=1)},
                           {"tests": dict(valid, executed=True)}, {"tests": dict(valid, runner_reported=2)},
                           {"status": "failed"}, {"script_sha256": "b" * 64}, {"schema": "stale"},
                           {"output_sha256": None}, {}):
                tests.write_text("raise SystemExit(1)\n" if change else "print('Ran 1 test in 0s\\nOK')\n")
                cached = {"schema": verify._PRISM_VERIFY_AC_SCHEMA, "id": item[0], "argv": list(item[3]),
                          "status": "passed", "script_sha256": verify.receipt.digest(tests.read_bytes()),
                          "output_sha256": "a" * 64, "tests": valid, **change}
                with self.subTest(change=change), \
                     patch.object(verify, "_prism_resolve_socket", return_value="fixture"), \
                     patch.object(verify, "_PrismUnixHTTP") as local, \
                     patch.object(verify, "_prism_resolve_https_ac", return_value={"read_only": True}), \
                     patch.object(verify, "_prism_https_ac_has_batch", return_value=None), \
                     patch.object(verify, "_prism_https_ac_get",
                                  side_effect=lambda cfg, key: dict(cached, cache_key=key)):
                    local.return_value.request.side_effect = TimeoutError()
                    result = verify.run(repo, ["xcstrings", "project-tests"], 5, io.StringIO())
                    execution = result["evidence"]["executions"][1]
                    self.assertEqual(result["outcome"]["status"], "failed" if change else "passed")
                    self.assertEqual(execution.get("cache"), None if change else "prism-https")


class PreflightTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is PreflightTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("PreflightTests")
    def test_real_wiring_failure_then_repair_without_native_execution(self):
        with repo_fixture() as repo:
            lint = repo / "scripts/lint-pbxproj-test-wiring.sh"
            shutil.copy2(ROOT / "tests/test_ci_pbxproj_test_wiring.sh",
                         repo / "tests/test_ci_pbxproj_test_wiring.sh")
            # A lint that accepts everything is what the regression guard catches.
            lint.write_text("#!/usr/bin/env bash\nexit 0\n")
            lint.chmod(0o755)
            with tempfile.TemporaryDirectory() as receipts:
                evidence = Path(receipts) / "receipt.json"
                failed = cli(repo, "--only", "test-wiring", "--receipt", str(evidence))
                self.assertEqual(failed.returncode, 1, failed.stdout + failed.stderr)
                self.assertIn("lint without --target should fail", failed.stdout)
                self.assertIn("--only test-wiring", failed.stdout)
                result = json.loads(evidence.read_text())
                self.assertEqual(result["outcome"]["status"], "failed")
                self.assertEqual(result["evidence"]["executions"][0]["argv"],
                                 ["bash", "tests/test_ci_pbxproj_test_wiring.sh"])
                self.assertEqual(verify.receipt.check(result, "typechecking")["status"], "skipped")
                shutil.copy2(ROOT / "scripts/lint-pbxproj-test-wiring.sh", lint)
                fixed = cli(repo, "--only", "test-wiring", "--receipt", str(evidence))
                self.assertEqual(fixed.returncode, 0, fixed.stdout + fixed.stderr)
                result = json.loads(evidence.read_text())
                self.assertEqual(result["outcome"]["status"], "passed")
                self.assertFalse(result["assessment"]["exact_verification"])
                self.assertIsNone(result["artifacts"]["produced"])

    @_fork_case("PreflightTests")
    def test_zero_test_success_is_rejected(self):
        with repo_fixture() as repo:
            (repo / "tests/test_normalize_pbxproj.py").write_text('print("Ran 0 tests in 0.000s\\nOK")')
            result = verify.run(repo, ["project-tests"], 5, io.StringIO())
            self.assertEqual(result["outcome"]["status"], "failed")
            self.assertEqual(result["tests"]["executed"], 0)

    @_fork_case("PreflightTests")
    def test_nonzero_test_count_and_skips_are_kept(self):
        with repo_fixture() as repo:
            (repo / "tests/test_normalize_pbxproj.py").write_text(
                'import unittest\nclass T(unittest.TestCase):\n'
                ' def test_ok(self): self.assertTrue(True)\n'
                ' @unittest.skip("fixture")\n def test_skip(self): pass\nunittest.main()\n')
            result = verify.run(repo, ["project-tests"], 5, io.StringIO())
            self.assertEqual(result["outcome"]["status"], "passed")
            self.assertEqual(result["tests"]["executed"], 1)
            self.assertEqual(result["tests"]["runner_reported"], 2)
            self.assertEqual(result["tests"]["skipped"], 1)
            self.assertIsNone(result["tests"]["selected"])

    @_fork_case("PreflightTests")
    def test_drift_rejects_an_otherwise_passing_preflight(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-xcstrings.py").write_text('from pathlib import Path\nPath("tracked").write_text("after")\n')
            output = io.StringIO()
            result = verify.run(repo, ["xcstrings"], 5, output)
            self.assertEqual(result["outcome"]["status"], "interrupted")
            self.assertIn("Source changed", output.getvalue())
            self.assertEqual(result["source"]["before"]["commit"], result["source"]["after"]["commit"])

    @_fork_case("PreflightTests")
    def test_source_observation_timeout_reports_recovery_without_claiming_drift(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-xcstrings.py").write_text('print("ok")\n')
            before = verify.receipt.observe(repo)
            unavailable = {"commit": None, "tree": None, "clean": None,
                           "reason": "git_observation_timeout"}
            output = io.StringIO()
            with patch.object(verify.receipt, "observe", side_effect=[before, unavailable]):
                result = verify.run(repo, ["xcstrings"], 5, output)
            self.assertEqual(result["outcome"]["status"], "unsupported")
            self.assertEqual(result["evidence"]["executions"][0]["status"], "passed")
            self.assertIn("Git source observation exceeded", output.getvalue())
            self.assertNotIn("Source changed during checks", output.getvalue())

    @_fork_case("PreflightTests")
    def test_timeout_settles_process_and_reports_interrupted(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-xcstrings.py").write_text('import threading\nthreading.Event().wait()\n')
            result = verify.run(repo, ["xcstrings"], .1, io.StringIO())
            self.assertEqual(result["outcome"]["status"], "interrupted")
            self.assertIsNotNone(result["evidence"]["executions"][0]["exit_code"])

    @_fork_case("PreflightTests")
    def test_missing_executable_is_unsupported(self):
        with repo_fixture() as repo:
            with patch.object(verify.subprocess, "Popen", side_effect=FileNotFoundError("fixture executable unavailable")):
                execution, output = verify.execute(repo, verify.CHECKS[0], 5)
            self.assertEqual(execution["status"], "unsupported")
            self.assertFalse(execution["executed"])

    @_fork_case("PreflightTests")
    def test_failure_output_is_bounded_and_not_copied_into_receipt(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-xcstrings.py").write_text('print("private-output-fixture" * 10000)\nraise SystemExit(1)\n')
            output = io.StringIO()
            result = verify.run(repo, ["xcstrings"], 5, output)
            self.assertLess(len(output.getvalue()), 9500)
            self.assertIn("private-output-fixture", output.getvalue())
            self.assertNotIn("private-output-fixture", json.dumps(result))
            self.assertEqual(result["outcome"]["status"], "failed")

    @_fork_case("PreflightTests")
    def test_requested_subset_does_not_run_other_checks(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-xcstrings.py").write_text('print("ok")\n')
            result = verify.run(repo, ["xcstrings"], 5, io.StringIO())
            self.assertEqual([e["id"] for e in result["evidence"]["executions"]], ["xcstrings"])
            self.assertEqual(result["outcome"]["status"], "passed")
            self.assertEqual(verify.receipt.check(result, "tests")["status"], "skipped")

    @_fork_case("PreflightTests")
    def test_jobs_overlaps_independent_checks_and_keeps_receipt_order(self):
        with repo_fixture() as repo:
            active = 0
            maximum = 0
            lock = threading.Lock()
            overlap = threading.Barrier(2)

            def fake_execute(_repo, item, _timeout):
                nonlocal active, maximum
                with lock:
                    active += 1
                    maximum = max(maximum, active)
                overlap.wait(timeout=5)
                with lock:
                    active -= 1
                return ({"id": item[0], "phase": item[1], "argv": item[3],
                         "status": "passed", "executed": True, "exit_code": 0,
                         "output_sha256": "fixture", "tests": None, "cancelled": False,
                         "elapsed_seconds": 0.05}, "")

            with patch.object(verify, "execute", side_effect=fake_execute):
                result = verify.run(repo, ["xcstrings", "localization"], 5, io.StringIO(), jobs=2)
            self.assertEqual(maximum, 2)
            self.assertEqual([item["id"] for item in result["evidence"]["executions"]],
                             ["xcstrings", "localization"])
            self.assertEqual(result["recipe"]["argv"][-2:], ["--jobs", "2"])

    @_fork_case("PreflightTests")
    def test_parallel_failure_feedback_is_flushed_before_earlier_check_finishes(self):
        with repo_fixture() as repo:
            first_started = threading.Event()
            feedback = threading.Event()
            first_observed_feedback = []

            class FeedbackStream(io.StringIO):
                def flush(self):
                    if ("fixture diagnostic" in self.getvalue() and
                            "Rerun from this checkout:" in self.getvalue()):
                        feedback.set()
                    super().flush()

            def fake_execute(_repo, item, _timeout):
                first = item[0] == "xcstrings"
                if first:
                    first_started.set()
                    first_observed_feedback.append(feedback.wait(timeout=5))
                elif not first_started.wait(timeout=5):
                    raise RuntimeError("first check did not start")
                return ({"id": item[0], "phase": item[1], "argv": item[3],
                         "status": "passed" if first else "failed", "executed": True,
                         "exit_code": 0 if first else 1, "output_sha256": "fixture",
                         "tests": None, "cancelled": False, "elapsed_seconds": 0},
                        "" if first else "fixture diagnostic")

            stream = FeedbackStream()
            with patch.object(verify, "execute", side_effect=fake_execute):
                result = verify.run(repo, ["xcstrings", "localization"], 5, stream, jobs=2)
            self.assertEqual(first_observed_feedback, [True])
            output = stream.getvalue()
            self.assertLess(output.index("FAILED localization"), output.index("PASSED xcstrings"))
            self.assertEqual(output.count("FAILED localization"), 1)
            self.assertEqual(output.count("PASSED xcstrings"), 1)
            self.assertEqual([e["id"] for e in result["evidence"]["executions"]],
                             ["xcstrings", "localization"])
            self.assertEqual(result["outcome"]["status"], "failed")

    @_fork_case("PreflightTests")
    def test_parallel_interrupt_does_not_report_completed_check_twice(self):
        with repo_fixture() as repo:
            def fake_execute(_repo, item, _timeout):
                return ({"id": item[0], "phase": item[1], "argv": item[3],
                         "status": "passed", "executed": True, "exit_code": 0,
                         "output_sha256": "fixture", "tests": None, "cancelled": False,
                         "elapsed_seconds": 0}, "")

            def interrupt_after_first(futures):
                yield next(iter(futures))
                raise KeyboardInterrupt

            stream = io.StringIO()
            with patch.object(verify, "execute", side_effect=fake_execute), \
                    patch.object(verify, "as_completed", side_effect=interrupt_after_first, create=True):
                result = verify.run(repo, ["xcstrings", "localization"], 5, stream, jobs=2)
            self.assertEqual(stream.getvalue().count("PASSED xcstrings"), 1)
            self.assertEqual([e["id"] for e in result["evidence"]["executions"]],
                             ["xcstrings", "localization"])
            self.assertEqual(result["outcome"]["status"], "interrupted")

    @_fork_case("PreflightTests")
    def test_parallel_interrupt_settles_all_child_checks(self):
        with repo_fixture() as repo:
            for name, marker in (("lint-xcstrings.py", "xcstrings.ready"),
                                 ("localization_catalog.py", "localization.ready")):
                (repo / "scripts" / name).write_text(
                    "from pathlib import Path\n"
                    f"Path({str(repo / marker)!r}).touch()\n"
                    "import time; time.sleep(10)\n"
                )
            child = subprocess.Popen(
                ["python3", str(repo / "scripts/verify-local.py"), "--repo", str(repo),
                 "--only", "xcstrings", "--only", "localization", "--jobs", "2"],
                cwd=repo.parent, start_new_session=True,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline and not all(
                        (repo / marker).exists() for marker in ("xcstrings.ready", "localization.ready")):
                    time.sleep(0.01)
                self.assertTrue(
                    all((repo / marker).exists() for marker in ("xcstrings.ready", "localization.ready")),
                    "both preflight checks must start before the interrupt is sent",
                )
                os.killpg(child.pid, signal.SIGINT)
                output, errors = child.communicate(timeout=5)
            finally:
                if child.poll() is None:
                    os.killpg(child.pid, signal.SIGKILL)
                    child.wait()
            self.assertNotEqual(child.returncode, 0)
            combined = output + errors
            self.assertIn("INTERRUPTED xcstrings", combined)
            self.assertIn("INTERRUPTED localization", combined)

    @_fork_case("PreflightTests")
    def test_submission_interrupt_keeps_submitted_and_unsent_receipts(self):
        with repo_fixture() as repo:
            class Future:
                def __init__(self, item):
                    self.item = item

                def cancel(self):
                    return False

                def cancelled(self):
                    return False

                def result(self):
                    return ({"id": self.item[0], "phase": self.item[1], "argv": self.item[3],
                             "status": "passed", "executed": True, "exit_code": 0,
                             "output_sha256": "fixture", "tests": None, "cancelled": False,
                             "elapsed_seconds": 0.01}, "")

            class Pool:
                def __init__(self, **_kwargs):
                    self.submissions = 0

                def submit(self, _function, item):
                    if self.submissions:
                        raise KeyboardInterrupt
                    self.submissions += 1
                    return Future(item)

                def shutdown(self, **_kwargs):
                    pass

            with patch.object(verify, "ThreadPoolExecutor", Pool):
                result = verify.run(repo, ["xcstrings", "localization"], 5, io.StringIO(), jobs=2)
            self.assertEqual(
                [execution["id"] for execution in result["evidence"]["executions"]],
                ["xcstrings", "localization"],
            )
            self.assertEqual(result["evidence"]["executions"][0]["status"], "passed")
            self.assertEqual(result["evidence"]["executions"][1]["status"], "interrupted")

    @_fork_case("PreflightTests")
    def test_ctrl_c_skips_remaining_checks(self):
        with repo_fixture() as repo:
            execution = {"id": "xcstrings", "phase": "static_analysis", "argv": [], "tests": None,
                         "cancelled": True, "status": "interrupted", "executed": True, "elapsed_seconds": 0}
            with patch.object(verify, "execute", return_value=(execution, "interrupted")) as run:
                result = verify.run(repo, ["xcstrings", "localization"], 5, io.StringIO())
                self.assertEqual(run.call_count, 1)
            self.assertEqual(result["evidence"]["executions"][1]["status"], "skipped")
            self.assertEqual(result["outcome"]["status"], "interrupted")

    @_fork_case("PreflightTests")
    def test_help_recommends_current_integration_branch_for_explicit_checks(self):
        with repo_fixture() as repo:
            result = cli(repo, "--help")
            self.assertEqual(result.returncode, 0, result.stderr)
            base = f"origin/{verify.INTEGRATION_BRANCH}"
            self.assertIn(f"--swift-changed {base}", result.stdout)
            self.assertIn(f"--affected {base} --list", result.stdout)

    @_fork_case("PreflightTests")
    def test_cli_rejects_unknown_selection_and_lists_without_repo(self):
        with repo_fixture() as repo:
            self.assertEqual(cli(repo, "--only", "typo").returncode, 2)
            result = cli(repo, "--list", "--repo", "/does-not-exist")
            self.assertEqual(result.returncode, 0)
            self.assertIn("test-wiring:", result.stdout)


class SwiftSyntaxTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is SwiftSyntaxTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("SwiftSyntaxTests")
    def test_swift_option_adds_parse_without_broadening_selected_static_checks(self):
        with repo_fixture() as repo:
            (repo / "Example.swift").write_text("let value = 1\n")
            (repo / "scripts/lint-xcstrings.py").write_text('print("ok")\n')
            with patch.object(verify.shutil, "which", return_value=None):
                result = verify.run(repo, ["xcstrings"], 5, io.StringIO(),
                                    swift_files=["Example.swift", "Example.swift"])
            self.assertEqual([e["id"] for e in result["evidence"]["executions"]],
                             ["swift-syntax", "xcstrings"])
            self.assertEqual(len(result["evidence"]["swift_inputs"]["before"]), 1)
            self.assertIn("--swift", result["recipe"]["argv"])

    @_fork_case("SwiftSyntaxTests")
    def test_no_files_is_an_error_not_a_passing_parse(self):
        with repo_fixture() as repo:
            result = cli(repo, "--only", "swift-syntax")
            self.assertEqual(result.returncode, 2)
            self.assertIn("requires --swift", result.stderr)

    @_fork_case("SwiftSyntaxTests")
    def test_rejects_missing_non_swift_and_outside_paths(self):
        with repo_fixture() as repo:
            for path in ("missing.swift", "tracked", "../outside.swift"):
                with self.subTest(path=path):
                    result = cli(repo, "--only", "swift-syntax", "--swift", path)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn("existing .swift file inside", result.stderr)

    @_fork_case("SwiftSyntaxTests")
    def test_missing_compiler_is_unsupported(self):
        with repo_fixture() as repo:
            (repo / "Example.swift").write_text("let value = 1\n")
            with patch.object(verify.shutil, "which", return_value=None):
                result = verify.run(repo, ["swift-syntax"], 5, io.StringIO(),
                                    swift_files=["Example.swift"])
            self.assertEqual(result["outcome"]["status"], "unsupported")
            self.assertEqual(verify.receipt.check(result, "parsing")["status"], "unsupported")
            self.assertFalse(result["evidence"]["executions"][0]["executed"])

    @_fork_case("SwiftSyntaxTests")
    def test_changed_untracked_input_interrupts_even_with_same_git_status(self):
        with repo_fixture() as repo:
            source = repo / "Example.swift"
            source.write_text("let value = 1\n")
            def changed(repo, item, timeout):
                source.write_text("let value = 2\n")
                return {"id": item[0], "phase": item[1], "argv": item[3], "tests": None,
                        "cancelled": False, "status": "passed", "executed": True,
                        "elapsed_seconds": 0}, ""
            # execute is faked, so no real swiftc runs; a host without one
            # (a Linux dev box) must still reach it instead of "unsupported".
            with patch.object(verify, "execute", side_effect=changed), \
                    patch.object(verify.shutil, "which", return_value="/nonexistent/swiftc"):
                result = verify.run(repo, ["swift-syntax"], 5, io.StringIO(),
                                    swift_files=["Example.swift"])
            self.assertEqual(result["outcome"]["status"], "interrupted")
            self.assertIn("selected_swift_source_drift_observed", result["assessment"]["qualifications"])
            self.assertFalse(result["assessment"]["exact_verification"])

    @unittest.skipUnless(shutil.which("swiftc"), "Swift parser unavailable")
    @_fork_case("SwiftSyntaxTests")
    def test_real_parser_catches_ci_raw_string_error_then_accepts_repair(self):
        with repo_fixture() as repo, tempfile.TemporaryDirectory() as output:
            source = repo / "Example with spaces.swift"
            source.write_text('let state = "ok"\nlet stdout = #"{"state":"#(state)"}"#\n')
            evidence = Path(output) / "parse.json"
            args = ("--only", "swift-syntax", "--swift", source.name, "--receipt", str(evidence))
            failed = cli(repo, *args)
            self.assertEqual(failed.returncode, 1, failed.stdout + failed.stderr)
            self.assertIn("Example with spaces.swift", failed.stdout)
            self.assertIn("--swift", failed.stdout)
            source.write_text('import UnavailableModule\nlet state = "ok"\nlet stdout = #"{"state":"\\#(state)"}"#\n')
            passed = cli(repo, *args)
            self.assertEqual(passed.returncode, 0, passed.stdout + passed.stderr)
            result = json.loads(evidence.read_text())
            self.assertEqual(verify.receipt.check(result, "parsing")["status"], "passed")
            self.assertEqual(verify.receipt.check(result, "typechecking")["status"], "skipped")
            self.assertEqual(verify.receipt.check(result, "tests")["status"], "skipped")
            self.assertEqual(len(result["evidence"]["swift_inputs"]["before"]), 1)
            self.assertIn("Swift", result["environment"]["toolchain"])
            self.assertNotIn(str(repo), json.dumps(result))
            self.assertEqual(result["evidence"]["executions"][0]["argv"][0], "swiftc")
            self.assertIn("./" + source.name, result["evidence"]["executions"][0]["argv"])
            self.assertFalse(result["assessment"]["exact_verification"])


class SwiftSelectionTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is SwiftSelectionTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    def git(self, repo, *args):
        return subprocess.check_output(["git", "-C", str(repo), *args]).decode().strip()

    def commit(self, repo):
        self.git(repo, "add", ".")
        self.git(repo, "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-qm", "baseline")

    @_fork_case("SwiftSelectionTests")
    def test_changed_selection_includes_staged_unstaged_untracked_and_renames(self):
        with repo_fixture() as repo:
            for name in ("Staged.swift", "Unstaged.swift", "Old.swift", "Deleted.swift"):
                (repo / name).write_text("let value = 1\n")
            (repo / ".gitignore").write_text("Ignored.swift\n")
            self.commit(repo)
            (repo / "Staged.swift").write_text("let value = 2\n")
            self.git(repo, "add", "Staged.swift")
            (repo / "Unstaged.swift").write_text("let value = 3\n")
            self.git(repo, "mv", "Old.swift", "Renamed.swift")
            (repo / "Deleted.swift").unlink()
            for name in ("New with spaces\nand newline.swift", "Ignored.swift", "note.md"):
                (repo / name).write_text("let value = 4\n")
            cache = repo / ".glaeda/apple-build/pkg.derived/runner.swift"
            cache.parent.mkdir(parents=True)
            cache.write_text("let generated = true\n")
            names, evidence = verify.changed_swift_files(repo, "HEAD")
            self.assertEqual(set(names), {"Staged.swift", "Unstaged.swift", "Renamed.swift",
                                          "New with spaces\nand newline.swift"})
            self.assertEqual(evidence["merge_base_sha"], self.git(repo, "rev-parse", "HEAD"))

    @_fork_case("SwiftSelectionTests")
    def test_base_includes_committed_branch_changes_and_working_tree(self):
        with repo_fixture() as repo:
            (repo / "OnlyBaseEdits.swift").write_text("let value = 1\n")
            self.commit(repo)
            common = self.git(repo, "rev-parse", "HEAD")
            self.git(repo, "branch", "base")
            (repo / "Committed.swift").write_text("let value = 1\n")
            self.commit(repo)
            feature = self.git(repo, "rev-parse", "HEAD")
            self.git(repo, "checkout", "-q", "base")
            (repo / "OnlyBaseEdits.swift").write_text("let value = 2\n")
            self.commit(repo)
            self.git(repo, "checkout", "-q", "--detach", feature)
            (repo / "Dirty.swift").write_text("let value = 2\n")
            names, evidence = verify.changed_swift_files(repo, "base")
            self.assertEqual(set(names), {"Committed.swift", "Dirty.swift"})
            self.assertEqual(evidence["base_sha"], self.git(repo, "rev-parse", "base"))
            self.assertEqual(evidence["merge_base_sha"], common)
            self.assertNotEqual(evidence["base_sha"], self.git(repo, "rev-parse", "HEAD"))
            self.assertEqual(verify.changed_swift_files(repo, "HEAD")[0], ["Dirty.swift"])

    @_fork_case("SwiftSelectionTests")
    def test_missing_base_fails_closed(self):
        with repo_fixture() as repo:
            result = cli(repo, "--swift-changed", "missing-base")
            self.assertEqual(result.returncode, 2)
            self.assertIn("Cannot select changed Swift files", result.stderr)

    @_fork_case("SwiftSelectionTests")
    def test_changed_empty_selection_is_a_json_noop_not_a_parse_pass(self):
        with repo_fixture() as repo:
            result = cli(repo, "--only", "swift-syntax", "--swift-changed", "--receipt", "-")
            self.assertEqual(result.returncode, 0, result.stderr)
            evidence = json.loads(result.stdout)
            self.assertEqual(evidence["outcome"]["status"], "skipped")
            self.assertEqual(verify.receipt.check(evidence, "parsing")["status"], "skipped")
            self.assertFalse(evidence["evidence"]["executions"][0]["executed"])
            self.assertEqual(evidence["evidence"]["swift_selection"]["paths"], [])
            self.assertIn("SKIPPED", result.stderr)
            self.assertFalse((repo.parent / "-").exists())

    @_fork_case("SwiftSelectionTests")
    def test_stdin0_filters_non_swift_and_rejects_unterminated_input(self):
        with repo_fixture() as repo:
            argv = ["python3", str(repo / "scripts/verify-local.py"), "--only", "swift-syntax",
                    "--swift-stdin0", "--receipt", "-"]
            empty = subprocess.run(argv, input=b"note.md\0", capture_output=True)
            self.assertEqual(empty.returncode, 0, empty.stderr)
            self.assertEqual(json.loads(empty.stdout)["outcome"]["status"], "skipped")
            bad = subprocess.run(argv, input=b"File.swift\n", capture_output=True)
            self.assertEqual(bad.returncode, 2)
            self.assertIn(b"NUL-terminated", bad.stderr)
            missing = subprocess.run(argv, input=b"Missing.swift\0", capture_output=True)
            self.assertEqual(missing.returncode, 2)
            self.assertIn(b"existing .swift file inside", missing.stderr)

    @_fork_case("SwiftSelectionTests")
    def test_empty_swift_selection_does_not_skip_other_selected_checks(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-xcstrings.py").write_text('print("ok")\n')
            result = cli(repo, "--only", "xcstrings", "--swift-changed", "--receipt", "-")
            self.assertEqual(result.returncode, 0, result.stderr)
            evidence = json.loads(result.stdout)
            self.assertEqual(evidence["outcome"]["status"], "passed")
            self.assertEqual(verify.receipt.check(evidence, "parsing")["status"], "skipped")
            self.assertEqual([e["status"] for e in evidence["evidence"]["executions"]], ["skipped", "passed"])

    @_fork_case("SwiftSelectionTests")
    def test_json_stdout_preserves_failed_check_exit_and_stderr_diagnostic(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-xcstrings.py").write_text('print("fixture diagnostic"); raise SystemExit(1)\n')
            result = cli(repo, "--only", "xcstrings", "--receipt", "-")
            self.assertEqual(result.returncode, 1)
            self.assertEqual(json.loads(result.stdout)["outcome"]["status"], "failed")
            self.assertIn("fixture diagnostic", result.stderr)
            self.assertNotIn("fixture diagnostic", result.stdout)

    @unittest.skipUnless(shutil.which("swiftc"), "Swift parser unavailable")
    @_fork_case("SwiftSelectionTests")
    def test_real_nul_pipeline_preserves_filename_and_json_stdout(self):
        with repo_fixture() as repo:
            name = 'Space and\nnewline "quoted".swift'
            (repo / name).write_text("let value = 1\n")
            producer = subprocess.run(["git", "-C", str(repo), "ls-files", "--others",
                                       "--exclude-standard", "-z"], check=True, capture_output=True)
            consumer = subprocess.run(["python3", str(repo / "scripts/verify-local.py"),
                                       "--only", "swift-syntax", "--swift-stdin0", "--receipt", "-"],
                                      input=producer.stdout, capture_output=True)
            self.assertEqual(consumer.returncode, 0, consumer.stderr)
            evidence = json.loads(consumer.stdout)
            self.assertEqual(evidence["outcome"]["status"], "passed")
            self.assertEqual(evidence["evidence"]["swift_selection"]["paths"], [name])
            self.assertEqual(evidence["evidence"]["swift_inputs"]["before"][0]["path"], name)
            self.assertIn(b"PASSED", consumer.stderr)



class AffectedChecksTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is AffectedChecksTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    def commit(self, repo):
        subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
        subprocess.run(["git", "-C", str(repo), "-c", "user.name=fixture",
                        "-c", "user.email=fixture@example.invalid", "commit", "-qm", "inputs"], check=True)

    @_fork_case("AffectedChecksTests")
    def test_catalog_selects_both_consumers_and_time_sensitive_check(self):
        with repo_fixture() as repo:
            (repo / "Resources").mkdir()
            (repo / "Resources" / "odd name\nstrings.xcstrings").write_text("{}")
            selected, evidence = verify.affected_checks(repo, "HEAD")
            self.assertEqual(selected, ["xcstrings", "localization", "localization-defaults", "feature-flags"])
            self.assertEqual(evidence["paths"], ["Resources/odd name\nstrings.xcstrings"])
            self.assertIn("time_sensitive", evidence["reasons"]["feature-flags"])

    @_fork_case("AffectedChecksTests")
    def test_shared_normalizer_selects_tests_and_production_check(self):
        with repo_fixture() as repo:
            (repo / "scripts/normalize-pbxproj.py").write_text("# changed helper")
            selected, _ = verify.affected_checks(repo, "HEAD")
            self.assertEqual(selected, ["project-tests", "project", "feature-flags"])

    @_fork_case("AffectedChecksTests")
    def test_current_ci_wiring_inputs_select_their_checks(self):
        for path, expected in (
            ("scripts/lint-pbxproj-test-wiring.sh", "test-wiring"),
        ):
            with self.subTest(path=path), repo_fixture() as repo:
                target = repo / path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text("changed")
                selected, evidence = verify.affected_checks(repo, "HEAD")
                self.assertIn(expected, selected)
                self.assertIn(path, evidence["reasons"][expected])
                self.assertEqual(evidence["fallback_paths"], [])

    @_fork_case("AffectedChecksTests")
    def test_configuration_and_generated_outputs_are_dependencies(self):
        with repo_fixture() as repo:
            (repo / "scripts/claude-launch-environment-policy.json").write_text("{}")
            selected, _ = verify.affected_checks(repo, "HEAD")
            self.assertEqual(selected, ["launch-policy", "feature-flags"])
            output = repo / "agent-chat/adapters/claude-environment-policy.generated.ts"
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_text("// edited generated output")
            selected, _ = verify.affected_checks(repo, "HEAD")
            self.assertIn("launch-policy", selected)

    @_fork_case("AffectedChecksTests")
    def test_deleted_input_and_rename_keep_old_and_new_dependencies(self):
        with repo_fixture() as repo:
            old = repo / "scripts/localization-plurals.json"
            old.write_text("{}")
            self.commit(repo)
            old.rename(repo / "scripts/claude-launch-environment-policy.json")
            selected, evidence = verify.affected_checks(repo, "HEAD")
            self.assertEqual(selected, ["localization", "launch-policy", "feature-flags"])
            self.assertIn("scripts/localization-plurals.json", evidence["paths"])

    @_fork_case("AffectedChecksTests")
    def test_unknown_input_mixed_with_known_input_falls_back_to_full_recipe(self):
        with repo_fixture() as repo:
            (repo / "scripts/localization-plurals.json").write_text("{}")
            (repo / "unmodeled-input").write_text("new")
            selected, evidence = verify.affected_checks(repo, "HEAD")
            self.assertEqual(selected, [c[0] for c in verify.CHECKS])
            self.assertEqual(evidence["fallback_paths"], ["unmodeled-input"])

    @_fork_case("AffectedChecksTests")
    def test_unchanged_or_docs_only_still_runs_date_sensitive_policy(self):
        with repo_fixture() as repo:
            self.assertEqual(verify.affected_checks(repo, "HEAD")[0], ["feature-flags"])
            (repo / "README.md").write_text("docs")
            selected, evidence = verify.affected_checks(repo, "HEAD")
            self.assertEqual(selected, ["feature-flags"])
            self.assertIn("xcstrings", evidence["omitted"])

    @_fork_case("AffectedChecksTests")
    def test_same_base_static_and_swift_selection_share_one_git_discovery(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-feature-flags.py").write_text("print('ok')")
            self.commit(repo)
            (repo / "README.md").write_text("docs edit")
            with patch.object(verify.subprocess, "run", wraps=subprocess.run) as git:
                result = verify.run(repo, [], 5, stream=io.StringIO(),
                                    affected="HEAD", swift_changed="HEAD")
            commands = [call.args[0] for call in git.call_args_list]
            self.assertEqual(sum(cmd[:2] == ["git", "-C"] and len(cmd) > 3
                                 and cmd[3] == "ls-files" and Path(cmd[2]).resolve() == repo.resolve()
                                 for cmd in commands), 1)
            self.assertEqual(result["outcome"]["status"], "passed")
            self.assertEqual(result["evidence"]["affected_selection"]["paths"], ["README.md"])
            self.assertEqual(result["evidence"]["swift_selection"]["paths"], [])

    @_fork_case("AffectedChecksTests")
    def test_same_base_preview_shares_discovery_and_preserves_deleted_swift_semantics(self):
        with repo_fixture() as repo:
            (repo / "Deleted.swift").write_text("let old = 1")
            self.commit(repo)
            (repo / "Deleted.swift").unlink()
            (repo / 'New "quoted"\nfile.swift').write_text("let new = 1")
            output = io.StringIO()
            argv = ["verify-local.py", "--repo", str(repo), "--affected", "HEAD",
                    "--swift-changed", "HEAD", "--list"]
            with patch.object(sys, "argv", argv), contextlib.redirect_stdout(output), \
                    patch.object(verify.subprocess, "run", wraps=subprocess.run) as git:
                self.assertEqual(verify.main(), 0)
            commands = [call.args[0] for call in git.call_args_list]
            self.assertEqual(sum(cmd[:2] == ["git", "-C"] and len(cmd) > 3
                                 and cmd[3] == "ls-files" and Path(cmd[2]).resolve() == repo.resolve()
                                 for cmd in commands), 1)
            self.assertIn("Deleted.swift", output.getvalue())
            self.assertIn("swift-syntax: Parse 1 selected Swift files", output.getvalue())
            self.assertIn(repr('New "quoted"\nfile.swift'), output.getvalue())

    @_fork_case("AffectedChecksTests")
    def test_different_bases_keep_separate_git_discovery(self):
        with repo_fixture() as repo:
            subprocess.run(["git", "-C", str(repo), "branch", "base"], check=True)
            (repo / "Changed.swift").write_text("let changed = 1")
            self.commit(repo)
            output = io.StringIO()
            argv = ["verify-local.py", "--repo", str(repo), "--affected", "base",
                    "--swift-changed", "HEAD", "--list"]
            with patch.object(sys, "argv", argv), contextlib.redirect_stdout(output), \
                    patch.object(verify.subprocess, "run", wraps=subprocess.run) as git:
                self.assertEqual(verify.main(), 0)
            commands = [call.args[0] for call in git.call_args_list]
            self.assertEqual(sum(cmd[:2] == ["git", "-C"] and len(cmd) > 3
                                 and cmd[3] == "ls-files" and Path(cmd[2]).resolve() == repo.resolve()
                                 for cmd in commands), 2)
            self.assertIn("Changed.swift", output.getvalue())
            self.assertIn("swift-syntax: Parse 0 selected Swift files", output.getvalue())

    @_fork_case("AffectedChecksTests")
    def test_base_includes_committed_changes_and_dirty_source(self):
        with repo_fixture() as repo:
            subprocess.run(["git", "-C", str(repo), "branch", "base"], check=True)
            (repo / "scripts/localization-plurals.json").write_text("{}")
            self.commit(repo)
            (repo / ".xcode-version").write_text("26")
            selected, evidence = verify.affected_checks(repo, "base")
            self.assertEqual(selected, ["localization", "project", "feature-flags"])
            self.assertEqual(evidence["base_ref"], "base")
            self.assertEqual(len(evidence["merge_base_sha"]), 40)

    @_fork_case("AffectedChecksTests")
    def test_plan_does_not_execute_scripts_and_missing_ref_fails(self):
        with repo_fixture() as repo:
            (repo / "README.md").write_text("docs")
            result = cli(repo, "--affected", "--list")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("feature-flags", result.stdout)
            self.assertIn("time_sensitive", result.stdout)
            self.assertEqual(cli(repo, "--affected", "missing-ref", "--list").returncode, 2)
            self.assertEqual(cli(repo, "--affected", "--only", "project").returncode, 2)

    @_fork_case("AffectedChecksTests")
    def test_cli_executes_only_selected_checks_and_emits_selection_in_json(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-feature-flags.py").write_text("print('policy ok')")
            self.commit(repo)
            (repo / "README.md").write_text("docs edit")
            result = cli(repo, "--affected", "--receipt", "-")
            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads(result.stdout)
            self.assertEqual([e["id"] for e in data["evidence"]["executions"]], ["feature-flags"])
            self.assertEqual(data["evidence"]["affected_selection"]["paths"], ["README.md"])
            self.assertFalse(data["assessment"]["exact_verification"])
            self.assertIsNone(data["tests"]["executed"])

    @_fork_case("AffectedChecksTests")
    def test_untracked_input_drift_interrupts_selected_run(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-feature-flags.py").write_text("print('ok')")
            self.commit(repo)
            target = repo / "README.md"
            target.write_text("before")
            original = verify.execute
            def mutate(*args):
                value = original(*args)
                target.write_text("after")
                return value
            with patch.object(verify, "execute", side_effect=mutate):
                data = verify.run(repo, [], 5, stream=io.StringIO(), affected="HEAD")
            self.assertEqual(data["outcome"]["status"], "interrupted")
            self.assertIn("affected_input_drift_observed", data["assessment"]["qualifications"])

class AutomaticSelectionTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is AutomaticSelectionTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    def remote_default(self, repo, remote="origin"):
        subprocess.run(["git", "-C", str(repo), "update-ref",
                        f"refs/remotes/{remote}/main", "HEAD"], check=True)
        subprocess.run(["git", "-C", str(repo), "symbolic-ref",
                        f"refs/remotes/{remote}/HEAD", f"refs/remotes/{remote}/main"], check=True)

    @_fork_case("AutomaticSelectionTests")
    def test_prefers_upstream_default_and_falls_back_to_origin(self):
        with repo_fixture() as repo:
            self.remote_default(repo)
            self.assertEqual(verify.automatic_scope(repo, {})["base_ref"], "refs/remotes/origin/main")
            self.remote_default(repo, "upstream")
            self.assertEqual(verify.automatic_scope(repo, {})["base_ref"], "refs/remotes/upstream/main")

    @_fork_case("AutomaticSelectionTests")
    def test_missing_base_and_ci_use_full_static_recipe(self):
        with repo_fixture() as repo:
            self.assertEqual(verify.automatic_scope(repo, {})["mode"], "full_fallback")
            self.remote_default(repo)
            for env in ({"CI": "true"}, {"GITHUB_ACTIONS": "true"}):
                self.assertEqual(verify.automatic_scope(repo, env)["mode"], "ci_full")
            self.assertEqual(verify.automatic_scope(repo, {"CI": "false"})["mode"], "affected")

    @_fork_case("AutomaticSelectionTests")
    def test_a_feat_cmux_next_branch_diffs_against_feat_cmux_next(self):
        # feat-cmux-next split from main long ago: main's merge base with a feat-cmux-next branch is
        # that old split, so every check (and every unrelated base failure) ran on a one-file change.
        with repo_fixture() as repo:
            git = ["git", "-C", str(repo)]
            def commit(name):
                (repo / name).write_text(name)
                subprocess.run(git + ["add", name], check=True)
                subprocess.run(git + ["-c", "user.name=t", "-c", "user.email=t@example.com",
                                      "commit", "-qm", name], check=True)
            split = subprocess.run(git + ["rev-parse", "HEAD"], capture_output=True, text=True,
                                   check=True).stdout.strip()
            commit("main-only.txt")
            subprocess.run(git + ["update-ref", "refs/remotes/origin/main", "HEAD"], check=True)
            subprocess.run(git + ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"],
                           check=True)
            subprocess.run(git + ["checkout", "-q", "--detach", split], check=True)
            commit("next-1.txt")
            commit("next-2.txt")
            subprocess.run(git + ["update-ref", "refs/remotes/origin/feat-cmux-next", "HEAD"], check=True)
            commit("my-change.txt")
            scope = verify.automatic_scope(repo, {})
            self.assertEqual((scope["mode"], scope["base_ref"]), ("affected", "refs/remotes/origin/feat-cmux-next"))
            # A branch off main still diffs against main.
            subprocess.run(git + ["checkout", "-q", "--detach", "refs/remotes/origin/main"], check=True)
            commit("main-change.txt")
            self.assertEqual(verify.automatic_scope(repo, {})["base_ref"], "refs/remotes/origin/main")

    @_fork_case("AutomaticSelectionTests")
    def test_stale_remote_default_uses_full_recipe(self):
        with repo_fixture() as repo:
            subprocess.run(["git", "-C", str(repo), "symbolic-ref",
                            "refs/remotes/origin/HEAD", "refs/remotes/origin/missing"], check=True)
            self.assertEqual(verify.automatic_scope(repo, {})["mode"], "full_fallback")

    @_fork_case("AutomaticSelectionTests")
    def test_plain_command_selects_branch_edits_and_reports_base(self):
        with repo_fixture() as repo:
            (repo / "scripts/lint-feature-flags.py").write_text("print('policy ok')")
            AffectedChecksTests().commit(repo)
            self.remote_default(repo)
            (repo / "README.md").write_text("branch documentation")
            AffectedChecksTests().commit(repo)
            with patch.dict(os.environ, {"CI": "", "GITHUB_ACTIONS": ""}):
                result = cli(repo, "--receipt", "-")
            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads(result.stdout)
            self.assertEqual(data["evidence"]["automatic_selection"]["base_ref"], "refs/remotes/origin/main")
            self.assertEqual(data["evidence"]["affected_selection"]["paths"], ["README.md"])
            executions = {e["id"]: e for e in data["evidence"]["executions"]}
            self.assertEqual(executions["feature-flags"]["status"], "passed")
            self.assertEqual(executions["swift-syntax"]["status"], "skipped")

    @_fork_case("AutomaticSelectionTests")
    def test_plain_preview_selects_swift_without_running_compiler(self):
        with repo_fixture() as repo:
            self.remote_default(repo)
            (repo / "Sources").mkdir()
            (repo / "Sources/Changed.swift").write_text("not valid Swift")
            with patch.dict(os.environ, {"CI": "", "GITHUB_ACTIONS": ""}):
                result = cli(repo, "--list")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Sources/Changed.swift", result.stdout)
            self.assertIn("swift-syntax", result.stdout)
            self.assertNotIn("RUN ", result.stdout)

    @_fork_case("AutomaticSelectionTests")
    def test_preview_respects_explicit_check_and_swift_file_selection(self):
        with repo_fixture() as repo:
            self.remote_default(repo)
            (repo / "Example.swift").write_text("invalid Swift")
            result = cli(repo, "--only", "swift-syntax", "--swift", "Example.swift", "--list")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Example.swift", result.stdout)
            self.assertNotIn("xcstrings:", result.stdout)
            self.assertNotIn("RUN ", result.stdout)

    @_fork_case("AutomaticSelectionTests")
    def test_all_and_ci_preserve_full_recipe_and_explicit_selection_wins(self):
        with repo_fixture() as repo:
            self.remote_default(repo)
            for args, env in [(("--all", "--list"), {"CI": ""}),
                              (("--list",), {"GITHUB_ACTIONS": "true"})]:
                with patch.dict(os.environ, env):
                    result = cli(repo, *args)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("xcstrings:", result.stdout)
                self.assertIn("project-tests:", result.stdout)
            result = cli(repo, "--all", "--affected")
            self.assertEqual(result.returncode, 2)
            result = cli(repo, "--only", "feature-flags", "--receipt", "-")
            self.assertNotIn("automatic_selection", json.loads(result.stdout)["evidence"])


_FORK_CLASSES.update({"PreflightTests": PreflightTests, "SwiftSyntaxTests": SwiftSyntaxTests, "SwiftSelectionTests": SwiftSelectionTests, "AffectedChecksTests": AffectedChecksTests, "AutomaticSelectionTests": AutomaticSelectionTests})


if __name__ == "__main__":
    unittest.main()
