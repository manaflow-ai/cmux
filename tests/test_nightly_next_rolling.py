#!/usr/bin/env python3
"""The nightly-next tick's rolling rule (scripts/ci/nightly_next_rolling.py).

The tick runs at landing; this rule decides whether it promotes now. Nothing building:
promote at once. A nightly-next push run building (any commit's): wait, because nightly-next
pushes share one concurrency group and a promotion now would get the run waiting on it
cancelled; the build's own finish ticks again and promotes the newest tip. A run that has
not started (queued 10 minutes without a runner) is not building anything.
"""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/nightly_next_rolling.py"
spec = importlib.util.spec_from_file_location("nightly_next_rolling", SCRIPT)
rolling = importlib.util.module_from_spec(spec)
sys.modules["nightly_next_rolling"] = rolling
spec.loader.exec_module(rolling)

NOW = dt.datetime(2026, 10, 29, 2, 0, tzinfo=dt.timezone.utc)
HEAD = "a" * 40
WAITING = "b" * 40


def at(minutes_ago: float) -> str:
    return (NOW - dt.timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")


LIVE = json.loads((Path(__file__).resolve().parent / "fixtures/nightly_next_live_run_jobs.json").read_text(encoding="utf-8"))


def run(run_id: int, minutes_ago: float, status: str = "in_progress", **extra) -> dict:
    """The recorded runs API payload of a nightly-next run, re-timed."""
    stamp = at(minutes_ago)
    return {**LIVE["run"], "id": run_id, "status": status, "conclusion": None, "created_at": stamp,
            "run_started_at": stamp, "html_url": f"https://github.com/o/r/actions/runs/{run_id}", **extra}


def job(name: str, status: str, minutes_ago: float = 1.0, runner: str = "", drop: tuple[str, ...] = ()) -> dict:
    """A recorded jobs API payload (tests/fixtures/nightly_next_live_run_jobs.json), re-timed: a queued
    job with no runner has runner_name "" and runner_id 0, as GitHub sends it."""
    base = LIVE["jobs"]["queued_deltas" if not runner else "mac_build_done"]
    stamp = at(minutes_ago)
    out = {**base, "name": name, "status": status, "created_at": stamp, "started_at": stamp,
           "conclusion": "success" if status == "completed" else None,
           "runner_name": runner or "", "runner_id": 1 if runner else 0}
    for field in drop:
        out.pop(field, None)
    return out


BUILDING = [job("decide", "completed", 12, "r"), job("build-nightly-app", "in_progress", 11, "mac")]


def decide(head_runs=(), jobs=None, promotions=(), waited_minutes: float | None = 5.0, head: str = HEAD):
    jobs_by_run = jobs or {}
    oldest = None if waited_minutes is None else (WAITING, NOW - dt.timedelta(minutes=waited_minutes))
    return rolling.decide(NOW, head=head, head_runs=list(head_runs),
                          jobs_of=lambda r: jobs_by_run.get(r["id"], BUILDING),
                          promotions=list(promotions), oldest_waiting=oldest)


class RollingRuleTests(unittest.TestCase):
    def test_nothing_building_promotes_at_once(self):
        """A landing on a quiet branch starts its build within minutes, not at the next cron."""
        go, reason = decide(head_runs=[run(1, 40, status="completed")])
        self.assertTrue(go, reason)
        self.assertIn("nothing is building", reason)

    def test_a_running_build_holds_a_landing_inside_the_window(self):
        """A burst of landings coalesces: the running build covers a wait under 10 minutes."""
        go, reason = decide(head_runs=[run(2, 12)], waited_minutes=5)
        self.assertFalse(go, reason)
        self.assertIn("runs/2", reason)

    def test_a_landing_that_waited_the_window_still_waits_for_the_running_build(self):
        """ask-4f5b99b22b (2026-11-12 00:40-02:56Z): nightly-next pushes share one concurrency group, so
        each promotion beside a running build got the run waiting on that group cancelled, 13 of 17."""
        go, reason = decide(head_runs=[run(3, 25)], waited_minutes=10.5)
        self.assertFalse(go, reason)
        self.assertIn("cancel", reason)

    def test_an_older_commit_s_running_build_holds_the_promotion(self):
        """nightly-next moved on (its head's run waits on the push group) while an older commit's run
        builds: that build holds the group, so promoting would cancel the head's waiting run."""
        holder = run(15, 30, head_sha="e" * 40)
        waiting = run(16, 12, status="pending", head_sha=HEAD)
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[waiting],
                                    jobs_of=lambda r: BUILDING if r["id"] == 15 else [], promotions=[],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)),
                                    starts=[holder, waiting])
        self.assertFalse(go, reason)
        # The head's run pending on the group holds too (run_holds_group): a promotion would replace it.
        self.assertRegex(reason, r"runs/1[56]\b")

    def test_a_queued_run_that_never_started_is_not_building(self):
        """Run 40738012059: `decide` queued 73 minutes on a label that started nothing."""
        stuck = {4: [job("decide", "queued", 15)]}
        go, reason = decide(head_runs=[run(4, 15, status="queued")], jobs=stuck, waited_minutes=5)
        self.assertTrue(go, reason)
        self.assertIn("nothing is building", reason)

    def test_a_run_whose_mac_job_waits_without_a_runner_is_not_building(self):
        stuck = {5: [job("decide", "completed", 30, "r"), job("build-nightly-app", "queued", 25)]}
        go, _ = decide(head_runs=[run(5, 31)], jobs=stuck, waited_minutes=5)
        self.assertTrue(go)

    def test_a_queued_job_without_times_is_aged_from_its_run(self):
        """The jobs API may omit a queued job's times; a missing time is never zero age."""
        bare = {13: [job("decide", "queued", drop=("created_at", "started_at"))]}
        go, _ = decide(head_runs=[run(13, 30, status="queued")], jobs=bare, waited_minutes=5)
        self.assertTrue(go, "a 30-minute-old run whose job has no time is not building")
        go, _ = decide(head_runs=[run(13, 3, status="queued")], jobs=bare, waited_minutes=5)
        self.assertFalse(go, "a 3-minute-old one still is")

    def test_a_job_queued_briefly_still_counts_as_building(self):
        fresh = {6: [job("decide", "completed", 3, "r"), job("build-nightly-app", "queued", 2)]}
        go, _ = decide(head_runs=[run(6, 3)], jobs=fresh, waited_minutes=5)
        self.assertFalse(go)

    def test_a_job_waiting_on_an_environment_is_gated_not_stuck(self):
        gated = {7: [job("publish-nightly", "waiting", 40)]}
        go, _ = decide(head_runs=[run(7, 45, status="waiting")], jobs=gated, waited_minutes=5)
        self.assertFalse(go)

    def test_a_published_run_still_holds_the_push_group_while_its_tail_runs(self):
        """Run 40799674473 published at 34 min and ran deltas until 47. The feed had it, but the run held
        the push group until 47, so a promotion before then got the run waiting on it cancelled."""
        published = {8: [job("publish-nightly", "completed", 13, "r"),
                         job("generate-nightly-deltas (arm64)", "in_progress", 13, "mac")]}
        go, reason = decide(head_runs=[run(8, 47)], jobs=published, waited_minutes=5)
        self.assertFalse(go, reason)
        go, reason = decide(head_runs=[run(8, 47, status="completed")], jobs=published, waited_minutes=5)
        self.assertTrue(go, reason)

    def test_the_loop_s_retry_holds_the_push_group(self):
        """Review of e39fee31: a retry (workflow_dispatch, 'Retry nightly-next (N of 2)') takes the push
        group; another dispatch on nightly-next (a sign stage, a resume) does not."""
        retry = run(17, 20, event="workflow_dispatch", display_title="Retry nightly-next (1 of 2)", head_sha="e" * 40)
        sign = run(18, 20, event="workflow_dispatch", display_title="Sign nightly-next run 1 attempt 1", head_sha="e" * 40)
        for holder, holds in ((retry, True), (sign, False)):
            with self.subTest(title=holder["display_title"]):
                go, reason = rolling.decide(NOW, head=HEAD, head_runs=[], jobs_of=lambda r: BUILDING, promotions=[],
                                            oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)),
                                            starts=[holder])
                self.assertEqual(go, not holds, reason)

    def test_a_retry_of_nightly_next_s_head_does_not_hold_a_newer_landing(self):
        """Tick 43440928169 (2026-11-13 14:15:01Z) waited on retry 43440656795 ('Retry nightly-next (2 of 2)',
        created 14:13:19Z) of 6ed5ffc2e386, nightly-next's head, a build that had already failed: "the newest
        build started 3 of 5 min ago; the next start ... waits for it to finish". The retry leaves the build
        slot only when a newer nightly-next push arrives (resolve-leave-build-slot.sh on feat-cmux-next),
        and no tick promoted one while it ran, so each such retry cost 19-41 min (43395284047, 43440656795).
        A retry of the head with a newer commit waiting is neither a holder nor a start: promote."""
        head = "6ed5ffc2e386abe13409809e500022e1a73586ef"
        retry = run(43440656795, 1.7, event="workflow_dispatch", display_title="Retry nightly-next (2 of 2)",
                    head_sha=head)
        go, reason = rolling.decide(NOW, head=head, head_runs=[retry], jobs_of=lambda r: BUILDING, promotions=[],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)), starts=[retry],
                                    window_minutes=5)
        self.assertTrue(go, reason)
        self.assertIn("ignoring the retry", reason)
        with self.subTest("nothing waits after the head: the retry is the newest build, so it holds"):
            go, reason = rolling.decide(NOW, head=head, head_runs=[retry], jobs_of=lambda r: BUILDING,
                                        promotions=[], oldest_waiting=None, starts=[retry], window_minutes=5)
            self.assertFalse(go, reason)
        with self.subTest("a retry of an older commit (nightly-next moved past it) still holds"):
            older = {**retry, "head_sha": "e" * 40}
            go, reason = rolling.decide(NOW, head=head, head_runs=[], jobs_of=lambda r: BUILDING, promotions=[],
                                        oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)), starts=[older],
                                        window_minutes=5)
            self.assertFalse(go, reason)
        with self.subTest("an ordinary push build of the head still holds"):
            push = run(43440000000, 1.7, head_sha=head)
            go, reason = rolling.decide(NOW, head=head, head_runs=[push], jobs_of=lambda r: BUILDING, promotions=[],
                                        oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)), starts=[push],
                                        window_minutes=5)
            self.assertFalse(go, reason)
        with self.subTest("a promotion seconds old still counts as a start"):
            promo = run(43440000002, 0.07, status="completed", display_title="Promote nightly-next to tick:" + WAITING)
            go, reason = rolling.decide(NOW, head=head, head_runs=[retry], jobs_of=lambda r: BUILDING,
                                        promotions=[promo], oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)),
                                        starts=[retry], window_minutes=5)
            self.assertFalse(go, reason)

    def test_a_run_waiting_in_its_leave_slot_step_does_not_hold(self):
        """Run 43558081148 of a22a4eb1 (created 04:43:49Z on 2026-11-14) waited 23 min in the push group behind
        86dc299b's build, started at 05:06 with 20 newer feat-cmux-next commits, and built the old head (it
        failed; its retry built a22a4eb1 again: 60.9 min from landing to the feed). On feat-cmux-next such a
        stale run waits in resolve's "Leave the build slot to a newer nightly-next push" step for a promotion,
        before any build job starts (resolve-leave-build-slot.sh). A run in that step builds nothing yet and
        leaves once nightly-next moves, so it is no holder: promote the newest buildable commit."""
        def resolve(step_status: str) -> dict:
            out = job("resolve-nightly-cmux-tui-client", "in_progress", 1, "ultra")
            out["steps"] = [{"name": "Checkout build ref", "status": "completed", "conclusion": "success"},
                            {"name": "Leave the build slot to a newer nightly-next push", "status": step_status, "conclusion": None}]
            return out
        stale = run(43558081148, 25, head_sha=HEAD)
        waiting = [job("decide", "completed", 2, "r"), resolve("in_progress"),
                   job("nightly-next-one", "queued", 0.1)]
        go, reason = decide(head_runs=[stale], jobs={43558081148: waiting}, waited_minutes=24)
        self.assertTrue(go, reason)
        self.assertIn("nothing is building", reason)
        with self.subTest("past the step, building: it holds"):
            past = [job("decide", "completed", 2, "r"), resolve("completed"),
                    job("nightly-next-one", "in_progress", 0.1, "mac")]
            go, reason = decide(head_runs=[stale], jobs={43558081148: past}, waited_minutes=24)
            self.assertFalse(go, reason)
        with self.subTest("a job beside it that has a runner holds"):
            beside = [*waiting, job("refresh-compilation-cache", "queued", 0.1, "mac")]
            go, reason = decide(head_runs=[stale], jobs={43558081148: beside}, waited_minutes=24)
            self.assertFalse(go, reason)
        with self.subTest("another build running beside it still holds"):
            go, reason = decide(head_runs=[stale, run(9, 30, head_sha="e" * 40)],
                                jobs={43558081148: waiting}, waited_minutes=24)
            self.assertFalse(go, reason)

    def test_evaluate_promotes_past_a_retry_of_the_head(self):
        """The same tick through evaluate's one listing (retries are dispatches in it)."""
        retry = run(43440656795, 1.7, event="workflow_dispatch", display_title="Retry nightly-next (2 of 2)",
                    head_sha=HEAD)
        api = api_for(compare("ahead", [(WAITING, 30)]), runs=[retry])
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api, window_minutes=5)
        self.assertTrue(go, reason)

    def test_a_fresh_promotion_counts_as_building(self):
        promo = run(9, 3, status="in_progress", display_title="Promote nightly-next to " + WAITING)
        go, reason = decide(promotions=[promo], waited_minutes=5)
        self.assertFalse(go, reason)
        self.assertIn("promotion run", reason)

    def test_a_stale_or_unrelated_promotion_does_not(self):
        stale = run(10, 40, status="queued", display_title="Promote nightly-next to " + WAITING)
        other = run(11, 2, status="in_progress", display_title="Nightly macOS build")
        go, _ = decide(promotions=[stale, other], waited_minutes=5)
        self.assertTrue(go)

    def test_nothing_waiting_needs_no_promotion(self):
        go, reason = decide(head_runs=[run(12, 12)], waited_minutes=None)
        self.assertFalse(go, reason)
        self.assertTrue(decide(head="")[0], "an empty head asks as before")

    def test_an_unknown_gap_counts_as_an_old_landing(self):
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[run(14, 12)], jobs_of=lambda r: BUILDING,
                                    promotions=[], oldest_waiting=rolling.UNKNOWN)
        self.assertFalse(go, "a running build holds even an unknown gap")
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[run(14, 40, status="completed")],
                                    jobs_of=lambda r: [], promotions=[], oldest_waiting=rolling.UNKNOWN)
        self.assertTrue(go, reason)


