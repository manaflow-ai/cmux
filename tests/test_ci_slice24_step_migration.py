#!/usr/bin/env python3
"""Tests for YAML-Exodus Slice 24 step-table migrations."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


class Slice24StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_windows_security_parity_unit_step(self) -> None:
        step = self.steps["windows-security-parity-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("scripts/ci/check-windows-security-parity.py", step.inputs)
        self.assertIn("cmux-tui/crates/cmux-server/src/pairing/protect.rs", step.inputs)
        self.assertIn("scripts/cmux-next/cef-manifest.json", step.inputs)
        self.assertIn("python3 scripts/ci/tests/test_windows_security_parity.py", step.run)

    def test_package_resolved_policy_unit_step(self) -> None:
        step = self.steps["package-resolved-policy-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("scripts/check-package-resolved-policy.py", step.inputs)
        self.assertIn("tests/git_fixture_env.py", step.inputs)
        self.assertIn("python3 tests/test_package_resolved_policy_remote_inputs.py", step.run)
        self.assertIn("python3 tests/test_check_package_resolved_policy.py", step.run)

    def test_ci_source_guards_unit_step(self) -> None:
        step = self.steps["ci-source-guards-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("scripts/ci/check_huge_files.py", step.inputs)
        self.assertIn("scripts/ci/check_test_struct_literals.py", step.inputs)
        self.assertIn("scripts/ci/cmux_next_fast_gates.py", step.inputs)
        self.assertIn("tests/git_fixture_env.py", step.inputs)
        self.assertIn("python3 tests/test_ci_check_huge_files.py", step.run)
        self.assertIn("python3 tests/test_ci_check_test_struct_literals.py", step.run)

    def test_zsh_shell_integration_unit_step(self) -> None:
        step = self.steps["zsh-shell-integration-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("Resources/cmux-cli-path/zsh/**", step.inputs)
        self.assertIn("Resources/shell-integration/cmux-zsh-integration.zsh", step.inputs)
        self.assertIn("bash scripts/cmux-next/tests/cli-path-folder-access.test.sh", step.run)
        self.assertIn("python3 tests/test_issue_4148_remote_p10k_keyboard_reset.py", step.run)

    def test_swift_build_diagnostics_unit_step(self) -> None:
        step = self.steps["swift-build-diagnostics-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("scripts/ci/swift_incremental_diagnostics.py", step.inputs)
        self.assertIn("scripts/ci/build_graph_health.py", step.inputs)
        self.assertIn("scripts/reload.sh", step.inputs)
        self.assertIn("scripts/measure/dev-loop/debug_link.sh", step.inputs)
        self.assertIn("python3 tests/test_swift_incremental_diagnostics.py", step.run)
        self.assertIn("python3 tests/test_build_graph_health.py", step.run)

    def test_routing_and_doc_ignore(self) -> None:
        cases = [
            (
                "windows-security-parity-unit",
                ["cmux-tui/crates/cmux-server/src/pairing/protect.rs"],
                ["scripts/ci/README.md"],
            ),
            (
                "package-resolved-policy-unit",
                ["scripts/check-package-resolved-policy.py"],
                ["README.md"],
            ),
            (
                "ci-source-guards-unit",
                ["scripts/ci/check_huge_files.py"],
                ["README.md"],
            ),
            (
                "zsh-shell-integration-unit",
                ["Resources/shell-integration/cmux-zsh-integration.zsh"],
                ["Resources/cmux-cli-path/zsh/README.md"],
            ),
            (
                "swift-build-diagnostics-unit",
                ["scripts/reload.sh"],
                ["README.md"],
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
