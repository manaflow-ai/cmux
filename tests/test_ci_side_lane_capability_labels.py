#!/usr/bin/env python3
"""The side-lane capability-label array: what the policy accepts, and where runs-on may read it.

Leo, 2026-11-16: "the roles/labels need to be modernized to what they actually are hiwhc is just genearl
blobs of compute". CI_SIDE_LANE_LABELS is a JSON label array, one side pool label and the capability tiers
(scripts/ci/runner_label_policy.py side_lane_labels_reason). GitHub gives a job any runner carrying every label
in it.

cmux#75070 (CI v2 R5) folded the routing variables set nowhere out of the workflows, this one included: the
variable is unset, so every `(vars.CI_SIDE_LANE_LABELS != '' && fromJSON(vars.CI_SIDE_LANE_LABELS) ||
vars.CI_SIDE_LANE_RUNNER)` wrapper resolved to vars.CI_SIDE_LANE_RUNNER and is now that read alone. This test
fails when:

- a runs-on reads vars.CI_SIDE_LANE_LABELS again without this test describing the route it adds;
- a route that reads the side lane does not resolve to the single side label;
- the policy accepts an array no runner can carry (two pools, a host label, an unknown tier).
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import workflow_jobs  # noqa: E402
from runs_on_labels import resolve_labels  # noqa: E402
import runner_label_policy as policy  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
READ = "vars.CI_SIDE_LANE_RUNNER"
ARRAY_READ = "vars.CI_SIDE_LANE_LABELS"
SIDE_LABEL = "glaeda-side-std-xcode-26.6"


def side_lane_routes() -> list[tuple[str, str]]:
    """(workflow#job, runs-on) for every non-nightly job whose runs-on reads the side-lane variable."""
    routes = []
    for path in sorted(WORKFLOWS.glob("*.yml")):
        if path.name.startswith("nightly"):
            continue
        for job_id, job in workflow_jobs.jobs(path).items():
            runs_on = workflow_jobs.runs_on(job)
            if READ in runs_on:
                routes.append((f"{path.name}#{job_id}", runs_on, job))
    return routes


class SideLaneCapabilityLabelsTests(unittest.TestCase):
    def test_no_runs_on_reads_the_folded_label_array(self) -> None:
        readers = [f"{path.name}#{job_id}" for path in sorted(WORKFLOWS.glob("*.yml"))
                   for job_id, job in workflow_jobs.jobs(path).items()
                   if ARRAY_READ in workflow_jobs.runs_on(job)]
        self.assertEqual(readers, [], "cmux#75070 folded vars.CI_SIDE_LANE_LABELS (set nowhere) out of runs-on")

    def test_each_side_lane_route_resolves_to_the_single_side_label(self) -> None:
        routes = side_lane_routes()
        self.assertGreater(len(routes), 20)
        for key, runs_on, _ in routes:
            with self.subTest(route=key):
                self.assertIn(SIDE_LABEL, resolve_labels(runs_on, variables={"CI_SIDE_LANE_RUNNER": [SIDE_LABEL]}))

    def test_the_policy_refuses_an_array_no_runner_carries(self) -> None:
        for value, why in (
            ('["glaeda-ram-48"]', "exactly one side pool"),
            ('["glaeda-side-xcode-26.6", "glaeda-side-std-xcode-26.6"]', "exactly one side pool"),
            ('["glaeda-side-xcode-26.6", "glaeda-runner-cmux76-glaeda"]', "not a capability label"),
            ('["glaeda-side-xcode-26.6", "glaeda-ram-32"]', "not a capability label"),
            ('["glaeda-side-xcode-26.6", "glaeda-ram-16", "glaeda-ram-16"]', "twice"),
            ('"glaeda-side-xcode-26.6"', "JSON array"),
            ("[]", "JSON array"),
            ("glaeda-side-xcode-26.6", "valid JSON"),
        ):
            with self.subTest(value=value):
                self.assertIn(why, policy.side_lane_labels_reason(value) or "")
        self.assertIsNone(policy.side_lane_labels_reason(""))
        drifted = policy.drifted_runner_variables({"CI_SIDE_LANE_LABELS": '["glaeda-ram-48"]'})
        self.assertEqual([name for name, _, _ in drifted], ["CI_SIDE_LANE_LABELS"])

    def test_the_repository_variable_checks_read_the_array(self) -> None:
        for name in ("ci-health-report.yml",):
            text = (WORKFLOWS / name).read_text(encoding="utf-8")
            self.assertIn("CI_SIDE_LANE_LABELS=${{ vars.CI_SIDE_LANE_LABELS }}", text, name)


if __name__ == "__main__":
    unittest.main()
