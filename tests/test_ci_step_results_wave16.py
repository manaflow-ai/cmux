#!/usr/bin/env python3
"""Tests for Step-Results Wave 16: false-hit closures, runner-state isolation, and daemon member routes."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


class StepResultsWave16Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_session_move_tests_does_not_ignore_embedded_markdown_and_closes_support(self) -> None:
        step = self.steps["session-move-tests"]
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.inputs_from, "ci/steps.d/acpmux-icount.reads")
        # acpmux compiles SKILL.md and docs/*.md via include_str!, so **/*.md must not be ignored.
        self.assertNotIn("**/*.md", step.ignore)
        self.assertIn("cmux-tui/crates/acpmux/tests/support/**", step.inputs)
        self.assertTrue(ci_steps.routed(step, ["skills/cmux/SKILL.md"], pr_scope=False))
        self.assertTrue(ci_steps.routed(step, ["cmux-tui/crates/cmux-home-rules/src/lib.rs"], pr_scope=False))

    def test_mux_closes_agent_pane_policy_fixture_and_bun_helper(self) -> None:
        step = self.steps["mux"]
        self.assertIs(step.reads_diff, False)
        self.assertIn("cmux-tui/crates/cmux-agent-pane-policy/tests/cases/environment.json", step.inputs)
        self.assertIn("scripts/ci/ensure-bun.sh", step.inputs)
        self.assertTrue(
            ci_steps.routed(step, ["cmux-tui/crates/cmux-agent-pane-policy/tests/cases/environment.json"], pr_scope=False)
        )

    def test_cmux_vm_check_pins_node_and_closes_auto_roll_inputs(self) -> None:
        step = self.steps["cmux-vm-check"]
        self.assertIs(step.reads_diff, False)
        self.assertIn("node", step.needs)
        for required in (
            "images/cmux-vm/auto-roll.json",
            "images/cmux-vm/inputs.lock.json",
            "images/cmux-vm/fallback-image.json",
            "images/cmux-vm/pin-cmux-tui.ts",
            "scripts/ci/ensure-setup-node.sh",
        ):
            self.assertIn(required, step.inputs)

    def test_r2_upload_closes_channel_point_helpers_and_isolates_host_budget(self) -> None:
        step = self.steps["r2-upload"]
        self.assertIs(step.reads_diff, False)
        for required in (
            "scripts/cmux-next/web-ota-pointer.py",
            "scripts/ci/cmux_tui_tree_key.py",
            "scripts/ci/timeout.sh",
            "scripts/ci/protocol_skew_check.py",
        ):
            self.assertIn(required, step.inputs)
        self.assertIn("export GLAEDA_GH_DIR=", step.run)
        self.assertIn("export RUNNER_TEMP=", step.run)

    def test_remote_daemon_behavior_closes_tailnet_go_and_isolates_env(self) -> None:
        step = self.steps["remote-daemon-behavior"]
        self.assertIs(step.reads_diff, False)
        self.assertIn("scripts/ci/tailnet-go.sh", step.inputs)
        self.assertIn("env -u CLAUDE_CODE_SHELL", step.run)

    def test_ios_matrix_protocol_isolates_output_dir(self) -> None:
        step = self.steps["ios-matrix-protocol"]
        self.assertIs(step.reads_diff, False)
        self.assertIn("mktemp -d", step.run)

    def test_cmux_next_acpmux_routes_subsession_worktree_and_person_allow(self) -> None:
        step = self.steps["cmux-next-acpmux"]
        self.assertIn("cmux-tui/crates/acpmux/src/subsession_worktree/*", step.inputs)
        self.assertIn("cmux-tui/crates/acpmux/tests/person_allow/*", step.inputs)
        self.assertTrue(ci_steps.routed(step, ["cmux-tui/crates/acpmux/src/subsession_worktree/names.rs"], pr_scope=False))
        self.assertTrue(ci_steps.routed(step, ["cmux-tui/crates/acpmux/tests/person_allow/phone.rs"], pr_scope=False))


if __name__ == "__main__":
    unittest.main()
