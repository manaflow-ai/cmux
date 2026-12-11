#!/usr/bin/env python3
"""Focused routing checks for nightly-sim's controller host capability model."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import sim  # noqa: E402


class Routing(unittest.TestCase):
    def test_workflow_and_job_expressions_and_host_capabilities(self):
        scenario_path = HERE / "scenarios" / "routing-capabilities.json"
        scenario = sim.load_scenario(scenario_path)
        workflow = sim.load_yaml(HERE / "scenarios" / scenario["workflow"])
        runner = sim.Sim(workflow, scenario, HERE.parents[1])
        runner.simulate()
        report = runner.report()
        jobs = report["runs"][0]["jobs"]

        self.assertEqual(jobs["workflow-expression"]["state"], "success")
        self.assertEqual(jobs["controller-key-fallback"]["state"], "success")
        self.assertEqual(jobs["too-small-vcpu"]["state"], "waiting")
        self.assertIn("vCPU", jobs["too-small-vcpu"]["why"])
        self.assertEqual(jobs["missing-served-label"]["state"], "waiting")
        self.assertIn("served", jobs["missing-served-label"]["why"])

    def test_work_advances_directly_to_eligible_runner_readiness(self):
        workflow = {"jobs": {"compile": {"runs-on": "mac-build-8vcpu"}}}
        scenario = {
            "runs": [{"id": "rc", "event": "push", "sha": "a" * 40}],
            "runners": {"hosts": [
                {"served_labels": ["wrong-label"], "vcpu": 16, "available_at": 2},
                {"served_labels": ["mac-build-8vcpu"], "vcpu": 4, "available_at": 3},
                {"served_labels": ["mac-build-8vcpu"], "vcpu": 8, "available_at": 25},
            ]},
            "durations": {"compile": 4},
        }
        runner = sim.Sim(workflow, scenario, HERE.parents[1])
        runner.simulate()
        job = runner.runs[0].jobs["compile"]
        self.assertEqual((job.start, job.end, job.result), (25, 29, "success"))
        self.assertEqual(runner.end_time, 29)

    def test_superseded_job_does_not_start_when_runner_appears(self):
        workflow = {"concurrency": {"group": "rc", "cancel-in-progress": True},
                    "jobs": {"compile": {"runs-on": "mac-build"}}}
        scenario = {
            "runs": [{"id": "old", "event": "push", "sha": "a" * 40},
                     {"id": "new", "at": 2, "event": "push", "sha": "b" * 40}],
            "runners": {"hosts": [{"served_labels": ["mac-build"], "available_at": 25}]},
        }
        runner = sim.Sim(workflow, scenario, HERE.parents[1])
        runner.simulate()
        old, new = [run.jobs["compile"] for run in runner.runs]
        self.assertEqual((old.result, old.start), ("cancelled", None))
        self.assertEqual((new.result, new.start), ("success", 25))


if __name__ == "__main__":
    unittest.main()
