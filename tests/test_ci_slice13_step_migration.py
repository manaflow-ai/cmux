#!/usr/bin/env python3
"""Verify YAML-Exodus Slice 13 step migrations (react-doctor and ghosttykit-release-check)."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))

import ci_steps  # noqa: E402


class Slice13StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load()

    def test_react_doctor_routes_on_push_tier_and_skips_feat_cmux_next_prs(self) -> None:
        step = self.table.steps["react-doctor"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertFalse(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertFalse(step.alone)
        self.assertFalse(step.reads_diff)
        self.assertEqual(step.needs, ())
        self.assertIn("scripts/ci/ensure-bun.sh 1.4.4", step.run)
        self.assertIn("scripts/ci/react_doctor_gate.py", step.run)
        self.assertIn("tests/test_react_doctor_gate.py", step.run)

        for hit in (
            "webviews/src/App.tsx",
            "agent-chat/src/index.tsx",
            "backend/apps/dashboard/src/App.tsx",
            "web/app/page.tsx",
            "cmux-tui/frontends/web/src/App.tsx",
            "scripts/ci/react_doctor_gate.py",
            ".github/workflows/cmux-next-react-doctor.yml",
        ):
            self.assertIn("react-doctor", ci_steps.route(self.table, [hit], pr_scope=True).get("linux", []), hit)
        self.assertNotIn("react-doctor", ci_steps.route(self.table, ["webviews/README.md"], pr_scope=True).get("linux", []))
        self.assertNotIn("react-doctor", ci_steps.route(self.table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))

        doc = yaml.safe_load((ROOT / ".github/workflows/cmux-next-react-doctor.yml").read_text(encoding="utf-8"))
        on = doc.get("on", doc.get(True))
        self.assertIn("feat-cmux-next", on["pull_request"]["branches-ignore"])

    def test_ghosttykit_release_check_routes_at_land_and_skips_feat_cmux_next_prs(self) -> None:
        step = self.table.steps["ghosttykit-release-check"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertFalse(step.alone)
        self.assertFalse(step.reads_diff)
        self.assertFalse(step.reuse)
        self.assertEqual(step.needs, ())
        self.assertIn("./scripts/download-prebuilt-ghosttykit.sh --verify-only", step.run)

        for hit in (
            "ghostty",
            "scripts/download-prebuilt-ghosttykit.sh",
            "scripts/validate-xcframework-archive.py",
            ".github/workflows/ci.yml",
        ):
            self.assertIn("ghosttykit-release-check", ci_steps.route(self.table, [hit], pr_scope=True).get("linux", []), hit)
            self.assertIn("ghosttykit-release-check", ci_steps.nightly_gate_steps(self.table, [hit], ["linux"]), hit)
        self.assertNotIn("ghosttykit-release-check", ci_steps.route(self.table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))

        doc = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
        cond = str(doc["jobs"]["ghosttykit-release-check"]["if"])
        self.assertIn("(github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next')", cond)


if __name__ == "__main__":
    unittest.main()
