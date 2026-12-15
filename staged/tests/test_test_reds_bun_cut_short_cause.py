"""A bun run with no summary: a fail-fast stop is no cut-short run; a killed one names what killed it (test_reds)."""
import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
reds = _script_module.load(ROOT / "scripts/ci/test_reds.py", "test_reds")

RUN = ["bun test v1.4.4 (38afee6c8)", "", "##[group]tests/a.test.ts:", "(pass) a > b [1.00ms]"]


def truncated(lines):
    result = reds.Result()
    reds.read_bun(lines, result)
    return result.truncated


class BunCutShortCause(unittest.TestCase):
    def test_a_run_the_step_table_stopped_by_fail_fast_is_not_cut_short(self):
        lines = ["##[notice]step web-tests-affected stopped: blocking step overflow-memory-floor failed (fail-fast)",
                 "##[group]web-tests-affected", *RUN, "##[endgroup]"]
        self.assertEqual(truncated(lines), [])

    def test_a_stop_note_of_another_step_leaves_the_run_cut_short(self):
        lines = ["##[notice]step profanity stopped: blocking step overflow-memory-floor failed (fail-fast)",
                 "##[group]profanity", "##[endgroup]", "##[group]web-tests-affected", *RUN]
        self.assertEqual(len(truncated(lines)), 1)

    def test_a_killed_run_names_its_cause(self):
        got = truncated(["##[group]web-tests", *RUN, "Killed", "##[error]step web-tests exited 137"])
        self.assertEqual(len(got), 1)
        self.assertIn("exited 137", got[0])

    def test_a_plain_cut_short_run_keeps_its_reason(self):
        self.assertEqual(truncated(["##[group]web-tests", *RUN]),
                         ["a bun test run printed no ` N pass` / ` N fail` summary before the log ended"])


if __name__ == "__main__":
    unittest.main()