class OneStartPerWindowTests(unittest.TestCase):
    """At most one new build per window while builds run, always the newest buildable commit.

    2026-10-29: after a cmux-tui tree stall every waiting landing was already past the window, so
    the ticks at 04:25:53, 04:28:13 and 04:29:13 each promoted (three starts in four minutes) and
    five nightly-next builds ran at once on contended runners. A started build is never cancelled."""

    def at_clock(self, hhmmss: str) -> dt.datetime:
        return dt.datetime.fromisoformat(f"2026-10-29T{hhmmss}+00:00")

    def stamp(self, hhmmss: str) -> str:
        return f"2026-10-29T{hhmmss}Z"

    def test_a_build_started_inside_the_window_holds_an_old_landing(self):
        start = run(30, 4, head_sha=HEAD)
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[start], jobs_of=lambda r: BUILDING, promotions=[],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)), starts=[start])
        self.assertFalse(go, reason)
        self.assertIn("started 4 of 10 min ago", reason)

    def test_a_window_old_start_still_waits_while_it_builds(self):
        start = run(31, 4, head_sha=HEAD)
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[start], jobs_of=lambda r: BUILDING, promotions=[],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)), starts=[start])
        self.assertFalse(go, reason)
        done = {**start, "status": "completed"}
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[done], jobs_of=lambda r: [], promotions=[],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)), starts=[done])
        self.assertFalse(go, "a finish inside the even cadence waits for the start that is due")
        self.assertIn("due in 6 min", reason)
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[done], jobs_of=lambda r: [], promotions=[],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)), starts=[done],
                                    cadence_minutes=0)
        self.assertTrue(go, "without the cadence its finish promotes the newest tip")

    def test_an_older_commit_s_newer_start_still_counts(self):
        """The newest start may be another commit's run (nightly-next moved on since)."""
        mine = run(32, 30, head_sha=HEAD)
        other = run(33, 3, head_sha="e" * 40)
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[mine], jobs_of=lambda r: BUILDING, promotions=[],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)), starts=[mine, other])
        self.assertFalse(go, reason)

    def test_a_promotion_seconds_old_counts_as_a_start_before_its_run_exists(self):
        """Tick 40817979989 promoted at 04:29:13, 4 s after promotion 40818000917 moved nightly-next."""
        promo = run(34, 0.07, status="completed", display_title="Promote nightly-next to tick:" + WAITING)
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[], jobs_of=lambda r: [], promotions=[promo],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)), starts=[])
        self.assertFalse(go, reason)
        self.assertRegex(reason, r"a build started [0-9]+ s ago")

    def test_a_running_promotion_past_the_race_window_is_still_a_start(self):
        """Review of 225721ef: a 3-minute-old promotion still running, its push run not listed, let
        an old landing promote a second build."""
        promo = run(38, 3, status="in_progress", display_title="Promote nightly-next to tick:" + WAITING)
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[], jobs_of=lambda r: [], promotions=[promo],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)), starts=[])
        self.assertFalse(go, reason)
        self.assertIn("started 3 of 10 min ago", reason)
        stale = run(39, 16, status="in_progress", display_title="Promote nightly-next to tick:" + WAITING)
        self.assertTrue(rolling.decide(NOW, head=HEAD, head_runs=[], jobs_of=lambda r: [], promotions=[stale],
                                       oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=24)), starts=[])[0],
                        "a promotion stuck past PROMOTION_MINUTES is not a start")

    def test_a_failed_read_after_a_young_start_waits(self):
        """Review of 225721ef: a jobs or promotion read that fails must not bypass a start it already saw."""
        for broken in ("event=workflow_dispatch", "/jobs?"):
            with self.subTest(broken=broken):
                api = api_for(compare("ahead", [(WAITING, 30)]), runs=[run(40, 4, head_sha=HEAD)])
                api.routes[broken] = OSError("502")
                go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api)
                self.assertFalse(go, reason)
                self.assertIn("so waiting", reason)
        # An open run created within RUN_LOOKBACK may wait at the push slot: a promotion would get it cancelled.
        old = api_for(compare("ahead", [(WAITING, 30)]), runs=[run(41, 30, head_sha=HEAD)])
        old.routes["/jobs?"] = OSError("502")
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=old)
        self.assertFalse(go, "an open run created within RUN_LOOKBACK and a failed read wait")
        self.assertIn("may be waiting at the push slot", reason)
        gone = api_for(compare("ahead", [(WAITING, 30)]), runs=[run(42, 200, head_sha=HEAD)])
        gone.routes["event=workflow_dispatch"] = OSError("502")
        self.assertTrue(rolling.evaluate(NOW, "o/r", TIP, api=gone)[0],
                        "only runs older than RUN_LOOKBACK and a failed read still promote")

    def test_with_nothing_building_and_no_recent_start_it_promotes_at_once(self):
        promo = run(35, 3, status="completed", display_title="Promote nightly-next to tick:" + WAITING)
        done = run(36, 40, status="completed", head_sha=HEAD)
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[done], jobs_of=lambda r: [], promotions=[promo],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=1)), starts=[done])
        self.assertTrue(go, reason)
        self.assertIn("nothing is building", reason)

    def test_replay_of_the_0425_burst_starts_one_build_not_three(self):
        """The ticks of 2026-10-29 04:25-04:32 against the runs that existed when each ran."""
        b0bb = {**run(40815647360, 0), "created_at": self.stamp("04:04:16"), "head_sha": "0bb2eda1" + "0" * 32}
        b1857 = {**run(40817728360, 0), "created_at": self.stamp("04:26:08"), "head_sha": "185716ef" + "0" * 32}
        promo_1857 = {**run(40817698795, 0, status="completed"), "created_at": self.stamp("04:25:49"),
                      "display_title": "Promote nightly-next to tick:185716e"}
        decisions = []
        for clock, head, starts, promos, oldest in (
                # Tick 40817598158 (its decision at 04:25:3x) made promotion 40817698795 for 185716ef.
                ("04:25:35", b0bb["head_sha"], [b0bb], [], "04:03:56"),
                # Tick 40817657120: 4 s after that promotion, before its run existed.
                ("04:25:53", b0bb["head_sha"], [b0bb], [promo_1857], "04:03:56"),
                ("04:28:13", b1857["head_sha"], [b0bb, b1857], [promo_1857], "04:05:00"),
                ("04:29:13", b1857["head_sha"], [b0bb, b1857], [promo_1857], "04:05:00"),
                ("04:31:41", b1857["head_sha"], [b0bb, b1857], [promo_1857], "04:05:00"),
                ("04:36:20", b1857["head_sha"], [b0bb, b1857], [promo_1857], "04:05:00")):
            now = self.at_clock(clock)
            head_runs = [r for r in starts if r["head_sha"] == head]
            go, _ = rolling.decide(now, head=head, head_runs=head_runs, jobs_of=lambda r: BUILDING,
                                   promotions=promos, starts=starts,
                                   oldest_waiting=(WAITING, self.at_clock(oldest)))
            decisions.append((clock, go))
        # Every tick waits while a build runs (one push group: a promotion would cancel the waiting
        # run); the builds' own finishes promote the newest tip. Before: 04:28:13 and 04:29:13 started
        # 68e51e81 and 913e9372 as well, and 04:25:35 and 04:36:20 promoted beside a running build.
        self.assertEqual(decisions, [("04:25:35", False), ("04:25:53", False), ("04:28:13", False),
                                     ("04:29:13", False), ("04:31:41", False), ("04:36:20", False)])

    def test_evaluate_reads_one_listing_of_nightly_next_runs(self):
        api = api_for(compare("ahead", [(WAITING, 30)]), runs=[run(37, 4, head_sha=HEAD)])
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api)
        self.assertFalse(go, reason)
        listing = [p for p in api.paths if "branch=nightly-next" in p]
        self.assertEqual(len(listing), 1)
        self.assertNotIn("event=", listing[0], "the loop's retries are dispatches; one listing reads both")
        self.assertNotIn("head_sha=", listing[0])


TIP = "c" * 40
# nightly-next's head built and finished: nothing holds the push group, so the rule promotes.
IDLE = [run(21, 40, status="completed", head_sha=HEAD)]


class SignerStaggerTests(unittest.TestCase):
    """2+ slots (the overlap rule, Leo 2026-12-08: "OVERLAP NOW"): a building run leaves the other signer Macs free,
    and the next start waits only OVERLAP_SPACING_MINUTES after the newest one, no signer stagger."""

    def decide(self, starts, slots=2, waiting=True):
        return rolling.decide(NOW, head=HEAD, head_runs=[r for r in starts if r.get("head_sha") == HEAD],
                              jobs_of=lambda r: ONE_BUILDING, promotions=[],
                              oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=5)) if waiting else None,
                              starts=starts, slots=slots)

    def test_one_build_half_done_promotes_onto_the_other_mac(self):
        go, reason = self.decide([run(40, 20, head_sha=HEAD)])
        self.assertTrue(go, reason)
        self.assertIn("1 of 2 nightly-next slots building", reason)

    def test_one_build_just_started_waits_only_the_overlap_spacing(self):
        go, reason = self.decide([run(41, 2.5, head_sha=HEAD)])
        self.assertFalse(go, reason)
        self.assertIn("started 2 of 3 min ago", reason)
        go, reason = self.decide([run(41, 4, head_sha=HEAD)])
        self.assertTrue(go, reason)
        self.assertIn("(overlap)", reason)

    def test_a_free_slot_with_nothing_waiting_waits(self):
        go, reason = self.decide([run(45, 20, head_sha=HEAD)], waiting=False)
        self.assertFalse(go, reason)

    def test_one_slot_is_unchanged(self):
        go, reason = self.decide([run(44, 20, head_sha=HEAD)], slots=1)
        self.assertFalse(go, reason)

    def test_three_slots_start_without_a_stagger(self):
        go, reason = self.decide([run(46, 9, head_sha=HEAD)], slots=3)
        self.assertTrue(go, reason)
        self.assertIn("1 of 3 nightly-next slots building", reason)

    def test_three_slots_two_building_promote_onto_the_third_mac(self):
        go, reason = self.decide([run(48, 25, head_sha="c" * 40), run(49, 12, head_sha=HEAD)], slots=3)
        self.assertTrue(go, reason)
        self.assertIn("2 of 3 nightly-next slots building", reason)
        go, reason = self.decide([run(48, 25, head_sha="c" * 40), run(49, 12, head_sha=HEAD)], slots=2)
        self.assertFalse(go, reason)


