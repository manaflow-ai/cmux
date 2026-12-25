#!/usr/bin/env python3
"""Tests for YAML-Exodus Slice 21 step-table migrations."""

from __future__ import annotations

import pathlib
import sys
import unittest
import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


class Slice21StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_cloud_vm_guest_unit_step(self) -> None:
        step = self.steps["cloud-vm-guest-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertFalse(step.reads_diff)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("web/services/vms/drivers/**", step.inputs)
        self.assertIn("scripts/ci/ensure-bun.sh", step.run)
        self.assertIn("bun-install.lock", step.run)
        self.assertIn("tests/vm-guest-install.test.ts", step.run)
        self.assertIn(
            "cloud-vm-guest-unit",
            ci_steps.route(self.table, ["web/services/vms/drivers/freestyle.ts"], pr_scope=True).get("linux", []),
        )
        self.assertNotIn(
            "cloud-vm-guest-unit",
            ci_steps.route(self.table, ["web/services/vms/drivers/README.md"], pr_scope=True).get("linux", []),
        )
        self.assertIn(
            "cloud-vm-guest-unit",
            ci_steps.nightly_gate_steps(self.table, ["web/tests/vm-guest-install.test.ts"], ["linux"]),
        )

    def test_cmux_tui_installers_unit_step_and_workflow_gates(self) -> None:
        step = self.steps["cmux-tui-installers-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertFalse(step.reads_diff)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("cmux-tui/scripts/machine-join.sh", step.inputs)
        self.assertIn("web/public/tui/install-static.sh", step.inputs)
        self.assertIn("Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Resources/web-update-keys.json", step.inputs)
        self.assertIn("sh cmux-tui/scripts/linux-release-verify.test.sh", step.run)
        self.assertIn("sh cmux-tui/scripts/machine-join.test.sh", step.run)
        self.assertIn(
            "cmux-tui-installers-unit",
            ci_steps.route(self.table, ["cmux-tui/scripts/machine-join.sh"], pr_scope=True).get("linux", []),
        )
        self.assertNotIn(
            "cmux-tui-installers-unit",
            ci_steps.route(self.table, ["docs/unrelated.md"], pr_scope=True).get("linux", []),
        )

        doc = yaml.safe_load((ROOT / ".github" / "workflows" / "cmux-tui-spec.yml").read_text(encoding="utf-8"))
        for job_name in ("inventory", "api-compat"):
            cond = str(doc["jobs"][job_name]["if"])
            self.assertIn("github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next'", cond)

    def test_cmux_next_notices_unit_step(self) -> None:
        step = self.steps["cmux-next-notices-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertFalse(step.reads_diff)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("scripts/cmux-next/notices/**", step.inputs)
        self.assertIn("cmux-tui/build-support/notices/test_rust_notices.py", step.run)
        self.assertIn("scripts/cmux-next/notices/test_ios_source_archive.py", step.run)
        self.assertIn(
            "cmux-next-notices-unit",
            ci_steps.route(self.table, ["scripts/cmux-next/notices/compose_notices.py"], pr_scope=True).get("linux", []),
        )
        self.assertNotIn(
            "cmux-next-notices-unit",
            ci_steps.route(self.table, ["scripts/cmux-next/notices/README.md"], pr_scope=True).get("linux", []),
        )

    def test_cloud_ops_readers_unit_step(self) -> None:
        step = self.steps["cloud-ops-readers-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertFalse(step.reads_diff)
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("tests/test_cloud_ops_served_by_platform.py", step.inputs)
        self.assertIn("python3 -I tests/test_cloud_ops_served_by_platform.py", step.run)
        self.assertIn(
            "cloud-ops-readers-unit",
            ci_steps.route(self.table, ["scripts/ci/cloud_ops_served_by_platform.py"], pr_scope=True).get("linux", []),
        )
        self.assertNotIn(
            "cloud-ops-readers-unit",
            ci_steps.route(self.table, ["docs/cloud.md"], pr_scope=True).get("linux", []),
        )


if __name__ == "__main__":
    unittest.main()
