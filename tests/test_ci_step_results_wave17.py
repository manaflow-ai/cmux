#!/usr/bin/env python3
"""Structural guards for Step-Results Wave 17 (ci-artifact-transport input closure)."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


class StepResultsWave17Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_ci_artifact_transport_closes_all_live_reads(self) -> None:
        step = self.steps["ci-artifact-transport"]
        self.assertIs(step.reads_diff, False)
        self.assertIs(step.reuse, True)
        self.assertIs(ci_steps.reusable(step), True)
        for path in (
            ".github/workflows/nightly.yml",
            "scripts/ci/ci_process_tree.py",
            "tests/fleet_test_host.py",
            "tests/test-execution.d/ci.toml",
            "scripts/ci/parallel_artifact_download.py",
            "tests/test_ci_parallel_artifact_transport.py",
        ):
            with self.subTest(path=path):
                self.assertTrue(
                    ci_steps.routed(step, [path]),
                    f"ci-artifact-transport did not route on {path}",
                )

    def test_ci_artifact_transport_still_ignores_unrelated_paths(self) -> None:
        step = self.steps["ci-artifact-transport"]
        self.assertFalse(ci_steps.routed(step, ["README.md"]))
        self.assertFalse(ci_steps.routed(step, ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/Unrelated.swift"]))


if __name__ == "__main__":
    unittest.main()
