#!/usr/bin/env python3
"""A Swift change's own suites run on its pull request into feat-cmux-next (cmux-next.yml swift-test-fleet with
SWIFT_SUITES_ONLY; 2026-12-06-pr-swift-suites.md). The step scripts' suites-only behaviour is tested in
manaflow-ai/cmux-infra (cmux/tests/test_cmux_next_swift_suites_only.py), next to the scripts.

Usage: python3 tests/test_cmux_next_pr_swift_suites.py
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from cmux_next_step_text import inline_steps  # noqa: E402

WORKFLOW = inline_steps((ROOT / ".github/workflows/cmux-next.yml").read_text())


class PullRequestSwiftSuites(unittest.TestCase):
    """A Swift change's own suites run on its pull request into feat-cmux-next (2026-12-06). cmux#75493 (a10c65b)
    changed CmuxNextBrowser and its tests; the path route named its suites (swift=true, swift_priority_filter below,
    run 47699854310) and every Swift test job skipped: swift-test-fleet never ran on a pull request and swift-test
    skips a feat-cmux-next base (2026-11-26-mac-jobs-after-merge.md). Now swift-test-fleet runs only those suites."""

    PRIORITY = r".*(BrowserSharedStoresTests|OneTimeCodeFieldScriptTests|VerificationFieldAnchorTests|VerificationPageScriptsTests)\."

    def context(self, **change):
        base = {"github.event_name": "pull_request", "github.event.action": "synchronize",
                "github.event.pull_request.base.ref": "feat-cmux-next", "github.event.pull_request.draft": False,
                "github.event.pull_request.labels.*.name": ["lane:polish"], "github.ref": "refs/pull/75493/merge",
                "github.event.pull_request.head.repo.full_name": "manaflow-ai/cmux",
                "github.repository": "manaflow-ai/cmux", "github.repository_owner": "manaflow-ai",
                "vars.CMUX_FLEET_CONTROLLER": "http://controller", "needs.web-bundles.result": "skipped",
                "needs.path_route.outputs.swift": "true", "needs.path_route.outputs.swift_priority_filter": self.PRIORITY,
                "needs.path_route.outputs.generated_host": "", "needs.push-head-preflight.outputs.current": ""}
        base.update(change)
        return base

    def test_a_swift_pull_request_schedules_its_swift_suites(self):
        sys.path.insert(0, str(ROOT / "tests"))
        from cmux_next_expr import evaluate  # noqa: E402
        job = yaml.safe_load(WORKFLOW)["jobs"]["swift-test-fleet"]
        self.assertTrue(evaluate(job["if"], self.context()))
        run = next(step for step in job["steps"] if step.get("id") == "run")
        self.assertEqual(run["env"]["SWIFT_PRIORITY_FILTER"], "${{ needs.path_route.outputs.swift_priority_filter }}")
        self.assertEqual(evaluate(run["env"]["SWIFT_SUITES_ONLY"], self.context()), "1")
        self.assertIn(evaluate(run["env"]["SWIFT_SUITES_ONLY"], self.context(**{"github.event_name": "workflow_dispatch"})),
                      ("", False))
        # Ordinary drafts, forks, empty selections, unrelated labels and the off switch remain excluded.
        for change in ({"github.event.pull_request.draft": True},
                       {"github.event.pull_request.head.repo.full_name": "someone/cmux"},
                       {"needs.path_route.outputs.swift_priority_filter": ""},
                       {"needs.path_route.outputs.swift": "false"},
                       {"github.event.action": "labeled", "github.event.label.name": "lane:polish"},
                       {"vars.CI_PR_SWIFT_SUITES": "0"}):
            with self.subTest(change=change):
                self.assertFalse(evaluate(job["if"], self.context(**change)))
        # Full CI explicitly requested for a held draft must run its selected suites once.
        draft_full = self.context(**{"github.event.pull_request.draft": True,
                                     "github.event.action": "labeled",
                                     "github.event.label.name": "full-ci",
                                     "github.event.pull_request.labels.*.name": ["full-ci"]})
        self.assertTrue(evaluate(job["if"], draft_full))
        for change in ({"github.event.action": "synchronize"},
                       {"github.event.label.name": "ready-to-land"},
                       {"github.event.pull_request.head.repo.full_name": "someone/cmux"},
                       {"needs.path_route.outputs.swift_priority_filter": ""},
                       {"vars.CI_PR_SWIFT_SUITES": "0"}):
            with self.subTest(draft_full_change=change):
                self.assertFalse(evaluate(job["if"], {**draft_full, **change}))
        # The post-merge paths keep their switch: a dispatch still needs CI_CMUX_NEXT_SWIFT_TEST_STEP.
        dispatch = self.context(**{"github.event_name": "workflow_dispatch", "needs.push-head-preflight.outputs.current": "true"})
        self.assertFalse(evaluate(job["if"], dispatch))
        self.assertTrue(evaluate(job["if"], {**dispatch, "vars.CI_CMUX_NEXT_SWIFT_TEST_STEP": "1"}))

if __name__ == "__main__":
    unittest.main()
