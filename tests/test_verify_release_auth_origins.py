#!/usr/bin/env python3
"""scripts/ci/verify-release-auth-origins.py refuses an app that names a staging or local sign-in."""

import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
import multiprocessing
import threading
import time

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/verify-release-auth-origins.py"
STAGING = "https://cmux-staging.vercel.app"


class VerifyReleaseAuthOriginsTests(unittest.TestCase):
    def verify(self, values):
        """Runs the gate as the workflows do, on an app whose Info.plist holds `values`."""
        with tempfile.TemporaryDirectory() as root:
            app = Path(root) / "cmux.app"
            if values is not None:
                (app / "Contents").mkdir(parents=True)
                (app / "Contents/Info.plist").write_bytes(plistlib.dumps(values))
            return subprocess.run(
                [sys.executable, "-I", str(SCRIPT), str(app)], capture_output=True, text=True
            )

    def test_production_apps_pass(self):
        for values in (
            {"CFBundleIdentifier": "com.cmuxterm.app"},
            {"LSEnvironment": {"CMUX_API_BASE_URL": "https://cmux.com"}},
            {"LSEnvironment": {"CMUX_AUTH_WWW_ORIGIN": "https://cmux.com/"}},
        ):
            with self.subTest(values=values):
                result = self.verify(values)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_staging_and_local_origins_are_refused(self):
        for values in (
            {"LSEnvironment": {"CMUX_AUTH_WWW_ORIGIN": STAGING}},
            {"LSEnvironment": {"CMUX_API_BASE_URL": "http://localhost:3777"}},
            {"LSEnvironment": {"CMUX_WWW_ORIGIN": "https://preview.example"}},
            {"CMUXNotes": STAGING},
        ):
            with self.subTest(values=values):
                self.assertEqual(self.verify(values).returncode, 1)

    def test_an_app_without_metadata_is_refused(self):
        self.assertEqual(self.verify(None).returncode, 1)

    def test_the_signed_app_checks_refuse_a_staging_app(self):
        """signed-app-checks.sh, which every NIGHTLY and RC build passes before it is published."""
        for origin, code in (("https://cmux.com", 0), (STAGING, 1)):
            with self.subTest(origin=origin), tempfile.TemporaryDirectory() as root:
                tree = Path(root)
                # The other checks read real binaries: stand-ins that pass.
                (tree / "scripts").mkdir()
                for name in ("verify-bundle-load-commands.sh", "verify-app-bundle-licenses.sh"):
                    (tree / "scripts" / name).write_text("#!/bin/sh\nexit 0\n")
                    (tree / "scripts" / name).chmod(0o755)
                contents = tree / "cmux.app/Contents"
                contents.mkdir(parents=True)
                (contents / "Info.plist").write_bytes(
                    plistlib.dumps({"LSEnvironment": {"CMUX_AUTH_WWW_ORIGIN": origin}})
                )
                result = subprocess.run(
                    ["bash", str(SCRIPT.with_name("signed-app-checks.sh")), "run", "cmux.app"],
                    cwd=tree, env={**os.environ, "RUNNER_TEMP": root},
                    capture_output=True, text=True,
                )
                self.assertEqual(result.returncode, code, result.stdout + result.stderr)
                self.assertEqual("failed: Verify release auth origins" in result.stdout, code == 1)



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
        and os.environ.get('TEST_VERIFY_RELEASE_AUTH_ORIGINS_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
