#!/usr/bin/env python3
"""Verify YAML-Exodus Slice 12 step migrations (code-mode-mcp and mobile-core-linux)."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))

import ci_steps  # noqa: E402


class Slice12StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load()

    def test_code_mode_mcp_routes_at_land_and_skips_feat_cmux_next_prs(self) -> None:
        step = self.table.steps["code-mode-mcp"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertFalse(step.alone)
        self.assertFalse(step.reads_diff)
        self.assertEqual(step.needs, ())
        self.assertIn("scripts/ci/ensure-bun.sh 1.4.4", step.run)
        self.assertIn("tests/test_cmux_code_mode_mcp.py", step.run)

        for hit in (
            "cmux-tui/bindings/typescript/code-mode/mcp.mjs",
            "scripts/cmux-next/cmux-code-mode-runner",
            "tests/test_cmux_code_mode_mcp.py",
            ".github/workflows/cmux-tui-sdks.yml",
        ):
            self.assertIn("code-mode-mcp", ci_steps.route(self.table, [hit], pr_scope=True).get("linux", []), hit)
            self.assertIn("code-mode-mcp", ci_steps.nightly_gate_steps(self.table, [hit], ["linux"]), hit)
        self.assertNotIn("code-mode-mcp", ci_steps.route(self.table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))

        doc = yaml.safe_load((ROOT / ".github/workflows/cmux-tui-sdks.yml").read_text(encoding="utf-8"))
        cond = str(doc["jobs"]["code-mode"]["if"])
        self.assertIn("(github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next')", cond)

    def test_mobile_core_linux_routes_at_land_and_skips_feat_cmux_next_prs(self) -> None:
        step = self.table.steps["mobile-core-linux"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertFalse(step.alone)
        self.assertFalse(step.reads_diff)
        self.assertEqual(step.needs, ())
        self.assertIn("Packages/Shared/CMUXMobileCore", step.run)
        self.assertIn("Packages/iOS/CmuxMobilePairedMac", step.run)
        self.assertIn("Packages/iOS/CmuxMobileShellModel", step.run)

        for hit in (
            "Packages/Shared/CMUXMobileCore/Sources/CMUXMobileCore/Foo.swift",
            "Packages/Shared/CmuxEgress/Sources/CmuxEgress/Bar.swift",
            "Packages/iOS/CmuxMobilePairedMac/Sources/CmuxMobilePairedMac/Baz.swift",
            "Packages/iOS/CmuxMobileShellModel/Sources/CmuxMobileShellModel/Qux.swift",
            ".github/workflows/test-ios.yml",
        ):
            self.assertIn("mobile-core-linux", ci_steps.route(self.table, [hit], pr_scope=True).get("linux", []), hit)
            self.assertIn("mobile-core-linux", ci_steps.nightly_gate_steps(self.table, [hit], ["linux"]), hit)
        self.assertNotIn("mobile-core-linux", ci_steps.route(self.table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))

        doc = yaml.safe_load((ROOT / ".github/workflows/test-ios.yml").read_text(encoding="utf-8"))
        cond = str(doc["jobs"]["mobile-core-linux"]["if"])
        self.assertIn("(github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next')", cond)


if __name__ == "__main__":
    unittest.main()
