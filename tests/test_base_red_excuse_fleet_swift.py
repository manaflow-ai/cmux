#!/usr/bin/env python3
"""base_red_excuse: a pull request's own Swift suites, judged per test against the base's tip Swift suite.

'cmux-next swift test (build fleet)' runs only on pull requests; the base runs its suites as 'cmux-next swift test'. By job
name no red of it could ever be compared, and about 77 tests were red on feat-cmux-next at once (2026-12-24): every pull
request that touched one of those suites would have been refused for the base's reds."""
from __future__ import annotations

import sys
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

REPO, HEAD, MERGE_BASE, OLDER = "manaflow-ai/cmux", "a" * 40, "b" * 40, "c" * 40
SHARED = ("theMenuKeepsItsOrder()", "MenuOrderTests.swift:12:3")
NEW = ("aNewRowIsDrawn()", "MenuOrderTests.swift:40:3")


def log(*failing, step="Run the changed Swift suites", code=1, end=True):
    lines = ["##[group]" + step]
    for test, where in failing:
        lines += [f"◇ Test {test} started.",
                  f"✘ Test {test} recorded an issue at {where}: Expectation failed: a == b",
                  f"✘ Test {test} failed after 0.010 seconds with 1 issue."]
    if failing:
        lines.append(f"✘ Test run with {len(failing)} tests in 1 suite failed after 0.030 seconds with "
                     f"{len(failing)} issues.")
    if end:
        lines += ["##[endgroup]", bre.FLEET_SWIFT_RESULTS, "- Build package and tests: exit 0 (60s)",
                  f"- {step}: exit {code} (3s)"]
    lines.append("##[error]a step failed at aaaaaaaaaaaa; the step lines above name it")
    return "\n".join(f"2026-12-25T02:10:37.8032610Z {line}" for line in lines)


class GitHub:
    """feat-cmux-next's tip Swift suites, newest first: (run id, tested commit, conclusion, log)."""

    def __init__(self, *suites):
        self.suites, self.read = suites, []

    def json(self, route, **_):
        if f"/compare/{MERGE_BASE}..." in route:
            return {"status": "behind" if OLDER in route else "ahead"}
        raise AssertionError(route)

    def log(self, repo, job):
        self.read.append(job["run_id"])
        return next(text for run, _, _, text in self.suites if run == job["run_id"])


class Evidence:
    verdict_repo = REPO

    def merge_base(self, sha):
        return MERGE_BASE


