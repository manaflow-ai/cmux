#!/usr/bin/env python3
"""A `Killed` line inside a run_parallel unit that exited on an ordinary status is no crash (hq#52466, hq#52364)."""
import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
reds = _script_module.load(ROOT / "scripts/ci/test_reds.py", "test_reds")


def log(*lines):
    return "\n".join(f"2026-12-09T11:16:26.7634580Z {line}" for line in lines)


STEP = ["##[group]Run python3 scripts/ci/run_parallel.py", "python3 scripts/ci/run_parallel.py",
        "shell: /usr/bin/bash -e {0}", "env:", "  GITHUB_REPO_NAME: o/r", "##[endgroup]"]
KILLED = "tools/guest/runner-guest.sh: line 1427: 151325 Killed                  runuser -u runner -- ./run.sh 2>&1"
RED = ["F.", "=" * 70, "FAIL: test_b (host_work_test.StalePurposeLint.test_b)", "-" * 70, "Ran 2 tests in 0.1s", "",
       "FAILED (failures=1)", "##[endgroup]",
       "##[error]Guest runner tools failed (exit 1); its log is in the group above",
       "run_parallel: 64 units, 1 failed, 255 s wall for 881 s of units",
       "##[error]Process completed with exit code 1."]


class UnitExit(unittest.TestCase):
    def test_a_kill_line_inside_a_unit_that_failed_on_exit_1_is_not_a_crash(self):
        job = log(*STEP, "##[group]FAIL Guest runner tools (exit 1, 71 s)", KILLED, *RED)
        self.assertEqual(reds.read(job).crashes, [])
        self.assertFalse(reds.classify(job, job, "Tooling tests").own)

    def test_a_unit_that_died_on_the_signal_is_still_a_crash(self):
        for header in ("FAIL Guest runner tools (exit -9, 71 s)", "FAIL Guest runner tools (exit 137, 71 s)"):
            died = log(*STEP, "##[group]" + header, KILLED, *RED)
            with self.subTest(header=header):
                self.assertIn("crashed (signal 9)", reds.classify(died, died, "Tooling tests").reasons[0])


if __name__ == "__main__":
    unittest.main()
