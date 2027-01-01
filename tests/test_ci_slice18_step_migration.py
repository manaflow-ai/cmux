#!/usr/bin/env python3
"""YAML-Exodus Slice 18: sdk-python-validate, sdk-rust-validate, webviews-per-file-runner-unit,
and remote-daemon-tests gate run in the step-table linux job on feat-cmux-next PRs."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps


SKIP_PR = "github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next'"


class Slice18StepMigrationTest(unittest.TestCase):
    def test_steps_loaded_with_expected_metadata(self) -> None:
        table = ci_steps.load(ROOT / "ci" / "steps.toml")
        steps = table.steps

        py = steps["sdk-python-validate"]
        self.assertEqual(py.job, "linux")
        self.assertIs(py.reads_diff, False)
        self.assertIs(py.land_gate, True)
        self.assertIn("cmux-tui/bindings/python/**", py.inputs)
        self.assertIn("check_package_license.py wheel", py.run)

        rs = steps["sdk-rust-validate"]
        self.assertEqual(rs.job, "linux")
        self.assertIs(rs.reads_diff, False)
        self.assertIs(rs.land_gate, True)
        self.assertIn("cmux-tui/bindings/rust/**", rs.inputs)
        self.assertIn("cargo test --locked -p cmux-sdk", rs.run)

        wv = steps["webviews-per-file-runner-unit"]
        self.assertEqual(wv.job, "linux")
        self.assertIs(wv.reads_diff, False)
        self.assertIs(wv.land_gate, True)
        self.assertIn("tests/test_webviews_tests_per_file.py", wv.inputs)
        self.assertIn("python3 tests/test_webviews_tests_per_file.py", wv.run)

    def test_workflows_skip_migrated_jobs_on_feat_cmux_next_prs(self) -> None:
        cases = [
            ("sdk-publish-python.yml", "build"),
            ("remote-daemon.yml", "remote-daemon-tests"),
        ]
        for wf_name, job_name in cases:
            doc = yaml.safe_load((ROOT / ".github" / "workflows" / wf_name).read_text(encoding="utf-8"))
            job = doc["jobs"][job_name]
            self.assertIn(SKIP_PR, str(job.get("if") or ""), f"{wf_name}:{job_name} missing feat-cmux-next PR skip")


if __name__ == "__main__":
    unittest.main()