class FleetSwiftSuites(unittest.TestCase):
    def judge(self, head, *suites, name=bre.FLEET_SWIFT_JOB):
        self.github = GitHub(*suites)

        def verdicts(repo, workflow, asked, *_, **__):
            self.assertEqual((repo, workflow, asked), (REPO, 7, "cmux-next swift test"))
            for number, (run, sha, conclusion, _) in enumerate(suites):
                yield ({"id": run, "head_sha": sha, "created_at": f"2026-12-24T{20 - number:02}:00:00Z",
                        "display_title": f"cmux-next tip Swift suite · {sha}"},
                       {"id": run * 10, "run_id": run, "name": asked, "conclusion": conclusion})

        with unittest.mock.patch.object(bre, "base_verdicts", verdicts):
            return bre.fleet_swift_verdict(REPO, "feat-cmux-next", HEAD, name, head, {"workflow_id": 7}, self.github,
                                           Evidence())

    def test_a_test_that_is_red_on_the_base_too_is_not_the_pull_requests(self):
        said = self.judge(log(SHARED), (20, MERGE_BASE, "failure", log(SHARED, NEW)))
        self.assertIn("excused 'cmux-next swift test (build fleet)'", said)
        self.assertIn(SHARED[0], said)

    def test_a_newly_red_test_is_the_pull_requests_even_beside_a_base_red(self):
        with self.assertRaisesRegex(bre.Refused, r"1 failing test\(s\).*aNewRowIsDrawn\(\)") as refused:
            self.judge(log(SHARED, NEW), (20, MERGE_BASE, "failure", log(SHARED)))
        self.assertNotIn(SHARED[0], str(refused.exception))

    def test_a_name_that_is_red_in_another_suite_on_the_base_excuses_nothing(self):
        # `offByDefault()` is in 28 suites of CmuxNext, and Swift prints it with no suite.
        glow, calls = ("offByDefault()", "AgentGlowSettingTests.swift:9:9"), ("offByDefault()", "CallsTests.swift:7:9")
        for head in (log(calls), log(glow, calls)):
            with self.assertRaisesRegex(bre.Refused, r"offByDefault\(\) \(here in .*CallsTests.swift"):
                self.judge(head, (20, MERGE_BASE, "failure", log(glow)))
        self.assertIn("excused", self.judge(log(glow), (20, MERGE_BASE, "failure", log(glow, calls))))

    def test_one_test_red_in_its_file_and_a_helper_is_still_one_red(self):
        own, helper = ("theMenuKeepsItsOrder()", "MenuOrderTests.swift:12:3"), ("theMenuKeepsItsOrder()", "Waits.swift:3:1")
        self.assertIn("excused", self.judge(log(own, helper), (20, MERGE_BASE, "failure", log(own))))

    def test_a_base_result_older_than_the_merge_base_decides_and_says_so(self):
        old = (20, OLDER, "failure", log(SHARED))
        self.assertIn("run 20, tested cccccccccccc, which is behind the merge-base", self.judge(log(SHARED), old))
        with self.assertRaisesRegex(bre.Refused, "aNewRowIsDrawn.*run 20, tested cccccccccccc, which is behind the "
                                                 "merge-base bbbbbbbbbbbb.*until the next tip suite ends"):
            self.judge(log(NEW), old)

    def test_a_tip_run_that_died_before_its_tests_is_passed_over(self):
        died = "2026-12-25T02:10:37.8032610Z ##[error]Process completed with exit code 1."
        said = self.judge(log(SHARED), (22, MERGE_BASE, "failure", died), (20, MERGE_BASE, "failure", log(SHARED)))
        self.assertIn(SHARED[0], said)
        self.assertEqual(self.github.read, [22, 20])

    def test_a_green_tip_suite_ends_the_window(self):
        with self.assertRaisesRegex(bre.Refused, "no test failed on feat-cmux-next run 22"):
            self.judge(log(SHARED), (22, MERGE_BASE, "success", ""), (20, MERGE_BASE, "failure", log(SHARED)))
        self.assertEqual(self.github.read, [])

    def test_a_suite_the_tip_did_not_run_is_never_said_to_pass(self):
        # A tip suite is green while a suite that needs a display skipped every test: it shows that nothing failed there.
        for older in ((), ((20, MERGE_BASE, "failure", log(NEW)),)):
            with self.assertRaises(bre.Refused) as green:
                self.judge(log(SHARED), (22, MERGE_BASE, "success", ""), *older)
            self.assertIn("no test failed on feat-cmux-next run 22", str(green.exception))
            self.assertNotIn("passed", str(green.exception))
        # A red one that skipped the test does not excuse it, and says that it may not have run.
        skipped = f"2026-12-25T02:10:37.8032610Z ➜ Test {SHARED[0]} skipped: \"needs a display\"\n"
        with self.assertRaisesRegex(bre.Refused, "pass, do not run or fail differently|not red on|do not run"):
            self.judge(log(SHARED), (22, MERGE_BASE, "failure", skipped + log(NEW)))

    def test_no_older_log_is_read_once_every_test_is_explained(self):
        self.judge(log(SHARED), (22, MERGE_BASE, "failure", log(SHARED)), (20, MERGE_BASE, "failure", log(SHARED)))
        self.assertEqual(self.github.read, [22])

    def test_a_run_cut_short_or_red_outside_its_tests_is_never_excused_here(self):
        base = (20, MERGE_BASE, "failure", log(SHARED))
        with self.assertRaisesRegex(bre.Refused, "exit 124.*cut short"):
            self.judge(log(SHARED, code=124), base)
        self.assertIsNone(self.judge(log(step="Build package and tests"), base))
        self.assertIsNone(self.judge(log(SHARED, end=False), base))

    def test_a_crash_is_the_pull_requests_even_when_the_base_fails_the_test(self):
        crash = log(SHARED).replace("##[endgroup]", "error: Exited with unexpected signal code 6")
        with self.assertRaises(bre.Refused):
            self.judge(crash, (20, MERGE_BASE, "failure", log(SHARED)))

    def test_every_other_job_keeps_its_rules(self):
        self.assertIsNone(self.judge(log(SHARED), name="cmux-next swift test"))


if __name__ == "__main__":
    unittest.main()
