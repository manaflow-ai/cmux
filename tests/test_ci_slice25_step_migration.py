#!/usr/bin/env python3
"""Structural guards for YAML-Exodus Slice 25 pure-tree Linux unit steps."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402

SLICE25_STEPS = {
    "access-levels-unit": (
        "scripts/ci/access_levels.py",
        "tests/test_ci_access_levels.py",
    ),
    "tailnet-go-unit": (
        "scripts/ci/tailnet-go.sh",
        "cmux-tui/crates/cmux-tailnet/go-version",
        "tests/test_tailnet_go.py",
    ),
    "webviews-tests-per-file-unit": (
        "scripts/ci/run-webviews-tests.sh",
        "scripts/ci/webviews_test_shards.py",
        "tests/test_webviews_tests_per_file.py",
    ),
    "rust-daemon-miss-builds-unit": (
        "scripts/cmux-next/build-acpmux.sh",
        "scripts/cmux-next/build-optchat-chief.sh",
        "scripts/cmux-next/tests/rust-daemon-miss-builds.test.sh",
    ),
    "actions-artifact-prune-unit": (
        "scripts/ci/actions_artifact_prune.py",
        "tests/test_actions_artifact_prune.py",
    ),
}


class Slice25StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_slice25_steps_are_pure_tree_reusable_land_gates(self) -> None:
        for name, required_inputs in SLICE25_STEPS.items():
            with self.subTest(step=name):
                step = self.steps[name]
                self.assertEqual(step.job, "linux")
                self.assertEqual(step.tier, "pr")
                self.assertIs(step.land_gate, False)
                self.assertIs(step.reads_diff, False)
                self.assertIs(step.reuse, True)
                self.assertIs(ci_steps.reusable(step), True)
                self.assertEqual(step.needs, ())
                self.assertIn("**/*.md", step.ignore)
                self.assertIn(f"ci/steps.d/{name}.toml", step.inputs)
                for path in required_inputs:
                    self.assertIn(path, step.inputs)
                    self.assertTrue(ci_steps.routed(step, [path], pr_scope=False))
                self.assertFalse(ci_steps.routed(step, ["docs/unrelated.md"], pr_scope=False))


    def test_webviews_tests_per_file_timeout_handles_contention(self) -> None:
        self.assertGreaterEqual(self.steps["webviews-tests-per-file-unit"].timeout, 300)


if __name__ == "__main__":
    unittest.main()
