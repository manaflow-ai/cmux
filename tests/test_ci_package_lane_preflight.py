from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import os
import json
import importlib.util
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import unittest
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py


ROOT = Path(__file__).resolve().parents[1]
OUTCOMES = ROOT / 'scripts/ci/package-test-lane/swift_suite_outcomes.py'


class SuiteOutcomeSignalTests(unittest.TestCase):
    def test_only_recognized_completed_failures_are_reusable(self):
        spec = importlib.util.spec_from_file_location('swift_suite_outcomes', OUTCOMES)
        outcomes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(outcomes)
        for phase, code, log, expected in (
            ('compile', 1, 'Foo.swift:12:4: error: missing symbol', True),
            ('compile', 1, 'error: disk full', False),
            # 2026-11-27: 36 of 92 failed suite steps without a receipt were compile errors swift build prints in
            # color ("Foo.swift:6:15: \x1b[1;31merror:"); the plain regex never matched, so none wrote a receipt.
            ('compile', 1, '/w/Foo.swift:6:15: \x1b[1;31merror: \x1b[1;39mactor cannot conform\x1b[0;0m\nerror: Build failed', True),
            ('compile', 1, 'macro expansion #expect:1:1: \x1b[1;31merror: \x1b[1;39munable to type-check\x1b[0;0m\nerror: Build failed', True),
            ('compile', 1, '/w/shim.c:3:1: \x1b[0;1;31merror: \x1b[0munknown type name', True),
            # A build plugin that fails on one host (no Python 3.10 on a cloud Mac) says nothing about the commit.
            ('compile', 1, 'error: failed: PrebuildCommand(...)\nerror: DaemonWireTypesPlugin needs Python 3.10+\nerror: Build failed', False),
            # SwiftPM's echo of a failed prebuild command quotes the old inline script, error text and all, mid-line;
            # the commit's own compile error after it is still the commit's (bb23166636a, 2026-11-28).
            ('compile', 1, 'error: failed: PrebuildCommand(arguments: ["-c", "...\\necho \\"error: DaemonWireTypesPlugin needs Python 3.10+\\" >&2"])\n/w/Foo.swift:6:15: error: x\nerror: Build failed', True),
            ('compile', 1, '/w/Foo.swift:6:15: error: x\nerror: No space left on device', False),
            ('compile', 124, 'Foo.swift:12:4: error: missing symbol', False),
            ('discovery', 2, 'no discovered test matches MissingSuite', True),
            ('discovery', 1, 'process crashed', False),
            ('assertion', 1, '✘ Test run with 1 test failed after 1 second.', True),
            ('assertion', 133, '✘ Test run with 1 test failed after 1 second.', False),
            ('assertion', 1, '◇ Test run started.\nfatal error', False),
        ):
            with self.subTest(phase=phase, code=code, log=log):
                self.assertEqual(outcomes.eligible_failure(phase, code, log), expected)

FAKE_SWIFT = """#!/bin/bash
printf '%s\\n' "$*" >> "$FAKE_SWIFT_CALLS"
case "$1 ${2:-}" in
  '--version '*) echo "${FAKE_SWIFT_TOOLCHAIN:-Swift version 6.3 (test toolchain)}"; exit 0 ;;
  'package resolve') exit 0 ;;
  'test list')
    printf '%s\\n' "${FAKE_DISCOVERY_OUTPUT:-PkgTests.FastSuite/check()
PkgTests.LongSuite/check()}"
    exit "${FAKE_DISCOVERY_STATUS:-0}" ;;
esac
if [ "$1" = build ]; then
  if [ "${FAKE_BUILD_STATUS:-0}" != 0 ]; then
    if [ -n "${FAKE_BUILD_COLOR:-}" ]; then
      printf 'Fixture.swift:1:1: \033[1;31merror: \033[1;39mcannot find symbol\033[0;0m\nerror: Build failed\n'
    else
      echo 'Fixture.swift:1:1: error: cannot find symbol'
    fi
    exit "$FAKE_BUILD_STATUS"
  fi
  echo 'Build complete!'
  exit 0
fi
if [ "${FAKE_TEST_FAILURE:-0}" = 1 ]; then
  echo '✘ Test run with 1 test failed after 0.001 seconds with 1 issue.'
  exit 1
fi
echo '✔ Test run with 1 test in 1 suite passed after 0.001 seconds.'
"""


