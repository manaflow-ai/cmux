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


class NightlySimRunnerLabels(unittest.TestCase):
    """Label resolution and host admission by served labels and vCPU size (cmux#80571)."""
    def make_sim(self, job, *, jobs=None, scenario=None):
        all_jobs = dict(jobs or {})
        all_jobs.setdefault("build", job)
        base = {
            "runs": [{"id": "r1", "event": "push", "sha": "a" * 40}],
            "runners": {
                "hosts": [
                    {
                        "name": "runner-a",
                        "served_labels": ["cmux-linux", "cmux-owned-build-x64-8vcpu"],
                        "ncpu": 8,
                    }
                ]
            },
        }
        if scenario:
            base.update(scenario)
        sim = load_sim().Sim({"name": "routing-test", "jobs": all_jobs}, base, ROOT)
        run = sim.runs[0]
        ev = sim.evaluator(
            run,
            sim.ctx(run, "build"),
            {"success": lambda: True, "failure": lambda: False, "cancelled": lambda: False},
        )
        return sim, run, ev

    def test_workflow_runs_on_expression_is_resolved(self):
        job = {"runs-on": "cmux-owned-build-x64-${{ inputs.size }}vcpu", "steps": []}
        sim, run, ev = self.make_sim(
            job,
            scenario={
                "runs": [
                    {
                        "id": "r1",
                        "event": "workflow_dispatch",
                        "sha": "a" * 40,
                        "inputs": {"size": "8"},
                    }
                ]
            },
        )
        labels, reason = sim._resolve_labels(run, "build", job, ev)
        self.assertEqual(labels, ["cmux-owned-build-x64-8vcpu"])
        self.assertEqual(reason, "")

    def test_unresolved_workflow_expression_uses_controller_key_labels(self):
        route = {"runs-on": "cmux-linux", "steps": []}
        build = {
            "needs": ["route"],
            "runs-on": "${{ needs.route.outputs.runner }}",
            "steps": [],
        }
        sim, run, ev = self.make_sim(
            build,
            jobs={"route": route},
            scenario={
                "controller": {"key_labels": {"build": ["cmux-owned-build-x64-8vcpu"]}}
            },
        )
        labels, reason = sim._resolve_labels(run, "build", build, ev)
        self.assertEqual(labels, ["cmux-owned-build-x64-8vcpu"])
        self.assertIn("controller key_labels", reason)

    def test_host_requires_every_served_label(self):
        sim, _, _ = self.make_sim(
            {"runs-on": ["cmux-linux", "cmux-glaeda-signing"], "steps": []},
            scenario={
                "runners": {
                    "hosts": [
                        {"name": "runner-a", "served_labels": ["cmux-linux"], "ncpu": 32}
                    ]
                }
            },
        )
        eligible, reason = sim._host_can_run(["cmux-linux", "cmux-glaeda-signing"])
        self.assertFalse(eligible)
        self.assertIn("missing", reason)

    def test_host_vcpu_requirement_rejects_small_and_accepts_large(self):
        sim, _, _ = self.make_sim({"runs-on": "cmux-linux-16vcpu", "steps": []})
        self.assertFalse(sim._host_can_run(["cmux-linux-16vcpu"])[0])
        sim.runner_hosts[0]["ncpu"] = 16
        self.assertTrue(sim._host_can_run(["cmux-linux-16vcpu"])[0])
        self.assertTrue(load_sim().vcpu_fits(["cmux-xl"], 16))
        self.assertFalse(load_sim().vcpu_fits(["cmux-xl"], 8))


if __name__ == "__main__":
    unittest.main()
