"""A head's ERRORED section of a step that passed for certain (jobs-API success, no continue-on-error in its workflow
step) is never its red (failed_view, passed_strict). 2026-12-10: cmux-infra#4281's 'guards shard 1 of 3' failed only
in its live-ref check, exactly as main did, and was refused with "errors not on main" for the `##[error]` lines its
passing test_live_ref_steps.py step printed as fixture output; a base view never keeps such a section, so the two
could never match."""
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

STEPS = [
    {"number": 1, "name": "Set up job", "conclusion": "success"},
    {"number": 2, "name": "Run python3 -IB infra/cmux/test_live_ref_steps.py", "conclusion": "success"},
    {"number": 3, "name": "wired cmux workflows carry the live-ref step", "conclusion": "failure"},
    {"number": 4, "name": "Complete job", "conclusion": "success"},
]
JOB = {"id": 1, "run_id": 2, "name": "guards shard 1 of 3", "conclusion": "failure", "steps": STEPS}
FIXTURE = "##[error]5 cmux tree step(s) lack the live-ref step after them; run cmux/live_ref_steps.py /tmp/x/nightly.yml"
RED = "##[error]1 cmux tree step(s) lack the live-ref step after them; run cmux/live_ref_steps.py nightly.yml"
OWNED = [("set up", 0, bre.PASSED), (FIXTURE, 1, bre.ERRORED), (RED, 2, bre.FAILED), ("done", 3, bre.PASSED)]
LOG = "\n".join(line for line, _, _ in OWNED)


def names(strict: bool) -> "bre.StepNames":
    found = bre.StepNames({2: True, 3: True})
    found.headers = {2: ("Run python3 -IB infra/cmux/test_live_ref_steps.py", True, strict),
                     3: ("Run python3 -IB infra/cmux/live_ref_steps.py --check", True, True)}
    return found


def statuses(view: "bre.FailedView") -> list:
    return [(k, status) for k, status, _ in view.sections]


class PassedStepErrors(unittest.TestCase):
    def view(self, step_names, base=False):
        with mock.patch.object(bre, "step_owners", return_value=OWNED):
            return bre.failed_view(JOB, LOG, step_names=step_names, base=base)

    def test_a_passed_strict_steps_error_lines_are_not_the_heads_red(self):
        view = self.view(names(strict=True))
        self.assertEqual(statuses(view), [(2, bre.FAILED)])
        # The same log read as a base's: its errors are now the head's, so a base red of it excuses this one.
        self.assertEqual(bre.signature(view)[2], bre.signature(self.view(names(strict=True), base=True))[2])

    def test_a_continue_on_error_steps_section_stays_the_heads(self):
        self.assertEqual(statuses(self.view(names(strict=False))), [(1, bre.ERRORED), (2, bre.FAILED)])

    def test_an_unread_workflow_proves_no_step_passed(self):
        self.assertEqual(statuses(self.view(bre.STEP_NAMES_UNKNOWN)), [(1, bre.ERRORED), (2, bre.FAILED)])

    def test_passed_strict_reads_the_jobs_api_and_the_workflow(self):
        self.assertEqual(bre.passed_strict(STEPS, names(strict=True)), frozenset({1}))
        self.assertEqual(bre.passed_strict(STEPS, names(strict=False)), frozenset())
        self.assertEqual(bre.passed_strict(STEPS, {2: True}), frozenset())


if __name__ == "__main__":
    unittest.main()
