"""base_red_excuse excuses a placed red whose failing tests fail by name in a red base verdict whose log step_owners
cannot place (test_name_verdict). cmux#77991, 2026-12-09: 'pr pipeline / linux' (run 48324996622) failed
test_cmux_next_route's test_native_script_inputs_run_the_app_compiles and test_nightly_next_recovery's workflow tests,
all red on feat-cmux-next, and was refused at 15:40Z: "its red base verdict's log does not map one to one onto its
steps (step_owners), so no base line can be told to a failed step"."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

STEP = "Run the routed linux steps (ci/steps.toml)"
ROUTE = ("test_native_script_inputs_run_the_app_compiles "
         "(__main__.PullRequestTiers.test_native_script_inputs_run_the_app_compiles)")
NIGHTLY = ("test_recovery_jobs_run_only_for_published_nightly_next "
           "(__main__.WorkflowTests.test_recovery_jobs_run_only_for_published_nightly_next)")
FLAKE = ("test_renders_successive_prompts (__main__.PromptTests.test_renders_successive_prompts)")
# The base's whole log, as an unplaced verdict reads it: the same two tests, their detail lines printed once.
BASE_LOG = (f"FAIL: {ROUTE}\nTraceback (most recent call last):\nAssertionError: Lists differ\nFAILED (failures=1)\n"
            f"FAIL: {NIGHTLY}\nKeyError: 'admit-nightly-next-source'\nFAILED (failures=1)\n"
            "##[error]Expected: 0\n##[error]Process completed with exit code 1.\n")
BASE_JOB = {"name": "pr pipeline / linux", "steps": [{"name": STEP, "conclusion": "failure"}]}
RUN = {"id": 48300000000}


def placed(*tests, errors=("Expected: #", "error: expect(received).toBe(expected)", "Received: #")):
    return {STEP}, set(tests), set(errors)


class TestNameMatch(unittest.TestCase):
    def setUp(self):
        self.found = bre.unplaced_signature(BASE_JOB, BASE_LOG)
        self.assertIn(ROUTE, self.found.tests)
        self.assertIn(NIGHTLY, self.found.tests)

    def test_the_base_s_failing_tests_with_their_own_detail_lines_are_excused(self):
        said = bre.test_name_verdict("pr pipeline / linux", "feat-cmux-next", placed(ROUTE, NIGHTLY), self.found, RUN)
        self.assertTrue(said.startswith("excused 'pr pipeline / linux'"), said)
        self.assertIn(bre.TEST_NAME_WHY, said)
        self.assertIn("feat-cmux-next run 48300000000", said)

    def test_a_test_the_base_passes_is_the_head_s_own(self):
        with self.assertRaises(bre.Refused) as caught:
            bre.test_name_verdict("pr pipeline / linux", "feat-cmux-next", placed(ROUTE, FLAKE), self.found, RUN)
        self.assertIn("not failing on feat-cmux-next run 48300000000", str(caught.exception))
        self.assertIn(FLAKE, str(caught.exception))

    def test_a_new_error_line_that_is_no_test_detail_is_the_head_s_own(self):
        compile_error = bre.normalise_error("src/app.ts(3,4): error TS2304: Cannot find name 'x'.")
        with self.assertRaises(bre.Refused) as caught:
            bre.test_name_verdict("pr pipeline / linux", "feat-cmux-next",
                                  placed(ROUTE, errors=("Expected: #", compile_error)), self.found, RUN)
        self.assertIn("no failing test's own detail", str(caught.exception))
        self.assertIn("TS#", str(caught.exception))

    def test_a_crash_or_a_head_that_names_no_test_is_never_matched_by_name(self):
        for kwargs, tests in (({"crashed": True}, (ROUTE,)), ({}, ())):
            with self.subTest(kwargs=kwargs, tests=tests), self.assertRaises(bre.Refused):
                bre.test_name_verdict("pr pipeline / linux", "feat-cmux-next", placed(*tests), self.found, RUN,
                                      **kwargs)

    def test_a_failed_step_the_base_did_not_fail_is_the_head_s_own(self):
        steps, tests, errors = placed(ROUTE)
        with self.assertRaises(bre.Refused) as caught:
            bre.test_name_verdict("pr pipeline / linux", "feat-cmux-next", (steps | {"Lint"}, tests, errors),
                                  self.found, RUN)
        self.assertIn("Lint", str(caught.exception))

    def test_test_detail_takes_runner_detail_and_never_a_compile_or_guard_line(self):
        for line in ("Expected: #", "Received: #", "error: expect(received).toBe(expected)", '- ""',
                     "KeyError: 'admit-nightly-next-source'", "step web-tests-# exited #; see its log group"):
            self.assertTrue(bre.TEST_DETAIL.match(line), line)
        for line in ("src/app.ts(#,#): error TS#: Cannot find name 'x'.", "error[E#]: mismatched types",
                     "[deterministic guard] edit it in manaflow-ai/cmux-infra", "shellcheck: SC#: x"):
            self.assertFalse(bre.TEST_DETAIL.match(line), line)


if __name__ == "__main__":
    unittest.main()
