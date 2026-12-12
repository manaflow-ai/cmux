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


if __name__ == "__main__":
    unittest.main()
