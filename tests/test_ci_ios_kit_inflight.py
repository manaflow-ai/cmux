#!/usr/bin/env python3
"""A killed ios-kit simulator run names the test in flight and keeps its result bundle.

test-category: guard why=run 49538421995's ios-kit step ended "Test crashed with signal term" with xcodebuild -quiet
and nothing uploaded, so no log said which test was running and the result bundle went with the runner

ci/ios_kit_inflight.py stamps xcodebuild's output with seconds (`stamp`) and, from that log, prints each test
that started and never ended (`report`). This checks both on xcodebuild's own line shapes, end to end through a fake
xcodebuild that is sent TERM while a test runs, and that the ios-kit step and both ios workflows use them.

    python3 tests/test_ci_ios_kit_inflight.py
"""

from __future__ import annotations

import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "ci/ios_kit_inflight.py"
ERROR = "::error title=ios-kit test in flight::"


def run(*args: str, stdin: str = "") -> subprocess.CompletedProcess[str]:
    if not SCRIPT.exists():
        raise AssertionError(f"{SCRIPT.relative_to(ROOT)} is missing: nothing names the test in flight")
    return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], input=stdin, capture_output=True, text=True,
                          check=False, timeout=60)


def report(log: str) -> str:
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp, "xcodebuild.log")
        path.write_text(log)
        done = run("report", str(path))
        assert done.returncode == 0, done.stderr
        return done.stdout


class ReportTest(unittest.TestCase):
    def test_a_signal_term_names_the_tests_that_had_started_and_not_ended(self) -> None:
        out = report("0\tTest Suite 'All tests' started\n"
                     "3\tTest case 'AOK.passes()' started on 'Clone 1 of iPhone 17 - xctest (1)'\n"
                     "4\tTest case 'AOK.passes()' passed on 'Clone 1 of iPhone 17 - xctest (1)' (0.4 seconds)\n"
                     "5\tTest case 'BHang.hangs()' started on 'Clone 1 of iPhone 17 - xctest (1)'\n"
                     "9\tTest case 'CSlow.waits()' started on 'Clone 2 of iPhone 17 - xctest (2)'\n"
                     "70\tTest case 'CSlow.waits()' failed on 'Clone 2 of iPhone 17 - xctest (2)' (Test crashed with signal term.)\n"
                     "71\tTest case 'BHang.hangs()' failed on 'Clone 1' (signal term)\n")
        lines = [line for line in out.splitlines() if line.startswith(ERROR)]
        self.assertEqual(len(lines), 2, out)
        self.assertIn("BHang.hangs() started at 5 s", lines[0])
        self.assertIn("CSlow.waits() started at 9 s", lines[1])
        self.assertIn("at 70 s", lines[1])
        self.assertIn("61 s in", lines[1])
        self.assertNotIn("AOK", out)

    def test_output_that_just_stops_names_what_was_running_at_its_last_line(self) -> None:
        out = report("1\tTest Case '-[KitTests.FooTests testA]' started.\n"
                     "2\tTest Case '-[KitTests.FooTests testA]' passed (0.1 seconds).\n"
                     "2\tTest Case '-[KitTests.FooTests testB]' started.\n"
                     "40\tsome log line\n")
        self.assertIn(f"{ERROR}-[KitTests.FooTests testB] started at 2 s, still running when its output ended (38 s in)",
                      out)
        self.assertNotIn("testA", out)

    def test_nothing_in_flight_says_so(self) -> None:
        out = report("1\tTest case 'A.a()' started on 'x'\n2\tTest case 'A.a()' passed on 'x' (1 seconds)\n")
        self.assertNotIn(ERROR, out)
        self.assertIn("no simulator test was in flight", out)

    def test_a_missing_log_is_no_error(self) -> None:
        done = run("report", "/nonexistent/xcodebuild.log")
        self.assertEqual(done.returncode, 0, done.stderr)


class StampTest(unittest.TestCase):
    def test_every_line_gets_its_seconds_and_a_last_partial_line_is_kept(self) -> None:
        done = run("stamp", stdin="one\ntwo\nthree")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual([line.split("\t", 1) for line in done.stdout.splitlines()],
                         [["0", "one"], ["0", "two"], ["0", "three"]])

    def test_a_killed_run_names_its_test_from_the_live_log(self) -> None:
        # A fake xcodebuild prints one finished and one started test, then hangs; the step's pipe (stamp) and its TERM
        # trap (report) are what the ios-kit step runs.
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp, "xcodebuild.log")
            body = (f"report() {{ python3 -I {SCRIPT} report {log}; }}\n"
                    "trap 'report; exit 143' TERM\n"
                    "{ echo \"Test case 'K.ok()' started on 'c'\"; echo \"Test case 'K.ok()' passed on 'c' (0 seconds)\";"
                    "  echo \"Test case 'K.hangs()' started on 'c'\"; sleep 300; } 2>&1 |"
                    f"  python3 -I {SCRIPT} stamp > {log} &\n"
                    "wait $!\n")
            proc = subprocess.Popen(["bash", "-c", body], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                    start_new_session=True)
            for _ in range(100):
                if "K.hangs()" in (log.read_text() if log.exists() else ""):
                    break
                time.sleep(0.1)
            os.kill(proc.pid, signal.SIGTERM)
            proc.wait(timeout=30)
            try:  # the fake xcodebuild's sleep outlives the trap and holds the pipes open
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            out, err = proc.communicate(timeout=30)
            self.assertEqual(proc.returncode, 143, err)
            self.assertIn(f"{ERROR}K.hangs() started at", out)
            self.assertNotIn("K.ok()", out)


class WiringTest(unittest.TestCase):
    def step(self) -> str:
        text = (ROOT / "ci/steps.toml").read_text()
        return text.split("[step.ios-kit]", 1)[1].split("\n[step.", 1)[0]

    def test_the_ios_kit_simulator_run_keeps_its_whole_output_and_names_the_test_in_flight(self) -> None:
        step = self.step()
        self.assertIn('"ci/ios_kit_inflight.py"', step)
        self.assertIn("ios_kit_inflight.py stamp", step)
        self.assertIn("ios_kit_inflight.py report", step)
        self.assertIn("trap ", step)
        self.assertIn("ios-sim.xcresult.zip", step)
        self.assertIn("ios-kit-evidence", step)
        # The simulator pass's xcodebuild test (the first) prints every test case; the measured-alone pass may stay quiet.
        first = step[step.index("xcodebuild test"):]
        first = first[:first.index("\n", first.index("-resultBundlePath"))]
        self.assertNotIn("-quiet", first)

    def test_both_ios_workflows_upload_the_evidence_when_the_job_fails_or_is_cancelled(self) -> None:
        for name in ("pr-pipeline.yml", "cmux-next-pr-pipeline-ios-batch.yml"):
            with self.subTest(workflow=name):
                text = (ROOT / ".github/workflows" / name).read_text()
                at = text.index("name: Upload the iOS simulator evidence")
                block = text[at:at + 600]
                self.assertIn("failure() || cancelled()", block)
                self.assertIn("ios-kit-evidence", block)


if __name__ == "__main__":
    unittest.main()
