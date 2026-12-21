#!/usr/bin/env python3
"""Tests for YAML-Exodus Slice 25 step-table migrations."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


class Slice25StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_start_cmux_profiling_unit_step(self) -> None:
        step = self.steps["start-cmux-profiling-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("Resources/bin/start-cmux-profiling", step.inputs)
        self.assertIn("Resources/bin/submit-cmux-profile", step.inputs)
        self.assertIn("bash tests/test_start_cmux_profiling.sh", step.run)

    def test_nightly_client_commit_unit_step(self) -> None:
        step = self.steps["nightly-client-commit-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("scripts/ci/resolve-cmux-tui-client-commit.sh", step.inputs)
        self.assertIn("scripts/ci/nightly-steps/require-app-cmux-tui-tree.sh", step.inputs)
        self.assertIn("bash tests/test_ci_resolve_cmux_tui_client_commit.sh", step.run)
        self.assertIn("bash tests/test_nightly_require_app_cmux_tui_tree.sh", step.run)

    def test_ci_guard_structure_unit_step(self) -> None:
        step = self.steps["ci-guard-structure-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn(".github/workflows/ci-guards.yml", step.inputs)
        self.assertIn("scripts/lint-stored-dispatch-work-items.py", step.inputs)
        self.assertIn("scripts/ci/base_red_excuse.py", step.inputs)
        self.assertIn("python3 tests/test_ci_source_lint_guard_structure.py", step.run)
        self.assertIn("python3 tests/test_lint_stored_dispatch_work_items.py", step.run)
        self.assertIn("python3 tests/test_ci_guard_check_isolation.py", step.run)

    def test_algo_stays_private_guard_step(self) -> None:
        step = self.steps["algo-stays-private-guard"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("cmux-tui/Cargo.toml", step.inputs)
        self.assertIn("cmux-tui/**/Cargo.toml", step.inputs)
        self.assertIn("Native/**/Cargo.toml", step.inputs)
        self.assertIn("python3 tests/test_algo_stays_private.py", step.run)

    def test_cmux_tui_go_pane_unit_step(self) -> None:
        step = self.steps["cmux-tui-go-pane-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ("go",))
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("cmux-tui/bindings/go-pane/**", step.inputs)
        self.assertIn("go test -race -count=1 ./...", step.run)

    def test_routing_and_doc_ignore(self) -> None:
        cases = [
            (
                "start-cmux-profiling-unit",
                ["Resources/bin/start-cmux-profiling"],
                ["README.md"],
            ),
            (
                "nightly-client-commit-unit",
                ["scripts/ci/resolve-cmux-tui-client-commit.sh"],
                ["README.md"],
            ),
            (
                "ci-guard-structure-unit",
                ["scripts/lint-stored-dispatch-work-items.py"],
                ["README.md"],
            ),
            (
                "algo-stays-private-guard",
                ["Native/OptChat/optchat-chief/Cargo.toml"],
                ["README.md"],
            ),
            (
                "cmux-tui-go-pane-unit",
                ["cmux-tui/bindings/go-pane/validate.go"],
                ["cmux-tui/bindings/go-pane/README.md"],
            ),
        ]
        for step_name, trigger_paths, doc_paths in cases:
            with self.subTest(step=step_name):
                routed = ci_steps.route(self.table, trigger_paths, tier="push")
                self.assertIn(step_name, routed.get("linux", []))
                routed_docs = ci_steps.route(self.table, doc_paths, tier="push")
                self.assertNotIn(step_name, routed_docs.get("linux", []))


if __name__ == "__main__":
    unittest.main()
