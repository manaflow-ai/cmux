"""ci_steps.red_cause: a red step's annotation names its failing test or last line (cmux#78989, 2026-12-10)."""
import importlib.util
import io
import pathlib
import sys
import unittest

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
_spec = importlib.util.spec_from_file_location("ci_steps", HERE / "ci_steps.py")
ci_steps = importlib.util.module_from_spec(_spec)
# Registered before it runs: a dataclass in it looks its module up in sys.modules (Python 3.12+).
sys.modules["ci_steps"] = ci_steps
_spec.loader.exec_module(ci_steps)


class RedCause(unittest.TestCase):
    def test_plain_text_guard_names_its_last_line(self):
        out = ("........\n----------------------------------------------------------------------\nRan 8 tests in 0.040s\n\nOK\n"
               "A workflow on both main and feat-cmux-next is one workflow: ...\n"
               ".github/workflows/ci-infra-overlay.yml job fetch: runs-on: 'a' in x, 'b' in y\n")
        self.assertEqual(ci_steps.red_cause(out), ".github/workflows/ci-infra-overlay.yml job fetch: runs-on: 'a' in x, 'b' in y")

    def test_unittest_names_its_first_failing_test(self):
        out = ("F.\n======\nFAIL: test_never_on_leos_gui_macs (__main__.Plan.test_never_on_leos_gui_macs)\n------\n"
               "Traceback (most recent call last):\nAssertionError: SystemExit not raised\n\nFAILED (failures=1)\n")
        self.assertEqual(ci_steps.red_cause(out), "FAIL: test_never_on_leos_gui_macs (__main__.Plan.test_never_on_leos_gui_macs)")

    def test_self_annotated_step_adds_nothing(self):
        self.assertEqual(ci_steps.red_cause("::error title=commit author::abc by bot\ncommit authors: 1 commits, 1 refused\n"), "")

    def test_empty_output_adds_nothing(self):
        self.assertEqual(ci_steps.red_cause(""), "")


if __name__ == "__main__":
    unittest.main()
