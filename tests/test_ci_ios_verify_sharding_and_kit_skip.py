#!/usr/bin/env python3
"""ios_verify: dynamic simulator shard capping and redundant CmuxMobileKit skip when pr pipeline / ios is green."""
from __future__ import annotations

import io
import json
import sys
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_verify  # noqa: E402
import proof_record  # noqa: E402


class DynamicShardingAndKitSkipTest(unittest.TestCase):
    def _selection(self, n_ui: int, n_kit: int) -> dict:
        return {
            "ios": True, "compile": True, "flows": ["smoke-launch-sign-in"],
            "kit": [f"CmuxMobileAgentChatTests/Kit{i}Tests" for i in range(n_kit)],
            "ui": [f"ChatScreen{i}UITests" for i in range(n_ui)],
            "swift": [], "scripts": [], "pair_e2e": [], "pair": False, "reason": {},
        }

    def test_plan_scales_shards_to_cap_ui_suites(self) -> None:
        sel = self._selection(n_ui=29, n_kit=0)
        steps = ios_verify.plan(sel, [], [], "auto", slim=True)
        self.assertEqual(len(steps), 5)
        seen_ui = []
        for s in steps:
            self.assertEqual(s["mode"], "test")
            self.assertFalse(any(a.startswith("only=") for a in s["args"]), s["args"])
            ui_arg = next(a for a in s["args"] if a.startswith("ui="))
            suites = ui_arg.split("=", 1)[1].split(",")
            self.assertLessEqual(len(suites), ios_verify.DEFAULT_MAX_UI_PER_SHARD)
            seen_ui.extend(suites)
        self.assertCountEqual(seen_ui, sel["ui"])

    def test_plan_honors_explicit_shards_and_skip_kit(self) -> None:
        sel = self._selection(n_ui=4, n_kit=20)
        steps = ios_verify.plan(sel, [], [], "auto", shards=4, skip_kit=True)
        self.assertEqual(len(steps), 4)
        for s in steps:
            self.assertFalse(any(a.startswith("only=") for a in s["args"]), s["args"])
            self.assertTrue(any(a.startswith("ui=") for a in s["args"]), s["args"])

    def test_delegated_kit_row_is_valid_proof_record_and_not_a_test_run(self) -> None:
        selection = {
            "swift": [{"package": "cmux-next-ios/CmuxMobileKit", "filter": "NoRawTimeoutCopyTests"}],
            "kit": ["CmuxMobileAgentChatTests/A", "CmuxMobileLiveTests/B"],
        }
        rows = ios_verify.delegated(selection, kit_note="delegated: pr pipeline / ios already passed on this head")
        self.assertEqual(len(rows), 2)
        kit_row = rows[1]
        self.assertEqual(kit_row["name"], "kit (2 suites)")
        self.assertEqual(kit_row["result"], "skipped")
        self.assertEqual(kit_row["mode"], "delegated")
        self.assertEqual(ios_verify.test_runs(rows), [])
        record = {
            "kind": proof_record.KIND, "version": proof_record.VERSION, "suite": ios_verify.SUITE,
            "repo": "manaflow-ai/cmux", "pr": 87970, "head_sha": "a" * 40,
            "selection": {"flows": ["f1"], "kit": selection["kit"], "ui": ["AppReviewGateUITests"],
                          "swift": selection["swift"], "scripts": [], "compile": True},
            "runs": [{"name": "sim 1/1: test ui=AppReviewGateUITests", "mode": "test", "result": "pass",
                      "step": "deadbeef1234", "seconds": 120}, *rows],
            "verdict": "pass", "timing": {"pushed_at": "2026-12-27T00:00:00Z", "proof_at": "2026-12-27T00:05:00Z",
                                          "push_to_proof_s": 300},
            "tool": "scripts/ci/ios_verify.py@abc123",
        }
        self.assertEqual(proof_record.problems(record), [])

    def test_pr_pipeline_ios_green_checks_latest_non_skipped_run(self) -> None:
        def check(check_runs):
            with mock.patch.object(ios_verify, "gh_json", return_value={"check_runs": check_runs}):
                return ios_verify.pr_pipeline_ios_green("manaflow-ai/cmux", "a" * 40)

        self.assertTrue(check([
            {"id": 1, "name": "pr pipeline / ios", "status": "completed", "conclusion": "success",
             "completed_at": "2026-12-27T10:00:00Z"},
            {"id": 2, "name": "pr pipeline / ios", "status": "completed", "conclusion": "skipped",
             "completed_at": "2026-12-27T10:10:00Z"},
        ]))
        self.assertFalse(check([
            {"id": 1, "name": "pr pipeline / ios", "status": "completed", "conclusion": "success",
             "completed_at": "2026-12-27T10:00:00Z"},
            {"id": 2, "name": "pr pipeline / ios", "status": "completed", "conclusion": "failure",
             "completed_at": "2026-12-27T10:10:00Z"},
        ]))
        self.assertFalse(check([
            {"id": 1, "name": "pr pipeline / ios", "status": "completed", "conclusion": "skipped",
             "completed_at": "2026-12-27T10:00:00Z"},
            {"id": 2, "name": "pr pipeline / ios", "status": "in_progress", "conclusion": None,
             "completed_at": None},
        ]))
        with mock.patch.object(ios_verify, "gh_json", side_effect=SystemExit("rate limit")):
            self.assertFalse(ios_verify.pr_pipeline_ios_green("manaflow-ai/cmux", "a" * 40))

    def test_main_plan_skips_kit_when_pr_pipeline_ios_green_and_respects_flags(self) -> None:
        sel = self._selection(n_ui=14, n_kit=30)
        view = {"number": 87970, "headRefName": "feat", "headRefOid": "b" * 40,
                "baseRefName": "feat-cmux-next", "url": "https://github.com/manaflow-ai/cmux/pull/87970",
                "isCrossRepository": False, "body": ""}

        def run_plan(argv: list[str], ios_green: bool) -> tuple[dict, int]:
            buf = io.StringIO()
            green_mock = mock.Mock(return_value=ios_green)
            with mock.patch.object(ios_verify, "pr_view", return_value=view), \
                 mock.patch.object(ios_verify, "fetch_head", return_value="b" * 40), \
                 mock.patch.object(ios_verify, "git", return_value="c" * 40), \
                 mock.patch.object(ios_verify, "head_takes_slim", return_value=True), \
                 mock.patch.object(ios_verify.select_flows, "load_manifest", return_value={"flows": []}), \
                 mock.patch.object(ios_verify.select_flows, "changed_from_git", return_value=["x.swift"]), \
                 mock.patch.object(ios_verify.select_flows, "edited_flows", return_value=[]), \
                 mock.patch.object(ios_verify.select_flows, "select", return_value=sel), \
                 mock.patch.object(ios_verify, "pr_pipeline_ios_green", green_mock), \
                 redirect_stdout(buf):
                rc = ios_verify.main(["--pr", "87970", "--plan", *argv])
            self.assertEqual(rc, 0)
            return json.loads(buf.getvalue()), green_mock.call_count

        plan_green, calls = run_plan([], ios_green=True)
        self.assertEqual(calls, 1)
        self.assertEqual(len(plan_green["steps"]), 3)
        self.assertTrue(all(not any(a.startswith("only=") for a in s["args"]) for s in plan_green["steps"]))
        self.assertTrue(any(d["name"] == "kit (30 suites)" for d in plan_green["delegated"]))

        plan_forced, calls = run_plan(["--no-skip-kit-if-green"], ios_green=True)
        self.assertEqual(calls, 0)
        self.assertTrue(all(any(a.startswith("only=") for a in s["args"]) for s in plan_forced["steps"]))
        self.assertEqual(plan_forced["delegated"], [])

        plan_ui, calls = run_plan(["--ui-only"], ios_green=False)
        self.assertEqual(calls, 0)
        self.assertEqual(len(plan_ui["steps"]), 3)
        self.assertTrue(all(not any(a.startswith("only=") for a in s["args"]) for s in plan_ui["steps"]))
        self.assertEqual(plan_ui["delegated"][0]["note"], "skipped: --ui-only")


if __name__ == "__main__":
    unittest.main()
