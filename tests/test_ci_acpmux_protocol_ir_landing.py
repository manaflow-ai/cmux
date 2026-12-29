#!/usr/bin/env python3
"""A pull request that changes an acpmux protocol type runs the protocol IR check on its landing head.

Below full-ci a pull request into feat-cmux-next skips cmux-tui-spec's "acpmux protocol IR is current", so a stale
spec/acpmux-protocol.json merged green and the post-merge batch went red, at least 8 times since 2026-11-22. #77179
(7b9568ca) changed store/session_meta.rs's createdBy and landed with that job and acpmux's lib tests skipped; #82303
regenerated the IR after it. The step acpmux-protocol-ir-landing (ci/steps.d/acpmux-protocol-ir-landing.toml) is
the land gate; scripts/ci/acpmux_protocol_ir_gate.py builds only when a schema input changed.
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402
import pr_router  # noqa: E402

STEP = "acpmux-protocol-ir-landing"
GATE = ROOT / "scripts" / "ci" / "acpmux_protocol_ir_gate.py"
# #77179's acpmux paths, as its pull request lists them.
CULPRIT_77179 = [
    "cmux-tui/crates/acpmux/src/hub/created_by.rs",
    "cmux-tui/crates/acpmux/src/hub/created_by_tests.rs",
    "cmux-tui/crates/acpmux/src/hub/desktop_bridge.rs",
    "cmux-tui/crates/acpmux/src/hub/pool/mod.rs",
    "cmux-tui/crates/acpmux/src/sender_program.rs",
    "cmux-tui/crates/acpmux/src/server/requests/session_new.rs",
    "cmux-tui/crates/acpmux/src/server/trigger_chat.rs",
    "cmux-tui/crates/acpmux-store/src/store/created_by.rs",
]
LAND_AFFECTED = ("cheap", pr_router.head_tier.LAND_AFFECTED_REASON + ": the full tier runs once an hour")


def read_tree(path: str) -> str:
    try:
        return (ROOT / path).read_text()
    except OSError:
        return ""


class RouterSelectsTheIrCheckTest(unittest.TestCase):
    def test_the_culprits_landing_head_runs_the_ir_check(self) -> None:
        callees = pr_router.load_manifest()
        table, only = pr_router.nightly_gate_table(callees, CULPRIT_77179, LAND_AFFECTED, ["pr-pipeline.yml"], [])
        self.assertIn("linux", table)
        self.assertIn(STEP, only)

    def test_the_pull_request_tier_runs_it_too(self) -> None:
        t = ci_steps.load()
        self.assertTrue(t.steps[STEP].land_gate)
        self.assertIn(STEP, ci_steps.route(t, CULPRIT_77179, pr_scope=True, tier="pr").get("linux", []))

    def test_spec_and_protocol_module_changes_route_it(self) -> None:
        t = ci_steps.load()
        for path in ("cmux-tui/crates/acpmux/spec/acpmux-protocol.json",
                     "cmux-tui/crates/acpmux/src/protocol/session.rs",
                     "cmux-tui/crates/acpmux-list-types/src/lib.rs"):
            with self.subTest(path=path):
                self.assertIn(STEP, ci_steps.nightly_gate_steps(t, [path], ["linux"]))

    def test_a_change_outside_acpmux_does_not_route_it(self) -> None:
        t = ci_steps.load()
        self.assertNotIn(STEP, ci_steps.nightly_gate_steps(t, ["docs/x.md", "webviews/src/app.ts"], ["linux"]))


class GateBuildsOnlyForSchemaInputsTest(unittest.TestCase):
    def setUp(self) -> None:
        import acpmux_protocol_ir_gate as gate
        self.gate = gate

    def test_the_culprits_schema_file_is_an_ir_input(self) -> None:
        hits = self.gate.ir_inputs(CULPRIT_77179, read_tree, lambda p: "")
        self.assertEqual(hits, ["cmux-tui/crates/acpmux-store/src/store/created_by.rs"])

    def test_a_schema_free_acpmux_change_builds_nothing(self) -> None:
        paths = ["cmux-tui/crates/acpmux/src/hub/created_by.rs", "cmux-tui/crates/acpmux/src/hub/pool/mod.rs"]
        self.assertEqual(self.gate.ir_inputs(paths, read_tree, lambda p: ""), [])
        with tempfile.NamedTemporaryFile("w", suffix=".txt") as changed:
            changed.write("\n".join(paths) + "\n")
            changed.flush()
            # The gate's default base is HEAD^1, which a one-commit checkout (cmux-guards' fetch-depth 1) does not
            # have, and the gate stops on a failed read. Name a base this checkout always has.
            proc = subprocess.run([sys.executable, "-I", str(GATE), "--base", "HEAD", "--changed", changed.name],
                                  capture_output=True, text=True, timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("nothing to build", proc.stdout)

    def test_a_file_that_drops_its_schema_is_an_ir_input(self) -> None:
        path = "cmux-tui/crates/acpmux/src/hub/x.rs"
        hits = self.gate.ir_inputs([path], lambda p: "", lambda p: "#[derive(JsonSchema)]\nstruct X;")
        self.assertEqual(hits, [path])


if __name__ == "__main__":
    unittest.main()
