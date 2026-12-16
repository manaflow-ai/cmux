#!/usr/bin/env python3
"""Regression coverage for owned jobs that otherwise wait without a rescue route."""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

from test_ci_next_macos_cascade import (
    PULL_DISPATCH,
    RESCUE,
    RETRY_JOBS,
    SMALL,
    WORKFLOW,
    env_of,
    route_at,
    runs_on_of,
)

ROOT = Path(__file__).resolve().parents[1]
HANDBOOK = ROOT / "docs/handbook/owned-job-waits-unrescued.md"
TARGET_JOBS = ("swift-test", "daemon-test", "generated-files")
# These are the routes the three jobs used for an unrelated workflow dispatch before the
# same-tree rescue branch was added.  The rescue branch must stay scoped to that dispatch.
PRE_RESCUE_ROUTES = {
    "swift-test": "mac-std",
    "daemon-test": "mac-std",
    "generated-files": "mac-gui",
}


class OwnedJobWaitRescue(unittest.TestCase):
    def test_same_tree_attempt_one_uses_placement_blacksmith_for_swift_test(self):
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        for route_name, expression in (
            ("runs-on", runs_on_of(jobs["swift-test"])),
            ("CMUX_NEXT_RUNNER", env_of(jobs["swift-test"])["CMUX_NEXT_RUNNER"]),
        ):
            with self.subTest(route=route_name):
                self.assertEqual(
                    route_at(expression, "workflow_dispatch", 1, RESCUE,
                             inputs=PULL_DISPATCH[0], retry=RETRY_JOBS),
                    SMALL,
                )

    def test_every_changed_route_copy_has_the_same_tree_rescue_gate(self):
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        for name in TARGET_JOBS:
            expressions = (
                ("runs-on", runs_on_of(jobs[name])),
                ("CMUX_NEXT_RUNNER", env_of(jobs[name])["CMUX_NEXT_RUNNER"]),
            )
            for route_name, expression in expressions:
                with self.subTest(job=name, route=route_name):
                    self.assertIn("inputs.same_tree_origin == 'pull_request'", expression)
                    self.assertIn("inputs.dev_daily", expression)
                    self.assertIn("inputs.no_reuse", expression)
                    self.assertIn("needs.macos-placement.outputs.rescue_runner_12", expression)
                    self.assertIn("needs.macos-placement.outputs.rescue_runner_6", expression)

    def test_unrelated_dispatch_keeps_each_pre_rescue_route(self):
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        for name in TARGET_JOBS:
            with self.subTest(job=name):
                expected = PRE_RESCUE_ROUTES[name]
                for route_name, expression in (
                    ("runs-on", runs_on_of(jobs[name])),
                    ("CMUX_NEXT_RUNNER", env_of(jobs[name])["CMUX_NEXT_RUNNER"]),
                ):
                    with self.subTest(route=route_name):
                        self.assertEqual(
                            route_at(expression, "workflow_dispatch", 1, RESCUE, inputs=PULL_DISPATCH[1]),
                            expected,
                        )

    def test_handbook_names_this_detector(self):
        text = HANDBOOK.read_text(encoding="utf-8")
        self.assertIn("tests/test_ci_owned_job_wait_rescue.py", text)
        self.assertIn("Every held owned job needs a rescue route", text)


if __name__ == "__main__":
    unittest.main()
