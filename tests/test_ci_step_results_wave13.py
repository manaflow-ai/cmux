#!/usr/bin/env python3
"""Guards for Step-Results Wave 13 false-hit closures and doc/fixture ignores across ci/steps.d/."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("ci_steps", ROOT / "scripts/ci/ci_steps.py")
ci_steps = importlib.util.module_from_spec(spec)
assert spec.loader is not None
sys.modules["ci_steps"] = ci_steps
spec.loader.exec_module(ci_steps)


class StepResultsWave13Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci/steps.toml")

    def test_router_replay_disables_reuse(self) -> None:
        step = self.table.steps["cmux-tui-router-replay"]
        self.assertFalse(step.reuse)
        self.assertFalse(ci_steps.reusable(step))

    def test_bash32_parse_closes_comsub_helper_input(self) -> None:
        step = self.table.steps["bash32-parse"]
        self.assertFalse(step.reads_diff)
        self.assertIn("scripts/ci/bash32_comsub_check.py", step.inputs)

    def test_agent_instructions_closes_copilot_and_tightens_cursor_and_ignores(self) -> None:
        step = self.table.steps["agent-instructions"]
        self.assertFalse(step.reads_diff)
        self.assertIn(".github/copilot-instructions.md", step.inputs)
        self.assertIn(".cursor/rules/**", step.inputs)
        self.assertNotIn(".cursor/**", step.inputs)
        for pat in ("legacy-skills/**", "archive/**", "**/fixtures/**", "**/testdata/**"):
            self.assertIn(pat, step.ignore)

        # Verify step_key ignores edits to excluded archive/fixture instruction files.
        base_files = [
            ("AGENTS.md", "100644", "1" * 40),
            ("archive/AGENTS.md", "100644", "a" * 40),
            ("tests/fixtures/AGENTS.md", "100644", "b" * 40),
        ]
        moved_files = [
            ("AGENTS.md", "100644", "1" * 40),
            ("archive/AGENTS.md", "100644", "c" * 40),
            ("tests/fixtures/AGENTS.md", "100644", "d" * 40),
        ]
        k1 = ci_steps.step_key(step, self.table, base_files, "t1", None, {})
        k2 = ci_steps.step_key(step, self.table, moved_files, "t2", None, {})
        self.assertEqual(k1, k2)

        # Editing .github/copilot-instructions.md MUST change the key.
        k3 = ci_steps.step_key(
            step,
            self.table,
            [*base_files, (".github/copilot-instructions.md", "100644", "e" * 40)],
            "t3",
            None,
            {},
        )
        self.assertNotEqual(k1, k3)

    def test_cmux_tui_cargo_steps_close_workspace_and_cargo_mem_helpers(self) -> None:
        wire_step = self.table.steps["wire-manifest-current"]
        for expected in (
            "cmux-tui/Cargo.toml",
            "cmux-tui/Cargo.lock",
            "cmux-tui/rust-toolchain.toml",
            "cmux-tui/.cargo/**",
            ".cargo/**",
        ):
            self.assertIn(expected, wire_step.inputs)

        cas_step = self.table.steps["cas-replay-tests"]
        for expected in (
            "cmux-tui/Cargo.toml",
            "cmux-tui/rust-toolchain.toml",
            "cmux-tui/.cargo/**",
            ".cargo/**",
        ):
            self.assertIn(expected, cas_step.inputs)

        for name in (
            "cas-replay-tests",
            "cmux-chat-index-bench",
            "cmux-relay-bench",
            "shotdiff",
            "session-move-tests",
            "pool-build-path",
        ):
            with self.subTest(cargo_mem_step=name):
                step = self.table.steps[name]
                self.assertIn("scripts/ci/cargo-mem-env.sh", step.inputs)
                self.assertIn("scripts/ci/cargo-mem-jobs.sh", step.inputs)
                self.assertIn("scripts/ci/cargo-giant-lock.sh", step.inputs)

    def test_pure_tree_steps_ignore_markdown_docs(self) -> None:
        for name in (
            "cmux-chat-index-bench",
            "cmux-next-terminal-find",
            "cmux-relay-bench",
            "cmux-startup-timings-unit",
            "shotdiff",
            # session-move-tests compiles acpmux which embeds SKILL.md/docs/*.md via include_str! (Wave 16).
            "cmux-vnc",
            "agent-brands-swift",
            "shell-integration",
            "zsh-head-watch",
            "helm-chart",
        ):
            with self.subTest(step=name):
                step = self.table.steps[name]
                self.assertFalse(step.reads_diff)
                self.assertIn("**/*.md", step.ignore)


if __name__ == "__main__":
    unittest.main()
