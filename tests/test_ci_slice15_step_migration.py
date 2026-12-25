#!/usr/bin/env python3
"""YAML-Exodus Slice 15: cmux-browser host-tests, swift-linux-packages linux-targets, and
cmux-next-size-budget web-host run in ci/steps.d/*.toml on feat-cmux-next pull requests."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps


SKIP_PR = "github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next'"


class Slice15StepMigrationTest(unittest.TestCase):
    def test_steps_loaded_with_expected_metadata(self) -> None:
        table = ci_steps.load(ROOT / "ci" / "steps.toml")
        steps = table.steps

        browser = steps["cmux-browser-host-tests"]
        self.assertEqual(browser.job, "linux")
        self.assertIs(browser.reads_diff, False)
        self.assertIs(browser.land_gate, True)
        self.assertIn("cmux-browser/**", browser.inputs)
        self.assertIn("./cmux-browser/scripts/run-host-tests.sh", browser.run)

        swift = steps["swift-linux-targets"]
        self.assertEqual(swift.job, "linux")
        self.assertIs(swift.reads_diff, False)
        self.assertIs(swift.land_gate, True)
        self.assertIn("scripts/ci/swift_linux_targets.py", swift.inputs)
        self.assertIn("python3 scripts/ci/swift_linux_targets.py --verify", swift.run)

        web_host = steps["web-host-first-load"]
        self.assertEqual(web_host.job, "linux")
        self.assertIs(web_host.reads_diff, False)
        self.assertIs(web_host.land_gate, False)
        self.assertIn("webviews/**", web_host.inputs)
        self.assertIn("./scripts/cmux-next/build-web-host.sh", web_host.run)
        self.assertIn("first-load-size.mjs", web_host.run)

    def test_workflows_skip_migrated_jobs_on_feat_cmux_next_prs(self) -> None:
        cases = [
            ("cmux-browser.yml", "host-tests"),
            ("swift-linux-packages.yml", "linux-targets"),
            ("cmux-next-size-budget.yml", "web-host"),
        ]
        for wf_name, job_name in cases:
            doc = yaml.safe_load((ROOT / ".github" / "workflows" / wf_name).read_text(encoding="utf-8"))
            job = doc["jobs"][job_name]
            self.assertIn(SKIP_PR, str(job.get("if") or ""), f"{wf_name}:{job_name} missing feat-cmux-next PR skip")


if __name__ == "__main__":
    unittest.main()
