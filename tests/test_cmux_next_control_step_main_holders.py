#!/usr/bin/env python3
"""The control step runs every suite that nests the main run loop outside the shared parallel run (2026-12-25: two such
suites held the main actor there, and 32 control requests of other tests passed their deadline)."""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

STEP = Path(__file__).resolve().parents[1] / "scripts/ci/cmux-next-steps" / (
    "swift-test-run-control-package-tests-and-callback-regressions.sh")
SAMPLER = """#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$CALLS"
case "$*" in *--no-parallel*) exit "${HELD_EXIT:-0}" ;; *) exit "${SHARED_EXIT:-0}" ;; esac
"""
NAMED = r"CmuxNextControlTests\.(ControlLaneTests)\b"
SOURCES = {
    "NestedWatchTests.swift": "@Suite(.serialized) struct NestedWatchTests {\n    CFRunLoopRunInMode(.defaultMode, 30, false)\n}\n",
    "QuitReplyTests.swift": "@MainActor\n@Suite(.serialized)\nstruct QuitReplyTests {\n    _ = RunLoop.main.run(mode: modal, before: end)\n}\n",
    "PlainTests.swift": "@Suite struct PlainTests {\n    let mode = CFRunLoopMode.defaultMode\n}\n",
    "ControlLaneTests.swift": "@Suite struct ControlLaneTests {}\n",
}


class ControlStepMainHoldersTests(unittest.TestCase):
    def run_step(self, sources: dict[str, str], **env: str) -> tuple[int, list[str]]:
        with tempfile.TemporaryDirectory() as tmp:
            package = Path(tmp) / "Packages/macOS/CmuxNext"
            tests = package / "Tests/CmuxNextControlTests"
            tests.mkdir(parents=True)
            for name, text in sources.items():
                (tests / name).write_text(text)
            sampler = Path(tmp) / "scripts/cmux-next/swift-test-with-hang-sampler.sh"
            sampler.parent.mkdir(parents=True)
            sampler.write_text(SAMPLER)
            sampler.chmod(0o755)
            calls = Path(tmp) / "calls"
            done = subprocess.run(["bash", "-e", str(STEP)], cwd=package, capture_output=True, text=True, timeout=60,
                                  env={"PATH": os.environ["PATH"], "CALLS": str(calls), "MAIN_THREAD_HOLDERS": NAMED, **env})
            return done.returncode, calls.read_text().splitlines()

    def test_a_suite_that_nests_the_main_run_loop_runs_one_at_a_time(self):
        code, (shared, held) = self.run_step(SOURCES)
        self.assertEqual(code, 0)
        skip, only = shared.rsplit("--skip ", 1)[1], held.rsplit("--filter ", 1)[1]
        self.assertEqual(skip, only)
        self.assertIn("--no-parallel", held)
        for suite in ("NestedWatchTests", "QuitReplyTests", "ControlLaneTests"):
            self.assertTrue(re.search(only, f"CmuxNextControlTests.{suite}/a()"), suite)
        self.assertFalse(re.search(only, "CmuxNextControlTests.PlainTests/a()"))

    def test_with_no_such_suite_the_named_list_stands_as_it_is(self):
        _, (shared, held) = self.run_step({"PlainTests.swift": SOURCES["PlainTests.swift"]})
        self.assertTrue(shared.endswith(f"--skip {NAMED}"))
        self.assertTrue(held.endswith(f"--filter {NAMED}"))

    def test_a_red_in_either_run_is_the_steps(self):
        for red in ("SHARED_EXIT", "HELD_EXIT"):
            code, calls = self.run_step(SOURCES, **{red: "1"})
            self.assertEqual((code, len(calls)), (1, 2), red)


if __name__ == "__main__":
    unittest.main()
