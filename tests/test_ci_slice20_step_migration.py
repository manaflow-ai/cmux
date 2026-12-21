#!/usr/bin/env python3
"""Tests for YAML-Exodus Slice 20 step-table migrations."""

from __future__ import annotations

import pathlib
import sys
import unittest
import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


class Slice20StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.steps = ci_steps.load(ROOT / "ci" / "steps.toml").steps

    def test_presence_worker_tests_step(self) -> None:
        step = self.steps["presence-worker-tests"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.reads_diff)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("workers/presence/**", step.inputs)
        self.assertIn("scripts/ci/ensure-bun.sh", step.run)
        self.assertIn("bun run relay-catalog:check", step.run)
        self.assertIn("bun run typecheck", step.run)
        self.assertIn("bun test", step.run)

    def test_nightly_sim_rules_step(self) -> None:
        step = self.steps["nightly-sim-rules"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.reads_diff)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("scripts/nightly-sim/**", step.inputs)
        self.assertIn("scripts/nightly-sim/test_stepgraph.py", step.run)
        self.assertIn("scripts/ci/nightly_timing.py check --trials 4000", step.run)

    def test_car_guards_unit_step_and_workflow_gate(self) -> None:
        step = self.steps["car-guards-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.reads_diff)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("tests/test_car_guards.py", step.inputs)
        self.assertIn("python3 -I tests/test_car_guards.py", step.run)

        doc = yaml.safe_load((ROOT / ".github" / "workflows" / "cmux-next-car-guards.yml").read_text(encoding="utf-8"))
        plan_if = str(doc["jobs"]["plan"]["if"])
        self.assertIn("github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next'", plan_if)


if __name__ == "__main__":
    unittest.main()