class EvenCadenceTests(unittest.TestCase):
    """Leo, 2026-11-25 (ask-f1544451a4): "at least evenly space them out a bit instead of nothing for 3 hours then
    3 at once?" No build starts within CADENCE_MINUTES of the newest start, whatever is building; the start that
    falls due takes the newest buildable commit, and a gap already longer than the cadence promotes at once."""

    def decide(self, starts, jobs=(), slots=1, waiting=True, promotions=(), cadence=rolling.CADENCE_MINUTES):
        return rolling.decide(NOW, head=HEAD, head_runs=[r for r in starts if r.get("head_sha") == HEAD],
                              jobs_of=lambda r: list(jobs), promotions=list(promotions),
                              oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=30)) if waiting else None,
                              starts=starts, slots=slots, cadence_minutes=cadence)

    def test_the_default_cadence_is_ten_minutes(self):
        self.assertEqual(rolling.CADENCE_MINUTES, 10.0)

    def test_nothing_building_inside_the_cadence_waits_and_says_when(self):
        """2026-11-25 01:03/01:04Z: a build that left its slot at once let a second start a minute later."""
        go, reason = self.decide([run(50, 6, status="completed", head_sha=HEAD)])
        self.assertFalse(go, reason)
        self.assertIn("started 6 of 10 min ago (even cadence)", reason)
        self.assertIn("due in 4 min", reason)

    def test_a_gap_longer_than_the_cadence_promotes_at_once(self):
        go, reason = self.decide([run(51, 11, status="completed", head_sha=HEAD)])
        self.assertTrue(go, reason)
        self.assertIn("nothing is building", reason)

    def test_no_start_at_all_promotes_at_once(self):
        self.assertTrue(self.decide([])[0])

    def test_nothing_waiting_still_reads_as_nothing_to_promote(self):
        go, reason = self.decide([run(52, 6, status="completed", head_sha=HEAD)], waiting=False)
        self.assertTrue(go, "with nothing waiting the promotion moves nothing, as before")

    def test_a_promotion_in_flight_counts_as_the_newest_start(self):
        promo = run(53, 4, status="in_progress", display_title="Promote nightly-next to tick:" + WAITING)
        go, reason = self.decide([run(54, 40, status="completed", head_sha=HEAD)], promotions=[promo])
        self.assertFalse(go, reason)

    def test_a_free_second_slot_waits_only_the_overlap_spacing(self):
        """With 2+ slots and a newer commit waiting the cadence shrinks to OVERLAP_SPACING_MINUTES."""
        go, reason = self.decide([run(55, 2.5, head_sha=HEAD)], jobs=ONE_BUILDING, slots=2)
        self.assertFalse(go, reason)
        self.assertIn("1 of 2 nightly-next slots building, and the newest build started 2 of 3", reason)
        self.assertTrue(self.decide([run(56, 8, head_sha=HEAD)], jobs=ONE_BUILDING, slots=2)[0])
        self.assertTrue(self.decide([run(56, 8, head_sha=HEAD)], jobs=ONE_BUILDING, slots=2, cadence=0)[0])

    def test_zero_is_the_rule_before_it(self):
        self.assertTrue(self.decide([run(57, 6, status="completed", head_sha=HEAD)], cadence=0)[0])

    def test_a_failed_read_inside_the_cadence_waits(self):
        api = api_for(compare("ahead", [(WAITING, 30)]), runs=[run(58, 7, status="completed", head_sha=HEAD)])
        api.routes["event=workflow_dispatch"] = OSError("502")
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api)
        self.assertFalse(go, reason)
        self.assertIn("started 7 of 10 min ago", reason)

    def test_main_reads_the_cadence_from_the_variable(self):
        with tempfile.TemporaryDirectory() as scratch:
            seen = {}
            real = rolling.evaluate
            rolling.evaluate = lambda *a, **k: (seen.update(k), (False, "x"))[1]
            try:
                env = {"NIGHTLY_NEXT_CADENCE_MINUTES": "25", "GITHUB_OUTPUT": str(Path(scratch) / "out")}
                old = {k: os.environ.get(k) for k in env}
                os.environ.update(env)
                try:
                    rolling.main(["--repo", "o/r", "--tip", TIP])
                finally:
                    for k, v in old.items():
                        if v is None:
                            os.environ.pop(k, None)
                        else:
                            os.environ[k] = v
            finally:
                rolling.evaluate = real
            self.assertEqual(seen["cadence_minutes"], 25.0)

    def test_replay_of_the_measured_starts_keeps_every_gap_at_least_the_cadence(self):
        """The nightly-next push starts of 2026-11-24 22:55Z to 2026-11-25 11:43Z, replayed one tick at each start
        and every 5 minutes (the cron): the rule starts a build only when the newest is a cadence old."""
        measured = ["22:55", "23:42", "23:58", "00:14", "01:03", "01:04", "01:59", "02:55", "04:03", "04:04", "04:42",
                    "05:11", "06:04", "06:42", "07:22", "07:59", "08:18", "09:01", "09:57", "10:20", "11:43"]
        base = dt.datetime(2026, 11, 24, tzinfo=dt.timezone.utc)

        def clock(hhmm, day):
            return base + dt.timedelta(days=day, hours=int(hhmm[:2]), minutes=int(hhmm[3:]))

        landings, day, last = [], 0, None
        for hhmm in measured:
            if last and hhmm < last:
                day = 1
            landings.append(clock(hhmm, day))
            last = hhmm
        started, now, i = [], landings[0], 0
        end = landings[-1] + dt.timedelta(minutes=30)
        while now <= end:
            waiting = [t for t in landings if t <= now and (not started or t > started[-1][1])]
            if waiting:
                starts = [{"id": n, "status": "completed", "head_sha": HEAD,
                           "created_at": t.strftime("%Y-%m-%dT%H:%M:%SZ")} for n, (t, _) in enumerate(started)]
                go, _ = rolling.decide(now, head=HEAD, head_runs=[], jobs_of=lambda r: [], promotions=[],
                                       oldest_waiting=(WAITING, waiting[0]), starts=starts)
                if go:
                    started.append((now, waiting[-1]))
            nxt = [t for t in landings if t > now]
            now = min([now + dt.timedelta(minutes=5)] + nxt[:1])
        gaps = [(b[0] - a[0]).total_seconds() / 60 for a, b in zip(started, started[1:])]
        self.assertGreaterEqual(min(gaps), rolling.CADENCE_MINUTES)
        self.assertEqual(started[-1][1], landings[-1], "the newest push wins")
        measured_gaps = [(b - a).total_seconds() / 60 for a, b in zip(landings, landings[1:])]
        self.assertEqual(sum(g < 10 for g in measured_gaps), 2, "measured: 01:03/01:04 and 04:03/04:04")
        self.assertEqual(sum(g < 10 for g in gaps), 0, "replayed: the second of each pair waits for its due start")


class Api:
    """Answers by path prefix, as `gh api` does; a value that is an exception is raised."""

    def __init__(self, routes: dict):
        self.routes, self.paths = routes, []

    def __call__(self, path: str):
        self.paths.append(path)
        for prefix, value in self.routes.items():
            if prefix in path:
                if isinstance(value, Exception):
                    raise value
                return value
        raise AssertionError(f"unexpected read {path}")


def compare(status: str, commits: list[tuple[str, float]], ahead_by: int | None = None) -> dict:
    """The compare API's shape: commits oldest first, each with commit.committer.date."""
    return {"status": status, "ahead_by": len(commits) if ahead_by is None else ahead_by, "behind_by": 0,
            "commits": [{"sha": sha, "commit": {"committer": {"date": at(minutes)}}} for sha, minutes in commits]}


def api_for(compare_answer, ref=None, runs=None, jobs=None) -> Api:
    return Api({
        "/git/ref/heads/nightly-next": ref if ref is not None else {"ref": "refs/heads/nightly-next", "object": {"sha": HEAD, "type": "commit"}},
        f"/compare/{HEAD}...{TIP}?per_page=1&page=1": compare_answer,
        "branch=nightly-next": {"total_count": 1, "workflow_runs": runs if runs is not None else [run(20, 12, head_sha=HEAD)]},
        "event=workflow_dispatch": {"total_count": 0, "workflow_runs": []},
        "/jobs?": {"total_count": 2, "jobs": jobs if jobs is not None else BUILDING},
    })


class ApiReadTests(unittest.TestCase):
    """nightly-next's head comes from git ls-remote of the public repository (no token, no API
    budget), the refs API as its fallback; every other read is an API read with the job's token
    and no shallow history (it fetches 150 commits)."""

    def test_the_head_comes_from_the_refs_api_and_the_gap_from_compare(self):
        api = api_for(compare("ahead", [(WAITING, 4), ("d" * 40, 2)]))
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api)
        self.assertFalse(go, reason)
        self.assertIn("repos/o/r/git/ref/heads/nightly-next", api.paths)
        self.assertIn(f"repos/o/r/compare/{HEAD}...{TIP}?per_page=1&page=1", api.paths)

    def test_the_head_comes_from_ls_remote_first_and_spends_no_api_read(self):
        """2026-11-04: an exhausted installation budget failed the refs API read, and ticks
        41791114042 and 41791169626 promoted nothing. git ls-remote costs no API budget."""
        api = api_for(compare("ahead", [(WAITING, 4), ("d" * 40, 2)]))
        asked = []
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api,
                                      ls_remote=lambda repo, branch: asked.append((repo, branch)) or HEAD)
        self.assertFalse(go, reason)
        self.assertEqual(asked, [("o/r", "nightly-next")])
        self.assertNotIn("repos/o/r/git/ref/heads/nightly-next", api.paths)
        self.assertIn(f"repos/o/r/compare/{HEAD}...{TIP}?per_page=1&page=1", api.paths)

    def test_a_rate_limited_refs_api_still_decides_when_ls_remote_answers(self):
        api = api_for(compare("ahead", [(WAITING, 30)]), ref=OSError("HTTP 403: API rate limit exceeded for installation"),
                      runs=IDLE)
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api, ls_remote=lambda repo, branch: HEAD)
        self.assertNotIn("could not read nightly-next", reason)
        self.assertTrue(go, reason)

    def test_a_failed_ls_remote_falls_back_to_the_refs_api(self):
        def broken(repo, branch):
            raise OSError("git: not found")
        api = api_for(compare("ahead", [(WAITING, 4), ("d" * 40, 2)]))
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api, ls_remote=broken)
        self.assertFalse(go, reason)
        self.assertIn("repos/o/r/git/ref/heads/nightly-next", api.paths)

    def test_main_reads_the_head_with_ls_remote(self):
        self.assertIn("ls_remote=watch.ls_remote_sha", SCRIPT.read_text(encoding="utf-8"))

    def test_the_oldest_waiting_commit_is_page_one_of_a_one_per_page_compare(self):
        """Page 1 at per_page=1 is the oldest commit after nightly-next (the API's documented order)."""
        api = api_for(compare("ahead", [(WAITING, 11)], ahead_by=2), runs=[run(20, 12, head_sha=HEAD)])
        self.assertEqual(rolling.oldest_after(api, "o/r", HEAD, TIP)[0], WAITING)
        self.assertIn(f"repos/o/r/compare/{HEAD}...{TIP}?per_page=1&page=1", api.paths)

    def test_a_gap_past_250_commits_still_finds_its_oldest_landing(self):
        """An unpaginated compare stops at 250 commits ending at the newest; page 1 of one per page
        is the oldest whatever the gap, and no shallow checkout is involved."""
        api = api_for(compare("ahead", [(WAITING, 300)], ahead_by=400), runs=IDLE)
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api)
        self.assertTrue(go, reason)
        sha, landed = rolling.oldest_after(api, "o/r", HEAD, TIP)
        self.assertEqual((sha, round((NOW - landed).total_seconds() / 60)), (WAITING, 300))
        self.assertTrue(all("/compare/" not in p or p.endswith("?per_page=1&page=1") for p in api.paths), api.paths)

    def test_a_tip_at_or_behind_nightly_next_waits_for_nothing(self):
        for status in ("identical", "behind"):
            with self.subTest(status=status):
                go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api_for(compare(status, [])))
                self.assertFalse(go, reason)

    def test_an_unknown_gap_promotes(self):
        """A failed compare, a diverged nightly-next (a train commit) or an empty list: unknown, which
        promotes when nothing builds (and waits, like any gap, while a push run builds)."""
        for answer in (OSError("502"), compare("diverged", [(WAITING, 1)]), compare("ahead", [], ahead_by=3)):
            with self.subTest(answer=repr(answer)[:40]):
                self.assertEqual(rolling.oldest_after(api_for(answer), "o/r", HEAD, TIP), rolling.UNKNOWN)
                go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api_for(answer, runs=IDLE))
                self.assertTrue(go, reason)

    def test_an_unreadable_nightly_next_waits_for_the_backstop_and_says_so(self):
        """Never a silent go: the feed watch's dispatch for one commit skips this rule."""
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api_for(compare("ahead", []), ref=OSError("401")))
        self.assertFalse(go)
        self.assertIn("could not read nightly-next", reason)

    def test_an_unreadable_run_listing_waits_and_says_so(self):
        """A run waiting at the push slot can't be ruled out: a promotion would get its pending job cancelled."""
        api = api_for(compare("ahead", [(WAITING, 4)]), jobs=None)
        api.routes["branch=nightly-next"] = OSError("rate limited")
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api)
        self.assertFalse(go)
        self.assertIn("could not read the running builds", reason)

    def test_main_writes_its_answer_without_any_git_remote(self):
        with tempfile.TemporaryDirectory() as scratch:
            out = Path(scratch) / "out"
            result = subprocess.run(
                [sys.executable, str(SCRIPT), "--repo", "o/r", "--tip", TIP],
                capture_output=True, text=True, cwd=scratch,
                env={"GITHUB_OUTPUT": str(out), "PATH": "/nonexistent"})
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("go=false", out.read_text())
            self.assertIn("::warning title=nightly-next rolling rule::", result.stdout)



