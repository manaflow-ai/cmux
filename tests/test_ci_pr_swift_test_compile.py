"""cmux-next-fast-gates.yml's compile-swift-tests runs on a same-repo pull request that reaches a Swift test target.

#72470 (2026-12-01) skipped it on every pull request; test files that no longer compiled then landed through the land
tier (#77128, the AutoCloud removal) and failed every feat-cmux-next push's Mac `generated files` and `daemon tests`
build step for hours (2026-12-08). The compile runs on the Linux build fleet and hands its wait to the controller.
"""

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-fast-gates.yml"


def job() -> dict:
    return yaml.safe_load(WORKFLOW.read_text())["jobs"]["compile-swift-tests"]


class PullRequestSwiftTestCompile(unittest.TestCase):
    def test_a_pull_request_is_not_excluded(self):
        self.assertNotIn("github.event_name != 'pull_request'", job()["if"])

    def test_a_same_repo_pull_request_with_test_packages_runs_it(self):
        cond = job()["if"]
        # pr-router.yml's route job hands the packages in (inputs.compile_*, RFD 0019); a dispatch reads compile-route.
        self.assertIn("(inputs.compile_swift_test_packages || needs.compile-route.outputs.swift_test_packages) != ''", cond)
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", cond)

    def test_a_pull_request_hands_the_wait_to_the_controller(self):
        read = next(s for s in job()["steps"] if s.get("id") == "read")["run"]
        self.assertIn('if [[ "$GITHUB_EVENT_NAME" == pull_request && "$LAND_TIER" != 0 ]]; then handoff=--handoff; fi',
                      read)

    def test_the_post_reads_a_red_test_compile(self):
        post = yaml.safe_load(WORKFLOW.read_text())["jobs"]["post"]
        self.assertIn("compile-swift-tests", post["needs"])


if __name__ == "__main__":
    unittest.main()
