#!/usr/bin/env python3
"""Tests for Step-Results Wave 14: false-hit closures, api-compat-surface inputs, and pure-tree annotations."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


class StepResultsWave14Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_live_false_hit_and_non_hermetic_steps_disable_reuse(self) -> None:
        for name in (
            "cmux-vm-cloud",
            "guard-steps-reached",
            "workflow-runner-guards",
            "wire-lockstep-peers",
            "acpmux-skew-matrix",
        ):
            with self.subTest(step=name):
                step = self.steps[name]
                self.assertIs(step.reuse, False)
                self.assertIs(ci_steps.reusable(step), False)

    def test_api_compat_surface_closes_cargo_and_registry_inputs_and_marks_pure_tree(self) -> None:
        step = self.steps["api-compat-surface"]
        self.assertIs(step.reuse, True)
        self.assertIs(ci_steps.reusable(step), True)
        self.assertIs(step.reads_diff, False)
        for required_input in (
            "cmux-tui/Cargo.toml",
            "cmux-tui/Cargo.lock",
            "cmux-tui/rust-toolchain.toml",
            ".cargo/**",
            "cmux-tui/spec/*.json",
            "cmux-tui/crates/*/spec/*.json",
            "cmux-next-ios/rust/crates/*/*.json",
        ):
            self.assertIn(required_input, step.inputs)

    def test_acpmux_icount_and_agent_pane_real_acpmux_invariants(self) -> None:
        icount = self.steps["acpmux-icount"]
        self.assertIs(icount.reads_diff, False)
        self.assertEqual(icount.inputs_from, "ci/steps.d/acpmux-icount.reads")
        # acpmux compiles SKILL.md files via include_str!, so **/*.md must not be ignored wholesale.
        self.assertNotIn("**/*.md", icount.ignore)

        real_acpmux = self.steps["agent-pane-real-acpmux"]
        # web_subareas.py has agent_pane reads the PR diff and exits 0 when untouched; must stay reads_diff = True.
        self.assertIs(real_acpmux.reads_diff, True)
        self.assertIn("web_subareas.py has agent_pane", real_acpmux.run)

    def test_wave14_pure_tree_steps_marked_reads_diff_false(self) -> None:
        expected_pure_tree = (
            "api-compat-surface",
            "api-workerd-gate",
            "app-platform",
            "automation-bench",
            "cache-receipts",
            "ci-artifact-transport",
            "ci-artifact-worker",
            "cloud-vm-image-lock",
            "cmux-tui-lib-deps",
            "indexnow",
            "ios-connection-notices",
            "labels-manifest",
            "linux-action-export-sources",
            "mobile-live-tests-ios-only-types",
            "mux",
            "new-tab-split-acceptance",
            "package-conventions-tests",
            "recording-shifts",
            "repair-nightly-appcast",
            "reusable-workflow-permissions",
            "risk-tier-tests",
            "shim-cpp",
            "skill-contracts",
            "static-capability-runtime-only",
            "terminal-hang-release-gate",
            "update-replay-diagnostics",
            "vendored-agent-cursor",
            "vm-image-pins",
        )
        for name in expected_pure_tree:
            with self.subTest(step=name):
                step = self.steps[name]
                self.assertIs(step.reads_diff, False)
                self.assertIs(ci_steps.reusable(step), True)

    def test_wave14_md_ignores_skip_docs_only_routing(self) -> None:
        cases = [
            ("ci-artifact-worker", "workers/ci-artifacts/README.md", "workers/ci-artifacts/src/index.ts", "push"),
            ("cmux-vm-sdk", "workers/cmux-vm/sdk/README.md", "workers/cmux-vm/sdk/src/index.ts", "push"),
            ("fleet-artifact-cdn-test", "workers/fleet-artifacts/README.md", "workers/fleet-artifacts/src/index.mjs", "push"),
            ("agent-brands-drift", "design/agent-icons/README.md", "design/agent-icons/claude.svg", "pr"),
            ("linux-action-export-sources", "Packages/macOS/CmuxNext/Sources/CmuxNextActions/README.md", "Packages/macOS/CmuxNext/LinuxActionExports/sources.txt", "pr"),
            ("mobile-live-tests-ios-only-types", "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/README.md", "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/Live.swift", "pr"),
            ("new-tab-split-acceptance", "scripts/cmux-next/fixtures/new-tab-split-baseline/README.md", "scripts/cmux-next/new_tab_split_acceptance.py", "pr"),
            ("package-conventions-tests", "Packages/Shared/README.md", "scripts/lint-ios-package-conventions.sh", "pr"),
            ("shim-cpp", "Packages/macOS/CmuxNext/CEFShim/README.md", "Packages/macOS/CmuxNext/CEFShim/shim.h", "push"),
            ("terminal-hang-release-gate", "Packages/Shared/CMUXMobileCore/README.md", "scripts/terminal-hang-release-gate.py", "pr"),
        ]
        for step_name, doc_path, code_path, tier in cases:
            with self.subTest(step=step_name):
                step = self.steps[step_name]
                self.assertIn("**/*.md", step.ignore)
                routed_doc = ci_steps.route(self.table, [doc_path], tier=tier)
                self.assertNotIn(step_name, routed_doc.get(step.job, []))
                routed_code = ci_steps.route(self.table, [code_path], tier=tier)
                self.assertIn(step_name, routed_code.get(step.job, []))


if __name__ == "__main__":
    unittest.main()
