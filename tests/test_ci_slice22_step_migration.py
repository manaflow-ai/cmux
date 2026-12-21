#!/usr/bin/env python3
"""Tests for YAML-Exodus Slice 22 step-table migrations and ensure-swift PATH propagation."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


class Slice22StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_swift_linux_targets_uses_flock_and_exports_path(self) -> None:
        step = self.steps["swift-linux-targets"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("swift-setup.lock", step.run)
        self.assertIn("scripts/ci/ensure-swift.sh", step.run)
        self.assertIn("export PATH=", step.run)
        self.assertIn("python3 scripts/ci/swift_linux_targets.py --verify", step.run)

    def test_swift_terminal_packages_linux_step(self) -> None:
        step = self.steps["swift-terminal-packages-linux"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("Packages/Shared/CmuxTerminalSizing/**", step.inputs)
        self.assertIn("Packages/Shared/CmuxTerminalStream/**", step.inputs)
        self.assertIn("scripts/ci/ensure-swift.sh", step.run)
        self.assertIn("export PATH=", step.run)
        self.assertIn("CmuxTerminalSizing", step.run)
        self.assertIn("CmuxTerminalStream", step.run)

    def test_release_rails_unit_step(self) -> None:
        step = self.steps["release-rails-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("scripts/cmux-next/release/**", step.inputs)
        self.assertIn("scripts/ci/ensure-bun.sh", step.run)
        self.assertIn("bun-install.lock", step.run)
        self.assertIn("bun --bun run typecheck", step.run)
        self.assertIn("test/worker-release.test.ts", step.run)

    def test_cloud_vm_guest_install_unit_step(self) -> None:
        step = self.steps["cloud-vm-guest-install-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("web/services/vms/**", step.inputs)
        self.assertIn("scripts/ci/ensure-bun.sh", step.run)
        self.assertIn("tests/vm-guest-install.test.ts", step.run)
        self.assertIn("tests/vm-guest-create-response.test.ts", step.run)

    def test_runnable_link_unit_step(self) -> None:
        step = self.steps["runnable-link-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("scripts/cmux-next/runnable-link.ts", step.inputs)
        self.assertIn("scripts/cmux-next/runnable-link.test.ts", step.inputs)
        self.assertIn("scripts/ci/ensure-bun.sh", step.run)
        self.assertIn("bun test scripts/cmux-next/runnable-link.test.ts", step.run)

    def test_routing_and_doc_ignore(self) -> None:
        cases = [
            (
                "swift-terminal-packages-linux",
                ["Packages/Shared/CmuxTerminalSizing/Sources/CmuxTerminalSizing/Sizing.swift"],
                ["Packages/Shared/CmuxTerminalSizing/README.md"],
            ),
            (
                "release-rails-unit",
                ["scripts/cmux-next/release/promote-lib.ts"],
                ["scripts/cmux-next/release/README.md"],
            ),
            (
                "cloud-vm-guest-install-unit",
                ["web/tests/vm-guest-install.test.ts"],
                ["web/services/vms/README.md"],
            ),
            (
                "runnable-link-unit",
                ["scripts/cmux-next/runnable-link.ts"],
                ["scripts/cmux-next/README.md"],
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