def one_job(status: str, steps: tuple[tuple[str, str, str | None], ...] = (), minutes_ago: float = 1.0) -> list[dict]:
    """A one-job loop run's jobs: decide done, nightly-next-one in `status` (a runner once it started)."""
    one = job("nightly-next-one", status, minutes_ago, "mac" if status in ("in_progress", "completed") else "")
    one["steps"] = [{"name": n, "status": st, "conclusion": c} for n, st, c in steps]
    return [job("decide", "completed", 20, "r"), one]


ONE_BUILDING = one_job("in_progress", (("Build the app", "in_progress", None),))
ONE_PENDING = one_job("pending", minutes_ago=0.5)
ONE_FINISHING = one_job("in_progress", (("Ask main's nightly-next tick at notarization", "completed", "success"),
                                         ("Notarize app ticket through final DMG", "in_progress", None)))
SET_UP = [job("decide", "completed", 3, "r"), job("resolve-nightly-cmux-tui-client", "in_progress", 2, "r")]


class OverlapRuleTests(unittest.TestCase):
    """Leo, 2026-12-08 23:10Z: "OVERLAP NOW". With 2+ slots a landing starts its run while earlier runs still build:
    only started builds count against the slots, repeats of a head already building or published yield, and starts
    are OVERLAP_SPACING_MINUTES apart at most. A started build is never cancelled: decide only says go or wait."""

    def decide(self, runs_and_jobs, slots=3, published=frozenset(), cadence=rolling.CADENCE_MINUTES):
        runs = [run_ for run_, _ in runs_and_jobs]
        jobs = {run_["id"]: jobs_ for run_, jobs_ in runs_and_jobs}
        return rolling.decide(NOW, head=HEAD, head_runs=[r for r in runs if r.get("head_sha") == HEAD],
                              jobs_of=lambda r: jobs[r["id"]], promotions=[],
                              oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=5)), starts=runs, slots=slots,
                              published=set(published), cadence_minutes=cadence)

    def test_a_landing_starts_while_an_earlier_run_is_still_building(self):
        go, reason = self.decide([(run(1, 20, head_sha=HEAD), ONE_BUILDING)])
        self.assertTrue(go, reason)
        self.assertIn("(overlap)", reason)

    def test_two_in_flight_and_a_third_starts(self):
        go, reason = self.decide([(run(1, 30, head_sha="c" * 40), ONE_BUILDING), (run(2, 15, head_sha=HEAD), ONE_BUILDING)])
        self.assertTrue(go, reason)
        self.assertIn("2 of 3 nightly-next slots building", reason)

    def test_every_slot_building_waits(self):
        go, reason = self.decide([(run(1, 30, head_sha="c" * 40), ONE_BUILDING),
                                  (run(2, 20, head_sha="d" * 40), ONE_BUILDING), (run(3, 10, head_sha=HEAD), ONE_BUILDING)])
        self.assertFalse(go, reason)
        self.assertIn("every one of 3 slots is building", reason)

    def test_the_spacing_is_short_not_the_ten_minute_cadence(self):
        self.assertLess(rolling.OVERLAP_SPACING_MINUTES, rolling.CADENCE_MINUTES)
        self.assertGreater(rolling.OVERLAP_SPACING_MINUTES, rolling.PROMOTION_RACE_MINUTES)
        self.assertFalse(self.decide([(run(1, 2.5, head_sha=HEAD), ONE_BUILDING)])[0])
        self.assertTrue(self.decide([(run(1, 3.5, head_sha=HEAD), ONE_BUILDING)])[0])

    def test_repeats_of_a_head_hold_no_slot(self):
        """29ebc387 (2026-12-08 09:41-10:56Z): a push run and two retries held all three slots."""
        retry = dict(event="workflow_dispatch", display_title="Retry nightly-next (2 of 2)")
        go, reason = self.decide([(run(1, 30, head_sha=HEAD), ONE_BUILDING),
                                  (run(2, 20, head_sha=HEAD, **retry), ONE_BUILDING),
                                  (run(3, 12, head_sha=HEAD, **retry), ONE_BUILDING)])
        self.assertTrue(go, reason)
        self.assertIn("1 of 3 nightly-next slots building, 2 repeat build(s) yield", reason)

    def test_a_build_of_a_published_head_holds_no_slot(self):
        go, reason = self.decide([(run(1, 30, head_sha="c" * 40), ONE_BUILDING),
                                  (run(2, 20, head_sha="d" * 40), ONE_BUILDING), (run(3, 10, head_sha=HEAD), ONE_BUILDING)],
                                 published={HEAD})
        self.assertTrue(go, reason)

    def test_a_retry_after_a_failure_is_no_repeat(self):
        """The first run of the head ended: a retry is the only build of it and counts like any build."""
        retry = dict(event="workflow_dispatch", display_title="Retry nightly-next (1 of 2)")
        runs = [(run(1, 30, head_sha="c" * 40), ONE_BUILDING), (run(2, 20, head_sha="d" * 40), ONE_BUILDING),
                (run(3, 10, head_sha=HEAD, **retry), ONE_BUILDING)]
        self.assertEqual(rolling.repeat_builds([r for r, _ in runs], set()), set())

    def test_a_split_jobs_run_still_holds(self):
        jobs = [*BUILDING, {**job("nightly-next-one", "completed"), "conclusion": "skipped"}]
        go, reason = self.decide([(run(1, 20, head_sha=HEAD), jobs)])
        self.assertFalse(go, reason)
        self.assertIn("split jobs", reason)

    def test_the_signer_visit_holds_the_slot_and_frees_it_when_signing_ends(self):
        """Leo, 2026-12-08: signer Macs do nothing but sign. With the split, nightly-next-sign-app holds the signer;
        nightly-next-one (notarize, DMG, publish off the signer) holds none."""
        def split(sign_status, one_status):
            sign = job(rolling.SIGN_JOB, sign_status, 5, "mac" if sign_status != "pending" else "")
            if sign_status == "completed":
                sign["conclusion"] = "success"
            one = job("nightly-next-one", one_status, 1, "pool" if one_status == "in_progress" else "")
            one["steps"] = [{"name": "Notarize the signed DMG and finish it", "status": "in_progress", "conclusion": None}]
            return [job("decide", "completed", 20, "r"), sign, one]

        signing = [(run(i, 30 - 5 * i, head_sha=sha * 40), split("in_progress", "pending"))
                   for i, sha in ((1, "c"), (2, "d"), (3, "e"))]
        go, reason = self.decide([*signing, (run(4, 5, head_sha=HEAD), [])])
        self.assertFalse(go, reason)
        self.assertIn("every one of 3 slots is building", reason)
        signed = [(run(i, 30 - 5 * i, head_sha=sha * 40), split("completed", "in_progress"))
                  for i, sha in ((1, "c"), (2, "d"), (3, "e"))]
        go, reason = self.decide([*signed, (run(4, 5, head_sha=HEAD), [])])
        self.assertTrue(go, reason)
        self.assertIn("0 of 3 nightly-next slots building", reason)

    def test_the_off_signer_compile_holds_a_slot_and_prevents_self_starvation(self):
        """2026-12-11: with nightly-next-build compiling off-signer (~19 min) before nightly-next-one exists,
        _decide_overlap() saw slot_job()==None and reported 0 of 3 slots building, promoting every ~5-6 min
        and piling 5+ concurrent builds onto the builder pool while every run yielded at nightly-next-one."""
        prebuild_running = [job("decide", "completed", 20, "r"),
                            job(rolling.BUILD_JOB, "in_progress", 12, "builder-mac")]
        prebuild_handoff = [job("decide", "completed", 25, "r"),
                            {**job(rolling.BUILD_JOB, "completed", 1, "builder-mac"), "conclusion": "success"},
                            job("nightly-next-one", "queued", 0.5)]
        prebuild_failed = [job("decide", "completed", 25, "r"),
                           {**job(rolling.BUILD_JOB, "completed", 1, "builder-mac"), "conclusion": "failure"},
                           job("nightly-next-one", "queued", 0.5)]
        # Three runs compiling in nightly-next-build fill 3 slots and block further promotions.
        go, reason = self.decide([(run(1, 25, head_sha="c" * 40), prebuild_running),
                                  (run(2, 18, head_sha="d" * 40), prebuild_running),
                                  (run(3, 10, head_sha=HEAD), prebuild_running)], slots=3)
        self.assertFalse(go, reason)
        self.assertIn("every one of 3 slots is building", reason)
        # A completed nightly-next-build handing off to a queued nightly-next-one still holds its slot.
        go, reason = self.decide([(run(1, 25, head_sha="c" * 40), prebuild_handoff),
                                  (run(2, 18, head_sha="d" * 40), prebuild_running),
                                  (run(3, 10, head_sha=HEAD), ONE_BUILDING)], slots=3)
        self.assertFalse(go, reason)
        self.assertIn("every one of 3 slots is building", reason)
        # Two compiling with 3 slots still allows one more overlapping build.
        go, reason = self.decide([(run(1, 25, head_sha="c" * 40), prebuild_running),
                                  (run(2, 10, head_sha=HEAD), prebuild_running)], slots=3)
        self.assertTrue(go, reason)
        self.assertIn("2 of 3 nightly-next slots building", reason)
        # A failed nightly-next-build whose fallback nightly-next-one has not started does not hold a slot.
        go, reason = self.decide([(run(1, 25, head_sha="c" * 40), prebuild_failed),
                                  (run(2, 18, head_sha="d" * 40), prebuild_running),
                                  (run(3, 10, head_sha=HEAD), prebuild_running)], slots=3)
        self.assertTrue(go, reason)
        self.assertIn("2 of 3 nightly-next slots building, 1 not started", reason)

    def test_nothing_waiting_never_promotes(self):
        runs = [run(1, 20, head_sha=HEAD)]
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=runs, jobs_of=lambda r: ONE_BUILDING, promotions=[],
                                    oldest_waiting=None, starts=runs, slots=3)
        self.assertFalse(go, reason)

    def test_a_promotion_in_flight_still_holds(self):
        promo = run(9, 1, status="in_progress", display_title="Promote nightly-next to tick:" + WAITING)
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[], jobs_of=lambda r: [], promotions=[promo],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=5)), starts=[], slots=3)
        self.assertFalse(go, reason)


