#!/usr/bin/env python3
"""The iOS dev-build gate (scripts/ci/ios_dev_build_gate.py, pr_router.ios_gate_dev_build).

Aziz, 2026-11-30: "id like us to stop iOS PR checks. all i care about is that it builds"; "all dev builds produced for
anyone in our team should be a union of latest merge target and current branch". An iOS-affecting head's
`cmux/ios-fast` passes on a `cmux/ios-dev-build` success at that exact head whose base is no more than BASE_MAX_AGE_H
behind feat-cmux-next's tip; the router starts no simulator work for it; `CI_IOS_GATE=sim` restores the old gate.
"""
from __future__ import annotations

import datetime as dt
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ios_dev_build_gate as gate  # noqa: E402
import pr_router  # noqa: E402

IOS_FILE = "cmux-next-ios/App/Sources/CmuxMobileApp.swift"
MAC_FILE = "Packages/macOS/CmuxNext/Sources/CmuxNextLayout/Model/LayoutModel.swift"


def build(state: str = "success", desc: str = "aziz built this exact head (tag t)") -> dict:
    return {"context": gate.DEV_BUILD_CONTEXT, "state": state, "description": desc}


def hours_ago(h: float) -> str:
    return (dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=h)).isoformat().replace("+00:00", "Z")


class Verdict(unittest.TestCase):
    def test_no_dev_build_waits(self):
        state, desc = gate.verdict([], 0.0)
        self.assertEqual(state, "pending")
        self.assertIn("dev build", desc)

    def test_a_failed_dev_build_waits_and_says_so(self):
        state, desc = gate.verdict([build("failure")], 0.0)
        self.assertEqual(state, "pending")
        self.assertIn("failure", desc)

    def test_a_dev_build_on_a_current_base_passes(self):
        state, desc = gate.verdict([build()], 1.0)
        self.assertEqual(state, "success")
        self.assertTrue(desc.startswith("Dev build"))
        self.assertLessEqual(len(desc), 140)

    def test_a_stale_base_waits_even_with_a_dev_build(self):
        state, desc = gate.verdict([build()], gate.BASE_MAX_AGE_H + 0.5)
        self.assertEqual(state, "pending")
        self.assertIn("Base too old", desc)

    def test_the_newest_dev_build_status_decides(self):
        # GitHub lists a commit's statuses newest first.
        self.assertEqual(gate.verdict([build("failure"), build()], 0.0)[0], "pending")
        self.assertEqual(gate.verdict([build(), build("failure")], 0.0)[0], "success")


class BaseAge(unittest.TestCase):
    def test_a_head_holding_the_tip_is_current(self):
        self.assertEqual(gate.base_age_h({"behind_by": 0}), 0.0)

    def test_age_runs_from_the_first_tip_commit_the_head_lacks(self):
        commits = [{"commit": {"committer": {"date": hours_ago(3)}}}]
        self.assertAlmostEqual(gate.base_age_h({"behind_by": 7}, commits), 3.0, delta=0.05)

    def test_without_the_tip_side_list_it_falls_back_to_the_merge_base(self):
        compare = {"behind_by": 2, "merge_base_commit": {"commit": {"committer": {"date": hours_ago(5)}}}}
        self.assertAlmostEqual(gate.base_age_h(compare), 5.0, delta=0.05)


class RouterOwns(unittest.TestCase):
    def test_a_non_ios_success_is_the_routers(self):
        s = [{"context": gate.GATE_CONTEXT, "state": "success", "description": "Touches nothing iOS builds"}]
        self.assertTrue(gate.router_owns(s))

    def test_a_pending_head_is_the_gates(self):
        s = [{"context": gate.GATE_CONTEXT, "state": "pending", "description": pr_router.IOS_DEV_BUILD_PENDING}]
        self.assertFalse(gate.router_owns(s))

    def test_an_earlier_dev_build_pass_is_the_gates(self):
        s = [{"context": gate.GATE_CONTEXT, "state": "success", "description": "Dev build at this head (aziz)"}]
        self.assertFalse(gate.router_owns(s))

    def test_no_router_status_posts_nothing(self):
        self.assertTrue(gate.router_owns([]))


class Record(unittest.TestCase):
    def test_a_refused_dispatch_judges_the_head_with_the_builders_token(self):
        # GitHub dispatches by file name only from the default branch (main); the gate lives on feat-cmux-next.
        import subprocess
        calls = []

        def fake_gh(*args):
            calls.append(args)
            if args[:2] == ("workflow", "run"):
                raise subprocess.CalledProcessError(1, "gh", stderr="HTTP 404: workflow not found on the default branch")
            return "tok" if args == ("auth", "token") else ""

        with mock.patch.object(gate, "gh", side_effect=fake_gh), mock.patch.object(gate, "judge") as judge:
            gate.record("o/r", "abc", "aziz")
        judge.assert_called_once_with("o/r", "abc", ["tok"], post=True, only_ios_heads=True)
        self.assertEqual(calls[0][:3], ("api", "-X", "POST"))

    def test_a_started_dispatch_leaves_the_verdict_to_the_workflow(self):
        with mock.patch.object(gate, "gh", return_value=""), mock.patch.object(gate, "judge") as judge:
            gate.record("o/r", "abc", "aziz")
        judge.assert_not_called()


