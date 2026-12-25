#!/usr/bin/env python3
"""Guards for YAML-Exodus Slice 32 pure-tree step-table migrations."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ci_steps  # noqa: E402

SLICE32_STEPS = (
    "cmux-tui-scripts-unit",
    "cmux-doctor-unit",
    "server-release-render-unit",
    "analyze-ios-network-log-unit",
)


class Slice32StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci/steps.toml")

    def test_slice32_steps_registered_with_pure_tree_metadata(self) -> None:
        for name in SLICE32_STEPS:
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