class SlotCapTests(unittest.TestCase):
    """NIGHTLY_NEXT_SLOTS (2026-11-21, design manaflow-ai/cmuxterm-hq#17011): one build per signer Mac. Cap 1 is the
    one-slot rule: a run that waits for the slot holds it. With 2+ slots the overlap rule (Leo, 2026-12-08: "OVERLAP
    NOW") counts only started builds: a run still in set-up or pending at its signer holds no slot, and a newer run
    may supersede that queued job (never a started one)."""

    def decide(self, runs_and_jobs, slots, waited_minutes=30.0):
        runs = [run_ for run_, _ in runs_and_jobs]
        jobs = {run_["id"]: jobs_ for run_, jobs_ in runs_and_jobs}
        return rolling.decide(NOW, head=HEAD, head_runs=runs, jobs_of=lambda r: jobs[r["id"]], promotions=[],
                              oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=waited_minutes)), starts=runs,
                              slots=slots)

    def test_cap_1_one_busy_waits_as_before(self):
        busy = (run(1, 20, head_sha=HEAD), ONE_BUILDING)
        self.assertEqual(self.decide([busy], 1), rolling.decide(
            NOW, head=HEAD, head_runs=[busy[0]], jobs_of=lambda r: busy[1], promotions=[],
            oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=30)), starts=[busy[0]]))
        self.assertFalse(self.decide([busy], 1)[0])

    def test_cap_2_one_busy_promotes(self):
        go, reason = self.decide([(run(1, 20, head_sha=HEAD), ONE_BUILDING)], 2)
        self.assertTrue(go, reason)

    def test_nothing_waiting_never_promotes_at_either_slot_count(self):
        busy = (run(1, 20, head_sha=HEAD), ONE_BUILDING)
        for slots in (1, 2):
            with self.subTest(slots=slots):
                go, reason = rolling.decide(
                    NOW, head=HEAD, head_runs=[busy[0]], jobs_of=lambda r: busy[1], promotions=[],
                    oldest_waiting=None, starts=[busy[0]], slots=slots)
                self.assertFalse(go, reason)
                self.assertIn("no feat-cmux-next commit waits after it", reason)

    def test_cap_2_two_busy_wait(self):
        go, reason = self.decide([(run(1, 25, head_sha="c" * 40), ONE_BUILDING),
                                  (run(2, 15, head_sha=HEAD), ONE_BUILDING)], 2)
        self.assertFalse(go, reason)
        self.assertIn("is building", reason)

    def test_cap_2_one_busy_and_one_pending_promote(self):
        """The pending run has started nothing: it holds no slot, and a newer run may supersede it."""
        go, reason = self.decide([(run(1, 25, head_sha="c" * 40), ONE_BUILDING),
                                  (run(2, 15, head_sha=HEAD), ONE_PENDING)], 2)
        self.assertTrue(go, reason)
        self.assertIn("1 of 2 nightly-next slots building, 1 not started", reason)
        with self.subTest("cap 1: the pending run holds the one slot"):
            go, reason = self.decide([(run(2, 15, head_sha=HEAD), ONE_PENDING)], 1)
            self.assertFalse(go, reason)

    def test_superseded_pending_push_run_holds_nothing(self):
        """2026-11-30 (tick 46523052191): push run 46511828638 of 0df778f waited at nightly-next-one with no
        runner for an hour after dispatch run 46513535192 published 0df778f, and the rule waited on it: nightly-next
        stood still. A pending run whose head is already in the feed holds nothing; one whose head is not still does."""
        pending = (run(2, 70, head_sha=HEAD), ONE_PENDING)
        runs, jobs = [pending[0]], {2: pending[1]}
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=runs, jobs_of=lambda r: jobs[r["id"]], promotions=[],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=60)), starts=runs, slots=2,
                                    published={HEAD.lower()})
        self.assertTrue(go, reason)
        with self.subTest("unpublished head: still holds at cap 1"):
            self.assertFalse(self.decide([pending], 1)[0])
        with self.subTest("nothing waits: no promotion"):
            go, reason = rolling.decide(NOW, head=HEAD, head_runs=runs, jobs_of=lambda r: jobs[r["id"]], promotions=[],
                                        oldest_waiting=None, starts=runs, slots=2, published={HEAD.lower()})
            self.assertFalse(go, reason)
        with self.subTest("a started nightly-next-one of a published head still holds"):
            busy = {2: ONE_BUILDING}
            go, reason = rolling.decide(NOW, head=HEAD, head_runs=runs, jobs_of=lambda r: busy[r["id"]], promotions=[],
                                        oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=60)), starts=runs, slots=1,
                                        published={HEAD.lower()})
            self.assertFalse(go, reason)

    def test_a_run_that_has_not_started_its_build_holds_only_at_cap_1(self):
        """Cap 1: a run whose nightly-next-one waits (on a group or a runner) is the one pending run, never a second.
        Cap 2+: it has started nothing, so a newer commit starts beside it (overlap)."""
        for name, jobs in (("job pending", ONE_PENDING), ("set-up still running", SET_UP),
                           ("job queued", one_job("queued", minutes_ago=0.5))):
            for slots, want in ((1, False), (2, True), (3, True)):
                with self.subTest(name, slots=slots):
                    go, reason = self.decide([(run(2, 15, head_sha=HEAD), jobs)], slots)
                    self.assertEqual(go, want, reason)

    def test_a_repeat_of_a_building_head_yields_to_a_newer_commit(self):
        """Coordinator, 2026-12-08: a newer passing commit takes a slot ahead of a repeat build. Runs 48032017301,
        48034159975 and 48035533373 all built 29ebc387 while 3fc62c3a, golden at 10:03Z, started at 10:40Z."""
        retry = run(2, 6, head_sha=HEAD, event="workflow_dispatch", display_title="Retry nightly-next (1 of 2)")
        fill = run(3, 5, head_sha=HEAD, event="workflow_dispatch", display_title="Retry nightly-next (2 of 2)")
        for phase, jobs in (("building", ONE_BUILDING), ("notarizing", ONE_FINISHING)):
            for other in (ONE_PENDING, ONE_BUILDING):
                with self.subTest(phase=phase, repeat=other[-1]["status"]):
                    go, reason = self.decide([(run(1, 20, head_sha=HEAD), jobs), (retry, other), (fill, other)], 2)
                    self.assertTrue(go, reason)
                    self.assertIn("repeat build(s) yield", reason)
        with self.subTest("cap 1 keeps the old rule"):
            self.assertFalse(self.decide([(run(1, 20, head_sha=HEAD), ONE_BUILDING), (retry, ONE_PENDING)], 1)[0])

    def test_a_lone_head_retry_yields_unless_it_waits_at_the_slot(self):
        """As on main, a lone retry of the head is ignored while a newer commit waits, in decide/resolve too: its
        group is run-<id> until nightly-next-one exists, and resolve's "Leave the build slot" only polls the ref
        for 6 min, so waiting on it rebuilt the failed commit. It holds only while a promotion would get it
        replaced: nightly-next-one queued, pending or waiting, or no job listed yet."""
        retry = run(2, 1, head_sha=HEAD, event="workflow_dispatch", display_title="Retry nightly-next (1 of 2)")
        for stage, jobs in (("no jobs", []), ("setup", SET_UP), ("queued", one_job("queued")),
                            ("pending", ONE_PENDING), ("running", ONE_BUILDING)):
            with self.subTest(slots=2, stage=stage, rule="overlap: one retry never fills two slots"):
                go, reason = self.decide([(retry, jobs)], 2)
                self.assertTrue(go, reason)
        for slots in (1,):
            for stage, jobs, want in (("no jobs", [], False), ("setup", SET_UP, True),
                                      ("queued", one_job("queued"), False), ("pending", ONE_PENDING, False),
                                      ("waiting", one_job("waiting"), False), ("running", ONE_BUILDING, True)):
                with self.subTest(slots=slots, stage=stage):
                    go, reason = self.decide([(retry, jobs)], slots)
                    self.assertEqual(go, want, reason)
                    if want:
                        self.assertIn("ignoring the retry", reason)
            with self.subTest(slots=slots, stage="pending run, no jobs"):
                go, reason = self.decide([({**retry, "status": "pending"}, [])], slots)
                self.assertFalse(go, reason)

    def test_a_head_retry_beside_a_run_past_its_slot_yields(self):
        """2026-11-29: push run 46214298365 of b9665b95 left nightly-next-one's slot at 02:25 and ran its tail to
        02:33. Tick 46215681987 at 02:27 saw it beside the head's retry 46215755555 (in resolve), so the retry was
        not the lone open run: it read the retry as building and promoted nothing; no nightly built 02:25-02:55.
        A run whose nightly-next-one finished holds nothing, so the retry is skipped as if it were alone."""
        retry = run(2, 1, head_sha=HEAD, event="workflow_dispatch", display_title="Retry nightly-next (1 of 2)")
        done = (run(1, 30, head_sha="c" * 40), [*one_job("completed", minutes_ago=2),
                                                job("generate-nightly-deltas (arm64)", "in_progress", 2, "mac")])
        with self.subTest(slots=2, rule="overlap"):
            self.assertTrue(self.decide([done, (retry, SET_UP)], 2)[0])
            self.assertTrue(self.decide([(run(1, 30, head_sha="c" * 40), ONE_BUILDING), (retry, SET_UP)], 2)[0])
        for slots in (1,):
            with self.subTest(slots=slots):
                go, reason = self.decide([done, (retry, SET_UP)], slots)
                self.assertTrue(go, reason)
                self.assertIn("ignoring the retry", reason)
            with self.subTest(slots=slots, beside="a run still building holds as before"):
                go, reason = self.decide([(run(1, 30, head_sha="c" * 40), ONE_BUILDING), (retry, SET_UP)], slots)
                self.assertFalse(go, reason)

    def test_a_run_that_built_nothing_is_no_split_jobs_run(self):
        """Run 48981037488 (2026-12-12): nightly-next-build, nightly-next-one and build-nightly-app all skipped, its
        App Store shelf still running. It builds nothing, so it must not hold the promotion as a split-jobs run."""
        def skipped(name):
            return {**job(name, "completed"), "conclusion": "skipped"}
        jobs = [job("decide", "completed", 12, "r"), skipped("build-nightly-app"), skipped("nightly-next-build"),
                skipped("nightly-next-one"), job("nightly App Store shelf", "in_progress", 10, "x")]
        self.assertFalse(rolling.split_jobs(jobs))
        self.assertTrue(rolling.split_jobs([*BUILDING, skipped("nightly-next-one")]))
        go, reason = self.decide([(run(1, 20, head_sha="c" * 40), jobs)], 3)
        self.assertNotIn("split jobs", reason)
        self.assertTrue(go, reason)

    def test_split_job_group_does_not_gain_a_second_signer_slot(self):
        jobs = [*BUILDING, {**job("nightly-next-one", "completed"), "conclusion": "skipped"}]
        go, reason = self.decide([(run(1, 20, head_sha=HEAD), jobs)], 2)
        self.assertFalse(go, reason)

    def test_watch_and_tick_recognize_both_generations_of_loop_jobs(self):
        loop = run(1, 20, head_sha=HEAD)
        for host in (None, "cmux15", "ultra1"):
            setup = [] if host is None else [job("pick-nightly-next-signer", "completed", 10, "linux")]
            for status in ("pending", "in_progress", "completed"):
                with self.subTest(host=host, status=status):
                    jobs = setup + one_job(status)
                    if host and status != "pending":
                        jobs[-1]["runner_name"] = f"{host}-glaeda"
                    self.assertEqual(rolling.watch.run_holds_group(loop, jobs, NOW), status != "completed")
                    for slots in (1, 2):
                        go, reason = self.decide([(loop, jobs)], slots)
                        self.assertEqual(go, status == "completed" or slots == 2, reason)

    def test_cap_2_a_run_pending_with_no_job_yet_holds_no_slot(self):
        go, reason = self.decide([(run(1, 25, head_sha="c" * 40), ONE_BUILDING),
                                  (run(2, 15, status="pending", head_sha=HEAD), [])], 2)
        self.assertTrue(go, reason)
        go, reason = self.decide([(run(1, 25, head_sha="c" * 40), ONE_BUILDING),
                                  (run(2, 15, status="pending", head_sha=HEAD), [])], 1)
        self.assertFalse(go, reason)

    def test_cap_2_a_finishing_head_beside_one_busy_promotes_one(self):
        """The finishing holder of the head holds nothing while no more loop runs are open than slots: the promoted
        run's nightly-next-one then pends behind it (the pick's furthest-along host), the one pending run."""
        older = (run(1, 25, head_sha="c" * 40), ONE_BUILDING)
        head = (run(2, 30, head_sha=HEAD), ONE_FINISHING)
        go, reason = self.decide([older, head], 2)
        self.assertTrue(go, reason)
        with self.subTest("a third open run, pending: it holds no slot, the finishing holder none either"):
            go, reason = self.decide([older, head, (run(3, 5, head_sha="d" * 40), ONE_PENDING)], 2)
            self.assertTrue(go, reason)
        with self.subTest("two builds running fill two slots"):
            go, reason = self.decide([older, head, (run(3, 5, head_sha="d" * 40), ONE_BUILDING)], 2)
            self.assertFalse(go, reason)
            self.assertIn("every one of 2 slots is building", reason)
        with self.subTest("cap 1: not alone, so it holds"):
            go, reason = self.decide([older, head], 1)
            self.assertFalse(go, reason)

    def test_cap_2_a_start_inside_the_race_window_waits(self):
        go, reason = self.decide([(run(1, 1, head_sha=HEAD), ONE_BUILDING)], 2)
        self.assertFalse(go, reason)

    def test_slots_from_the_variable(self):
        for value, want in (("", 1), (None, 1), ("1", 1), ("2", 2), (" 2 ", 2), ("0", 1), ("-3", 1), ("two", 1),
                            ("3", 3), ("4", 4), ("20", 4)):
            with self.subTest(value=value):
                self.assertEqual(rolling.slots_from(value), want)

    def test_evaluate_passes_the_cap(self):
        busy = run(1, 20, head_sha=HEAD)
        for slots, want in ((1, False), (2, True)):
            with self.subTest(slots=slots):
                api = api_for(compare("ahead", [(WAITING, 30)]), runs=[busy], jobs=ONE_BUILDING)
                go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api, window_minutes=5, slots=slots)
                self.assertEqual(go, want, reason)


