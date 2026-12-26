#!/usr/bin/env python3
"""Tests for Step-Results Wave 15: warm Cargo caching, input closures, and sound ignores in ci/steps.toml."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402

CARGO_MEM_INPUTS = (
    "scripts/ci/cargo-mem-env.sh",
    "scripts/ci/cargo-mem-jobs.sh",
    "scripts/ci/cargo-giant-lock.sh",
)


class StepResultsWave15Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_cargo_steps_wire_warm_cache_env_and_mem_inputs(self) -> None:
        cargo_steps = (
            "acpmux-icount",
            "api-compat-surface",
            "cmux-next-daemon-crates",
            "agent-pane-real-acpmux",
            "settings-published-keys",
            "cmux-cloud-cli",
            "cmux-vm-clients-rust",
            "ios-matrix-protocol",
            "ios-roaming-headless",
            "phone-speed-icount",
            "diff-sidecar-check",
        )
        workflow_locked = {"cmux-cloud-cli", "cmux-vm-clients-rust"}
        for name in cargo_steps:
            with self.subTest(step=name):
                step = self.steps[name]
                self.assertIn("CARGO_INCREMENTAL=0", step.run)
                self.assertIn("CARGO_NET_RETRY=10", step.run)
                self.assertIn("CARGO_HTTP_TIMEOUT=120", step.run)
                self.assertIn("scripts/ci/cargo-mem-env.sh", step.run)
                if name not in workflow_locked:
                    for req in CARGO_MEM_INPUTS:
                        self.assertIn(req, step.inputs)

        # acpmux-icount uses --profile gate and must also disable gate incremental state.
        self.assertIn("CARGO_PROFILE_GATE_INCREMENTAL=false", self.steps["acpmux-icount"].run)

    def test_cmux_tui_debug_cargo_steps_restore_warm_target(self) -> None:
        for name in (
            "api-compat-surface",
            "cmux-next-daemon-crates",
            "settings-published-keys",
            "cmux-cloud-cli",
        ):
            with self.subTest(step=name):
                step = self.steps[name]
                if name != "cmux-cloud-cli":
                    self.assertIn("scripts/ci/cmux-tui-test-target.sh", step.inputs)
                self.assertIn('cmux-tui-test-target.sh" restore || true', step.run)

    def test_ci_group_guards_and_next_checks_structure_closures(self) -> None:
        cg = self.steps["ci-group-guards"]
        self.assertIs(cg.reads_diff, False)
        self.assertIs(ci_steps.reusable(cg), True)
        for req in (
            "scripts/ci/pr_router.py",
            "scripts/ci/base_red_excuse.py",
            "scripts/ci/cmux_next_pair_start_on_send.py",
        ):
            self.assertIn(req, cg.inputs)
        self.assertIn("**/*.md", cg.ignore)
        self.assertFalse(ci_steps.routed(cg, ["ci/proof-record/README.md"], pr_scope=True))
        self.assertTrue(ci_steps.routed(cg, ["scripts/ci/pr_router.py"], pr_scope=True))

        ncs = self.steps["next-checks-structure"]
        # Reads docs/ci/cmux-next-workflow-notes.md, so that doc must stay tracked while unrelated .github/*.md are ignored.
        self.assertIn("docs/ci/cmux-next-workflow-notes.md", ncs.inputs)
        self.assertTrue(ci_steps.routed(ncs, ["docs/ci/cmux-next-workflow-notes.md"], pr_scope=False))
        self.assertFalse(ci_steps.routed(ncs, [".github/pull_request_template.md"], pr_scope=False))
        self.assertFalse(ci_steps.routed(ncs, ["scripts/ci/README.md"], pr_scope=False))

    def test_r2_upload_and_workflow_twins_invariants(self) -> None:
        r2 = self.steps["r2-upload"]
        self.assertIs(r2.reads_diff, False)
        self.assertIn("scripts/ci/cmux-machine-channel-point.sh", r2.inputs)
        self.assertIn("scripts/ci/gh_budget_wait.sh", r2.inputs)
        self.assertIn(".github/runners.json", r2.inputs)

        wt_step = self.steps["workflow-twins"]
        self.assertIs(wt_step.reuse, False)
        self.assertIs(ci_steps.reusable(wt_step), False)

    def test_wave15_md_ignores_skip_docs_only_edits(self) -> None:
        cases = (
            ("unix-only-on-windows", "cmux-tui/crates/acpmux/README.md", "cmux-tui/crates/acpmux/src/lib.rs"),
            ("webviews-typecheck", "webviews/README.md", "webviews/src/main.tsx"),
                        ("persisted-formats", "persisted-formats/README.md", "persisted-formats/formats.toml"),
            ("compile-preflight-rules", ".github/actions/r2-artifact/README.md", ".github/workflows/pr-router.yml"),
            ("cmux-cloud-cli", "cmux-tui/crates/cmux-cloud-cli/README.md", "cmux-tui/crates/cmux-cloud-cli/src/main.rs"),
            ("ios-matrix-protocol", "cmux-next-ios/rust/README.md", "cmux-next-ios/rust/Cargo.toml"),
            ("ios-roaming-headless", "cmux-next-ios/rust/README.md", "cmux-next-ios/rust/Cargo.toml"),
            ("phone-speed-icount", "scripts/bench/phone-speed/README.md", "scripts/bench/phone-speed/Cargo.toml"),
            ("swift-acpmux-protocol", "cmux-tui/crates/acpmux/spec/README.md", "cmux-tui/crates/acpmux/spec/acpmux-protocol.json"),
            ("remote-daemon-packaging", "scripts/cmux-next/README.md", "daemon/remote/main.go"),
            ("removed-ui", "webviews/src/README.md", "webviews/src/index.ts"),
        )
        wc = self.steps["webviews-checks"]
        self.assertIn("webviews/**/*.md", wc.ignore)
        self.assertFalse(ci_steps.routed(wc, ["webviews/docs/notes.md"], pr_scope=False))
        self.assertTrue(ci_steps.routed(wc, ["cmux-tui/crates/acpmux/spec/protocol.md"], pr_scope=False))
        self.assertTrue(ci_steps.routed(wc, ["webviews/src/main.tsx"], pr_scope=False))

        for name, doc_path, code_path in cases:
            with self.subTest(step=name):
                step = self.steps[name]
                self.assertIn("**/*.md", step.ignore)
                self.assertFalse(ci_steps.routed(step, [doc_path], pr_scope=False), f"{name} should ignore {doc_path}")
                self.assertTrue(ci_steps.routed(step, [code_path], pr_scope=False), f"{name} should route {code_path}")


if __name__ == "__main__":
    unittest.main()
