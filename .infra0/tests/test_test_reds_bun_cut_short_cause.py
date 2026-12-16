"""A bun run with no summary: a fail-fast stop is no cut-short run; a killed one names what killed it (test_reds)."""
import os
import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, os.path.dirname(str(ROOT / "scripts/ci/test_reds.py")))
import test_reds as reds  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)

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
