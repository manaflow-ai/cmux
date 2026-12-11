#!/usr/bin/env python3
"""Focused nightly-sim routing checks."""
from __future__ import annotations

import importlib.util
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SIM_PATH = ROOT / "scripts" / "nightly-sim" / "sim.py"
ROUTING_SCENARIO = ROOT / "scripts" / "nightly-sim" / "scenarios" / "routing-capabilities.json"


def load_sim():
    spec = importlib.util.spec_from_file_location("nightly_sim", SIM_PATH)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


class NightlySimRouting(unittest.TestCase):
    def test_routing_scenario_covers_expression_key_capacity_and_served_label(self):
        done = subprocess.run([sys.executable, str(SIM_PATH), str(ROUTING_SCENARIO)], cwd=ROOT,
                              capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("vCPU", done.stdout)
        self.assertIn("served", done.stdout)

    def test_list_labels_must_share_one_structured_host(self):
        sim_module = load_sim()
        workflow = {"jobs": {"job": {"runs-on": ["linux", "special"], "steps": []}}}
        scenario = {
            "runs": [{"id": "r", "event": "push", "sha": "a"}],
            "runners": {"hosts": [
                {"name": "linux", "served_labels": ["linux"]},
                {"name": "special", "served_labels": ["special"]},
            ]},
        }
        sim = sim_module.Sim(workflow, scenario, ROOT)
        sim.simulate()
        self.assertEqual(sim.runs[0].jobs["job"].state, "waiting")
        self.assertIn("linux", sim.runs[0].jobs["job"].why)

    def test_legacy_labels_and_absent_runners_remain_live(self):
        sim_module = load_sim()
        workflow = {"jobs": {"job": {"runs-on": "cmux-linux", "steps": []}}}
        for scenario, expected in (
            ({"runs": [{"id": "r", "event": "push", "sha": "a"}],
              "runners": {"labels": ["cmux-*"]}}, "success"),
            ({"runs": [{"id": "r", "event": "push", "sha": "a"}]}, "success"),
        ):
            sim = sim_module.Sim(workflow, scenario, ROOT)
            sim.simulate()
            self.assertEqual(sim.runs[0].jobs["job"].result, expected)


if __name__ == "__main__":
    unittest.main()
