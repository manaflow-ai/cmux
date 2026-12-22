#!/usr/bin/env python3
"""YAML-Exodus Slice 16: cas-replay.yml (5 PR jobs) and cmux-next-degenerate-lab.yml
(3 PR jobs) retire from feat-cmux-next PRs in favor of ci/steps.d/cas-replay-tests.toml
and ci/steps.d/degenerate-lab-unit.toml."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps


class Slice16StepMigrationTest(unittest.TestCase):
    def test_steps_loaded_with_expected_metadata(self) -> None:
        table = ci_steps.load(ROOT / "ci" / "steps.toml")
        steps = table.steps

        cas = steps["cas-replay-tests"]
        self.assertEqual(cas.job, "linux")
        self.assertIs(cas.reads_diff, False)
        self.assertIs(cas.land_gate, True)
        self.assertIn("cmux-tui/crates/cmux-cas/**", cas.inputs)
        self.assertIn("cargo test -p cmux-cas --locked", cas.run)
        self.assertIn("tests/test_verify_cas_replay_artifact.py", cas.run)

        lab = steps["degenerate-lab-unit"]
        self.assertEqual(lab.job, "linux")
        self.assertIs(lab.reads_diff, False)
        self.assertIs(lab.land_gate, True)
        self.assertIn("scripts/cmux-next/degenerate-lab/**", lab.inputs)
        self.assertIn("python3 -I scripts/cmux-next/degenerate-lab/test_lab.py", lab.run)

    def test_workflows_ignore_feat_cmux_next_pull_requests(self) -> None:
        for wf_name in ("cas-replay.yml", "cmux-next-degenerate-lab.yml"):
            doc = yaml.safe_load((ROOT / ".github" / "workflows" / wf_name).read_text(encoding="utf-8"))
            on = doc.get("on", doc.get(True))
            self.assertIn(
                "feat-cmux-next",
                on["pull_request"].get("branches-ignore", []),
                f"{wf_name} must ignore feat-cmux-next on pull_request",
            )


if __name__ == "__main__":
    unittest.main()