class PackageLanePreflightTests(unittest.TestCase):
    def setUp(self):
        self.scratch = Path(tempfile.mkdtemp(prefix='suite-preflight-'))
        self.addCleanup(shutil.rmtree, self.scratch)
        self.repo = self.scratch / 'repo'
        (self.repo / 'scripts').mkdir(parents=True)
        (self.repo / 'scripts/ci').symlink_to(ROOT / 'scripts/ci')
        package = self.repo / 'Packages/macOS/Fixture'
        package.mkdir(parents=True)
        (package / 'Package.swift').write_text('// swift-tools-version: 6.0\n')
        binaries = self.scratch / 'bin'
        binaries.mkdir()
        (binaries / 'swift').write_text(FAKE_SWIFT)
        sdk = self.scratch / 'MacOSX.sdk'
        sdk.mkdir()
        (binaries / 'xcrun').write_text(f'#!/bin/bash\nprintf "%s\\n" "{sdk}"\n')
        (binaries / 'xcodebuild').write_text('#!/bin/bash\nprintf "Xcode 26.6\\nBuild version fixture1\\n"\n')
        (binaries / 'swift').chmod(0o755)
        (binaries / 'xcrun').chmod(0o755)
        (binaries / 'xcodebuild').chmod(0o755)
        self.calls = self.scratch / 'swift.calls'
        self.env = {
            'PATH': str(binaries) + os.pathsep + os.environ['PATH'],
            'HOME': str(self.scratch),
            'RUNNER_TEMP': str(self.scratch),
            'DEVELOPER_DIR': '/Applications/Xcode_26.6.app/Contents/Developer',
            'CMUX_PACKAGE_LANE_TEST_OS': 'Darwin',
            'FAKE_SWIFT_CALLS': str(self.calls),
            'PYTHONDONTWRITEBYTECODE': '1',
        }
        self.history = []
        self.receipt = self.scratch / 'failure.json'

    def invoke(self, filters='FastSuite,LongSuite', cwd=None, **environment):
        return subprocess.run(
            ['bash', 'scripts/ci/package-test-lane.sh', 'suite', 'Packages/macOS/Fixture', filters],
            cwd=cwd or self.repo, env={**self.env, **environment}, capture_output=True, text=True, timeout=30,
            stdin=subprocess.DEVNULL,
        )

    def executions(self):
        return [line for line in self.calls.read_text().splitlines()
                if line.startswith('test ') and not line.startswith('test list ')]

    def enable_failure_cache(self):
        owner = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.end_headers()
                self.wfile.write(json.dumps({'jobs': owner.history, 'has_more': False}).encode())

            def log_message(self, *arguments):
                pass

        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.env.update({
            'CMUX_CI_CONTROLLER': f'http://127.0.0.1:{server.server_port}',
            'CMUX_CI_SUITE_FAILURE_CONTEXT': 'c' * 64,
            'CMUX_CI_SUITE_FAILURE_REF': 'a' * 40,
            'CMUX_CI_SUITE_FAILURE_REPO': 'manaflow-ai/cmux',
            'CMUX_CI_SUITE_FAILURE_FILE': str(self.receipt),
        })

    def publish_failure(self, age_hours=0):
        if not self.receipt.exists():
            return
        receipt = json.loads(self.receipt.read_text())
        receipt['context'] = self.env['CMUX_CI_SUITE_FAILURE_CONTEXT']
        receipt['reported_at'] = (datetime.now(timezone.utc) - timedelta(hours=age_hours)).isoformat()
        self.history = [{
            'id': 'original-failed-job', 'kind': 'ci-step',
            'state': 'done' if receipt['exit_code'] == 0 else 'failed',
            'ref': self.env['CMUX_CI_SUITE_FAILURE_REF'],
            'script': 'scripts/ci/package-test-lane.sh',
            'exit_code': receipt['exit_code'], 'suite_result': receipt,
        }]

    def builds(self):
        return [line for line in self.calls.read_text().splitlines() if line.startswith('build ')]

    def test_compile_failure_starts_no_suites(self):
        result = self.invoke(FAKE_BUILD_STATUS='1')
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.executions(), [])

    def test_missing_named_filter_fails_before_any_suite_runs(self):
        result = self.invoke('MissingSuite,LongSuite')
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.executions(), [])
        self.assertIn('MissingSuite', result.stdout + result.stderr)

    def test_discovery_process_failure_starts_no_suites(self):
        result = self.invoke(FAKE_DISCOVERY_STATUS='17')
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.executions(), [])

    def test_empty_discovery_starts_no_suites(self):
        result = self.invoke(FAKE_DISCOVERY_OUTPUT=' ')
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.executions(), [])

    def test_valid_filters_still_execute_after_one_discovery(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.calls.read_text().splitlines()
        listings = [line for line in calls if line.startswith('test list ')]
        self.assertEqual(len(listings), 1, calls)
        self.assertEqual(len(self.executions()), 2, calls)
        self.assertLess(calls.index(listings[0]), calls.index(self.executions()[0]))

    def test_identical_compile_failure_stays_red_without_another_build(self):
        self.enable_failure_cache()
        first = self.invoke(FAKE_BUILD_STATUS='1')
        self.publish_failure()
        second = self.invoke(FAKE_BUILD_STATUS='1')
        self.assertEqual((first.returncode, second.returncode), (1, 1))
        self.assertEqual(len(self.builds()), 1, self.calls.read_text())
        self.assertEqual(json.loads(self.receipt.read_text())['reused_from'], 'original-failed-job')

    def test_a_colored_compile_error_writes_a_receipt_and_stays_red(self):
        self.enable_failure_cache()
        first = self.invoke(FAKE_BUILD_STATUS='1', FAKE_BUILD_COLOR='1')
        self.assertEqual(json.loads(self.receipt.read_text())['phase'], 'compile', first.stdout + first.stderr)
        self.publish_failure()
        self.assertEqual(self.invoke(FAKE_BUILD_STATUS='1', FAKE_BUILD_COLOR='1').returncode, 1)
        self.assertEqual(len(self.builds()), 1, self.calls.read_text())

    def test_a_step_limited_to_compile_and_discovery_writes_no_assertion_receipt(self):
        # A GUI, display or artifact step (the worker names its phases): its compile failure is the commit's,
        # a test failure may be its display's.
        self.enable_failure_cache()
        limited = dict(CMUX_CI_SUITE_FAILURE_PHASES='compile,discovery')
        self.assertEqual(self.invoke(FAKE_TEST_FAILURE='1', **limited).returncode, 1)
        self.assertFalse(self.receipt.exists())
        self.assertEqual(self.invoke(FAKE_BUILD_STATUS='1', **limited).returncode, 1)
        self.assertEqual(json.loads(self.receipt.read_text())['phase'], 'compile')

    def test_identical_assertion_failure_stays_red_without_rerunning_suites(self):
        self.enable_failure_cache()
        first = self.invoke(FAKE_TEST_FAILURE='1')
        self.publish_failure()
        second = self.invoke(FAKE_TEST_FAILURE='1')
        self.assertEqual((first.returncode, second.returncode), (1, 1))
        self.assertEqual(len(self.builds()), 1)
        self.assertEqual(len(self.executions()), 2)

    def test_source_toolchain_filter_and_retest_invalidate_failure_reuse(self):
        self.enable_failure_cache()
        self.invoke(FAKE_BUILD_STATUS='1')
        self.publish_failure()
        cases = (
            ('FastSuite,LongSuite', {'CMUX_CI_SUITE_FAILURE_REF': 'b' * 40}),
            ('FastSuite,LongSuite', {'FAKE_SWIFT_TOOLCHAIN': 'Swift version 6.4 (other toolchain)'}),
            ('FastSuite,LongSuite', {'CMUX_CI_SUITE_FAILURE_CONTEXT': 'd' * 64}),
            ('FastSuite,LongSuite', {'CMUX_SWIFT_RETRY_FAILED': '1'}),
            ('FastSuite,LongSuite', {'CMUX_SWIFT_SUITE_CONFIGURATION': 'release'}),
            ('LongSuite', {}),
        )

        prepared = []
        for index, (filters, environment) in enumerate(cases):
            repo_i = self.scratch / f'repo-{index}'
            (repo_i / 'scripts').mkdir(parents=True)
            (repo_i / 'scripts/ci').symlink_to(ROOT / 'scripts/ci')
            pkg_i = repo_i / 'Packages/macOS/Fixture'
            pkg_i.mkdir(parents=True)
            (pkg_i / 'Package.swift').write_text('// swift-tools-version: 6.0\n')
            calls_file = self.scratch / f'swift.calls.{index}'
            receipt_file = self.scratch / f'failure.{index}.json'
            runner_temp = self.scratch / f'runner-temp-{index}'
            runner_temp.mkdir()
            prepared.append((repo_i, filters, environment, calls_file, receipt_file, runner_temp))

        def run_case(item):
            repo_i, filters, environment, calls_file, receipt_file, runner_temp = item
            result = self.invoke(
                filters,
                cwd=repo_i,
                FAKE_BUILD_STATUS='1',
                FAKE_SWIFT_CALLS=str(calls_file),
                CMUX_CI_SUITE_FAILURE_FILE=str(receipt_file),
                HOME=str(runner_temp),
                RUNNER_TEMP=str(runner_temp),
                **environment,
            )
            builds = [line for line in calls_file.read_text().splitlines() if line.startswith('build ')]
            return filters, environment, result, len(builds)

        with ThreadPoolExecutor(max_workers=len(prepared)) as pool:
            outcomes = list(pool.map(run_case, prepared))
        for filters, environment, result, build_count in outcomes:
            with self.subTest(filters=filters, environment=environment):
                self.assertEqual(result.returncode, 1)
                self.assertEqual(build_count, 1)

    def test_expired_or_reused_failures_do_not_keep_extending_the_cache(self):
        self.enable_failure_cache()
        self.invoke(FAKE_BUILD_STATUS='1')
        self.publish_failure(age_hours=25)
        self.invoke(FAKE_BUILD_STATUS='1')
        self.assertEqual(len(self.builds()), 2)
        self.publish_failure()
        if self.history:
            self.history[0]['suite_result']['reused_from'] = 'an-older-job'
        self.invoke(FAKE_BUILD_STATUS='1')
        self.assertEqual(len(self.builds()), 3)

    def test_timeout_is_never_a_cached_compile_failure(self):
        self.enable_failure_cache()
        self.assertEqual(self.invoke(FAKE_BUILD_STATUS='124').returncode, 124)
        self.assertFalse(self.receipt.exists())
        self.publish_failure()
        self.assertEqual(self.invoke(FAKE_BUILD_STATUS='124').returncode, 124)
        self.assertEqual(len(self.builds()), 2)

    def test_successful_explicit_retest_invalidates_the_older_failure(self):
        self.enable_failure_cache()
        self.invoke(FAKE_BUILD_STATUS='1')
        self.publish_failure()
        older = list(self.history)
        self.assertEqual(self.invoke(CMUX_SWIFT_RETRY_FAILED='1').returncode, 0)
        self.publish_failure()
        self.history[0]['id'] = 'successful-retest'
        self.history.extend(older)
        self.assertEqual(self.invoke(FAKE_BUILD_STATUS='1').returncode, 1)
        self.assertEqual(len(self.builds()), 3)

    def test_newer_equivalent_unclassified_result_prevents_stale_failure_reuse(self):
        self.enable_failure_cache()
        self.invoke(FAKE_BUILD_STATUS='1')
        self.publish_failure()
        self.history.insert(0, {
            'id': 'older-worker-retest', 'kind': 'ci-step', 'state': 'done',
            'ref': self.env['CMUX_CI_SUITE_FAILURE_REF'],
            'script': 'scripts/ci/package-test-lane.sh',
            'suite_request_context': self.env['CMUX_CI_SUITE_FAILURE_CONTEXT'],
            'updated_at': datetime.now(timezone.utc).isoformat(),
        })
        self.invoke(FAKE_BUILD_STATUS='1')
        self.assertEqual(len(self.builds()), 2)




def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_CI_PACKAGE_LANE_PREFLIGHT_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    setup_mod = globals().get("setUpModule")
    teardown_mod = globals().get("tearDownModule")
    if callable(setup_mod):
        setup_mod()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        ctx = _mp.get_context("fork")
        with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        if callable(teardown_mod):
            teardown_mod()
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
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
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
