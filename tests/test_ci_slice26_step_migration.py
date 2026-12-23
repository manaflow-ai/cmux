#!/usr/bin/env python3
"""Structural guards for YAML-Exodus Slice 26 pure-tree Linux unit steps."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402

SLICE26_STEPS = {
    "cmux-next-kill-switches-unit": (
        "scripts/cmux-next/check-kill-switches.py",
        "tests/test_cmux_next_kill_switches.py",
    ),
    "nightly-timing-unit": (
        "scripts/ci/nightly_timing.py",
        "tests/test_nightly_timing.py",
    ),
    "cmux-next-update-dev-daily-unit": (
        "scripts/cmux-next/update-dev-daily.sh",
        "tests/test_cmux_next_update_dev_daily.py",
    ),
    "cmux-next-classic-to-next-unit": (
        "scripts/cmux-next/classic-to-next.py",
        "tests/fixtures/classic-to-next/session-com.cmuxterm.app.json",
        "tests/test_cmux_next_classic_to_next.py",
    ),
    "verify-final-dmg-staple-modes-unit": (
        ".github/workflows/nightly.yml",
        "scripts/ci/background_build.py",
        "scripts/ci/nightly-steps/final-dmg-mount.sh",
        "scripts/ci/nightly-steps/one-job.sh",
        "scripts/ci/nightly-steps/verify-final-dmg.sh",
        "scripts/ci/verify-dmg-artifact.sh",
        "tests/test_verify_final_dmg_staple_modes.py",
    ),
    "cmux-tui-headless-debug-workflow-unit": (
        ".github/workflows/cmux-tui-headless-debug.yml",
        ".github/workflows/cmux-tui-sdks.yml",
        "tests/workflow_jobs.py",
        "tests/test_cmux_tui_headless_debug_workflow.py",
    ),
}


class Slice26StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_slice26_steps_are_pure_tree_reusable_pr_steps(self) -> None:
        for name, probe_paths in SLICE26_STEPS.items():
            with self.subTest(step=name):
                step = self.steps[name]
                self.assertEqual(step.job, "linux")
                self.assertEqual(step.tier, "pr")
                self.assertIs(step.land_gate, False)
                self.assertIs(step.reads_diff, False)
                self.assertIs(step.reuse, True)
                self.assertIs(ci_steps.reusable(step), True)
                self.assertEqual(step.needs, ())
                self.assertGreaterEqual(step.timeout, 180)
                self.assertIn("**/*.md", step.ignore)
                self.assertIn(f"ci/steps.d/{name}.toml", step.inputs)
                for path in probe_paths:
                    self.assertTrue(
                        ci_steps.routed(step, [path]),
                        f"{name} did not route on {path}",
                    )

    def test_slice26_steps_ignore_unrelated_docs_and_sources(self) -> None:
        for name in SLICE26_STEPS:
            with self.subTest(step=name):
                step = self.steps[name]
                self.assertFalse(ci_steps.routed(step, ["README.md"]))
                self.assertFalse(ci_steps.routed(step, ["plans/cmux-next/notes.md"]))
                self.assertFalse(
                    ci_steps.routed(step, ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/Unrelated.swift"])
                )


if __name__ == "__main__":
    unittest.main()
