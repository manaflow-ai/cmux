"""A failed shell step whose only words are its own last line before the runner's exit line (cmux-infra's `tests`
job: release/vendor.sh --check) is compared by that line (base_red_excuse.STEP_LAST_LINE). The fixtures are the
real lines of cmux-infra#4625's head run 48638156854 (job 149480079432) and main's run 48643891260 (job
149502166000), 2026-12-10."""
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

STEPS = [
    {"number": 1, "name": "Set up job", "conclusion": "success"},
    {"number": 2, "name": "vendor check", "conclusion": "failure"},
    {"number": 3, "name": "Complete job", "conclusion": "success"},
]
JOB = {"id": 1, "run_id": 2, "name": "tests", "conclusion": "failure", "steps": STEPS}
HEAD_LINE = ("vendor: vendor/leo-workspace (tree 7ba15e227b9360a7ce4789980cb38797949bffe8) is not "
             "leo-workspace@e60aa8442e9a minus tools/ (tree 79bcf677321768165a58c19c39bc23317ccb89b2): a hand edit "
             "or a partial refresh; run release/vendor.sh --check PATH_TO_LEO_WORKSPACE to name the files, then "
             "release/vendor.sh PATH_TO_LEO_WORKSPACE")
BASE_LINE = ("vendor: vendor/leo-workspace (tree ceb5e7d2172b52c1598ade20ce1f1c443eab5f4c) is not "
             "leo-workspace@5591fefa9e7f minus tools/ (tree bb1261a140d69c72b7a74c02567e891aeb35325a): a hand edit "
             "or a partial refresh; run release/vendor.sh --check PATH_TO_LEO_WORKSPACE to name the files, then "
             "release/vendor.sh PATH_TO_LEO_WORKSPACE")
OTHER_LINE = "vendor: vendor/leo-workspace is missing tools/land_judge/engine.py"
EXIT = "##[error]Process completed with exit code 1."


def view(line: str, base: bool, exit_line: str = EXIT) -> "bre.FailedView":
    owned = [("set up", 0, bre.PASSED), ("\x1b[36;1m  release/vendor.sh --check\x1b[0m", 1, bre.FAILED),
             (line, 1, bre.FAILED), (exit_line, 1, bre.FAILED), ("done", 2, bre.PASSED)]
    log = "\n".join(text for text, _, _ in owned)
    with mock.patch.object(bre, "step_owners", return_value=owned):
        return bre.failed_view(JOB, log, step_names=bre.StepNames({1: True}), base=base)


class StepLastLine(unittest.TestCase):
    def test_the_same_last_line_on_head_and_base_is_one_error(self):
        head, base = bre.step_errors(view(HEAD_LINE, False)), bre.step_errors(view(BASE_LINE, True))
        self.assertEqual(len(head), 1)
        self.assertEqual(head, base)
        self.assertTrue(head <= base)

    def test_a_different_last_line_is_the_heads_own(self):
        self.assertFalse(bre.step_errors(view(OTHER_LINE, False)) <= bre.step_errors(view(BASE_LINE, True)))

    def test_a_step_with_no_exit_line_names_nothing_new(self):
        self.assertEqual(bre.step_errors(view(HEAD_LINE, False, exit_line="done")), set())

    def test_a_step_with_its_own_error_line_keeps_only_that(self):
        errs = bre.step_errors(view("error: something broke at line 4", False))
        self.assertEqual({e for _, e in errs}, {bre.normalise_error("error: something broke at line 4")})


if __name__ == "__main__":
    unittest.main()
