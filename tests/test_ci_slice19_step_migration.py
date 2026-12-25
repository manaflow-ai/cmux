#!/usr/bin/env python3
"""YAML-Exodus Slice 19: sdk-bindings-codegen, ios-app-store-rules, and
cmux-tui-router-replay run in the step-table linux job on feat-cmux-next PRs."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps


SKIP_PR = "github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next'"


class Slice19StepMigrationTest(unittest.TestCase):
    def test_steps_loaded_with_expected_metadata(self) -> None:
        table = ci_steps.load(ROOT / "ci" / "steps.toml")
        steps = table.steps

        codegen = steps["sdk-bindings-codegen"]
        self.assertEqual(codegen.job, "linux")
        self.assertIs(codegen.reads_diff, False)
        self.assertIs(codegen.land_gate, True)
        self.assertIn("cmux-tui/bindings/codegen/**", codegen.inputs)
        self.assertIn("cmux-tui/bindings/conformance/test_runner.py", codegen.run)

        ios_rules = steps["ios-app-store-rules"]
        self.assertEqual(ios_rules.job, "linux")
        self.assertIs(ios_rules.reads_diff, False)
        self.assertIs(ios_rules.land_gate, True)
        self.assertIn("scripts/cmux-next/check-app-store-rules.py", ios_rules.inputs)
        self.assertIn("python3 tests/test_ios_app_review_gate.py", ios_rules.run)
        self.assertIn("python3 scripts/cmux-next/check-app-store-rules.py --source .", ios_rules.run)

        replay = steps["cmux-tui-router-replay"]
        self.assertEqual(replay.job, "linux")
        self.assertIs(replay.reads_diff, True)
        self.assertIs(replay.land_gate, True)
        self.assertIn("scripts/ci/affected_jobs_replay.py", replay.inputs)
        self.assertIn("affected_jobs_replay.py --base-ref HEAD^1 --limit 30", replay.run)

    def test_cmux_tui_spec_skips_router_replay_on_feat_cmux_next_prs(self) -> None:
        doc = yaml.safe_load((ROOT / ".github" / "workflows" / "cmux-tui-spec.yml").read_text(encoding="utf-8"))
        job = doc["jobs"]["router-replay"]
        self.assertIn(SKIP_PR, str(job.get("if") or ""), "cmux-tui-spec.yml:router-replay missing feat-cmux-next PR skip")


if __name__ == "__main__":
    unittest.main()
