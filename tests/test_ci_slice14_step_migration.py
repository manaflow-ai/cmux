#!/usr/bin/env python3
"""Verify YAML-Exodus Slice 14 step migrations (cmux-vm-check and cmux-tui-fmt-check)."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))

import ci_steps  # noqa: E402


class Slice14StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load()

    def test_cmux_vm_check_routes_at_land_and_skips_feat_cmux_next_prs(self) -> None:
        step = self.table.steps["cmux-vm-check"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertFalse(step.alone)
        self.assertFalse(step.reads_diff)
        self.assertEqual(step.needs, ("node",))
        self.assertIn("scripts/ci/ensure-bun.sh 1.4.4", step.run)
        self.assertIn('flock "$CI_TOOLS/bun-install.lock" bun install --frozen-lockfile', step.run)
        self.assertIn("bun run test:workers", step.run)
        self.assertIn("bun run bundle:check", step.run)

        for hit in (
            "workers/cmux-vm/src/index.ts",
            "libs/svix-webhook/src/index.ts",
            "libs/vm-instance-identity/src/index.ts",
            "images/cmux-vm/auto-roll.ts",
            ".github/workflows/cmux-vm.yml",
        ):
            self.assertIn("cmux-vm-check", ci_steps.route(self.table, [hit], pr_scope=True).get("linux", []), hit)
            self.assertIn("cmux-vm-check", ci_steps.nightly_gate_steps(self.table, [hit], ["linux"]), hit)
        self.assertNotIn("cmux-vm-check", ci_steps.route(self.table, ["workers/cmux-vm/README.md"], pr_scope=True).get("linux", []))
        self.assertNotIn("cmux-vm-check", ci_steps.route(self.table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))

        doc = yaml.safe_load((ROOT / ".github/workflows/cmux-vm.yml").read_text(encoding="utf-8"))
        cond = str(doc["jobs"]["check"]["if"])
        self.assertIn("(github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next')", cond)

    def test_cmux_tui_fmt_check_routes_on_push_tier_and_skips_feat_cmux_next_prs(self) -> None:
        step = self.table.steps["cmux-tui-fmt-check"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertFalse(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertFalse(step.alone)
        self.assertFalse(step.reads_diff)
        self.assertEqual(step.needs, ("rust",))
        self.assertIn("test_cmux_tui_fmt_changed.py", step.run)
        self.assertIn("cmux-tui-fmt-changed.py", step.run)

        for hit in (
            ".github/scripts/cmux-tui-fmt-changed.py",
            ".github/scripts/test_cmux_tui_fmt_changed.py",
            "cmux-tui/crates/cmux-tui/src/main.rs",
            ".github/workflows/cmux-tui-spec.yml",
        ):
            self.assertIn("cmux-tui-fmt-check", ci_steps.route(self.table, [hit], pr_scope=True).get("linux", []), hit)
        self.assertNotIn("cmux-tui-fmt-check", ci_steps.route(self.table, ["cmux-tui/README.md"], pr_scope=True).get("linux", []))
        self.assertNotIn("cmux-tui-fmt-check", ci_steps.route(self.table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))

        doc = yaml.safe_load((ROOT / ".github/workflows/cmux-tui-spec.yml").read_text(encoding="utf-8"))
        cond = str(doc["jobs"]["rustfmt"]["if"])
        self.assertIn("(github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next')", cond)


if __name__ == "__main__":
    unittest.main()
