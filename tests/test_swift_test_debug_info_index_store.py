#!/usr/bin/env python3
"""Hermetic tests for scripts/ci/swift-test-debug-info.sh index-store and debug-info flags."""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/swift-test-debug-info.sh"


class SwiftTestDebugInfoTests(unittest.TestCase):
    def source_args(self, os_name: str = "Darwin", **env_overrides: str) -> subprocess.CompletedProcess[str]:
        """Source the script with `uname -s` answering os_name, so the result does not depend on the test host."""
        shim = tempfile.TemporaryDirectory()
        self.addCleanup(shim.cleanup)
        uname = Path(shim.name) / "uname"
        uname.write_text(f"#!/bin/sh\necho {os_name}\n")
        uname.chmod(0o755)
        env = dict(os.environ)
        for key in (
            "CMUX_SWIFT_TEST_DEBUG_INFO",
            "CMUX_SWIFT_TEST_INDEX_STORE",
            "CMUX_SWIFT_SANITIZE",
            "CMUX_CI_CPU_BUDGET",
        ):
            env.pop(key, None)
        env.update(env_overrides)
        env["PATH"] = f"{shim.name}{os.pathsep}{env.get('PATH', '')}"
        return subprocess.run(
            [
                "bash",
                "-c",
                f'source "{SCRIPT}" && printf "%s\\n" "${{swift_test_debug_info_args[@]}}"',
            ],
            env=env,
            capture_output=True,
            text=True, stdin=subprocess.DEVNULL,
        )

    def test_daemon_build_and_both_skip_build_runs_share_the_policy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ci = root / "scripts/ci"
            ci.mkdir(parents=True)
            (root / "Packages/macOS/CmuxNext").mkdir(parents=True)
            (ci / SCRIPT.name).write_bytes(SCRIPT.read_bytes())
            calls = root / "calls"
            # Intercept the timeout boundary. No compiler, daemon, network or host cleanup.
            for path, body in (
                (root / "git", 'if [ "$1" = rev-parse ]; then echo "$PWD"; fi'),
                (root / "uname", "echo Darwin"),
                (root / "pkill", "exit 0"),
                (root / "launchctl", "exit 1"),
                (ci / "swiftpm-build-cap.sh", "exit 0"),
                (ci / "timeout.sh", 'shift 2; echo "$*" >> "$CALLS"'),
            ):
                path.write_text("#!/bin/sh\n" + body + "\n")
                path.chmod(0o755)
            env = {"PATH": f"{root}:{os.environ['PATH']}", "CALLS": str(calls), "RUNNER_TEMP": tmp,
                   "CMUX_CI_CPU_BUDGET": "3"}
            script = ROOT / "scripts/ci/cmux-next-steps/daemon-test-fleet-step.sh"
            for overrides, flags in [
                ({}, ["-debug-info-format", "none", "--disable-index-store", "--jobs", "3"]),
                ({"CMUX_SWIFT_SANITIZE": "address", "CMUX_SWIFT_TEST_INDEX_STORE": "auto",
                  "CMUX_CI_CPU_BUDGET": ""}, []),
            ]:
                calls.write_text("")
                result = subprocess.run(["bash", str(script)], cwd=root, env={**env, **overrides},
                                        capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL)
                self.assertEqual(result.returncode, 0, result.stderr)
                commands = [line.split() for line in calls.read_text().splitlines()]
                builds = [cmd for cmd in commands if cmd[:2] == ["swift", "build"]]
                self.assertEqual(builds, [["swift", "build", "--build-tests", *flags]])
                runs = [cmd for cmd in commands if cmd[0].endswith("swift-test-with-hang-sampler.sh")]
                self.assertEqual(len(runs), 2)
                for cmd in runs:
                    self.assertEqual(cmd[1:cmd.index("--skip-build")], flags)

    def test_bash_syntax_valid(self) -> None:
        res = subprocess.run(["bash", "-n", str(SCRIPT)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_defaults_disable_debug_info_and_index_store(self) -> None:
        res = self.source_args()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.splitlines(), ["-debug-info-format", "none", "--disable-index-store"])

    def test_index_store_on_and_auto(self) -> None:
        res_on = self.source_args(CMUX_SWIFT_TEST_INDEX_STORE="on")
        self.assertEqual(res_on.returncode, 0, res_on.stderr)
        self.assertEqual(res_on.stdout.splitlines(), ["-debug-info-format", "none", "--enable-index-store"])

        res_auto = self.source_args(CMUX_SWIFT_TEST_INDEX_STORE="auto")
        self.assertEqual(res_auto.returncode, 0, res_auto.stderr)
        self.assertEqual(res_auto.stdout.splitlines(), ["-debug-info-format", "none"])

    def test_invalid_index_store_returns_2(self) -> None:
        res = self.source_args(CMUX_SWIFT_TEST_INDEX_STORE="bogus")
        self.assertEqual(res.returncode, 2)
        self.assertIn("CMUX_SWIFT_TEST_INDEX_STORE", res.stderr)

    def test_sanitizer_keeps_dwarf_but_disables_index_store_by_default(self) -> None:
        res = self.source_args(CMUX_SWIFT_SANITIZE="thread")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.splitlines(), ["--disable-index-store"])

    def test_linux_default_keeps_swiftpm_index_store(self) -> None:
        # SwiftPM on Linux finds XCTest tests through the index store; with --disable-index-store every
        # `swift build --build-tests` of a package with XCTest tests fails "index store path does not exist"
        # (cmux Swift packages on Linux, run 48973522881, after cmux-infra#6194).
        res = self.source_args(os_name="Linux")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.splitlines(), ["-debug-info-format", "none"])

    def test_linux_explicit_index_store_values_still_apply(self) -> None:
        res_off = self.source_args(os_name="Linux", CMUX_SWIFT_TEST_INDEX_STORE="off")
        self.assertEqual(res_off.returncode, 0, res_off.stderr)
        self.assertEqual(res_off.stdout.splitlines(), ["-debug-info-format", "none", "--disable-index-store"])
        res_on = self.source_args(os_name="Linux", CMUX_SWIFT_TEST_INDEX_STORE="on")
        self.assertEqual(res_on.stdout.splitlines(), ["-debug-info-format", "none", "--enable-index-store"])

    def test_cpu_budget_appends_jobs(self) -> None:
        res = self.source_args(CMUX_CI_CPU_BUDGET="6")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(
            res.stdout.splitlines(),
            ["-debug-info-format", "none", "--disable-index-store", "--jobs", "6"],
        )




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
        or _os.environ.get("CMUX_TEST_SWIFT_TEST_DEBUG_INFO_INDEX_STORE_SERIAL") == "1"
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
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    ctx = _mp.get_context("fork")
    with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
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
