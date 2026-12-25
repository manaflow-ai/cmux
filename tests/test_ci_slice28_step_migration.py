#!/usr/bin/env python3
"""Structural guards for YAML-Exodus Slice 28 pure-tree Linux unit steps."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402

SLICE28_STEPS = {
    "workflow-file-size-unit": (
        ".github/workflows/ci-guards.yml",
        "tests/test_workflow_file_size.py",
    ),
    "ci-web-bundle-builders-bun-unit": (
        ".github/workflows/ci-guards.yml",
        "tests/test_ci_web_bundle_builders_set_up_bun.py",
    ),
    "ci-dispatch-ref-lipo-archs-unit": (
        ".github/workflows/ci-guards.yml",
        "tests/test_ci_dispatch_ref_and_lipo_archs.py",
    ),
    "ci-fleet-test-products-unit": (
        "scripts/ci/fleet-test-products.py",
        "tests/test_ci_fleet_test_products.py",
    ),
    "advisory-job-names-unit": (
        ".github/workflows/ci-guards.yml",
        "tests/test_advisory_job_names.py",
    ),
    "ci-ios-sim-public-requeue-unit": (
        "scripts/ci/ios_sim_public.py",
        "tests/test_ci_ios_sim_public_requeue.py",
    ),
}


class Slice28StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_slice28_steps_are_pure_tree_reusable_pr_steps(self) -> None:
        for name, probe_paths in SLICE28_STEPS.items():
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

    def test_slice28_steps_ignore_unrelated_docs_and_sources(self) -> None:
        for name in SLICE28_STEPS:
            with self.subTest(step=name):
                step = self.steps[name]
                self.assertFalse(ci_steps.routed(step, ["README.md"]))
                self.assertFalse(ci_steps.routed(step, ["plans/cmux-next/notes.md"]))
                self.assertFalse(
                    ci_steps.routed(step, ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/Unrelated.swift"])
                )


if __name__ == "__main__":
    unittest.main()
