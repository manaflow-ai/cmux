#!/usr/bin/env python3
"""The cmux.app upload marker must follow Apple's receipt, not the step's exit.

ios-appstore-upload.yml skips a scheduled poll when a completed run for the
same main SHA left a `cmux-app-testflight-upload` artifact: the marker says
"Apple already has this revision", and the next poll only retries group
assignment. The two steps that write and retain that marker ran only on
success, so a failure after App Store Connect had accepted the IPA (issue
#13690: an unbound array in the notes step, after "uploaded": true) left no
marker. Every hourly poll then archived and uploaded the same revision again.

These tests run the marker step's own script against a fake runner directory,
with and without an upload receipt, and check that both steps are allowed to
run after the upload step fails.
"""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml
import multiprocessing
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/ios-appstore-upload.yml"
RECORD = "Record completed upload before group assignment"
RETAIN = "Retain completed upload for assignment retries"
APP_ID = "6783338052"
RECEIPT = {"uploadId": "41b619d5", "fileName": "cmux-resigned.ipa", "uploaded": True}


def upload_steps():
    workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    return workflow["jobs"]["upload"]["steps"]


def step(name):
    for candidate in upload_steps():
        if candidate.get("name") == name:
            return candidate
    raise AssertionError(f"missing step {name!r}")


def runs_after_a_failed_step(condition):
    # GitHub skips a step after a failure unless its condition carries a
    # status function that allows it.
    return any(fn in str(condition or "") for fn in ("always()", "failure()", "!cancelled()"))


class UploadMarkerTests(unittest.TestCase):
    def record(self, outcome, receipt=None, build_number_file="20260922133206", output_build=""):
        """Run the marker step's script; return (GITHUB_OUTPUT dict, marker or None)."""
        record = step(RECORD)
        with tempfile.TemporaryDirectory() as directory:
            temp = Path(directory)
            upload_dir = temp / "cmux-ios-upload"
            upload_dir.mkdir()
            if receipt is not None:
                (upload_dir / "upload.log").write_text(receipt, encoding="utf-8")
            if build_number_file is not None:
                (temp / "cmux-final-build-number.txt").write_text(
                    build_number_file + "\n", encoding="utf-8"
                )
            output = temp / "github_output"
            output.touch()
            env = {
                **os.environ,
                "RUNNER_TEMP": str(temp),
                "GITHUB_OUTPUT": str(output),
                "GITHUB_SHA": "head-sha",
            }
            for key, value in (record.get("env") or {}).items():
                value = str(value)
                value = value.replace("${{ runner.temp }}", str(temp))
                value = value.replace("${{ steps.upload.outcome }}", outcome)
                value = value.replace("${{ steps.upload.outputs.final_build_number }}", output_build)
                env[key] = value
            result = subprocess.run(
                ["bash", "-e", "-c", record["run"]], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            outputs = dict(
                line.split("=", 1) for line in output.read_text().splitlines() if "=" in line
            )
            marker_path = temp / "cmux-app-upload-marker" / "upload.json"
            marker = json.loads(marker_path.read_text()) if marker_path.exists() else None
            return outputs, marker

    def test_marker_steps_run_after_a_failed_upload_step(self):
        self.assertTrue(runs_after_a_failed_step(step(RECORD).get("if")), step(RECORD).get("if"))
        retain = str(step(RETAIN).get("if") or "")
        self.assertTrue(runs_after_a_failed_step(retain), retain)
        # Retention follows what the record step decided, so a failure before
        # Apple accepted anything never publishes a marker.
        self.assertIn("steps.record_upload.outputs.recorded == 'true'", retain)
        self.assertEqual(step(RECORD).get("id"), "record_upload")

    def test_failure_after_the_receipt_records_the_upload(self):
        outputs, marker = self.record("failure", receipt=json.dumps(RECEIPT) + "\n")
        self.assertEqual(outputs.get("recorded"), "true")
        self.assertEqual(
            marker, {"sha": "head-sha", "app_id": APP_ID, "build_number": "20260922133206"}
        )

    def test_receipt_among_other_log_lines_is_found(self):
        log = "Uploading cmux-resigned.ipa (53037920 bytes)\n" + json.dumps(RECEIPT, indent=2) + "\n"
        outputs, marker = self.record("failure", receipt=log)
        self.assertEqual(outputs.get("recorded"), "true")
        self.assertEqual(marker["build_number"], "20260922133206")

    def test_failure_before_the_receipt_records_nothing(self):
        # upload-testflight.sh writes the build number file before archiving,
        # so the file alone must never produce a marker.
        for receipt in (None, "", "error: export failed\n", json.dumps({**RECEIPT, "uploaded": False})):
            with self.subTest(receipt=receipt):
                outputs, marker = self.record("failure", receipt=receipt)
                self.assertNotEqual(outputs.get("recorded"), "true")
                self.assertIsNone(marker)

    def test_receipt_without_a_numeric_build_number_records_nothing(self):
        for build_number in (None, "", "unknown"):
            with self.subTest(build_number=build_number):
                outputs, marker = self.record(
                    "failure", receipt=json.dumps(RECEIPT), build_number_file=build_number
                )
                self.assertNotEqual(outputs.get("recorded"), "true")
                self.assertIsNone(marker)

    def test_successful_upload_still_records(self):
        outputs, marker = self.record(
            "success", receipt=json.dumps(RECEIPT), output_build="20260922133206"
        )
        self.assertEqual(outputs.get("recorded"), "true")
        self.assertEqual(marker["build_number"], "20260922133206")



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
        and os.environ.get('TEST_IOS_APPSTORE_UPLOAD_MARKER_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
