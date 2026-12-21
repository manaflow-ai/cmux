#!/usr/bin/env python3
"""YAML-Exodus Slice 17: bench-relevance-pr, sdk-go-validate, screen-share-netem-unit,
and swift-acpmux-protocol check run in the step-table linux job on feat-cmux-next PRs."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps


SKIP_PR = "github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next'"


class Slice17StepMigrationTest(unittest.TestCase):
    def test_steps_loaded_with_expected_metadata(self) -> None:
        table = ci_steps.load(ROOT / "ci" / "steps.toml")
        steps = table.steps

        bench = steps["bench-relevance-pr"]
        self.assertEqual(bench.job, "linux")
        self.assertIs(bench.reads_diff, True)
        self.assertIs(bench.land_gate, False)
        self.assertIn("scripts/bench/**", bench.inputs)
        self.assertIn("scripts/bench/cmux-bench for-paths", bench.run)

        go_sdk = steps["sdk-go-validate"]
        self.assertEqual(go_sdk.job, "linux")
        self.assertIs(go_sdk.reads_diff, False)
        self.assertIs(go_sdk.land_gate, True)
        self.assertIn("cmux-tui/bindings/go/**", go_sdk.inputs)
        self.assertIn("go test ./...", go_sdk.run)
        self.assertIn("check_package_license.py go-module", go_sdk.run)

        netem = steps["screen-share-netem-unit"]
        self.assertEqual(netem.job, "linux")
        self.assertIs(netem.reads_diff, False)
        self.assertIs(netem.land_gate, True)
        self.assertIn("cmux-tui/crates/cmux-rd-host/scripts/**", netem.inputs)
        self.assertIn("test_screen_share_netem.py", netem.run)

    def test_workflows_skip_migrated_jobs_on_feat_cmux_next_prs(self) -> None:
        cases = [
            ("bench-relevance-pr.yml", "bench"),
            ("sdk-publish-go.yml", "validate-go-module"),
            ("swift-acpmux-protocol.yml", "check"),
        ]
        for wf_name, job_name in cases:
            doc = yaml.safe_load((ROOT / ".github" / "workflows" / wf_name).read_text(encoding="utf-8"))
            job = doc["jobs"][job_name]
            self.assertIn(SKIP_PR, str(job.get("if") or ""), f"{wf_name}:{job_name} missing feat-cmux-next PR skip")


if __name__ == "__main__":
    unittest.main()
