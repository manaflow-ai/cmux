#!/usr/bin/env python3
"""Structural guard: Cargo-compiling steps in ci/steps.d/*.toml keep warm cache & memory guards wired.

Without CARGO_INCREMENTAL=0, sccache and kache (RUSTC_WRAPPER) bypass caching for debug cargo test/check/build
compilations and incremental dep-graph artifacts bloat runner disks. Without scripts/ci/cargo-mem-env.sh,
heavy Rust compiles can OOM on capped slots; without scripts/ci/cmux-tui-test-target.sh restore, debug
cmux-tui workspace test steps rebuild cold on GHA runners instead of reusing the hourly R2 target.
"""

from __future__ import annotations

import pathlib
import re
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


_CARGO_COMPILE_RE = re.compile(r"\bcargo\s+(?:build|check|test|bench|run|clippy)\b")

_DEBUG_CMUX_TUI_TARGET_STEPS = (
    "acpmux-client-unit",
    "acpmux-skew-matrix",
    "cas-replay-tests",
    "cmux-computer-use-lib",
    "cmux-next-terminal-find",
    "cmux-rd-link-net",
    "cmux-startup-timings-unit",
    "cmux-view-rows-unit",
    "wire-lockstep",
    "wire-lockstep-peers",
    "wire-manifest-current",
)


def _strip_comments(script: str) -> str:
    return "\n".join(line for line in script.splitlines() if not line.lstrip().startswith("#"))


class RustStepsWarmCacheTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps_d_names = sorted(
            m.group(1)
            for p in sorted((ROOT / "ci" / "steps.d").glob("*.toml"))
            for m in re.finditer(r"(?m)^\[step\.([A-Za-z0-9_-]+)\]\s*$", p.read_text(encoding="utf-8"))
        )

    def test_every_cargo_compiling_steps_d_entry_disables_incremental_compilation(self) -> None:
        checked = 0
        for name in self.steps_d_names:
            step = self.table.steps[name]
            body = _strip_comments(step.run)
            if not _CARGO_COMPILE_RE.search(body):
                continue
            checked += 1
            with self.subTest(step=name):
                self.assertIn(
                    "CARGO_INCREMENTAL=0",
                    body,
                    f"{name}: Cargo-compiling step in ci/steps.d/ must export CARGO_INCREMENTAL=0 so sccache/kache can cache artifacts",
                )
        self.assertGreaterEqual(checked, 18)

    def test_cargo_compiling_steps_d_entries_wire_cargo_mem_env_and_inputs(self) -> None:
        for name in self.steps_d_names:
            if name == "acpmux-skew-matrix":
                continue
            step = self.table.steps[name]
            body = _strip_comments(step.run)
            if not _CARGO_COMPILE_RE.search(body):
                continue
            with self.subTest(step=name):
                self.assertIn("scripts/ci/cargo-mem-env.sh", body)
                self.assertIn("scripts/ci/cargo-mem-env.sh", step.inputs)
                self.assertIn("scripts/ci/cargo-mem-jobs.sh", step.inputs)
                self.assertIn("scripts/ci/cargo-giant-lock.sh", step.inputs)

    def test_cmux_tui_debug_steps_restore_warm_test_target_and_declare_input(self) -> None:
        for name in _DEBUG_CMUX_TUI_TARGET_STEPS:
            with self.subTest(step=name):
                step = self.table.steps[name]
                body = _strip_comments(step.run)
                self.assertIn("scripts/ci/cmux-tui-test-target.sh", body)
                self.assertIn("restore", body)
                self.assertIn("scripts/ci/cmux-tui-test-target.sh", step.inputs)

    def test_session_move_restores_the_build_its_own_workflow_saves(self) -> None:
        step = self.table.steps["session-move-tests"]
        body = _strip_comments(step.run)
        workflow = (ROOT / ".github/workflows/session-move-tests.yml").read_text(encoding="utf-8")
        action = (ROOT / ".github/actions/cargo-build-r2/action.yml").read_text(encoding="utf-8")
        self.assertEqual(workflow.count("name: cmux-tui-session-move\n"), 2)  # restore and save
        # The action's key, NAME-cargo-v1-CHECKOUT-, made the same way here.
        checkout = """checkout="$(printf '%s\\n%s' "$GITHUB_WORKSPACE" "${CARGO_HOME:-$HOME/.cargo}" | sha256sum | cut -c1-8)\""""
        self.assertIn(checkout, action)
        self.assertIn('prefix="$NAME-cargo-v1-$checkout-"', action)
        self.assertIn(checkout, body)
        self.assertIn('prefix="cmux-tui-session-move-cargo-v1-$checkout-"', body)
        self.assertIn('r2-cache.sh" restore "$target"', body)
        for path in ("scripts/ci/r2-cache.sh", ".github/actions/cargo-build-r2/action.yml"):
            self.assertIn(path, step.inputs)


if __name__ == "__main__":
    unittest.main()
