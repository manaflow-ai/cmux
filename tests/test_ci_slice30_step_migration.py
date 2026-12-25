#!/usr/bin/env python3
"""Guards for YAML-Exodus Slice 30 pure-tree step-table migrations."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ci_steps  # noqa: E402

SLICE30_STEPS = (
    "ci-owned-catch-up-unit",
    "ci-fetch-complexity-base-unit",
    "ci-fixit-lint-unit",
    "ci-frame-pacing-summary-unit",
    "stale-agent-prs-unit",
    "auto-journal-nightly-artifact-unit",
)


class Slice30StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci/steps.toml")

    def test_slice30_steps_registered_with_pure_tree_metadata(self) -> None:
        for name in SLICE30_STEPS:
            with self.subTest(step=name):
                self.assertIn(name, self.table.steps)
                step = self.table.steps[name]
                self.assertEqual(step.job, "linux")
                self.assertFalse(step.reads_diff)
                self.assertEqual(step.tier, "pr")
                self.assertFalse(step.land_gate)
                self.assertEqual(list(step.needs), [])
                self.assertIn("**/*.md", step.ignore)
                self.assertGreaterEqual(step.timeout, 120)
                self.assertIn(f"ci/steps.d/{name}.toml", step.inputs)


if __name__ == "__main__":
    unittest.main()
