#!/usr/bin/env python3
"""The advisory report never waits in a runner queue on a pull request's head.

`PR checks (advisory)` queued 13-29 min for a runner on feat-cmux-next heads (2026-12-01: #70549, #70753, #70885)
and was the last thing on them. Leo, 2026-11-30: "why do we even have those advisory things as part of ci anyways";
"I thought we were either parallelizing advisory checks or not doing them anymore". Now pr-router.yml's route job
(which runs on every push anyway) dispatches pr-checks.yml on feat-cmux-next: the work's check runs sit on the base
tip, and the head's own pull_request run of pr-checks.yml skips its job, complete at once.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
try:
    import yaml
except ImportError:  # the repository's vendored copy
    sys.path.insert(0, str(ROOT / "scripts/ci/_vendor"))
    import yaml

CHECKS = ROOT / ".github/workflows/pr-checks.yml"
ROUTER = ROOT / ".github/workflows/pr-router.yml"


def load(path: Path) -> dict:
    doc = yaml.safe_load(path.read_text(encoding="utf-8"))
    doc["on"] = doc.get("on", doc.get(True))
    return doc


class AdvisoryOffHeadTest(unittest.TestCase):
    def test_the_heads_own_run_skips_and_only_the_dispatch_works(self):
        doc = load(CHECKS)
        job = doc["jobs"]["advisory"]
        self.assertEqual(job["if"].replace(" ", ""), "${{github.event_name=='workflow_dispatch'}}")
        inputs = doc["on"]["workflow_dispatch"]["inputs"]
        self.assertTrue({"pr", "sha", "action", "before", "size_edit", "ui_edit"} <= set(inputs))

    def test_no_step_reads_the_dispatch_event_as_a_pull_request(self):
        steps = load(CHECKS)["jobs"]["advisory"]["steps"]
        self.assertEqual(steps[0]["id"], "ev")
        for step in steps:
            text = yaml.safe_dump(step)
            self.assertNotRegex(text, r"github\.event\.(pull_request|action|before|changes)", step["name"])
            self.assertNotRegex(text, r"github\.sha\b", step["name"])

    def test_the_base_only_rule_finds_the_previous_heads_dispatched_run(self):
        text = CHECKS.read_text(encoding="utf-8")
        self.assertIn("format('#{0} {1} at {2}{3}{4}', inputs.pr, inputs.action, inputs.sha", text)
        self.assertIn("event=workflow_dispatch", text)
        self.assertIn('(opened|synchronize|reopened|ready_for_review) at @BEFORE@$', text)

    def test_the_route_job_dispatches_it_for_the_events_that_started_it(self):
        route = load(ROUTER)["jobs"]["route"]
        self.assertEqual(route["permissions"]["actions"], "write")
        step = next(s for s in route["steps"] if s.get("name") == "Hand the advisory report to the base tip")
        cond = step["if"]
        for needle in ('["opened","synchronize","reopened","ready_for_review"]', "'Size:'", "'UI review'", "'Verdict:'",
                       "vars.CI_QUOTA_HOLD != '1'", "!github.event.pull_request.draft",
                       "github.event.pull_request.head.repo.full_name == github.repository"):
            self.assertIn(needle, cond)
        self.assertTrue(step["continue-on-error"])
        self.assertIn("actions/workflows/pr-checks.yml/dispatches", step["run"])
        self.assertIn('"ref": "feat-cmux-next"', step["run"])
        # An edit that moved only the UI review section or its Verdict line reaches the route job.
        self.assertIn("'UI review'", route["if"])
        self.assertIn("'Verdict:'", route["if"])


    def test_it_is_dispatched_only_once_the_pull_request_is_landing(self):
        # Leo, 2026-11-30: "why do we even have those advisory things as part of ci anyways". The report gates
        # nothing, so it runs at land: on the `ready-to-land` labeled event (every check) and any event after it.
        # CI_ADVISORY_AT_LAND=0 restores every event.
        step = next(s for s in load(ROUTER)["jobs"]["route"]["steps"]
                    if s.get("name") == "Hand the advisory report to the base tip")
        cond = step["if"]
        self.assertIn("(format('{0}', vars.CI_ADVISORY_AT_LAND) == '0' || "
                      "contains(github.event.pull_request.labels.*.name, 'ready-to-land'))", cond)
        self.assertIn("github.event.action == 'labeled' && github.event.label.name == 'ready-to-land' && "
                      "format('{0}', vars.CI_ADVISORY_AT_LAND) != '0'", cond)
        # pr-checks.yml refuses an action it does not know; the land's label event asks for every check.
        self.assertEqual(step["env"]["ACTION"],
                         "${{ github.event.action == 'labeled' && 'ready_for_review' || github.event.action }}")
        self.assertIn("|ready_for_review|", CHECKS.read_text(encoding="utf-8").split("unknown action")[0].rsplit("case", 1)[1])

if __name__ == "__main__":
    unittest.main()
