"""base_red_excuse reads whether a pipeline's red ran tests in its failed steps alone (ran_tests_in). cmux#79493 at
525c7fe7, 2026-12-10: 'pr pipeline / linux' (job 149335144605, run 48586656326) failed one step,
cmux-tui-spec-routes, on a single `##[error]` line, and ran no test there; passing steps beside it printed
`Ran 32 tests in ...`. The whole-log read said "its log ran tests but names no failing test; nothing is compared with
the base", so its error line was never compared with the base's.

The fixture is that job's log around the failed step (gh-call lines dropped), with the pipeline's closing lines."""
import sys
import unittest
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402
import test_reds  # noqa: E402

LOG = (Path(__file__).resolve().parent / "fixtures" / "pr_pipeline_linux_spec_routes_79493.log").read_text()
JOB = {"name": "pr pipeline / linux", "steps": [{"name": "Run pipeline", "conclusion": "failure", "number": 9}]}


class RanTestsInFailedSteps(unittest.TestCase):
    def test_79493_a_failed_step_that_ran_no_test_is_compared_by_its_error_line(self) -> None:
        lines = test_reds.lines_of(LOG)
        self.assertTrue(any(test_reds.RAN.search(line) for line in lines))  # passing steps ran tests
        self.assertFalse(bre.ran_tests_in(lines))
        got = bre.unplaced_signature(JOB, LOG)
        self.assertFalse(got.ran_tests)
        self.assertTrue(any("paths miss" in error for error in got.errors), got.errors)

    def test_a_failed_step_that_ran_tests_still_counts(self) -> None:
        log = LOG.replace("##[group]cmux-tui-spec-routes\n",
                          "##[group]cmux-tui-spec-routes\nRan 4 tests in 0.1s\n")
        self.assertTrue(bre.ran_tests_in(test_reds.lines_of(log)))

    def test_a_log_naming_no_failed_pipeline_step_is_read_whole(self) -> None:
        lines = ["##[group]Run tests", "Ran 3 tests in 0.2s", "##[endgroup]", "##[error]Process completed with exit code 1."]
        self.assertTrue(bre.ran_tests_in(lines))
        self.assertFalse(bre.ran_tests_in(["##[error]boom", "##[error]Process completed with exit code 1."]))


class ClaPrOnly(unittest.TestCase):
    def test_a_cla_red_is_refused_as_a_pr_only_check_not_a_base_gap(self) -> None:
        said = bre.pr_only_check_refusal("CLA Assistant", {"name": "CLA Assistant"}, "no other PR's head fails it")
        self.assertIn("PR-only check", said)
        self.assertIn("signs the CLA", said)
        self.assertNotIn("no feat-cmux-next run", said)
        guard = bre.pr_only_check_refusal("CLA policy guard", {"name": "CLA policy guard"}, "none")
        self.assertIn("edits the CLA guard", guard)

    def test_another_workflow_keeps_the_base_gap_refusal(self) -> None:
        self.assertIsNone(bre.pr_only_check_refusal("pr pipeline / linux", {"name": "pr router"}, "none"))


if __name__ == "__main__":
    unittest.main()
