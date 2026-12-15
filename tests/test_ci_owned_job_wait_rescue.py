#!/usr/bin/env python3
"""Regression coverage for owned jobs that otherwise wait without a rescue route."""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

from test_ci_next_macos_cascade import (
    CMUX_NEXT_REF,
    PULL_DISPATCH,
    RESCUE,
    RERUN_BOT,
    SIDE,
    SMALL,
    WORKFLOW,
    _RerunPlacedNeeds,
    env_of,
    evaluate,
    github_context,
    runs_on_of,
)

ROOT = Path(__file__).resolve().parents[1]
HANDBOOK = ROOT / "docs/handbook/owned-job-waits-unrescued.md"
TARGET_JOBS = ("swift-test", "daemon-test", "generated-files")


class _SameTreePlacementNeeds(_RerunPlacedNeeds):
    """Placement outputs for an attempt-one same-tree dispatch in the small Blacksmith pool."""

    def __init__(self, job: str):
        super().__init__(1)
        self.job = job

    def get(self, key, default=None):
        out = super().get(key, default)
        out["outputs"].update(
            blacksmith_12_jobs="",
            blacksmith_6_jobs=f" {self.job} ",
            rescue_runner_12="",
            rescue_runner_6=SMALL,
        )
        return out


def same_tree_context(needs: _SameTreePlacementNeeds | None = None):
    context = github_context(
        "workflow_dispatch",
        ref="refs/heads/feat-cmux-next",
        CI_PR_POOL_OWNED="1",
        CI_SIDE_LANE_RUNNER=SIDE,
        CI_BLACKSMITH_MACOS=RESCUE,
        MACOS_RUNNER_26=SMALL,
    )
    context["github"].update(
        run_attempt="1",
        triggering_actor=RERUN_BOT,
        repository="manaflow-ai/cmux",
        workflow_ref=CMUX_NEXT_REF,
        event={},
    )
    context["inputs"] = {
        "same_tree_origin": "pull_request",
        "same_tree_sha": "a" * 40,
        "same_tree_state": "ready",
        "same_tree_tiers": "daemon,scheme",
        "dev_daily": False,
        "tip_swift_suite": False,
        "tip_daemon_suite": False,
        "base_tier": False,
        "no_reuse": False,
    }
    context["needs"] = needs or _RerunPlacedNeeds(1)
    return context


class OwnedJobWaitRescue(unittest.TestCase):
    def test_same_tree_attempt_one_uses_placement_blacksmith_for_both_route_copies(self):
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        for name in TARGET_JOBS:
            with self.subTest(job=name):
                context = same_tree_context(_SameTreePlacementNeeds(name))
                self.assertEqual(evaluate(runs_on_of(jobs[name]), context), SMALL)
                self.assertEqual(evaluate(env_of(jobs[name])["CMUX_NEXT_RUNNER"], context), SMALL)

    def test_unrelated_dispatch_keeps_the_owned_side_lane(self):
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        for name in TARGET_JOBS:
            with self.subTest(job=name):
                context = same_tree_context(None)
                context["inputs"].update(PULL_DISPATCH[1])
                self.assertEqual(evaluate(runs_on_of(jobs[name]), context), SIDE)

    def test_handbook_names_this_detector(self):
        text = HANDBOOK.read_text(encoding="utf-8")
        self.assertIn("tests/test_ci_owned_job_wait_rescue.py", text)
        self.assertIn("Every held owned job needs a rescue route", text)


if __name__ == "__main__":
    unittest.main()
