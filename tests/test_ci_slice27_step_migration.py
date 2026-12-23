#!/usr/bin/env python3
"""Structural guards for YAML-Exodus Slice 27 pure-tree Linux unit steps."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402

SLICE27_STEPS = {
    "pr-proof-section-unit": (
        "scripts/ci/pr_proof_section.py",
        "tests/test_pr_proof_section.py",
    ),
    "ci-pool-make-room-unit": (
        ".github/workflows/cmux-tui-build-package.yml",
        "scripts/ci/pool-make-room.sh",
        "tests/test_ci_pool_make_room.py",
    ),
    "ci-hot-verify-checkout-bounded-unit": (
        ".github/workflows/cmux-next-hot-verify.yml",
        "tests/test_ci_hot_verify_checkout_bounded.py",
    ),
    "ci-ios-sim-public-user-agent-unit": (
        "scripts/ci/ios_sim_public.py",
        "tests/test_ci_ios_sim_public_user_agent.py",
    ),
    "ci-bun-pin-unit": (
        ".github/workflows/ci-guards.yml",
        "webviews/package.json",
        "tests/test_ci_bun_pin.py",
    ),
    "pr-cloud-backend-check-unit": (
        ".github/cloud-backend-paths.json",
        ".github/workflows/pr-body-checks.yml",
        "ci/steps.toml",
        "scripts/ci/pr_cloud_backend_check.py",
        "tests/test_pr_cloud_backend_check.py",
    ),
}


class Slice27StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_slice27_steps_are_pure_tree_reusable_pr_steps(self) -> None:
        for name, probe_paths in SLICE27_STEPS.items():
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

    def test_slice27_steps_ignore_unrelated_docs_and_sources(self) -> None:
        for name in SLICE27_STEPS:
            with self.subTest(step=name):
                step = self.steps[name]
                self.assertFalse(ci_steps.routed(step, ["README.md"]))
                self.assertFalse(ci_steps.routed(step, ["plans/cmux-next/notes.md"]))
                self.assertFalse(
                    ci_steps.routed(step, ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/Unrelated.swift"])
                )


if __name__ == "__main__":
    unittest.main()
