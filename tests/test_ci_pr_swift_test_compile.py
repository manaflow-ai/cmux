"""cmux-next-fast-gates.yml's compile-swift-tests runs on a same-repo pull request that reaches a Swift test target.

#72470 (2026-12-01) skipped it on every pull request; test files that no longer compiled then landed through the land
tier (#77128, the AutoCloud removal) and failed every feat-cmux-next push's Mac `generated files` and `daemon tests`
build step for hours (2026-12-08). The compile runs on the Linux build fleet and hands its wait to the controller.
"""

from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-fast-gates.yml"


def job() -> dict:
    return yaml.safe_load(WORKFLOW.read_text())["jobs"]["compile-swift-tests"]


def test_a_pull_request_is_not_excluded():
    cond = job()["if"]
    assert "github.event_name != 'pull_request'" not in cond
    assert "github.event_name == 'pull_request' &&" not in cond.split("swift_test_packages")[0]


def test_a_same_repo_pull_request_with_test_packages_runs_it():
    cond = job()["if"]
    assert "needs.compile-route.outputs.swift_test_packages != ''" in cond
    assert "github.event.pull_request.head.repo.full_name == github.repository" in cond


def test_a_pull_request_hands_the_wait_to_the_controller():
    read = next(s for s in job()["steps"] if s.get("id") == "read")["run"]
    assert 'if [[ "$GITHUB_EVENT_NAME" == pull_request && "$LAND_TIER" != 0 ]]; then handoff=--handoff; fi' in read


def test_the_post_reads_a_red_test_compile():
    post = yaml.safe_load(WORKFLOW.read_text())["jobs"]["post"]
    assert "compile-swift-tests" in post["needs"]
