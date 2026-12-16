#!/usr/bin/env python3
"""A ready-to-land label event at a head whose earlier pr-router land-tier run is already in flight
(or passed green with no red checks) skips duplicate callees instead of queuing pending pipeline jobs
behind the callee concurrency group."""
from __future__ import annotations

import os
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import head_tier  # noqa: E402
import pr_router  # noqa: E402

sys.path.append(str(Path(__file__).resolve().parents[3] / "tests"))
from own_clock import own_sleep  # noqa: E402

SHA = "a" * 40
ROUTER_REF = "manaflow-ai/cmux/.github/workflows/pr-router.yml@refs/pull/85710/merge"


def labeled_event(added: str = "ready-to-land", labels: tuple[str, ...] = ("ready-to-land",),
                  updated_at: str = "2026-12-16T13:09:44Z", draft: bool = False) -> dict:
    return {
        "action": "labeled",
        "label": {"name": added},
        "pull_request": {
            "draft": draft,
            "updated_at": updated_at,
            "user": {"login": "cmux-agents-lanes[bot]", "type": "Bot"},
            "labels": [{"name": name} for name in labels],
            "base": {"ref": "feat-cmux-next", "repo": {"full_name": "manaflow-ai/cmux"}},
            "head": {"sha": SHA, "repo": {"full_name": "manaflow-ai/cmux"}},
        },
    }


def status(context: str, state: str = "success", description: str = "",
           updated_at: str = "2026-12-16T13:09:10Z") -> dict:
    return {"context": context, "state": state, "description": description,
            "created_at": updated_at, "updated_at": updated_at}


def router_run(run_id: int, run_status: str = "in_progress", conclusion: str | None = None,
               created_at: str = "2026-12-16T13:08:30Z",
               path: str = ".github/workflows/pr-router.yml") -> dict:
    return {"id": run_id, "path": path, "status": run_status, "conclusion": conclusion,
            "created_at": created_at}


def check_run(name: str, run_status: str = "in_progress", conclusion: str | None = None,
              started_at: str | None = "2026-12-16T13:09:24Z", check_id: int = 1) -> dict:
    return {"id": check_id, "name": name, "status": run_status, "conclusion": conclusion,
            "started_at": started_at}


BASE_ENV = {
    "GH_TOKEN": "t",
    "GITHUB_REPOSITORY": "manaflow-ai/cmux",
    "GITHUB_RUN_ID": "49804279411",
    "GITHUB_WORKFLOW_REF": ROUTER_REF,
    "CI_LAND_TIER": "1",
    "CI_HEAVY_AT_LAND": "1",
    "CI_SAME_HEAD_LAND_CARRY": "1",
    "CI_SAME_HEAD_IN_FLIGHT_SKIP": "1",
}