def git_repo(scratch: str):
    """A linear history of four commits a minute apart (committer dates set), and a side commit off
    the second: git(*args) runs in it."""
    env = {"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t", "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"}

    def git(*args: str, when: str | None = None) -> str:
        extra = {"GIT_COMMITTER_DATE": when, "GIT_AUTHOR_DATE": when} if when else {}
        return subprocess.run(["git", "-C", scratch, *args], check=True, capture_output=True, text=True,
                              env={**env, **extra}).stdout

    git("init", "-q", "-b", "main")
    shas = []
    for minutes in (40, 30, 20, 10):
        git("commit", "-q", "--allow-empty", "-m", f"c{minutes}", when=at(minutes))
        shas.append(git("rev-parse", "HEAD").strip())
    git("checkout", "-q", "-b", "side", shas[1])
    git("commit", "-q", "--allow-empty", "-m", "side", when=at(5))
    shas.append(git("rev-parse", "HEAD").strip())
    return git, shas


class LocalGapTests(unittest.TestCase):
    """The gap from nightly-next's head to the tip comes from the tick's checkout of feat-cmux-next
    (150 commits deep), not the compare API: one REST read less per request job, on a budget that
    ran dry every hour on 2026-11-04. The compare API stays the fallback when the head is not in
    the checkout."""

    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.git, self.shas = git_repo(self.scratch.name)

    def gap(self, head: str, tip: str):
        return rolling.git_oldest_after(head, tip, git=lambda *args: self.git(*args))

    def test_the_oldest_commit_after_head_and_when_it_landed(self):
        sha, landed = self.gap(self.shas[0], self.shas[3])
        self.assertEqual(sha, self.shas[1])
        self.assertEqual(landed, NOW - dt.timedelta(minutes=30))

    def test_the_oldest_landing_is_by_date_not_topological_order(self):
        """A merge of an older side commit: the side commit landed first, whatever rev-list's order."""
        self.git("checkout", "-q", "-b", "merged", self.shas[3])
        self.git("merge", "-q", "--no-ff", "-m", "merge side", self.shas[4], when=at(1))
        # A side commit older than every mainline commit after shas[2].
        self.git("checkout", "-q", "-b", "older", self.shas[2])
        self.git("commit", "-q", "--allow-empty", "-m", "older side", when=at(15))
        self.git("checkout", "-q", "merged")
        self.git("merge", "-q", "--no-ff", "-m", "merge older", "older", when=at(0.5))
        sha, landed = self.gap(self.shas[2], self.git("rev-parse", "HEAD").strip())
        self.assertEqual(sha, self.git("rev-parse", "older").strip())
        self.assertEqual(landed, NOW - dt.timedelta(minutes=15))

    def test_a_shallow_cut_inside_the_gap_falls_back(self):
        """A merged side history cut by the 150-commit fetch: the range may miss older commits, so the
        compare API answers instead."""
        clone = Path(self.scratch.name) / "shallow"
        self.git("checkout", "-q", "-b", "merged", self.shas[3])
        self.git("merge", "-q", "--no-ff", "-m", "merge side", self.shas[4], when=at(1))
        tip = self.git("rev-parse", "HEAD").strip()
        subprocess.run(["git", "clone", "-q", "--depth", "2", "--no-local", "-b", "merged",
                        f"file://{self.scratch.name}", str(clone)], check=True, capture_output=True)
        run = lambda *args: subprocess.run(["git", "-C", str(clone), *args], check=True, capture_output=True,
                                           text=True).stdout
        self.assertEqual(run("rev-parse", "--is-shallow-repository").strip(), "true")
        with self.assertRaises(LookupError):
            rolling.git_oldest_after(self.shas[3], tip, git=run)
        # Deep enough, the same shallow kind of checkout answers on its own.
        deep = Path(self.scratch.name) / "deep"
        subprocess.run(["git", "clone", "-q", "--depth", "10", "--no-local", "-b", "merged",
                        f"file://{self.scratch.name}", str(deep)], check=True, capture_output=True)
        run = lambda *args: subprocess.run(["git", "-C", str(deep), *args], check=True, capture_output=True,
                                           text=True).stdout
        self.assertEqual(rolling.git_oldest_after(self.shas[3], tip, git=run)[0], self.shas[4])

    def test_nothing_waits_at_or_behind_head(self):
        self.assertIsNone(self.gap(self.shas[3], self.shas[3]))
        self.assertIsNone(self.gap(self.shas[3], self.shas[1]))

    def test_a_diverged_head_is_unknown(self):
        self.assertEqual(self.gap(self.shas[4], self.shas[3]), rolling.UNKNOWN)

    def test_a_head_outside_the_checkout_falls_back(self):
        with self.assertRaises(LookupError):
            self.gap("e" * 40, self.shas[3])

    def test_evaluate_reads_no_compare_when_the_checkout_answers(self):
        api = api_for(compare("ahead", [(WAITING, 30)]))
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api, ls_remote=lambda repo, branch: HEAD,
                                      local_gap=lambda head, tip: (WAITING, NOW - dt.timedelta(minutes=4)))
        self.assertFalse(go, reason)
        self.assertFalse([p for p in api.paths if "/compare/" in p], api.paths)
        self.assertFalse([p for p in api.paths if "/git/ref/" in p], api.paths)

    def test_evaluate_reads_compare_when_the_head_is_not_in_the_checkout(self):
        def missing(head, tip):
            raise LookupError("not here")
        api = api_for(compare("ahead", [(WAITING, 30)]), runs=IDLE)
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api, ls_remote=lambda repo, branch: HEAD, local_gap=missing)
        self.assertTrue(go, reason)
        self.assertIn(f"repos/o/r/compare/{HEAD}...{TIP}?per_page=1&page=1", api.paths)

    def test_a_tip_already_on_nightly_next_reads_nothing_and_waits(self):
        """A finished build or the cron backstop often finds the tip promoted: no listing, no jobs
        read, no request (it would stop at the tip with "already on nightly-next")."""
        api = api_for(compare("ahead", [(WAITING, 30)]))
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api, ls_remote=lambda repo, branch: HEAD,
                                      local_gap=lambda head, tip: None)
        self.assertFalse(go, reason)
        self.assertIn("nothing waits", reason)
        self.assertEqual(api.paths, [])

    def test_a_real_checkout_at_the_head_reads_nothing(self):
        api = api_for(compare("ahead", [(WAITING, 30)]))
        go, reason = rolling.evaluate(NOW, "o/r", self.shas[3], api=api, ls_remote=lambda repo, branch: self.shas[3],
                                      local_gap=lambda head, tip: self.gap(head, tip))
        self.assertFalse(go, reason)
        self.assertEqual(api.paths, [])

    def test_main_reads_the_gap_from_the_checkout(self):
        self.assertIn("local_gap=git_oldest_after", SCRIPT.read_text(encoding="utf-8"))


class GhApiSpareTokenTests(unittest.TestCase):
    """gh_api: a refused read goes out once more on SPARE_READ_TOKEN, and a refusal names gh's words."""

    def runner(self, answers):
        calls = []

        def run(argv, capture_output, text, env, timeout=None):
            calls.append((env or {}).get("GH_TOKEN", "job"))
            code, out, err = answers.pop(0)
            return subprocess.CompletedProcess(argv, code, out, err)
        return run, calls

    def test_a_refused_read_is_read_on_the_spare_token(self):
        run, calls = self.runner([(1, "", "HTTP 403: API rate limit exceeded"), (0, '{"ok": 1}', "")])
        self.assertEqual(rolling.gh_api("repos/o/r/actions/runs", env={"SPARE_READ_TOKEN": "s"}, run=run), {"ok": 1})
        self.assertEqual(calls, ["job", "s"])

    def test_no_spare_fails_once_with_gh_s_words(self):
        run, calls = self.runner([(1, "", "HTTP 403: API rate limit exceeded\n")])
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            rolling.gh_api("repos/o/r/actions/runs", env={}, run=run)
        self.assertEqual(calls, ["job"])
        self.assertIn("API rate limit exceeded", repr(caught.exception))

    def test_both_refused_names_the_spare_s_refusal(self):
        run, calls = self.runner([(1, "", "HTTP 403: rate limit"), (1, "", "HTTP 404: Not Found")])
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            rolling.gh_api("repos/o/r/actions/runs", env={"SPARE_READ_TOKEN": "s"}, run=run)
        self.assertEqual(calls, ["job", "s"])
        self.assertIn("404", repr(caught.exception))

    def test_a_hung_read_is_a_refused_read_and_goes_to_the_spare(self):
        calls = []

        def run(argv, capture_output, text, env, timeout=None):
            calls.append(((env or {}).get("GH_TOKEN", "job"), timeout))
            if len(calls) == 1:
                raise subprocess.TimeoutExpired(argv, timeout)
            return subprocess.CompletedProcess(argv, 0, '{"ok": 1}', "")
        self.assertEqual(rolling.gh_api("repos/o/r/x", env={"SPARE_READ_TOKEN": "s"}, run=run), {"ok": 1})
        self.assertEqual(calls, [("job", rolling.GH_API_SECONDS), ("s", rolling.GH_API_SECONDS)])

    def test_a_hung_read_with_no_spare_names_the_bound(self):
        def run(argv, capture_output, text, env, timeout=None):
            raise subprocess.TimeoutExpired(argv, timeout)
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            rolling.gh_api("repos/o/r/x", env={}, run=run)
        self.assertIn(f"more than {rolling.GH_API_SECONDS} s", repr(caught.exception))

    def test_a_good_read_never_touches_the_spare(self):
        run, calls = self.runner([(0, "[]", "")])
        self.assertEqual(rolling.gh_api("repos/o/r/x", env={"SPARE_READ_TOKEN": "s"}, run=run), [])
        self.assertEqual(calls, ["job"])


class GhApiNoTokenAndSecondaryWaitTests(unittest.TestCase):
    """gh_api: both tokens refused, a read with no token answers; a secondary limit waits once, then reads again."""

    SECONDARY = "HTTP 403: You have exceeded a secondary rate limit ... https://docs.github.com/en/site-policy/github-terms/github-terms-of-service"

    def setUp(self):
        rolling._secondary_waited = False
        self.addCleanup(setattr, rolling, "_secondary_waited", False)

    def runner(self, answers):
        calls = []

        def run(argv, capture_output, text, env, timeout=None):
            calls.append((env or {}).get("GH_TOKEN", "job"))
            code, out, err = answers.pop(0)
            return subprocess.CompletedProcess(argv, code, out, err)
        return run, calls

    def test_both_tokens_refused_is_read_with_no_token(self):
        run, calls = self.runner([(1, "", self.SECONDARY), (1, "", self.SECONDARY)])
        asked = []
        answer = rolling.gh_api("repos/o/r/actions/runs", env={"SPARE_READ_TOKEN": "s"}, run=run,
                                anonymous=lambda path: asked.append(path) or {"workflow_runs": []},
                                sleep=lambda s: self.fail("no wait when the no-token read answers"))
        self.assertEqual(answer, {"workflow_runs": []})
        self.assertEqual(calls, ["job", "s"])
        self.assertEqual(asked, ["repos/o/r/actions/runs"])

    def test_a_secondary_limit_everywhere_waits_once_then_reads(self):
        run, calls = self.runner([(1, "", self.SECONDARY), (1, "", self.SECONDARY), (0, '{"ok": 1}', "")])
        slept = []

        def anonymous(path):
            raise OSError("HTTP Error 403: rate limit exceeded")
        answer = rolling.gh_api("repos/o/r/x", env={"SPARE_READ_TOKEN": "s"}, run=run, anonymous=anonymous,
                                sleep=slept.append)
        self.assertEqual(answer, {"ok": 1})
        self.assertEqual(slept, [rolling.SECONDARY_WAIT_SECONDS])
        self.assertEqual(calls, ["job", "s", "job"])

    def test_the_wait_happens_once_per_process(self):
        run, calls = self.runner([(1, "", self.SECONDARY)] * 3)
        slept = []
        for _ in range(2):
            with self.assertRaises(subprocess.CalledProcessError) as caught:
                rolling.gh_api("repos/o/r/x", env={}, run=run, sleep=slept.append)
        self.assertEqual(slept, [rolling.SECONDARY_WAIT_SECONDS])
        self.assertEqual(calls, ["job", "job", "job"])
        self.assertIn("secondary rate limit", repr(caught.exception))

    def test_a_plain_refusal_never_waits(self):
        run, calls = self.runner([(1, "", "HTTP 404: Not Found")])
        with self.assertRaises(subprocess.CalledProcessError):
            rolling.gh_api("repos/o/r/x", env={}, run=run, sleep=lambda s: self.fail("waited on a 404"))
        self.assertEqual(calls, ["job"])

    def test_main_runs_the_rule_on_the_production_reads(self):
        text = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("api=production_api", text)
        self.assertIn("anonymous=public_get, sleep=time.sleep", text)


