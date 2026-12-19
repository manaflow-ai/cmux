#!/usr/bin/env python3
"""scripts/ci/ios_kit_crash_report.py: what a crashed simulator test runner said.

A runner that traps fails every test it had not finished with one line ("Test crashed with signal trap"), and
`xcodebuild -quiet` prints nothing else: ios-kit steps 82f6d855d4fb to 25746a535b48 (2026-12-13) failed 311 to 366
CmuxMobileAgentChatTests that way and named neither the test nor the reason. The script prints the crash report's
message and crashed thread, and the runner's output around its fatal line.
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/ios_kit_crash_report.py"
spec = importlib.util.spec_from_file_location("ios_kit_crash_report", SCRIPT)
report = importlib.util.module_from_spec(spec)
spec.loader.exec_module(report)

IPS = {
    "exception": {"type": "EXC_BREAKPOINT", "signal": "SIGTRAP"},
    "asi": {"libswiftCore.dylib": ["Fatal error: Index out of range"]},
    "usedImages": [{"name": "CmuxMobileAgentChatTests"}],
    "threads": [
        {"id": 1, "frames": [{"imageIndex": 0, "symbol": "idle"}]},
        {"triggered": True, "queue": "com.apple.main-thread",
         "frames": [{"imageIndex": 0, "symbol": "aTest()", "sourceFile": "ATests.swift", "sourceLine": 12},
                    {"imageIndex": 0, "imageOffset": 16}]},
    ],
}


class CrashReportTest(unittest.TestCase):
    def run_main(self, *argv: str) -> str:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(report.main(["ios_kit_crash_report.py", *argv]), 0)
        return out.getvalue()

    def test_a_new_xctest_report_prints_its_message_and_crashed_thread(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "xctest-2026-12-13.ips").write_text(json.dumps({"app_name": "xctest"}) + "\n" + json.dumps(IPS, indent=1))
            said = self.run_main("60", "", folder)
        self.assertIn("exception: EXC_BREAKPOINT SIGTRAP", said)
        self.assertIn("message: Fatal error: Index out of range", said)
        self.assertIn("crashed thread: com.apple.main-thread", said)
        self.assertIn("CmuxMobileAgentChatTests: aTest() (ATests.swift:12)", said)
        self.assertNotIn("idle", said, "only the crashed thread is printed")

    def test_an_old_report_and_an_unreadable_one_never_fail_the_step(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "xctest-broken.ips").write_text("not json")
            said = self.run_main("60", "", folder)
            self.assertIn("could not read it", said)
            self.assertIn("0 xctest reports", self.run_main("0", "", folder))

    def test_the_runners_output_is_cut_around_its_fatal_line(self) -> None:
        text = "\n".join(f"Test t{i} started" for i in range(100)) + "\nA/B.swift:7: Fatal error: boom\nafter\n"
        lines = report.output_lines(text)
        self.assertTrue(any("A/B.swift:7: Fatal error: boom" in line for line in lines))
        self.assertTrue(any("Test t99 started" in line for line in lines), "the tests started just before it")
        self.assertFalse(any("Test t10 started" in line for line in lines), "not the whole log")
        self.assertEqual(report.output_lines("all passed\n"), [])

    def test_the_step_and_the_workflows_script_ask_for_it_and_cannot_fail_on_it(self) -> None:
        step = tomllib.loads((ROOT / "ci/steps.toml").read_text())["step"]["ios-kit"]
        self.assertIn("scripts/ci/ios_kit_crash_report.py", step["inputs"])
        # The workflow's script is one of scripts/ci, which CI's test jobs lay from ci-infra/stable over the tree
        # (changed-tests.yml, RFD 0284): until that copy has the call, the script here may not, so only a call that
        # is there is checked. The step table is the tree's own.
        script = (ROOT / "scripts/ci/ios-kit-sim-mac-test.sh").read_text()
        for text, required in ((step["run"], True), (script, False)):
            calls = [line for line in text.splitlines() if "ios_kit_crash_report.py" in line and "python3" in line]
            self.assertLessEqual(len(calls), 1)
            if required:
                self.assertEqual(len(calls), 1)
            for call in calls:
                self.assertTrue(call.rstrip().endswith("|| true"), "the report never changes the step's result")
            # `grep -q` in a pipe fails the pipe under pipefail when it exits early: nothing was printed (3b61cfc6f1c1).
            self.assertNotIn("grep -Eq 'Crash: ", text)


if __name__ == "__main__":
    unittest.main()