class SameHeadInFlightTests(unittest.TestCase):
    def decide(self, event: dict, statuses, runs, checks, env: dict | None = None):
        with patch.dict(os.environ, {**BASE_ENV, **(env or {})}), \
             patch.object(head_tier, "statuses_at", return_value=statuses), \
             patch.object(head_tier, "runs_at", return_value=runs), \
             patch.object(head_tier, "checks_at", return_value=checks), \
             patch.object(head_tier, "head_facts", return_value=None):
            return head_tier.decide_with_facts("pull_request", event)

    def test_in_flight_land_router_run_skips_duplicate_labeled_event(self) -> None:
        ev = labeled_event()
        statuses = [
            status("cmux/land-tier", "success"),
            status("cmux/ios-fast", "success"),
            status("cmux/ui-proof", "success"),
            status("land gates (routed step-table checks)", "pending"),
        ]
        runs = [router_run(49804026743, "in_progress"), router_run(49804279411, "in_progress")]
        checks = [
            check_run("pr router", "completed", "success", check_id=1),
            check_run("pr pipeline / linux", "queued", None, started_at=None, check_id=2),
        ]
        decided, facts = self.decide(ev, statuses, runs, checks)
        self.assertEqual(decided[0], "none", decided)
        self.assertTrue(head_tier.same_head_in_flight(decided), decided)
        self.assertEqual(facts.get("same_head_run_id"), 49804026743)
        self.assertEqual(pr_router.land_status(ev, decided), "success")
        self.assertEqual(pr_router.ios_status(ev, ["cmux-next-ios/App/Foo.swift"], [], "success", decided), ("", ""))
        self.assertEqual(pr_router.ui_status(ev, ["Packages/macOS/App/View.swift"], decided), ("", ""))
        start, _ = pr_router.route(ev, pr_router.load_manifest(), ["webviews/app.tsx"], decided=decided)
        self.assertEqual(start, [])
        same_head, web = pr_router.same_head_routes(
            ev, decided, pr_router.load_manifest(), set(), (True, "web touched: runs"),
            carry=lambda *a, **k: self.fail("should not read receipts for in-flight skip"),
        )
        self.assertEqual(same_head, set())
        self.assertFalse(web[0])

    def test_completed_green_router_run_with_pending_controller_status_skips(self) -> None:
        ev = labeled_event()
        statuses = [
            status("cmux/land-tier", "success"),
            status("cmux/ios-fast", "success"),
            status("cmux/ui-proof", "success"),
            status("React Doctor (changed React projects)", "pending"),
        ]
        runs = [router_run(49804026743, "completed", "success")]
        checks = [check_run("pr pipeline / linux", "completed", "success", check_id=2)]
        decided, _ = self.decide(ev, statuses, runs, checks)
        self.assertTrue(head_tier.same_head_in_flight(decided), decided)

    def test_completed_green_router_run_with_pending_ui_proof_still_runs(self) -> None:
        ev = labeled_event()
        statuses = [
            status("cmux/land-tier", "success"),
            status("cmux/ios-fast", "success"),
            status("cmux/ui-proof", "pending"),
        ]
        runs = [router_run(49804026743, "completed", "success")]
        checks = [check_run("pr pipeline / linux", "completed", "success", check_id=2)]
        decided, _ = self.decide(ev, statuses, runs, checks)
        self.assertFalse(head_tier.same_head_in_flight(decided), decided)

    def test_red_check_or_red_status_or_failed_earlier_run_still_reruns(self) -> None:
        ev = labeled_event()
        runs = [router_run(49804026743, "in_progress")]
        statuses = [status("cmux/land-tier", "success")]
        decided, _ = self.decide(ev, statuses, runs, [check_run("pr pipeline / linux", "completed", "failure")])
        self.assertFalse(head_tier.same_head_in_flight(decided))
        decided, _ = self.decide(ev, statuses, runs, [check_run("pr pipeline / linux", "completed", "cancelled")])
        self.assertFalse(head_tier.same_head_in_flight(decided))
        decided, _ = self.decide(ev, [status("cmux/land-tier", "success"), status("cmux/ios-fast", "failure")],
                                 runs, [check_run("pr router", "completed", "success")])
        self.assertFalse(head_tier.same_head_in_flight(decided))
        decided, _ = self.decide(ev, statuses, [router_run(49804026743, "completed", "failure")],
                                 [check_run("pr router", "completed", "success")])
        self.assertFalse(head_tier.same_head_in_flight(decided))

    def test_deferred_ios_fast_at_land_never_skips(self) -> None:
        ev = labeled_event()
        statuses = [
            status("cmux/land-tier", "success"),
            status("cmux/ios-fast", "pending",
                   "iOS-affecting: the fast verdict runs when ready-to-land is added again at this head"),
        ]
        runs = [router_run(49804026743, "in_progress")]
        checks = [check_run("pr router", "completed", "success")]
        decided, _ = self.decide(ev, statuses, runs, checks)
        self.assertFalse(head_tier.same_head_in_flight(decided))

    def test_full_ci_or_switch_off_or_other_workflow_never_skips(self) -> None:
        statuses = [status("cmux/land-tier", "success")]
        runs = [router_run(49804026743, "in_progress")]
        checks = [check_run("pr pipeline / linux", "in_progress", None)]
        decided, _ = self.decide(labeled_event("full-ci", ("full-ci",)), statuses, runs, checks)
        self.assertFalse(head_tier.same_head_in_flight(decided))
        decided, _ = self.decide(labeled_event(), statuses, runs, checks,
                                 env={"CI_SAME_HEAD_IN_FLIGHT_SKIP": "0"})
        self.assertFalse(head_tier.same_head_in_flight(decided))
        decided, _ = self.decide(labeled_event(), statuses, runs, checks,
                                 env={"GITHUB_WORKFLOW_REF": "manaflow-ai/cmux/.github/workflows/ci.yml@refs/pull/1/merge"})
        self.assertFalse(head_tier.same_head_in_flight(decided))

    def test_overlapping_route_race_waits_briefly_and_skips_once_land_tier_posts(self) -> None:
        ev = labeled_event(updated_at="2026-12-16T12:26:27Z")
        status_seq = [
            [],  # initial read before earlier route finished
            [status("cmux/land-tier", "success", updated_at="2026-12-16T12:27:14Z")],
        ]
        runs = [router_run(49796252707, "in_progress", created_at="2026-12-16T12:26:21Z")]
        checks = [check_run("pr router", "completed", "success", started_at="2026-12-16T12:26:26Z")]
        sleeps: list[float] = []
        now = [1000.0]

        def fake_sleep(sec: float) -> None:
            sleeps.append(sec)
            now[0] += sec

        with patch.dict(os.environ, {**BASE_ENV, "GITHUB_RUN_ID": "49796291277"}), \
             patch.object(head_tier, "statuses_at", side_effect=status_seq), \
             patch.object(head_tier, "runs_at", return_value=runs), \
             patch.object(head_tier, "checks_at", return_value=checks), \
             own_sleep(head_tier, side_effect=fake_sleep), \
             patch.object(head_tier.time, "time", side_effect=lambda: now[0]):
            decided, facts = head_tier.decide_with_facts("pull_request", ev)
        self.assertTrue(head_tier.same_head_in_flight(decided), decided)
        self.assertEqual(facts.get("same_head_run_id"), 49796252707)
        self.assertEqual(len(sleeps), 1)

    def test_cheap_tier_pending_from_older_run_does_not_wait_or_skip(self) -> None:
        ev = labeled_event(updated_at="2026-12-16T13:38:19Z")
        statuses = [status("cmux/land-tier", "pending", updated_at="2026-12-16T13:37:48Z")]
        # Earlier run started BEFORE pending was posted: it already decided cheap tier.
        runs = [router_run(49809400413, "in_progress", created_at="2026-12-16T13:36:15Z")]
        sleeps: list[float] = []
        with patch.dict(os.environ, {**BASE_ENV, "GITHUB_RUN_ID": "49809796370"}), \
             patch.object(head_tier, "statuses_at", return_value=statuses), \
             patch.object(head_tier, "runs_at", return_value=runs), \
             patch.object(head_tier, "checks_at") as checks, \
             patch.object(head_tier, "head_facts", return_value=None), \
             own_sleep(head_tier, side_effect=sleeps.append):
            decided, _ = head_tier.decide_with_facts("pull_request", ev)
        self.assertFalse(head_tier.same_head_in_flight(decided))
        self.assertEqual(sleeps, [])
        checks.assert_not_called()

    def test_double_pulse_race_waits_for_earlier_pulse_created_after_pending(self) -> None:
        ev = labeled_event(updated_at="2026-12-16T13:38:35Z")
        status_seq = [
            [status("cmux/land-tier", "pending", updated_at="2026-12-16T13:37:48Z")],
            [status("cmux/land-tier", "success", updated_at="2026-12-16T13:39:35Z")],
        ]
        runs = [
            router_run(49809796370, "in_progress", created_at="2026-12-16T13:38:19Z"),
            router_run(49809400413, "in_progress", created_at="2026-12-16T13:36:15Z"),
        ]
        checks = [check_run("pr pipeline / linux", "in_progress", None)]
        sleeps: list[float] = []
        now = [2000.0]

        def fake_sleep(sec: float) -> None:
            sleeps.append(sec)
            now[0] += sec

        with patch.dict(os.environ, {**BASE_ENV, "GITHUB_RUN_ID": "49809845635"}), \
             patch.object(head_tier, "statuses_at", side_effect=status_seq), \
             patch.object(head_tier, "runs_at", return_value=runs), \
             patch.object(head_tier, "checks_at", return_value=checks), \
             own_sleep(head_tier, side_effect=fake_sleep), \
             patch.object(head_tier.time, "time", side_effect=lambda: now[0]):
            decided, facts = head_tier.decide_with_facts("pull_request", ev)
        self.assertTrue(head_tier.same_head_in_flight(decided), decided)
        self.assertEqual(facts.get("same_head_run_id"), 49809796370)
        self.assertEqual(len(sleeps), 1)


if __name__ == "__main__":
    unittest.main()
