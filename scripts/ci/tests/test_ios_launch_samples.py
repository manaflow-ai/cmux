"""Regression: XCTest succeeds but console export is empty; use retained samples."""

import concurrent.futures
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "ios_launch_samples.py"
spec = importlib.util.spec_from_file_location("samples", SCRIPT)
samples = importlib.util.module_from_spec(spec)
spec.loader.exec_module(samples)


def line(flow="chat", phase="warm", **values):
    return "LAUNCHTTI " + json.dumps(dict(flow=flow, phase=phase, list_ms=10, open_ms=2, tti_ms=12, **values)) + "\n"


class SamplesTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.out = Path(self.temp.name)
        (self.out / "ui-console.txt").touch()

    def attach(self, prefix, text):
        folder = self.out / (prefix + "-attachments")
        folder.mkdir(parents=True, exist_ok=True)
        # xcresulttool may use a UUID instead of the attachment's display name.
        (folder / "arbitrary-uuid.txt").write_text(text)

    def run_collector(self, *suites, via_subprocess=False):
        argv = [str(SCRIPT), str(self.out), "--suites", *suites]
        if via_subprocess:
            return subprocess.run([sys.executable, *argv], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        out = io.StringIO()
        err = io.StringIO()
        with mock.patch.object(sys, "argv", argv), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = samples.main()
        return subprocess.CompletedProcess([sys.executable, *argv], code, out.getvalue(), err.getvalue())

    def test_suite_summary_survives_empty_arrays_under_nounset(self):
        # Execute the runner's actual statement: a crash here prevents evidence.zip.
        runner = SCRIPT.with_name("cmux-next-ios-sim.sh").read_text()
        summary = next(row for row in runner.splitlines() if 'note "- UI tests ' in row)
        bash = os.environ.get("CMUX_TEST_BASH", "bash")
        combos = ((False, False), (True, False), (False, True), (True, True))
        def _run_combo(combo):
            warm, cold = combo
            setup = '''set -euo pipefail
note() { printf '%s\\n' "$1"; }
out=$1
ui_status=0 ui_action=test ui_seconds=1 t0=$SECONDS
ui_suites=() ui_cold=()
'''
            if warm:
                setup += 'ui_suites=("LaunchTTIUITests/testChatOpenWarm")\n'
            if cold:
                setup += 'ui_cold=("LaunchTTIColdUITests/testChatOpenCold")\n'
            return warm, cold, subprocess.run([bash, "-c", setup + summary, "summary", str(self.out)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
            results = list(ex.map(_run_combo, combos))
        for warm, cold, result in results:
            with self.subTest(warm=warm, cold=cold):
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("exit 0", result.stdout)
                self.assertEqual("LaunchTTIUITests/testChatOpenWarm" in result.stdout, warm)
                self.assertEqual("LaunchTTIColdUITests/testChatOpenCold" in result.stdout, cold)

    def test_empty_console_uses_attachments_without_double_counting(self):
        self.attach("ui", line() * 10)
        (self.out / "ui-console.txt").write_text(line() * 10)
        result = self.run_collector("-only-testing:CmuxMobileAppUITests/LaunchTTIUITests/testChatOpenWarm", via_subprocess=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len((self.out / "launch-tti.jsonl").read_text().splitlines()), 10)
        (self.out / "ui-console.txt").write_text("")
        self.assertEqual(len(samples.collect(self.out)), 10)

    def test_cold_bundles_and_legacy_stdout(self):
        (self.out / "ui-console.txt").write_text(line() * 10)
        for n in range(10):
            self.attach(f"ui-cold/testTerminalInputCold-{n}", line("terminal", "cold", echo_ms=0))
            (self.out / f"ui-cold/testTerminalInputCold-{n}-console.txt").touch()
        result = self.run_collector("LaunchTTIUITests/testChatOpenWarm", "LaunchTTIColdUITests/testTerminalInputCold")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(samples.collect(self.out)), 20)

    def test_missing_or_partial_samples_fail(self):
        for n in (0, 9):
            with self.subTest(n=n):
                (self.out / "ui-console.txt").write_text(line() * n)
                result = self.run_collector("LaunchTTIUITests/testChatOpenWarm")
                self.assertEqual(result.returncode, 1)
                self.assertIn(f"expected 10 samples, got {n}", (self.out / "launch-tti-error.txt").read_text())

    def test_invalid_measurement_fails(self):
        self.attach("ui", line("terminal", echo_ms=float("nan")))
        result = self.run_collector("LaunchTTIUITests")
        self.assertEqual(result.returncode, 1)
        self.assertIn("invalid echo_ms", result.stderr)

    def test_other_ui_suites_need_no_launch_samples(self):
        result = self.run_collector("SomeOtherUITests")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_suite_counts_and_skipped_inherited_methods(self):
        self.assertEqual(samples.expected_counts(["LaunchTTIUITests", "LaunchTTIColdUITests"], 3),
                         {("chat", "warm"): 10, ("terminal", "warm"): 10, ("chat", "cold"): 3, ("terminal", "cold"): 3})
        self.assertEqual(samples.expected_counts(["LaunchTTIColdUITests/testChatOpenWarm"], 3), {})


def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _run_parallel_main():
    import multiprocessing as mp  # noqa: PLC0415
    if (
        len(sys.argv) > 1
        or os.environ.get("TEST_IOS_LAUNCH_SAMPLES_SERIAL") == "1"
        or sys.platform == "win32"
        or "fork" not in mp.get_all_start_methods()
    ):
        return False
    loader = unittest.defaultTestLoader
    items = [(SamplesTests.__name__, m) for m in loader.getTestCaseNames(SamplesTests)]
    workers = min(len(items), os.cpu_count() or 1, 4)
    if workers <= 1:
        return False
    t0 = time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    sys.stderr.write(f"OK{suffix}\n")
    return True


if __name__ == "__main__":
    if not _run_parallel_main():
        unittest.main()