FAKE_GH = """#!/usr/bin/env bash
# gh api PATH, answered from the test's files; anything else is a refused read.
case "$2" in
  *branch=nightly-next*) cat "$FIXTURES/pushes.json" ;;
  *branch=main*) cat "$FIXTURES/promotions.json" ;;
  */jobs\\?*) echo '{"jobs": []}' ;;
  *) echo "unexpected gh $*" >&2; exit 1 ;;
esac
"""


class DivergedPromotionTests(unittest.TestCase):
    """2026-12-02: the tick requested 5a182f9b and then 30f11258, commits on a line that does not hold nightly-next
    (46b722f5, then 5085b3e0); main's promote job refused each ("not an ancestor of ... (compare status diverged);
    nothing promoted"). The refused promotion still read as a build start ("a build started 30 s ago ... waits for it
    to finish"), so the next tick promoted nothing either (ticks 46902259384, 46904769622, 46905865539, 46909574752).

    The rule as the tick runs it: the script on the command line, in a checkout shaped like that history (nightly-next
    N on the second parent's line of a merge whose first parent's line does not hold it), nightly-next read with git
    ls-remote, the runs from gh. The last build started an hour ago and nothing is building."""

    def git(self, *args: str, when: float | None = None) -> str:
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}
        if when is not None:
            env["GIT_AUTHOR_DATE"] = env["GIT_COMMITTER_DATE"] = self.stamp(when)
        return subprocess.run(["git", "-C", str(self.repo), "-c", "commit.gpgsign=false", *args],
                              check=True, capture_output=True, text=True, env=env).stdout.strip()

    def stamp(self, minutes_ago: float) -> str:
        return (self.now - dt.timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")

    def commit(self, name: str, minutes_ago: float) -> str:
        self.git("commit", "-q", "--allow-empty", "-m", name, when=minutes_ago)
        return self.git("rev-parse", "HEAD")

    def setUp(self):
        # One clock for the fixtures and the rule (--now): a promotion 30 s old stays 30 s old however slow the run.
        self.now = dt.datetime(2026, 12, 2, 15, 0, tzinfo=dt.timezone.utc)
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.tmp = Path(scratch.name)
        self.repo = self.tmp / "repo"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "feat-cmux-next")
        base = self.commit("B", 120)
        self.head = self.commit("N", 100)  # nightly-next
        self.git("checkout", "-q", "-b", "side", base)
        self.diverged = self.commit("S1", 90)  # published, but its line does not hold nightly-next
        self.git("checkout", "-q", "feat-cmux-next")
        self.ahead = self.commit("O1", 80)  # fast-forwards from nightly-next
        self.git("checkout", "-q", "side")
        self.git("merge", "-q", "--no-ff", "-m", "Merge origin/feat-cmux-next into feat-cmux-next", self.ahead, when=70)
        self.tip = self.commit("T", 60)
        server = self.tmp / "server"
        (server / "example").mkdir(parents=True)
        subprocess.run(["git", "init", "-q", "--bare", str(server / "example/repo")], check=True)
        self.git("push", "-q", str(server / "example/repo"), f"{self.head}:refs/heads/nightly-next")
        self.server = server
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        (self.bin / "gh").write_text(FAKE_GH)
        (self.bin / "gh").chmod(0o755)
        (self.tmp / "pushes.json").write_text(json.dumps({"workflow_runs": [{
            "id": 1, "event": "push", "head_branch": "nightly-next", "head_sha": self.head, "status": "completed",
            "conclusion": "success", "created_at": self.stamp(60), "display_title": "N",
            "html_url": "https://github.com/example/repo/actions/runs/1"}]}))

    def tick(self, target: str, seconds_ago: float, status: str, conclusion: str | None) -> tuple[bool, str]:
        """The rule's answer the moment after a promotion of `target` was dispatched."""
        (self.tmp / "promotions.json").write_text(json.dumps({"workflow_runs": [{
            "id": 2, "event": "workflow_dispatch", "head_branch": "main", "head_sha": "f" * 40, "status": status,
            "conclusion": conclusion, "created_at": self.stamp(seconds_ago / 60),
            "display_title": f"Promote nightly-next to tick:{target}",
            "html_url": "https://github.com/example/repo/actions/runs/2"}]}))
        out = self.tmp / "out"
        out.write_text("")
        env = {"PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}", "HOME": str(self.tmp),
               "GITHUB_OUTPUT": str(out), "GITHUB_SERVER_URL": str(self.server), "FIXTURES": str(self.tmp),
               "GIT_TERMINAL_PROMPT": "0"}
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--repo", "example/repo", "--tip", self.tip, "--window-minutes", "5",
             "--cadence-minutes", "10", "--slots", "1", "--now", self.now.isoformat()],
            cwd=self.repo, env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        answer = dict(line.split("=", 1) for line in out.read_text().splitlines() if "=" in line)
        return answer.get("go") == "true", answer.get("reason", "") + "\n" + result.stdout

    def test_a_promotion_refused_as_diverged_does_not_hold_the_next_tick(self):
        go, reason = self.tick(self.diverged, 30, "completed", "failure")
        self.assertTrue(go, reason)
        self.assertIn("nothing is building nightly-next", reason)

    def test_a_diverged_promotion_still_counts_while_it_runs_or_when_it_moved_nightly_next(self):
        # decideNewest can promote a request it evicted instead of the titled commit: until the run says it was
        # refused, it is a start.
        for status, conclusion in (("in_progress", None), ("completed", "success")):
            with self.subTest(status=status, conclusion=conclusion):
                go, reason = self.tick(self.diverged, 30, status, conclusion)
                self.assertFalse(go, reason)
                self.assertRegex(reason, r"a build started [0-9]+ s ago")

    def test_a_promotion_that_fast_forwards_still_counts_as_a_start(self):
        # Finished green or not: only a refusal as diverged is no start, not every unsuccessful promotion.
        for conclusion in ("success", "failure"):
            with self.subTest(conclusion=conclusion):
                go, reason = self.tick(self.ahead, 30, "completed", conclusion)
                self.assertFalse(go, reason)
                self.assertRegex(reason, r"a build started [0-9]+ s ago")


class HoldOnlyTests(unittest.TestCase):
    """A tick dispatched for one commit (the feed watch's starvation backstop, or a person) gets the rule's hold
    alone: a running or starting build holds it, the cadence and the window do not.

    2026-11-29: tick 46249552481 promoted 98fdc253 at 09:53Z; the feed watch dispatched tick 46249658748 for one
    commit, which skipped this rule and promoted 6e5f123e at 10:02 while 98fdc253's push run (46249701256) held the
    group. That run left its slot unbuilt, 6e5f123e's run failed, and nothing published from 09:33Z to 11:00Z."""

    def decide(self, *, starts=(), promotions=(), jobs=None):
        return rolling.decide(NOW, head=HEAD, head_runs=[r for r in starts if r.get("head_sha") == HEAD],
                              jobs_of=lambda r: BUILDING if jobs is None else jobs,
                              promotions=list(promotions), oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=30)),
                              starts=list(starts), hold_only=True)

    def test_the_2026_11_29_dispatch_waits_for_the_promoted_run_holding_the_group(self):
        holder = run(46249701256, 8, head_sha=HEAD)
        go, reason = self.decide(starts=[holder])
        self.assertFalse(go, reason)
        self.assertIn("runs/46249701256", reason)
        self.assertIn("superseded", reason)

    def test_a_promotion_still_moving_nightly_next_holds_the_dispatch(self):
        """The same morning one step earlier: the promotion ran and its push run was not listed yet."""
        promo = run(46249552481, 1, status="in_progress", display_title="Promote nightly-next to " + WAITING)
        go, reason = self.decide(promotions=[promo])
        self.assertFalse(go, reason)

    def test_the_cadence_does_not_hold_a_dispatch(self):
        """The backstop fires after 20 min with nothing published; a finished start 6 min ago is not a build."""
        done = run(30, 6, status="completed", head_sha=HEAD)
        go, reason = self.decide(starts=[done])
        self.assertTrue(go, reason)
        # The same start holds a cron tick (even cadence).
        go, reason = rolling.decide(NOW, head=HEAD, head_runs=[done], jobs_of=lambda r: [], promotions=[],
                                    oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=30)), starts=[done])
        self.assertFalse(go, reason)

    def test_a_run_that_never_started_does_not_hold_a_dispatch(self):
        stuck = run(31, 15, status="queued", head_sha=HEAD)
        go, reason = self.decide(starts=[stuck], jobs=[job("decide", "queued", 15)])
        self.assertTrue(go, reason)

    def test_an_unreadable_head_or_run_listing_promotes_a_dispatch(self):
        """The dispatch is the backstop those waits lean on, so it never waits on a failed read."""
        api = api_for(compare("ahead", [(WAITING, 30)]), ref=OSError("HTTP 502"))
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api, ls_remote=None, hold_only=True)
        self.assertTrue(go, reason)
        api = Api({"/git/ref/heads/nightly-next": {"object": {"sha": HEAD}},
                   "branch=nightly-next": OSError("HTTP 403: API rate limit exceeded")})
        go, reason = rolling.evaluate(NOW, "o/r", TIP, api=api, hold_only=True,
                                      local_gap=lambda head, tip: (WAITING, NOW - dt.timedelta(minutes=30)))
        self.assertTrue(go, reason)
        go, _ = rolling.evaluate(NOW, "o/r", TIP, api=api,
                                 local_gap=lambda head, tip: (WAITING, NOW - dt.timedelta(minutes=30)))
        self.assertFalse(go, "a cron tick still waits on that read")

    def test_main_passes_hold_only_through(self):
        seen = {}
        original = rolling.evaluate
        output = os.environ.pop("GITHUB_OUTPUT", None)
        self.addCleanup(lambda: output is None or os.environ.__setitem__("GITHUB_OUTPUT", output))
        try:
            rolling.evaluate = lambda *a, **k: seen.update(k) or (False, "x")
            rolling.main(["--repo", "o/r", "--tip", TIP, "--hold-only"])
            self.assertTrue(seen["hold_only"])
            rolling.main(["--repo", "o/r", "--tip", TIP])
            self.assertFalse(seen["hold_only"])
        finally:
            rolling.evaluate = original

    def test_the_rule_and_the_feed_watch_share_the_promotion_predicate(self):
        self.assertIs(rolling.PROMOTION_MINUTES, rolling.watch.PROMOTION_MINUTES)
        self.assertIs(rolling.PROMOTION_RACE_MINUTES, rolling.watch.PROMOTION_RACE_MINUTES)
        self.assertIn("watch.promotion_may_start(", SCRIPT.read_text(encoding="utf-8"))