class Router(unittest.TestCase):
    EVENT = {"action": "synchronize", "pull_request": {"draft": False, "base": {"ref": "feat-cmux-next"},
                                                       "head": {"repo": {"full_name": "manaflow-ai/cmux"}},
                                                       "user": {"login": "app/cmux-agents-lander"}},
             "repository": {"full_name": "manaflow-ai/cmux"}}

    def setUp(self):
        env = mock.patch.dict(os.environ, {}, clear=False)
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop("CI_IOS_GATE", None)
        os.environ.pop("CI_IOS_FAST_VERDICT", None)

    def test_the_dev_build_gate_is_the_default(self):
        self.assertTrue(pr_router.ios_gate_dev_build())
        os.environ["CI_IOS_GATE"] = "sim"
        self.assertFalse(pr_router.ios_gate_dev_build())
        os.environ["CI_IOS_GATE"] = "SIM"
        self.assertFalse(pr_router.ios_gate_dev_build())

    def test_the_verdict_runner_and_the_ios_job_start_nothing(self):
        skip, why = pr_router.ios_fast_skip([IOS_FILE], self.EVENT)
        self.assertTrue(skip)
        self.assertIn("dev-build gate", why)
        self.assertIn("ios", pr_router.full_ci_only_jobs())
        os.environ["CI_IOS_GATE"] = "sim"
        self.assertNotIn("ios", pr_router.full_ci_only_jobs())

    def test_an_ios_head_waits_for_its_dev_build(self):
        with mock.patch.object(pr_router.head_tier, "land_rule_applies", return_value=True), \
                mock.patch.object(pr_router.pr_author, "agent_pr", return_value=True):
            self.assertEqual(pr_router.ios_status(self.EVENT, [IOS_FILE], [], ""),
                             ("pending", pr_router.IOS_DEV_BUILD_PENDING))
            state, _ = pr_router.ios_status(self.EVENT, [MAC_FILE], [], "")
            self.assertEqual(state, "success")


class Wiring(unittest.TestCase):
    def test_the_router_hands_a_pending_head_to_the_gate(self):
        router = (ROOT / ".github/workflows/pr-router.yml").read_text()
        self.assertIn("CI_IOS_GATE: ${{ vars.CI_IOS_GATE }}", router)
        self.assertIn("scripts/ci/ios_dev_build_gate.py evaluate --sha \"$SHA\" --post", router)
        self.assertIn("            scripts/ci/ios_dev_build_gate.py\n", router)

    def test_the_auto_verify_and_its_requeue_run_only_under_the_sim_gate(self):
        for name in ("cmux-next-ios-verify-auto.yml", "cmux-next-ios-verify-requeue.yml"):
            text = (ROOT / ".github/workflows" / name).read_text()
            self.assertIn("format('{0}', vars.CI_IOS_GATE) == 'sim'", text, name)

    def test_the_gate_workflow_judges_only_ios_heads(self):
        text = (ROOT / ".github/workflows/ios-dev-build-gate.yml").read_text()
        self.assertIn("--only-ios-heads", text)
        self.assertIn("workflow_dispatch", text)
        self.assertIn("statuses: write", text)


class ReviewHandOff(unittest.TestCase):
    """cmux-next-ios/scripts/review.sh builds the union of the PR and feat-cmux-next and records its iPhone build."""
    TEXT = (ROOT / "cmux-next-ios/scripts/review.sh").read_text()

    def test_it_merges_the_base_before_anything_builds(self):
        main = self.TEXT[self.TEXT.index("main() {"):]
        self.assertLess(main.index("review_sync_base"), main.index("review_run"))
        self.assertIn("ios_dev_build_gate.py\" sync-base --pr", self.TEXT)

    def test_it_records_the_build_only_once_the_iphone_build_is_ready(self):
        run = self.TEXT[self.TEXT.index("review_run() {"):]
        self.assertLess(run.index("read_ios_artifact"), run.index("record_ios_dev_build"))
        self.assertIn("[[ $ios_ok -eq 0 ]] || record_ios_dev_build", run)
        self.assertIn('ios_dev_build_gate.py" record --sha "$SHA"', self.TEXT)

    def test_both_steps_have_an_off_switch(self):
        self.assertIn("CNX_REVIEW_SYNC_BASE", self.TEXT)
        self.assertIn("CNX_REVIEW_RECORD_DEV_BUILD", self.TEXT)


class PostMergeFlows(unittest.TestCase):
    def test_flows_run_on_feat_cmux_next_and_a_red_is_bisected(self):
        flows = (ROOT / ".github/workflows/cmux-next-ios-flows-postmerge.yml").read_text()
        self.assertIn("branches: [feat-cmux-next]", flows)
        self.assertIn("cancel-in-progress: false", flows)
        self.assertIn("select_flows.py --base", flows)
        bisect = (ROOT / ".github/workflows/ios-base-bisect.yml").read_text()
        self.assertIn('"cmux-next-ios flows (post-merge)"', bisect)
        self.assertIn(".github/workflows/cmux-next-ios-flows-postmerge.yml", bisect)


if __name__ == "__main__":
    unittest.main()
