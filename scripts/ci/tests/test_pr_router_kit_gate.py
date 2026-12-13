#!/usr/bin/env python3
"""A landing pull request that changes the CmuxMobileKit tests' inputs runs the kit before the merge.

cmux#72470 (2026-12-01) took every pull request off pr-pipeline.yml's `ios` and `ios macos` jobs, and the affected
landing tier routes no table job, so kit reds landed unseen (StressCodex, ChatJumpToTop, WorkspacesMinuteTick and
DevSwitches all landed that way). The router's kit gate writes `kit=true` for a landing head whose change routes
ci/steps.toml ios-kit; pr-router.yml passes it to pr-pipeline.yml (cmux tests/test_ci_pr_kit_route.py guards that half).
"""
import os
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pr_router as router  # noqa: E402

KIT_FILE = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileAgentChat/ChatTranscriptList.swift"
AFFECTED = ("cheap", router.head_tier.LAND_AFFECTED_REASON + ": the full tier runs once an hour")
ASKED = ("cheap", router.head_tier.LAND_ASK_REASON + ": a later push of a ready-to-land pull request runs the cheap tier")
FULL = ("full", "ready-to-land added")
DRAFT = ("cheap", "draft")


def event(fork: bool = False) -> dict:
    head = "someone/fork" if fork else "manaflow-ai/cmux"
    return {"action": "synchronize", "pull_request": {
        "labels": [{"name": router.head_tier.LAND_LABEL}],
        "head": {"repo": {"full_name": head}}, "base": {"repo": {"full_name": "manaflow-ai/cmux"}}}}


def table(routes: dict[str, list[str]]) -> router.RoutingTable:
    snapshot = router.RoutingTable()
    snapshot._table = SimpleNamespace(steps={})
    snapshot.route = lambda files, tier: routes  # type: ignore[method-assign]
    return snapshot


KIT = {"ios": ["ios-build", "ios-kit"]}
OFF_KIT = {"linux": ["guards"]}


class KitGateTests(unittest.TestCase):
    def setUp(self) -> None:
        patcher = patch.dict(os.environ, {router.KIT_GATE_VAR: "1"}) if hasattr(router, "KIT_GATE_VAR") else None
        if patcher:
            patcher.start()
            self.addCleanup(patcher.stop)

    def gate(self, ev: dict, files: list[str] | None, decided: tuple[str, str], routes: dict) -> bool:
        gate = getattr(router, "kit_gate", None)
        if gate is None:  # before the gate no landing pull request ran the kit
            return False
        return gate(ev, files, decided, table(routes))[0]

    def test_a_kit_touching_landing_head_runs_the_kit(self) -> None:
        for decided in (AFFECTED, ASKED, FULL):
            with self.subTest(decided=decided[1]):
                self.assertTrue(self.gate(event(), [KIT_FILE], decided, KIT))

    def test_unknown_files_or_an_unreadable_table_route_more(self) -> None:
        self.assertTrue(self.gate(event(), None, AFFECTED, OFF_KIT), "unknown files route more, never less")
        broken = router.RoutingTable(Path(tempfile.gettempdir()) / "no-such-steps.toml")
        self.assertTrue(router.kit_gate(event(), [KIT_FILE], AFFECTED, broken)[0])

    def test_other_heads_keep_the_kit_off(self) -> None:
        self.assertFalse(self.gate(event(), ["docs/a.md"], AFFECTED, OFF_KIT), "a change off the kit's inputs")
        self.assertFalse(self.gate(event(), [KIT_FILE], DRAFT, KIT), "a cheap head before land asks")
        self.assertFalse(self.gate(event(fork=True), [KIT_FILE], FULL, KIT), "a fork has no owned simulator")
        with patch.dict(os.environ, {"CI_KIT_ON_PR": "0"}):
            self.assertFalse(self.gate(event(), [KIT_FILE], AFFECTED, KIT), "vars.CI_KIT_ON_PR=0 turns it off")

    def test_the_gate_starts_the_pipeline_and_writes_the_kit_output(self) -> None:
        start, why = ["cmux-next-fast-gates.yml"], {}
        self.assertTrue(router.kit_start(event(), [KIT_FILE], AFFECTED, start, why, table(KIT)))
        self.assertIn("pr-pipeline.yml", start)
        self.assertIn("kit gate", why["pr-pipeline.yml"])
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            with patch.dict(os.environ, {"GITHUB_OUTPUT": str(out), "GITHUB_STEP_SUMMARY": str(Path(tmp) / "s")}), \
                 patch.object(router, "area_report", return_value=([], [])), \
                 patch.object(router, "areas_output", return_value="all"):
                router.write_outputs(start, why, [KIT_FILE], kit=True)
            self.assertIn("kit=true\n", out.read_text())

    def test_the_real_step_table_routes_the_kit_for_a_kit_source(self) -> None:
        # The cmux tree run_guards.py overlays: its ci/steps.toml says which files are the kit's inputs.
        if router.ci_steps is None or not Path(router.ci_steps.TABLE).exists():
            self.skipTest("no cmux tree under this copy (run_guards.py --cmux runs it)")
        self.assertTrue(router.kit_gate(event(), [KIT_FILE], AFFECTED)[0])
        self.assertFalse(router.kit_gate(event(), ["docs/a.md"], AFFECTED)[0])


if __name__ == "__main__":
    unittest.main()