class WorkflowOnlyDeployTests(unittest.TestCase):
    """Workflow/release-tooling-only commits advance nightly-next immediately without waiting for the
    3-slot Nightly app-build limit (Leo, 2026-12-15, cmux#84998), while app-code and mixed commits still
    respect the slot limit."""

    CMUX_84998_FILES = (
        ("100644", "100644", ".github/sparse-checkout-default-path.json"),
        ("100644", "100644", ".github/workflow-job-bounds.json"),
        ("100644", "100644", ".github/workflows/stable-next.yml"),
        ("100644", "100644", "tests/test_ci_gateway_jobs_on_linux.py"),
    )

    def _three_busy_slots(self):
        starts = [
            run(101, 18, head_sha="1" * 40),
            run(102, 10, head_sha="2" * 40),
            run(103, 4, head_sha=HEAD),
        ]
        jobs_by_run = {
            101: [job("decide", "completed", 17, "linux"), job("nightly-next-build", "in_progress", 16, "mac-a")],
            102: [job("decide", "completed", 9, "linux"), job("nightly-next-one", "in_progress", 8, "mac-b")],
            103: [job("decide", "completed", 3.5, "linux"), job("nightly-next-build", "in_progress", 3.4, "mac-c")],
        }
        return starts, jobs_by_run

    def test_classify_workflow_only_cmux_84998_files(self):
        verdict = rolling.classify_workflow_only(list(self.CMUX_84998_FILES))
        self.assertTrue(verdict.workflow_only, verdict.reason)
        self.assertEqual(verdict.files, 4)

    def test_classify_release_scripts_only(self):
        entries = [
            ("100644", "100644", "scripts/release/cut-rc.sh"),
            ("100644", "100644", "scripts/ci/nightly_next_rolling.py"),
            ("100644", "100644", "scripts/prepare_candidate_plan.py"),
            ("100644", "100644", "docs/ci/prepare-candidate.md"),
        ]
        verdict = rolling.classify_workflow_only(entries)
        self.assertTrue(verdict.workflow_only, verdict.reason)

    def test_classify_app_code_commit_is_not_workflow_only(self):
        for path in (
            "Sources/AppDelegate.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNext/App.swift",
            "cmux-tui/crates/cmux-tui/src/main.rs",
            "Package.swift",
            "scripts/build-ghostty-cli-helper.sh",
            "scripts/sign-cmux-bundle.sh",
        ):
            with self.subTest(path=path):
                verdict = rolling.classify_workflow_only([("100644", "100644", path)])
                self.assertFalse(verdict.workflow_only, f"{path} must not bypass build slots")

    def test_classify_mixed_commit_is_not_workflow_only(self):
        entries = [
            ("100644", "100644", ".github/workflows/stable-next.yml"),
            ("100644", "100644", "Sources/AppDelegate.swift"),
        ]
        verdict = rolling.classify_workflow_only(entries)
        self.assertFalse(verdict.workflow_only, verdict.reason)
        self.assertIn("Sources/AppDelegate.swift", verdict.reason)

    def test_classify_rejects_empty_submodule_and_tests_only(self):
        self.assertFalse(rolling.classify_workflow_only([]).workflow_only)
        self.assertFalse(rolling.classify_workflow_only([("160000", "160000", ".github/sub")]).workflow_only)
        self.assertFalse(rolling.classify_workflow_only([("100644", "100644", "tests/test_foo.py")]).workflow_only)

    def test_workflow_only_bypasses_three_full_app_build_slots(self):
        starts, jobs_by_run = self._three_busy_slots()
        oldest = (WAITING, NOW - dt.timedelta(minutes=1))

        # Workflow-only deploy advances immediately despite all 3 app-build slots being full.
        go_wf, reason_wf = rolling.decide(
            NOW, head=HEAD, head_runs=[starts[-1]], jobs_of=lambda r: jobs_by_run[r["id"]],
            promotions=[], oldest_waiting=oldest, starts=starts, slots=3, cadence_minutes=10.0,
            workflow_only=True, workflow_only_reason="4 file(s), all workflow/release tooling",
        )
        self.assertTrue(go_wf, reason_wf)
        self.assertIn("workflow-only deploy", reason_wf)
        self.assertIn("3-slot", reason_wf)

        # Normal app commit (and mixed commit -> workflow_only=False) still blocks behind the 3 busy slots.
        go_app, reason_app = rolling.decide(
            NOW, head=HEAD, head_runs=[starts[-1]], jobs_of=lambda r: jobs_by_run[r["id"]],
            promotions=[], oldest_waiting=oldest, starts=starts, slots=3, cadence_minutes=10.0,
            workflow_only=False,
        )
        self.assertFalse(go_app, reason_app)
        self.assertIn("every one of 3 slots is building", reason_app)

    def test_workflow_only_still_waits_for_active_promotion_run(self):
        starts, jobs_by_run = self._three_busy_slots()
        active_promo = run(999, 0.5, status="in_progress", display_title="Promote nightly-next to " + WAITING)
        go, reason = rolling.decide(
            NOW, head=HEAD, head_runs=[starts[-1]], jobs_of=lambda r: jobs_by_run[r["id"]],
            promotions=[active_promo], oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=1)),
            starts=starts, slots=3, workflow_only=True, workflow_only_reason="1 file(s)",
        )
        self.assertFalse(go, reason)
        self.assertIn("is moving nightly-next", reason)

    def test_workflow_only_bypasses_one_slot_and_hold_only(self):
        holder = run(201, 2, head_sha=HEAD)
        for slots, hold_only in ((1, False), (3, True)):
            with self.subTest(slots=slots, hold_only=hold_only):
                go, reason = rolling.decide(
                    NOW, head=HEAD, head_runs=[holder], jobs_of=lambda r: BUILDING,
                    promotions=[], oldest_waiting=(WAITING, NOW - dt.timedelta(minutes=1)),
                    starts=[holder], slots=slots, hold_only=hold_only,
                    workflow_only=True, workflow_only_reason="1 file(s)",
                )
                self.assertTrue(go, reason)
                self.assertIn("workflow-only deploy", reason)

    def test_evaluate_workflow_only_bypasses_slot_full_and_skips_nightly_run_list(self):
        calls = []

        def api(path: str):
            calls.append(path)
            if "branch=main" in path:
                return {"workflow_runs": []}
            raise AssertionError(f"workflow-only deploy should not read nightly app-build runs: {path}")

        go, reason = rolling.evaluate(
            NOW, "o/r", TIP, api=api,
            ls_remote=lambda repo, ref: HEAD,
            local_gap=lambda h, t: (WAITING, NOW - dt.timedelta(minutes=1)),
            slots=3,
            workflow_only=lambda h, t: rolling.WorkflowOnlyVerdict(True, "4 file(s), all workflow/release tooling", 4),
        )
        self.assertTrue(go, reason)
        self.assertIn("workflow-only deploy", reason)
        self.assertEqual(len(calls), 1)
        self.assertIn("branch=main", calls[0])

    def test_real_git_replay_workflow_only_vs_app_vs_mixed_under_full_slots(self):
        """Replay cmux#84998 (workflow-only), an app-code commit, and a mixed commit in a real git repo
        against 3 occupied Nightly app-build slots through rolling.main()."""
        now = dt.datetime(2026, 12, 15, 23, 30, tzinfo=dt.timezone.utc)

        def stamp(minutes_ago: float) -> str:
            return (now - dt.timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")

        with tempfile.TemporaryDirectory() as scratch:
            tmp = Path(scratch)
            repo = tmp / "repo"
            repo.mkdir()
            server = tmp / "server"
            (server / "example").mkdir(parents=True)
            subprocess.run(["git", "init", "-q", "--bare", str(server / "example/repo")], check=True)

            def git(*args: str, minutes_ago: float = 10.0) -> str:
                env = {
                    "PATH": os.environ["PATH"],
                    "GIT_AUTHOR_NAME": "test", "GIT_AUTHOR_EMAIL": "t@example.org",
                    "GIT_COMMITTER_NAME": "test", "GIT_COMMITTER_EMAIL": "t@example.org",
                    "GIT_AUTHOR_DATE": stamp(minutes_ago), "GIT_COMMITTER_DATE": stamp(minutes_ago),
                }
                return subprocess.run(
                    ["git", "-C", str(repo), "-c", "commit.gpgsign=false", *args],
                    check=True, capture_output=True, text=True, env=env,
                ).stdout.strip()

            git("init", "-q", "-b", "feat-cmux-next")
            (repo / "Sources").mkdir(parents=True)
            (repo / "Sources/App.swift").write_text("let v = 1\n", encoding="utf-8")
            (repo / ".github/workflows").mkdir(parents=True)
            (repo / ".github/workflows/stable-next.yml").write_text("name: stable\n", encoding="utf-8")
            (repo / ".github/workflow-job-bounds.json").write_text("{}\n", encoding="utf-8")
            (repo / ".github/sparse-checkout-default-path.json").write_text("{}\n", encoding="utf-8")
            (repo / "tests").mkdir(parents=True)
            (repo / "tests/test_ci_gateway_jobs_on_linux.py").write_text("# test\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-qm", "base", minutes_ago=60)
            head = git("rev-parse", "HEAD")
            git("push", "-q", str(server / "example/repo"), f"{head}:refs/heads/nightly-next")

            # Branch 1: workflow-only commit (exact cmux#84998 path set)
            git("checkout", "-q", "-b", "wf-only", head)
            (repo / ".github/workflows/stable-next.yml").write_text("name: stable v2\n", encoding="utf-8")
            (repo / ".github/workflow-job-bounds.json").write_text('{"a": 1}\n', encoding="utf-8")
            (repo / ".github/sparse-checkout-default-path.json").write_text('{"b": 2}\n', encoding="utf-8")
            (repo / "tests/test_ci_gateway_jobs_on_linux.py").write_text("# updated\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-qm", "workflow only", minutes_ago=2)
            wf_tip = git("rev-parse", "HEAD")

            # Branch 2: app-code commit
            git("checkout", "-q", "-b", "app-only", head)
            (repo / "Sources/App.swift").write_text("let v = 2\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-qm", "app change", minutes_ago=2)
            app_tip = git("rev-parse", "HEAD")

            # Branch 3: mixed commit (workflow + app code)
            git("checkout", "-q", "-b", "mixed", head)
            (repo / ".github/workflows/stable-next.yml").write_text("name: stable v3\n", encoding="utf-8")
            (repo / "Sources/App.swift").write_text("let v = 3\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-qm", "mixed change", minutes_ago=2)
            mixed_tip = git("rev-parse", "HEAD")

            # Fake gh returning 3 occupied Nightly app-build slots
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            (tmp / "pushes.json").write_text(json.dumps({"workflow_runs": [
                {"id": 301, "event": "push", "head_branch": "nightly-next", "head_sha": "1" * 40,
                 "status": "in_progress", "conclusion": None, "created_at": stamp(15), "display_title": "b1",
                 "html_url": "https://github.com/example/repo/actions/runs/301"},
                {"id": 302, "event": "push", "head_branch": "nightly-next", "head_sha": "2" * 40,
                 "status": "in_progress", "conclusion": None, "created_at": stamp(9), "display_title": "b2",
                 "html_url": "https://github.com/example/repo/actions/runs/302"},
                {"id": 303, "event": "push", "head_branch": "nightly-next", "head_sha": head,
                 "status": "in_progress", "conclusion": None, "created_at": stamp(4), "display_title": "b3",
                 "html_url": "https://github.com/example/repo/actions/runs/303"},
            ]}), encoding="utf-8")
            (tmp / "jobs.json").write_text(json.dumps({"jobs": [
                {"name": "decide", "status": "completed", "conclusion": "success",
                 "created_at": stamp(10), "started_at": stamp(10), "runner_name": "linux"},
                {"name": "nightly-next-build", "status": "in_progress", "conclusion": None,
                 "created_at": stamp(9), "started_at": stamp(9), "runner_name": "mac"},
            ]}), encoding="utf-8")
            (tmp / "promotions.json").write_text(json.dumps({"workflow_runs": []}), encoding="utf-8")
            fake_gh = bin_dir / "gh"
            fake_gh.write_text("""#!/bin/sh
case "$*" in
  *branch=main*) cat "$FIXTURES/promotions.json" ;;
  *branch=nightly-next*) cat "$FIXTURES/pushes.json" ;;
  */jobs*) cat "$FIXTURES/jobs.json" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
""", encoding="utf-8")
            fake_gh.chmod(0o755)

            def run_main(tip: str) -> dict[str, str]:
                out = tmp / f"out-{tip[:8]}"
                out.write_text("", encoding="utf-8")
                env = {
                    "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                    "HOME": str(tmp),
                    "GITHUB_OUTPUT": str(out),
                    "GITHUB_SERVER_URL": str(server),
                    "FIXTURES": str(tmp),
                    "GIT_TERMINAL_PROMPT": "0",
                }
                proc = subprocess.run(
                    [sys.executable, str(SCRIPT), "--repo", "example/repo", "--tip", tip,
                     "--window-minutes", "10", "--cadence-minutes", "10", "--slots", "3",
                     "--now", now.isoformat()],
                    cwd=repo, env=env, capture_output=True, text=True, timeout=60,
                )
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                return dict(line.split("=", 1) for line in out.read_text(encoding="utf-8").splitlines() if "=" in line)

            wf_out = run_main(wf_tip)
            self.assertEqual(wf_out["go"], "true", wf_out)
            self.assertEqual(wf_out["workflow_only"], "true", wf_out)
            self.assertIn("workflow-only deploy", wf_out["reason"])

            app_out = run_main(app_tip)
            self.assertEqual(app_out["go"], "false", app_out)
            self.assertEqual(app_out["workflow_only"], "false", app_out)
            self.assertIn("every one of 3 slots is building", app_out["reason"])

            mixed_out = run_main(mixed_tip)
            self.assertEqual(mixed_out["go"], "false", mixed_out)
            self.assertEqual(mixed_out["workflow_only"], "false", mixed_out)
            self.assertIn("every one of 3 slots is building", mixed_out["reason"])

if __name__ == "__main__":
    unittest.main(verbosity=2)
