#!/usr/bin/env python3
"""The post-merge batch tier (scripts/ci/post_merge_batch.py): the tick, the plan, the red
judgement and the bisect, plus the manifest, the caller jobs and the callees kept in step."""

from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from argparse import Namespace
from unittest import mock
import io
import os
from datetime import datetime, timedelta, timezone
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
_git_fixture_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests" / "git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import post_merge_batch as pmb  # noqa: E402

WORKFLOW = ROOT / ".github" / "workflows" / pmb.WORKFLOW
NOW = datetime(2026, 11, 21, 12, 0, tzinfo=timezone.utc)


def ago(minutes: int) -> str:
    """A created_at this many minutes before the real clock (cmd_tick reads datetime.now)."""
    return (datetime.now(timezone.utc) - timedelta(minutes=minutes)).strftime("%Y-%m-%dT%H:%M:%SZ")


def run(run_id: int, sha: str, created: str, *, status: str = "completed", title: str = "batch tick") -> dict:
    return {"id": run_id, "head_sha": sha, "created_at": created, "status": status, "display_title": title}


class TickTest(unittest.TestCase):
    def test_dispatches_with_no_batch_yet(self) -> None:
        self.assertEqual(pmb.tick_decision("a" * 40, [], NOW, 120)[0], "dispatch")

    def test_skips_a_tested_tip(self) -> None:
        runs = [run(1, "a" * 40, "2026-11-21T08:00:00Z")]
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 120)[0], "skip")

    def test_waits_out_the_window(self) -> None:
        runs = [run(1, "b" * 40, "2026-11-21T11:00:00Z")]
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 120)[0], "skip")
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 30)[0], "dispatch")

    def test_skips_while_a_batch_runs_and_ignores_probes(self) -> None:
        runs = [run(3, "c" * 40, "2026-11-21T11:59:00Z", status="in_progress", title="probe drill drill at x")]
        runs.append(run(2, "b" * 40, "2026-11-21T09:00:00Z", status="queued"))
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 120)[0], "skip")
        self.assertEqual(pmb.tick_decision("a" * 40, runs[:1], NOW, 120)[0], "dispatch")

    def test_redispatches_a_tip_batch_with_no_verdict_once(self) -> None:
        # Drill-8 run 44966393364: the plan lost its runner, so the tip was never tested.
        runs = [run(1, "a" * 40, "2026-11-21T11:50:00Z")]
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 120, judged=lambda rid: False)[0], "dispatch")
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 120, judged=lambda rid: True)[0], "skip")
        runs.insert(0, run(2, "a" * 40, "2026-11-21T11:55:00Z"))
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 120, judged=lambda rid: False)[0], "skip")

    def test_a_batch_with_no_verdict_on_an_older_tip_opens_no_window(self) -> None:
        # Run 45105503067 (2026-11-23): its plan failed on 4ec58f90a4 and the tip moved on; the window held the
        # next batch back two hours.
        runs = [run(1, "b" * 40, "2026-11-21T11:30:00Z")]
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 120, judged=lambda rid: False)[0], "dispatch")
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 120, judged=lambda rid: True)[0], "skip")

    def test_dispatches_inside_the_window_once_ten_merges_pile_up(self) -> None:
        # Leo, 2026-11-21: "de facto, im asking for 99% fewer minutes of ci time, period." A batch every ~10 merges.
        runs = [run(1, "b" * 40, "2026-11-21T11:50:00Z")]
        asked = []

        def ahead(base):
            asked.append(base)
            return 10

        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 120, every_merges=10, ahead=ahead)[0], "dispatch")
        self.assertEqual(asked, ["b" * 40])
        action, reason = pmb.tick_decision("a" * 40, runs, NOW, 120, every_merges=10, ahead=lambda base: 9)
        self.assertEqual(action, "skip")
        self.assertIn("9 of 10 merges", reason)
        # An unknown count (the compare call failed) and a count of 0 (off) leave the window alone in charge.
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 120, every_merges=10, ahead=lambda base: None)[0], "skip")
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 120, every_merges=0, ahead=lambda base: 50)[0], "skip")
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 5, every_merges=10, ahead=lambda base: 1)[0], "dispatch")

    def test_the_count_never_overrides_a_batch_in_flight_or_a_tested_tip(self) -> None:
        def ahead(base):
            raise AssertionError("no compare call needed")

        live = [run(2, "b" * 40, "2026-11-21T11:55:00Z", status="in_progress")]
        self.assertEqual(pmb.tick_decision("a" * 40, live, NOW, 120, every_merges=10, ahead=ahead)[0], "skip")
        tested = [run(1, "a" * 40, "2026-11-21T11:50:00Z")]
        self.assertEqual(pmb.tick_decision("a" * 40, tested, NOW, 120, every_merges=10, ahead=ahead)[0], "skip")

    def test_a_finishing_batch_starts_the_next(self) -> None:
        # The judge's last step ticks with its own run id: that run is in progress and its judge job has not
        # concluded yet, but it is neither in flight nor unjudged for the tick.
        own = [run(7, "b" * 40, "2026-11-21T11:40:00Z", status="in_progress"), run(6, "c" * 40, "2026-11-21T11:20:00Z")]
        unjudged = lambda rid: rid != 7  # noqa: E731
        self.assertEqual(pmb.tick_decision("a" * 40, own, NOW, 120, unjudged, 10, lambda base: 12, self_run_id=7)[0], "dispatch")
        self.assertEqual(pmb.tick_decision("a" * 40, own, NOW, 120, unjudged, 10, lambda base: 3, self_run_id=7)[0], "skip")
        self.assertEqual(pmb.tick_decision("b" * 40, own, NOW, 120, unjudged, 10, lambda base: 0, self_run_id=7)[0], "skip")
        # Another batch already queued behind it still holds the next one back.
        queued = [run(8, "d" * 40, "2026-11-21T11:58:00Z", status="queued"), *own]
        self.assertEqual(pmb.tick_decision("a" * 40, queued, NOW, 120, unjudged, 10, lambda base: 12, self_run_id=7)[0], "skip")
        # Without its id the same run reads as in flight.
        self.assertEqual(pmb.tick_decision("a" * 40, own, NOW, 120, unjudged, 10, lambda base: 12)[0], "skip")

    def test_every_merges_value(self) -> None:
        self.assertEqual(pmb.every_merges(None), 100)
        self.assertEqual(pmb.every_merges("bad"), 100)
        self.assertEqual(pmb.every_merges("0"), 0)
        self.assertEqual(pmb.every_merges("25"), 25)

    def test_ahead_by_reads_one_compare(self) -> None:
        calls = []

        def api(path, **_):
            calls.append(path)
            return {"ahead_by": 11}

        self.assertEqual(pmb.ahead_by("o/r", "b" * 40, "a" * 40, api=api), 11)
        self.assertEqual(calls, [f"repos/o/r/compare/{'b' * 40}...{'a' * 40}?per_page=1"])

        def broken(path, **_):
            raise RuntimeError("HTTP 404")

        with unittest.mock.patch("sys.stdout"):
            self.assertIsNone(pmb.ahead_by("o/r", "b" * 40, "a" * 40, api=broken))
        self.assertIsNone(pmb.ahead_by("o/r", "", "a" * 40, api=api))

    def test_the_judge_ticks_the_next_batch_and_never_fails_for_it(self) -> None:
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["judge"]["steps"]
        last = steps[-1]
        self.assertIn("tick", last["run"])
        self.assertIn('--self-run-id "$GITHUB_RUN_ID"', last["run"])
        self.assertTrue(last["continue-on-error"])
        self.assertIn("inputs.mode != 'probe'", last["if"])

    def test_a_stalled_batch_is_superseded(self) -> None:
        # Run 46164328032 (11-28 16:17Z): a Mac job stuck in runner setup held every tick 2.5 h and no base row moved.
        live = [run(9, "b" * 40, "2026-11-21T08:30:00Z", status="in_progress"), run(8, "c" * 40, "2026-11-21T05:00:00Z")]
        self.assertEqual(pmb.tick_decision("a" * 40, live, NOW, 240)[0], "skip")  # before: held with no bound
        none_judging = lambda rid: False  # noqa: E731
        stalled = pmb.stalled_batches(live, NOW, 200, none_judging)
        self.assertEqual([r["id"] for r in stalled], [9])
        after = pmb.superseded(live, stalled)
        self.assertEqual(pmb.tick_decision("a" * 40, after, NOW, 240, judged=lambda rid: rid == 8)[0], "dispatch")
        # Healthy: younger than the bound, or its judge has started, or the bound is off, or it is the asking run.
        self.assertEqual(pmb.stalled_batches(live, NOW, 240, none_judging), [])
        self.assertEqual(pmb.stalled_batches(live, NOW, 200, lambda rid: True), [])
        self.assertEqual(pmb.stalled_batches(live, NOW, 0, none_judging), [])
        self.assertEqual(pmb.stalled_batches(live, NOW, 200, none_judging, self_run_id=9), [])
        probe = [run(10, "b" * 40, "2026-11-21T01:00:00Z", status="in_progress", title="probe web all at x")]
        self.assertEqual(pmb.stalled_batches(probe, NOW, 200, none_judging), [])

    def test_a_slow_batch_whose_jobs_all_run_is_not_stalled(self) -> None:
        # Run 46231028589 (11-29 05:52Z, the first batch after cmux#66170): cancelled at 207 min with 128 of 129
        # jobs done and pr-pipeline-linux running, so its judge never ran. Linux took 151 to 207+ min that night.
        live = [run(9, "b" * 40, ago(207), status="in_progress")]
        none_judging = lambda rid: False  # noqa: E731
        running = [{"name": "pr-pipeline-linux / linux", "status": "in_progress", "created_at": ago(206)}]
        now = datetime.now(timezone.utc)
        self.assertFalse(pmb.waiting_on_runner(running, now))
        self.assertEqual(pmb.stalled_batches(live, now, 200, none_judging, waiting=lambda rid: False), [])
        # A job queued for a runner 30+ min past the bound is stalled (run 46164328032's Mac job); a job just queued is not.
        queued = [{"name": "pr-pipeline-mac / mac", "status": "queued", "created_at": ago(45)}]
        self.assertTrue(pmb.waiting_on_runner(queued, now))
        self.assertFalse(pmb.waiting_on_runner([{**queued[0], "created_at": ago(5)}], now))
        # Every job running but past RUNNING_STALL_MINUTES: a hung job under a long timeout is still superseded.
        old = [run(9, "b" * 40, ago(pmb.RUNNING_STALL_MINUTES + 5), status="in_progress")]
        self.assertEqual([r["id"] for r in pmb.stalled_batches(old, now, 200, none_judging, waiting=lambda rid: False)], [9])

    def test_stall_value(self) -> None:
        self.assertEqual(pmb.stall_minutes(None), pmb.DEFAULT_STALL_MINUTES)
        self.assertEqual(pmb.stall_minutes("bad"), pmb.DEFAULT_STALL_MINUTES)
        self.assertEqual(pmb.stall_minutes("0"), 0)
        self.assertEqual(pmb.stall_minutes("90"), 90)

    def test_window_value(self) -> None:
        self.assertEqual(pmb.window_minutes(""), 240)
        self.assertEqual(pmb.window_minutes("bad"), 240)
        self.assertEqual(pmb.window_minutes("45"), 45)


class WebTickTest(unittest.TestCase):
    """The batch's `web` suite replaced cmux-next-web.yml's coalescing tick: a tick dispatches no web run."""

    def test_a_tick_dispatches_no_web_workflow(self) -> None:
        calls = []

        def api(path, method="GET", fields=None, **_):
            calls.append((method, path, fields))
            return {"sha": "a" * 40} if path.endswith("/commits/feat-cmux-next") else None

        args = Namespace(repo="o/r", branch="feat-cmux-next", window_minutes="120", dry_run=True)
        with unittest.mock.patch.object(pmb, "gh_api", api), \
                unittest.mock.patch.object(pmb, "list_runs", lambda repo, branch: [run(1, "a" * 40, "2026-11-21T11:00:00Z")]), \
                unittest.mock.patch("sys.stdout"):
            self.assertEqual(pmb.cmd_tick(args), 0)
        self.assertFalse([call for call in calls if "cmux-next-web.yml" in call[1]])

    def test_a_tick_that_cannot_reach_github_goes_red(self) -> None:
        # 2026-11-27 23:55Z on: every tick's reads were rate limited on every token, each run ended green with
        # "::warning::tick skipped", and no batch ran for over 2 h. An error that dispatched nothing is red now;
        # a tick with nothing to do (a batch already in flight) stays green.
        def limited(path, method="GET", fields=None, **_):
            raise RuntimeError(f"gh api {method} {path}: API rate limit exceeded for installation ID 175618676. (HTTP 403)")

        args = Namespace(repo="o/r", branch="feat-cmux-next", window_minutes="120", dry_run=False)
        out = io.StringIO()
        with unittest.mock.patch.object(pmb, "gh_api", limited), unittest.mock.patch("sys.stdout", out):
            self.assertEqual(pmb.cmd_tick(args), 1)
        self.assertIn("::error::tick dispatched nothing", out.getvalue())

        dispatched = []

        def covered(path, method="GET", fields=None, **_):
            if method == "POST":
                dispatched.append(path)
            return {"sha": "a" * 40} if path.endswith("/commits/feat-cmux-next") else None

        with unittest.mock.patch.object(pmb, "gh_api", covered), \
                unittest.mock.patch.object(pmb, "list_runs", lambda repo, branch: [run(1, "b" * 40, ago(60), status="in_progress")]), \
                unittest.mock.patch("sys.stdout"):
            self.assertEqual(pmb.cmd_tick(args), 0)
        self.assertFalse([p for p in dispatched if pmb.WORKFLOW in p])

    def test_a_tick_cancels_a_stalled_batch_and_starts_the_next(self) -> None:
        # Detector for a batch that holds the base: run 46164328032's shape, 200+ min live with no judge job.
        posts = []
        jobs = {9: [{"name": "pr-pipeline-mac / mac", "status": "queued", "created_at": ago(120)}],
                8: [{"name": "judge", "status": "completed", "conclusion": "success"}]}

        def api(path, method="GET", fields=None, **_):
            if method == "POST":
                posts.append(path)
                return None
            if path.endswith("/commits/feat-cmux-next"):
                return {"sha": "a" * 40}
            if "/runs/" in path and "/jobs" in path:
                return {"jobs": jobs[int(path.split("/runs/")[1].split("/")[0])]}
            return None

        def tick(runs) -> None:
            posts.clear()
            args = Namespace(repo="o/r", branch="feat-cmux-next", window_minutes="240", dry_run=False, stall_minutes="200")
            with unittest.mock.patch.object(pmb, "gh_api", api), \
                    unittest.mock.patch.object(pmb, "list_runs", lambda repo, branch: runs), \
                    unittest.mock.patch.object(pmb, "hourly_kick", lambda *a, **k: "skip"), \
                    unittest.mock.patch("sys.stdout"):
                self.assertEqual(pmb.cmd_tick(args), 0)

        dispatch = f"repos/o/r/actions/workflows/{pmb.WORKFLOW}/dispatches"
        for age, how in ((210, "cancel"), (270, "force-cancel")):
            tick([run(9, "b" * 40, ago(age), status="in_progress"), run(8, "c" * 40, ago(age + 180))])
            self.assertEqual(posts, [f"repos/o/r/actions/runs/9/{how}", dispatch])
        # Under the bound, or its judge started (the batch is ending): the tick leaves it alone.
        tick([run(9, "b" * 40, ago(150), status="in_progress"), run(8, "c" * 40, ago(330))])
        self.assertEqual(posts, [])
        jobs[9].append({"name": "judge", "status": "in_progress"})
        tick([run(9, "b" * 40, ago(210), status="in_progress"), run(8, "c" * 40, ago(390))])
        self.assertEqual(posts, [])
        # Every job running (none waiting on a runner): slow, not stalled, until RUNNING_STALL_MINUTES; then cancel,
        # and an hour past that, force-cancel.
        jobs[9] = [{"name": "pr-pipeline-linux / linux", "status": "in_progress", "created_at": ago(209)}]
        tick([run(9, "b" * 40, ago(210), status="in_progress"), run(8, "c" * 40, ago(390))])
        self.assertEqual(posts, [])
        for age, how in ((pmb.RUNNING_STALL_MINUTES + 5, "cancel"), (pmb.RUNNING_STALL_MINUTES + 65, "force-cancel")):
            tick([run(9, "b" * 40, ago(age), status="in_progress"), run(8, "c" * 40, ago(age + 180))])
            self.assertEqual(posts, [f"repos/o/r/actions/runs/9/{how}", dispatch])


class PlanAndJudgeTest(unittest.TestCase):
    suites = {
        "web": pmb.Suite("web", "ci-web.yml", ["webviews/**"], {"check": "check"}),
        "rust": pmb.Suite("rust", "rust.yml", ["cmux-tui/**", "Cargo.lock"], {"test": "test"}),
    }

    def test_plan_reaches_by_paths_since_last_batch(self) -> None:
        runs = [run(1, "b" * 40, "2026-11-21T09:00:00Z")]
        plan = pmb.plan_batch("a" * 40, runs, self.suites, lambda base: ["webviews/src/x.ts"])
        self.assertEqual((plan["base"], plan["suites"]), ("b" * 40, ["web"]))
        self.assertEqual(pmb.plan_batch("a" * 40, [], self.suites, lambda base: [])["suites"], ["web", "rust"])

    def test_cadence_suite_runs_once_per_window_reached_since_it_last_ran(self) -> None:
        suites = {**self.suites, "sweep": pmb.Suite("sweep", "sweep.yml", ["cmux-tui/crates/acpmux/**"], {}, every_hours=20)}
        now = pmb.parse_time("2026-11-30T12:00:00Z")
        runs = [run(3, "b" * 40, "2026-11-30T09:00:00Z"), run(2, "c" * 40, "2026-11-30T05:00:00Z"),
                run(1, "d" * 40, "2026-11-29T10:00:00Z")]
        paths = {"b" * 40: [], "c" * 40: [], "d" * 40: ["cmux-tui/crates/acpmux/src/x.rs"]}
        # It last ran on run 1, 26 h ago: due, and reached by the acpmux change since run 1 though not since run 3.
        plan = pmb.plan_batch("a" * 40, runs, suites, paths.__getitem__, ran=lambda rid, key: rid == 1, now=now)
        self.assertEqual((plan["suites"], plan["held"]), (["sweep"], []))
        # It ran on run 2, 7 h ago: held, whatever the paths say.
        plan = pmb.plan_batch("a" * 40, runs, suites, lambda base: ["cmux-tui/crates/acpmux/src/x.rs"],
                              ran=lambda rid, key: rid == 2, now=now)
        self.assertEqual((plan["suites"], plan["held"]), (["rust"], ["sweep"]))
        # Due but nothing it reaches changed since it last ran: not picked.
        plan = pmb.plan_batch("a" * 40, runs, suites, lambda base: [], ran=lambda rid, key: rid == 1, now=now)
        self.assertEqual(plan["suites"], [])
        # Never seen in the lookback: runs. POST_MERGE_CADENCE=0: every batch again.
        self.assertIn("sweep", pmb.plan_batch("a" * 40, runs, suites, lambda base: ["cmux-tui/crates/acpmux/src/x.rs"],
                                              ran=lambda rid, key: False, now=now)["suites"])
        with unittest.mock.patch.dict(os.environ, {pmb.CADENCE_ENV: "0"}):
            plan = pmb.plan_batch("a" * 40, runs, suites, lambda base: ["cmux-tui/crates/acpmux/src/x.rs"],
                                  ran=lambda rid, key: rid == 2, now=now)
            self.assertIn("sweep", plan["suites"])

    def test_batch_ran_suite_ignores_skipped_jobs(self) -> None:
        self.assertTrue(pmb.batch_ran_suite([{"name": "sweep / acpmux simulation sweep", "conclusion": "failure"}], "sweep"))
        self.assertFalse(pmb.batch_ran_suite([{"name": "sweep / acpmux simulation sweep", "conclusion": "skipped"},
                                        {"name": "sweeper / x", "conclusion": "success"}], "sweep"))

    def test_plan_skips_a_batch_whose_judge_never_succeeded(self) -> None:
        # Drill-2 (2026-11-21): run 2's plan died, so it tested nothing; the base is run 1's head.
        runs = [run(2, "b" * 40, "2026-11-21T10:00:00Z"), run(1, "c" * 40, "2026-11-21T09:00:00Z")]
        plan = pmb.plan_batch("a" * 40, runs, self.suites, lambda base: [], lambda rid: rid == 1)
        self.assertEqual(plan["base"], "c" * 40)
        self.assertEqual(pmb.plan_batch("a" * 40, runs, self.suites, lambda base: None or [], lambda rid: False)["suites"], ["web", "rust"])

    def test_tip_compile_keeps_package_changes_after_a_no_verdict_batch(self) -> None:
        suites = {
            **self.suites,
            "tip-test-compile": pmb.Suite("tip-test-compile", "tip.yml", ["Packages/**"], {}),
        }
        runs = [run(2, "b" * 40, "2026-11-21T10:00:00Z"), run(1, "c" * 40, "2026-11-21T09:00:00Z")]
        paths = {"b" * 40: ["webviews/src/x.ts"], "c" * 40: ["Packages/Example/Tests/ExampleTests.swift"]}
        jobs = {
            2: [{"name": pmb.TIP_COMPILE_JOB, "conclusion": "success",
                 "steps": [{"name": pmb.TIP_COMPILE_PASS_STEP, "conclusion": "skipped"}]}],
            1: [{"name": pmb.TIP_COMPILE_JOB, "conclusion": "success",
                 "steps": [{"name": pmb.TIP_COMPILE_PASS_STEP, "conclusion": "success"}]}],
        }
        plan = pmb.plan_batch("a" * 40, runs, suites, paths.__getitem__,
                              tip_verified=lambda rid: pmb.tip_compile_passed(jobs[rid]))
        self.assertEqual(plan["base"], "b" * 40)
        self.assertEqual(plan["tip_compile_base"], "c" * 40)
        self.assertEqual(plan["suites"], ["web", "tip-test-compile"])

        plan = pmb.plan_batch("a" * 40, runs[:1], suites, paths.__getitem__,
                              tip_verified=lambda rid: pmb.tip_compile_passed(jobs[rid]))
        self.assertEqual(plan["tip_compile_base"], "--all")
        self.assertEqual(plan["suites"], ["web", "tip-test-compile"])

    def test_job_id_matches_matrix_legs(self) -> None:
        self.assertEqual(self.suites["rust"].job_id("test (linux, 1)"), "test")
        self.assertEqual(self.suites["rust"].job_id("other"), "")

    def test_new_red_needs_an_earlier_green(self) -> None:
        verdicts = {"web / check": ("web", "failure"), "rust / test": ("rust", "failure")}
        runs = [run(2, "b" * 40, "2026-11-21T10:00:00Z"), run(1, "c" * 40, "2026-11-21T08:00:00Z")]
        older = {2: {"rust / test": ("rust", "failure")}, 1: {"web / check": ("web", "success")}}
        found, notes = pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid])
        self.assertEqual(found, [("web / check", "web", "c" * 40)])
        self.assertEqual(len(notes), 1)
        self.assertIn("known red", notes[0])


    def test_a_red_on_an_unjudged_run_is_still_bisected(self) -> None:
        # Run 2's judge died (rate limit), so its red was never bisected: look past it to run 1's green.
        verdicts = {"web / check": ("web", "failure")}
        runs = [run(2, "b" * 40, "2026-11-21T10:00:00Z"), run(1, "c" * 40, "2026-11-21T08:00:00Z")]
        older = {2: ({"web / check": ("web", "failure")}, False), 1: ({"web / check": ("web", "success")}, True)}
        found, _ = pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid])
        self.assertEqual(found, [("web / check", "web", "c" * 40)])
        older[2] = ({"web / check": ("web", "failure")}, True)
        found, notes = pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid])
        self.assertEqual(found, [])
        self.assertIn("known red", notes[0])

    def test_a_red_on_other_steps_is_another_red(self) -> None:
        # Run 46058976708 (11-27): web-typecheck red on `Install dependencies` after a batch that was red on `Typecheck`.
        # They are two reds: the install red looks past the typecheck one to the green (one confirm probe, not a
        # seven-probe bisect of a stuck red), and the typecheck red is still the typecheck red's own known red.
        verdicts = {"web / check": ("web", "failure")}
        runs = [run(3, "b" * 40, "2026-11-21T10:00:00Z"), run(2, "c" * 40, "2026-11-21T08:00:00Z"),
                run(1, "d" * 40, "2026-11-21T06:00:00Z")]
        older = {3: ({"web / check": ("web", "failure")}, True), 2: ({"web / check": ("web", "failure")}, True),
                 1: ({"web / check": ("web", "success")}, True)}
        typecheck = {"web / check": frozenset({"Typecheck"})}
        install = {"web / check": frozenset({"Install dependencies"})}
        steps = {3: typecheck, 2: typecheck, 1: {}}
        found, _ = pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid], None, install, steps.get)
        self.assertEqual(found, [("web / check", "web", "d" * 40)])
        self.assertEqual(pmb.stuck_reds("a" * 40, verdicts, runs, lambda rid: older[rid], self.suites,
                                        steps=install, steps_of=steps.get), [])
        found, notes = pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid], None, typecheck, steps.get)
        self.assertEqual(found, [])
        self.assertIn("known red", notes[0])
        self.assertEqual(pmb.stuck_reds("a" * 40, verdicts, runs, lambda rid: older[rid], self.suites,
                                        steps=typecheck, steps_of=steps.get), [("web / check", "web", "d" * 40, "c" * 40)])
        # Unknown steps on either side keep the job-level reading.
        found, _ = pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid], None, {}, steps.get)
        self.assertEqual(found, [])

    def stuck_setup(self):
        verdicts = {"rust / test (linux, 1)": ("rust", "failure"), "rust / test (linux, 2)": ("rust", "failure")}
        runs = [run(3, "b" * 40, "2026-11-21T10:00:00Z"), run(2, "c" * 40, "2026-11-21T08:00:00Z"),
                run(1, "d" * 40, "2026-11-21T06:00:00Z")]
        red = {"rust / test (linux, 1)": ("rust", "failure"), "rust / test (linux, 2)": ("rust", "failure")}
        older = {3: (red, True), 2: (red, True), 1: ({k: ("rust", "success") for k in red}, True)}
        return verdicts, runs, older

    def test_a_known_red_is_bisected_between_its_last_green_and_first_red(self) -> None:
        # Batch run 45768539377 (2026-11-26) skipped 43 of 48 reds as known: they get a bisect, legs collapsed.
        verdicts, runs, older = self.stuck_setup()
        found, _ = pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid])
        self.assertEqual(found, [])
        stuck = pmb.stuck_reds("a" * 40, verdicts, runs, lambda rid: older[rid], self.suites)
        self.assertEqual(stuck, [("rust / test (linux, 1)", "rust", "d" * 40, "c" * 40)])

    def test_a_stuck_red_waits_for_its_running_bisect_and_stops_after_rebisects(self) -> None:
        verdicts, runs, older = self.stuck_setup()
        start = lambda good, bad: "c" * 40
        probe = run(4, "c" * 40, "2026-11-21T08:30:00Z", status="in_progress", title=f"probe rust test at {'c' * 40}")
        older[4] = ({}, True)
        self.assertEqual(pmb.stuck_reds("a" * 40, verdicts, [probe] + runs, lambda rid: older[rid], self.suites, start), [])
        probe["status"] = "completed"
        self.assertEqual(len(pmb.stuck_reds("a" * 40, verdicts, [probe] + runs, lambda rid: older[rid], self.suites, start)), 1)
        # MAX_REBISECTS judged bisects started at the chain's first sha: named only.
        again = [run(5 + i, "c" * 40, f"2026-11-21T09:{i:02d}:00Z", title=f"probe rust test at {'c' * 40}")
                 for i in range(pmb.MAX_REBISECTS - 1)]
        for r in again:
            older[r["id"]] = ({}, True)
        self.assertEqual(pmb.stuck_reds("a" * 40, verdicts, again + [probe] + runs, lambda rid: older[rid], self.suites, start), [])

    def test_a_bisect_whose_judge_died_is_not_a_rebisect(self) -> None:
        # 2026-11-27: web-typecheck and five more reds were capped after chains whose judge hit the rate limit
        # (cmux#60709); red batch runs were counted, not finished bisects.
        verdicts, runs, older = self.stuck_setup()
        start = lambda good, bad: "c" * 40
        dead = [run(4 + i, "c" * 40, f"2026-11-21T08:3{i}:00Z", title=f"probe rust test at {'c' * 40}")
                for i in range(pmb.MAX_REBISECTS + 1)]
        for r in dead:
            older[r["id"]] = ({}, False)
        more = [run(20 + i, f"{i:x}" * 40, f"2026-11-21T09:{i:02d}:30Z") for i in range(5)]
        for r in more:
            older[r["id"]] = (older[3][0], True)
        runs2 = more[::-1] + runs
        # A probe at another sha (a later step of a chain) is not a chain start either.
        step = run(30, "e" * 40, "2026-11-21T08:50:00Z", title=f"probe rust test at {'e' * 40}")
        older[30] = ({}, True)
        got = pmb.stuck_reds("a" * 40, verdicts, [step] + dead + runs2, lambda rid: older[rid], self.suites, start)
        self.assertEqual(len(got), 1)

    def test_a_git_failure_skips_one_stuck_red_not_the_judge(self) -> None:
        # Judge 141873671139 (11-30 16:25Z) died in stuck_chain_start with "fatal: not a git repository" while its
        # runner pruned the checkout: no red of that batch was judged and its revert was skipped.
        verdicts, runs, older = self.stuck_setup()

        def broken(good, bad):
            raise RuntimeError("git rev-list --first-parent --reverse: fatal: not a git repository")

        skipped: dict[str, str] = {}
        got = pmb.stuck_reds("a" * 40, verdicts, runs, lambda rid: older[rid], self.suites, broken, skipped=skipped)
        self.assertEqual(got, [])
        self.assertIn("git could not read", skipped["rust / test (linux, 1)"])

    def test_a_stuck_red_needs_a_green_in_reach(self) -> None:
        verdicts, runs, older = self.stuck_setup()
        older[1] = (older[2][0], True)
        self.assertEqual(pmb.stuck_reds("a" * 40, verdicts, runs, lambda rid: older[rid], self.suites), [])

    def test_a_stuck_probe_starts_mid_range_and_its_judge_accepts_it(self) -> None:
        commits = ["c1", "c2", "c3", "c4", "c5"]
        probe = pmb.stuck_probe("rust / test", "rust", "test", "g", "c5", "9", commits)
        self.assertEqual((probe.sha, probe.good, probe.bad), ("c3", "g", "c5"))
        self.assertEqual(pmb.stuck_probe("rust / test", "rust", "test", "c4", "c5", "9", commits).sha, "c5")
        origin = {"id": 9, "head_sha": "c7", "path": f".github/workflows/{pmb.WORKFLOW}", "head_branch": "main",
                  "display_title": "batch tick"}
        covered = lambda good, head: ["c1", "c2", "c3", "c4", "c5", "c6", "c7"]
        self.assertEqual(pmb.probe_refusal(probe, "main", origin, [("rust / test", "rust", "g")], covered), "")

    def test_a_one_commit_stuck_range_that_passes_is_a_flake(self) -> None:
        probe = pmb.Probe("s", "s / j", "j", "c5", "c4", "c5", "1")
        self.assertEqual(pmb.next_step(probe, "success", ["c5"])[0], "flake")
        self.assertEqual(pmb.next_step(probe, "failure", ["c5"]), ("culprit", "c5"))


class RateLimitTest(unittest.TestCase):
    def setUp(self) -> None:
        self.saved = pmb.API_WAIT_BUDGET["seconds"]

    def tearDown(self) -> None:
        pmb.API_WAIT_BUDGET["seconds"] = self.saved

    def call(self, replies: list[tuple[int, str]], budget: float) -> tuple[object, list[float]]:
        pmb.API_WAIT_BUDGET["seconds"] = budget
        slept: list[float] = []

        def fake_run(argv, **_):
            code, text = replies.pop(0)
            return subprocess.CompletedProcess(argv, code, stdout=text if not code else "", stderr=text if code else "")

        got = pmb.gh_api("repos/x/y/actions/runs/1/jobs", run=fake_run, sleep=slept.append, clock=lambda: 1000.0, reset_at=lambda: 1100.0)
        return got, slept

    def test_waits_for_the_reset_then_retries(self) -> None:
        limited = "gh: API rate limit exceeded for installation ID 1. (HTTP 403)"
        got, slept = self.call([(1, limited), (0, '{"jobs": []}')], 600)
        self.assertEqual(got, {"jobs": []})
        self.assertEqual(slept, [105.0])

    def test_reset_is_the_soonest_of_the_tokens(self) -> None:
        # Probe run 46155774726 (11-28): token resets 14:51:46 and 14:55:12; the first one back lets the read through.
        replies = {"app": '{"resources": {"core": {"reset": 1795877712}}}', "job": '{"resources": {"core": {"reset": 1795877506}}}', "bad": "nope"}

        def fake(argv, env=None, **_):
            return subprocess.CompletedProcess(argv, 0, stdout=replies[(env or {}).get("GH_TOKEN", "bad")], stderr="")

        with mock.patch.object(pmb.subprocess, "run", fake):
            self.assertEqual(pmb._core_reset(["app", "job", "bad"]), 1795877506.0)
            self.assertIsNone(pmb._core_reset(["bad"]))

    def test_judge_budget_outlasts_an_hourly_reset(self) -> None:
        with mock.patch.object(pmb, "cmd_judge", lambda _a: pmb.API_WAIT_BUDGET["seconds"]):
            self.assertGreaterEqual(pmb.main(["judge", "--branch", "b", "--mode", "batch", "--sha", "s", "--run-id", "1"]), 3600)

    def test_gives_up_past_the_budget_and_never_retries_other_errors(self) -> None:
        limited = "gh: API rate limit exceeded for installation ID 1. (HTTP 403)"
        with self.assertRaises(RuntimeError):
            self.call([(1, limited), (1, limited), (1, limited)], 120)
        with self.assertRaises(RuntimeError):
            self.call([(1, "HTTP 404: Not Found")], 600)
        self.assertEqual(pmb.rate_limit_wait(0, None, 30), 30)
        self.assertEqual(pmb.rate_limit_wait(0, 1, 0), 0)

    def test_a_read_answered_5xx_is_tried_again(self) -> None:
        # A probe's read of its origin run that GitHub answered 5xx used to refuse the probe and end the bisect.
        got, slept = self.call([(1, "gh: Server Error (HTTP 502)"), (1, "HTTP 503: Service Unavailable"), (0, '{"id": 7}')], 0)
        self.assertEqual(got, {"id": 7})
        self.assertEqual(slept, list(pmb.READ_RETRY_WAITS))

    def test_a_read_still_5xx_after_its_retries_fails(self) -> None:
        with self.assertRaises(RuntimeError):
            self.call([(1, "HTTP 502")] * (len(pmb.READ_RETRY_WAITS) + 1), 0)

    def test_a_write_answered_5xx_is_not_retried_here(self) -> None:
        replies = [(1, "HTTP 500: Failed to run workflow dispatch")]

        def fake_run(argv, **_):
            code, text = replies.pop(0)
            return subprocess.CompletedProcess(argv, code, stdout="", stderr=text)

        slept: list[float] = []
        with self.assertRaises(RuntimeError):
            pmb.gh_api("repos/x/y/dispatches", method="POST", fields={}, run=fake_run, sleep=slept.append, tokens=["t"])
        self.assertEqual(slept, [])

    def test_a_spent_token_falls_to_the_next_before_waiting(self) -> None:
        limited = "gh: API rate limit exceeded for installation ID 1. (HTTP 403)"
        replies = [(1, limited), (0, '{"jobs": []}')]
        used: list[str] = []

        def fake_run(argv, env=None, **_):
            used.append((env or {}).get("GH_TOKEN", ""))
            code, text = replies.pop(0)
            return subprocess.CompletedProcess(argv, code, stdout=text if not code else "", stderr=text if code else "")

        slept: list[float] = []
        got = pmb.gh_api("repos/x/y/actions/runs/1/jobs", run=fake_run, sleep=slept.append, clock=lambda: 1000.0,
                         reset_at=lambda: 1100.0, tokens=["app", "job"])
        self.assertEqual(got, {"jobs": []})
        self.assertEqual(used, ["app", "job"])
        self.assertEqual(slept, [])

    def test_a_spent_write_token_falls_to_the_fallback_budget(self) -> None:
        # The tick's dispatch: the bot App's budget spent, the job token (GH_FALLBACK_TOKEN) still has room.
        limited = "gh: API rate limit exceeded for installation ID 175618676. (HTTP 403)"
        replies = [(1, limited), (0, "")]
        used: list[str] = []

        def fake_run(argv, env=None, **_):
            used.append((env or {}).get("GH_TOKEN", ""))
            code, text = replies.pop(0)
            return subprocess.CompletedProcess(argv, code, stdout="", stderr=text if code else "")

        keys = ("GH_TOKEN", "GH_READ_TOKEN", "GH_FALLBACK_TOKEN")
        saved = {k: os.environ.get(k) for k in keys}
        os.environ.update({"GH_TOKEN": "app", "GH_FALLBACK_TOKEN": "job"})
        os.environ.pop("GH_READ_TOKEN", None)
        try:
            self.assertEqual(pmb.write_tokens(), ["app", "job"])
            self.assertEqual(pmb.read_tokens(), ["app", "job"])
            slept: list[float] = []
            pmb.gh_api("repos/x/y/actions/workflows/w.yml/dispatches", method="POST", fields={}, run=fake_run,
                       sleep=slept.append, clock=lambda: 1000.0, reset_at=lambda: 1100.0)
            self.assertEqual(used, ["app", "job"])
            self.assertEqual(slept, [])
            os.environ["GH_FALLBACK_TOKEN"] = "app"
            self.assertEqual(pmb.write_tokens(), ["app"])
        finally:
            for k, v in saved.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v


    def test_plan_runs_every_suite_when_the_runs_are_unreadable(self) -> None:
        def refused(*_a, **_k):
            raise RuntimeError("gh: API rate limit exceeded for installation (HTTP 403)")

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            saved = pmb.list_runs
            pmb.list_runs = refused
            try:
                pmb.main(["plan", "--github-output", str(out), "--summary", str(Path(tmp) / "s"), "--sha", "a" * 40])
            finally:
                pmb.list_runs = saved
            self.assertIn("suites= drill ", out.read_text())

    def test_plan_keeps_a_base_when_one_jobs_read_fails(self) -> None:
        # Run 46725375268: one HTTP 502 on an earlier run's jobs sent the plan to its fallback with an empty base,
        # and every gallery-health red state failed. The run list was read, so the newest batch head stays the base.
        runs = [{"id": 9, "display_title": "batch tick", "status": "completed", "head_sha": "b" * 40},
                {"id": 8, "display_title": "probe x", "status": "completed", "head_sha": "c" * 40}]

        def jobs(*_a, **_k):
            raise RuntimeError("gh api GET repos/o/r/actions/runs/9/jobs: gh: Server Error (HTTP 502)")

        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(pmb, "list_runs", return_value=runs), \
                mock.patch.object(pmb, "run_jobs", side_effect=jobs):
            out = Path(tmp) / "out"
            pmb.main(["plan", "--github-output", str(out), "--summary", str(Path(tmp) / "s"), "--sha", "a" * 40])
            text = out.read_text()
        self.assertIn("suites= drill ", text)
        self.assertIn(f"base={'b' * 40}\n", text)
        self.assertEqual(pmb.fallback_base("b" * 40, runs), "")

    def test_a_probe_is_judged_against_its_known_good_commit(self) -> None:
        # A bisect probe's suite judges its reds against `good` (gallery-health's `base`): a standing red
        # there too is not the probed merge's, so the bisect hunts only the red that is new.
        for good, base in (("c" * 40, "c" * 40), ("", "")):
            # Planning also checks for reusable verdicts; keep this CLI regression offline.
            with tempfile.TemporaryDirectory() as tmp, mock.patch.object(pmb, "list_runs", return_value=[]) as runs:
                out = Path(tmp) / "out"
                pmb.main(["plan", "--github-output", str(out), "--summary", str(Path(tmp) / "s"), "--mode", "probe",
                          "--suite", "drill", "--probe-sha", "a" * 40, "--good", good])
                runs.assert_called_once()
                self.assertIn(f"base={base}\n", out.read_text())

class BisectTest(unittest.TestCase):
    def walk(self, commits: list[str], culprit: str) -> tuple[str, int]:
        """Drives next_step from the confirming probe to its end with a red from culprit on."""
        good, tip = "g", commits[-1]
        probe = pmb.Probe("s", "s / j", "j", tip, good, "", "1")
        runs = 0
        while True:
            runs += 1
            red = probe.sha != good and commits.index(probe.sha) >= commits.index(culprit)
            head = probe.bad or probe.sha
            span = commits[: commits.index(head) + 1] if probe.good == good else commits[commits.index(probe.good) + 1 : commits.index(head) + 1]
            step, value = pmb.next_step(probe, "failure" if red else "success", span)
            if step == "culprit":
                return value, runs
            self.assertEqual(step, "probe")
            probe = value

    def test_every_culprit_in_31_commits_in_seven_runs(self) -> None:
        commits = [f"c{i:02d}" for i in range(31)]
        for culprit in commits:
            found, runs = self.walk(commits, culprit)
            self.assertEqual(found, culprit)
            self.assertLessEqual(runs, 7, culprit)  # one confirming run, the good anchor, then log2(31) = 5

    def test_every_culprit_in_31_commits_in_six_runs_with_the_anchor_off(self) -> None:
        commits = [f"c{i:02d}" for i in range(31)]
        with mock.patch.dict(os.environ, {"POST_MERGE_GOOD_ANCHOR": "0"}):
            for culprit in commits:
                found, runs = self.walk(commits, culprit)
                self.assertEqual(found, culprit)
                self.assertLessEqual(runs, 6, culprit)  # one confirming run, then log2(31) = 5

    def test_one_commit_needs_no_bisect(self) -> None:
        self.assertEqual(self.walk(["c0"], "c0"), ("c0", 1))

    def test_a_red_that_does_not_repeat_is_a_flake(self) -> None:
        probe = pmb.Probe("s", "s / j", "j", "c3", "g", "", "1")
        self.assertEqual(pmb.next_step(probe, "success", ["c1", "c2", "c3"])[0], "flake")

    def test_a_probe_without_verdict_retries_then_stops(self) -> None:
        probe = pmb.Probe("s", "s / j", "j", "c1", "g", "c3", "1")
        for n in range(1, pmb.MAX_PROBE_RETRIES + 1):
            step, probe = pmb.next_step(probe, "cancelled", ["c1", "c2", "c3"])
            self.assertEqual((step, probe.tries), ("retry", n))
        self.assertEqual(pmb.next_step(probe, "", ["c1", "c2", "c3"])[0], "lost")

    def test_a_probe_judge_runs_when_its_plan_died(self) -> None:
        # Drill-8 probe run 44980687386: the plan job lost its runner and the bisect stopped with no judge.
        judge = yaml.safe_load(WORKFLOW.read_text())["jobs"]["judge"]
        self.assertIn("inputs.mode == 'probe'", judge["if"])
        self.assertIn("!cancelled()", judge["if"])

    def test_first_parent_range_on_a_real_repo(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            def g(*argv: str) -> str:
                return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *argv], cwd=tmp, check=True,
                                      capture_output=True, text=True, env=git_fixture_env.fixture_env()).stdout.strip()
            git_fixture_env.init_repo(tmp)
            shas = []
            for i in range(4):
                Path(tmp, "f").write_text(str(i))
                g("add", "f")
                g("commit", "-qm", f"c{i} (#{100 + i})")
                shas.append(g("rev-parse", "HEAD"))
            self.assertEqual(pmb.first_parent_range(shas[0], shas[3], cwd=Path(tmp)), shas[1:])
            self.assertEqual(pmb.PR_RE.search(g("log", "-1", "--format=%s")).group(1), "103")


class GoodAnchorTest(unittest.TestCase):
    """A new red's bisect probes its last green once before walking good..bad (good_anchor_on): 13 of 30 confirm
    rounds in the 24 h to 11-27 23:30Z found the parent (good itself) red too, after a walk where every probe failed."""

    span = ["c1", "c2", "c3", "c4"]

    def test_the_red_repeating_on_the_batch_commit_probes_good_next(self) -> None:
        first = pmb.Probe("s", "s / j", "j", "c4", "g", "", "1", step="build")
        step, anchor = pmb.next_step(first, "failure", self.span)
        self.assertEqual(step, "probe")
        self.assertEqual((anchor.sha, anchor.good, anchor.bad, anchor.step), ("g", "g", "c4", "build"))
        self.assertTrue(pmb.is_anchor(anchor))

    def test_good_red_too_ends_the_bisect_with_no_culprit(self) -> None:
        anchor = pmb.Probe("s", "s / j", "j", "g", "g", "c4", "1")
        self.assertEqual(pmb.next_step(anchor, "failure", self.span), ("anchored", None))

    def test_good_green_walks_the_range_as_before(self) -> None:
        anchor = pmb.Probe("s", "s / j", "j", "g", "g", "c4", "1")
        step, nxt = pmb.next_step(anchor, "success", self.span)
        self.assertEqual((step, nxt.sha, nxt.good, nxt.bad), ("probe", "c2", "g", "c4"))
        self.assertFalse(pmb.is_anchor(nxt))
        self.assertEqual(pmb.next_step(pmb.Probe("s", "s / j", "j", "g", "g", "c1", "1"), "success", ["c1"]), ("culprit", "c1"))

    def test_a_one_commit_range_and_the_off_switch_skip_the_anchor(self) -> None:
        first = pmb.Probe("s", "s / j", "j", "c1", "g", "", "1")
        self.assertEqual(pmb.next_step(first, "failure", ["c1"]), ("culprit", "c1"))
        with mock.patch.dict(os.environ, {"POST_MERGE_GOOD_ANCHOR": "0"}):
            step, nxt = pmb.next_step(pmb.Probe("s", "s / j", "j", "c4", "g", "", "1"), "failure", self.span)
        self.assertEqual((step, nxt.sha), ("probe", "c2"))

    def test_probe_refusal_takes_the_anchor_at_the_last_green(self) -> None:
        origin = {"id": 9, "path": f".github/workflows/{pmb.WORKFLOW}", "head_branch": "main", "head_sha": "c4",
                  "display_title": "batch", "event": "schedule"}
        found = [("s / j", "s", "g")]
        covered = lambda good, head: self.span
        with mock.patch.object(pmb, "is_batch", return_value=True):
            self.assertEqual(pmb.probe_refusal(pmb.Probe("s", "s / j", "j", "g", "g", "c4", "9"), "main", origin, found, covered), "")
            # Only the last green itself: another commit outside the range is still refused.
            self.assertIn("not in the commits", pmb.probe_refusal(pmb.Probe("s", "s / j", "j", "x", "x", "c4", "9"), "main", origin, found, covered))

    def test_the_judge_step_passes_the_switch(self) -> None:
        self.assertIn("POST_MERGE_GOOD_ANCHOR: ${{ vars.POST_MERGE_GOOD_ANCHOR }}", WORKFLOW.read_text())


class WiringTest(unittest.TestCase):
    """The manifest, the caller jobs and the callees agree."""

    def setUp(self) -> None:
        self.suites = pmb.load_manifest()
        self.workflow = yaml.safe_load(WORKFLOW.read_text())

    def test_each_suite_has_its_caller_job(self) -> None:
        jobs = self.workflow["jobs"]
        callers = {k for k, v in jobs.items() if "uses" in v}
        self.assertEqual(callers, set(self.suites))
        for key, suite in self.suites.items():
            job = jobs[key]
            self.assertEqual(job["uses"], f"./.github/workflows/{suite.workflow}", key)
            self.assertEqual(job["if"], f"contains(needs.plan.outputs.suites, ' {key} ')", key)
            # sha and only always; a suite may take more of plan's outputs (gallery-health's base, cmux#57172).
            self.assertEqual({k: v for k, v in job["with"].items() if k in ("sha", "only")},
                             {"sha": "${{ needs.plan.outputs.sha }}", "only": "${{ needs.plan.outputs.only }}"}, key)
            for k, v in job["with"].items():
                # A literal is the called workflow's own constant (swift-acpmux-protocol.yml's `check: acpmux`,
                # #61885 folded several Swift checks into one workflow); an expression is plan's output of its name.
                if isinstance(v, str) and "${{" not in v:
                    continue
                expected = f"${{{{ needs.plan.outputs.{k} }}}}"
                if (key, k) == (pmb.TIP_COMPILE_SUITE, "base"):
                    expected = "${{ needs.plan.outputs.tip_compile_base || needs.plan.outputs.base }}"
                self.assertEqual(v, expected, f"{key}: {k}")
            if key == "gallery-health":
                self.assertEqual(job["with"]["base"], "${{ needs.plan.outputs.base }}")
            self.assertNotIn("name", job, f"{key}: the caller job's name must be the suite key")
        self.assertEqual(set(jobs["judge"]["needs"]), {"plan", "judge-early", *self.suites})

    def test_the_table_suites_reach_every_input_of_their_job(self) -> None:
        # A suite that runs `ci/run run --job J` must start for any path a step of J reads, or a merge that
        # changes only that path never runs the step after the merge.
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import ci_steps  # noqa: PLC0415

        steps = ci_steps.load().steps.values()
        # pr-pipeline-ios also names its `ios macos` leg (ios-macos), which runs the same `--job ios` table alone.
        for key, job, ids in (("pr-pipeline-mac", "mac", {"mac"}), ("pr-pipeline-ios", "ios", {"ios", "ios-macos"})):
            with self.subTest(suite=key):
                suite = self.suites[key]
                self.assertEqual(set(suite.jobs), ids)
                want = set(ci_steps.PIPELINE_PATHS) | {f".github/workflows/{suite.workflow}"}
                want |= {p for s in steps if s.job == job for p in s.inputs}
                self.assertLessEqual(want, set(suite.paths), sorted(want - set(suite.paths)))
                text = (WORKFLOW.parent / suite.workflow).read_text()
                self.assertIn(f"ci/run run --job {job}", text)
                self.assertIn("inputs.base", text)

    def test_a_red_ios_macos_probes_that_leg_alone(self) -> None:
        suite = self.suites["pr-pipeline-ios"]
        self.assertEqual(suite.probe_only("ios macos"), "ios-macos")
        self.assertEqual(suite.probe_only("ios"), "ios")
        callee = yaml.safe_load((WORKFLOW.parent / suite.workflow).read_text())
        jobs = callee["jobs"]
        self.assertIn("inputs.only == 'ios-macos'", jobs["ios-macos"]["if"])
        for other in ("ios", "kit-sim-fleet"):
            self.assertNotIn("'ios-macos'", jobs[other]["if"], other)

    def test_each_callee_takes_sha_and_only_and_gates_its_jobs(self) -> None:
        for key, suite in self.suites.items():
            callee = yaml.safe_load((WORKFLOW.parent / suite.workflow).read_text())
            on = callee.get(True) or callee.get("on")
            inputs = on["workflow_call"]["inputs"]
            self.assertTrue({"sha", "only"} <= set(inputs), key)
            for job_id in suite.jobs:
                # A gateway job's id ends in -fleet while its manifest id does not (cmux#56548).
                callee_id = job_id if job_id in callee["jobs"] else f"{job_id}-fleet"
                gate = str(callee["jobs"][callee_id].get("if", ""))
                self.assertIn(f"inputs.only == '{job_id}'", gate, f"{key}/{job_id}")
            for job_id, job in callee["jobs"].items():
                display = job.get("name", job_id)
                if "${{" in display or f"inputs.only == '{job_id}'" not in str(job.get("if", "")):
                    continue
                # A static job with its own selector must have a manifest route from its display name.
                self.assertEqual(suite.job_id(display), job_id, f"{key}/{display}")
            self.assertIn("inputs.sha", (WORKFLOW.parent / suite.workflow).read_text(), key)

    def test_tui_spec_probes_target_each_selectable_job(self) -> None:
        suite = self.suites["cmux-tui-spec"]
        callee = yaml.safe_load((WORKFLOW.parent / suite.workflow).read_text())
        for job_id, job in callee["jobs"].items():
            if f"inputs.only == '{job_id}'" in job.get("if", ""):
                with self.subTest(job=job_id):
                    self.assertEqual(suite.probe_only(job.get("name", job_id)), job_id)

    def test_root_probe_runs_the_red_workspace_alone(self) -> None:
        """A probe of `rust-workspaces / cmux-tui/crates/cmux-app-ffi` runs only=workspace=ROOT, and rust-workspaces.yml
        plans that root alone (the detector for a red workspace's probe running all ~21: run 46200410373, 11-28)."""
        rust = self.suites["rust-workspaces"]
        self.assertEqual(rust.probe_only("cmux-tui/crates/cmux-app-ffi"), "workspace=cmux-tui/crates/cmux-app-ffi")
        self.assertEqual(rust.probe_only("cmux-tui"), "workspace=cmux-tui")
        self.assertTrue(rust.probe_only("plan (changed Cargo workspaces)").startswith(pmb.LONE_PREFIX))
        with mock.patch.dict(os.environ, {pmb.ROOT_PROBE_ENV: "0"}):
            self.assertTrue(rust.probe_only("cmux-tui/crates/cmux-app-ffi").startswith(pmb.LONE_PREFIX))
        for key, suite in self.suites.items():
            if not suite.root_probe:
                continue
            callee = yaml.safe_load((WORKFLOW.parent / suite.workflow).read_text())
            job = callee["jobs"][suite.root_probe]
            self.assertIn(f"startsWith(inputs.only, '{suite.root_probe}=')", str(job.get("if", "")), key)
            plan = "\n".join(str(step.get("run", "")) for j in callee["jobs"].values() for step in j.get("steps", []))
            self.assertIn(f'"$ONLY" == {suite.root_probe}=*', plan, key)

    def test_leg_probe_runs_the_red_leg_alone(self) -> None:
        """A probe of `Web tests (3/4)` runs only=web-tests-3, and ci-web.yml's matrix holds that one shard for it (the
        detector for a matrix probe running every leg: 943 runner-min of probes on 11-28, mostly web shards unread)."""
        web = self.suites["web"]
        self.assertEqual(web.probe_only("Web tests (3/4)"), "web-tests-3")
        self.assertEqual(web.probe_only("web-typecheck"), "web-typecheck")
        with mock.patch.dict(os.environ, {pmb.LEG_PROBE_ENV: "0"}):
            self.assertEqual(web.probe_only("Web tests (3/4)"), "web-tests")
        for key, suite in self.suites.items():
            callee = yaml.safe_load((WORKFLOW.parent / suite.workflow).read_text())
            for job_id in suite.leg_probes:
                job = callee["jobs"][job_id]
                self.assertIn(f"startsWith(inputs.only, '{job_id}-')", str(job.get("if", "")), f"{key}/{job_id}")
                legs = str(job["strategy"]["matrix"]["shard"])
                for n in range(1, 5):
                    self.assertIn(f"inputs.only == '{job_id}-{n}'", legs, f"{key}/{job_id}-{n}")

    def test_every_web_probe_job_is_gated_on_only(self) -> None:
        """webviews-typecheck ran on every web probe whatever job it bisected (run 46207347316)."""
        callee = yaml.safe_load((WORKFLOW.parent / "ci-web.yml").read_text())
        self.assertIn("inputs.only == 'webviews-typecheck'", str(callee["jobs"]["webviews-typecheck"]["if"]))

    def test_a_hung_checkout_is_bounded_and_tried_once_more(self) -> None:
        """A fetch that hangs must not take the job's whole budget and its verdict with it (plan job
        137288423007 and judge job 137302455752, 2026-11-22: cancelled in "Fetching the repository")."""
        for key in ("plan", "judge-early", "judge", "revert"):
            job = self.workflow["jobs"][key]
            steps = [s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@")]
            self.assertEqual(len(steps), 2, f"{key}: one checkout and one retry")
            first, again = steps
            self.assertTrue(first.get("continue-on-error"), key)
            self.assertEqual(again.get("if"), f"steps.{first.get('id')}.outcome != 'success'", key)
            self.assertEqual(first["with"], again["with"], key)
            self.assertEqual(first["uses"], again["uses"], key)
            bound = first.get("timeout-minutes", 0) + again.get("timeout-minutes", 0)
            self.assertTrue(0 < first.get("timeout-minutes", 0) and 0 < again.get("timeout-minutes", 0), key)
            history = next(s for s in job["steps"] if s.get("name") == "Fetch this ref's history")
            self.assertGreater(job["steps"].index(history), job["steps"].index(again), key)
            bound += history["timeout-minutes"]
            self.assertLess(bound, job["timeout-minutes"], f"{key}: every try fits inside the job's budget")
            # Only this ref: fetch-depth 0 fetches every branch of the repository, which is what hung.
            self.assertNotIn("fetch-depth", first["with"], key)
            self.assertIn('origin "$(git rev-parse HEAD)"', history["run"], key)
            self.assertIn("--unshallow", history["run"], key)


class GuardTest(unittest.TestCase):
    """A probe's inputs are checked against the batch run that found the red; a teammate's culprit gets a held revert."""

    COMMITS = ["c1", "c2", "c3", "c4"]
    ORIGIN = {"id": 50, "display_title": "batch schedule", "path": ".github/workflows/cmux-next-post-merge.yml", "head_branch": "feat-cmux-next", "head_sha": "c4"}
    FOUND = [("s / j", "s", "g")]

    def refusal(self, probe, origin=ORIGIN, found=FOUND) -> str:
        return pmb.probe_refusal(probe, "feat-cmux-next", origin, found, lambda good, head: self.COMMITS if (good, head) == ("g", "c4") else [])

    def test_the_bisect_the_batch_started_passes(self) -> None:
        self.assertEqual(self.refusal(pmb.Probe("s", "s / j", "j", "c4", "g", "", "50")), "")
        self.assertEqual(self.refusal(pmb.Probe("s", "s / j", "j", "c2", "g", "c4", "50")), "")
        self.assertEqual(self.refusal(pmb.Probe("s", "s / j", "j", "c3", "c2", "c4", "50")), "")

    def test_a_forged_range_is_refused(self) -> None:
        # bad=X, good=X^ naming any X: X is not in the batch's covered commits.
        self.assertIn("sha", self.refusal(pmb.Probe("s", "s / j", "j", "x", "x0", "x", "50")))
        self.assertIn("bad", self.refusal(pmb.Probe("s", "s / j", "j", "c2", "g", "x", "50")))
        self.assertIn("good", self.refusal(pmb.Probe("s", "s / j", "j", "c3", "x0", "c4", "50")))
        self.assertIn("confirming", self.refusal(pmb.Probe("s", "s / j", "j", "c2", "g", "", "50")))

    def test_a_job_that_was_not_a_new_red_is_refused(self) -> None:
        self.assertIn("not a new red", self.refusal(pmb.Probe("s", "s / k", "k", "c4", "g", "", "50")))
        self.assertIn("not a new red", self.refusal(pmb.Probe("s", "s / j", "j", "c4", "g", "", "50"), found=[]))

    def test_an_origin_that_is_not_our_batch_run_is_refused(self) -> None:
        probe = pmb.Probe("s", "s / j", "j", "c4", "g", "", "50")
        self.assertIn("unreadable", self.refusal(probe, origin=None))
        for change in ({"display_title": "probe s j at c4"}, {"path": ".github/workflows/other.yml"}, {"head_branch": "lane/x"}):
            self.assertIn("not a batch run", self.refusal(probe, origin={**self.ORIGIN, **change}))

    def test_a_teammates_culprit_is_held(self) -> None:
        self.assertEqual(pmb.merged_by_teammate("o/r", "7", api=lambda path: {"user": {"login": "lawrencecchen"}}), "lawrencecchen")
        self.assertEqual(pmb.merged_by_teammate("o/r", "7", api=lambda path: {"user": {"login": "some-agent"}}), "")
        self.assertEqual(pmb.merged_by_teammate("o/r", "", api=lambda path: 1 / 0), "")

        def unreadable(path):
            raise RuntimeError("gh api: 403")

        self.assertTrue(pmb.merged_by_teammate("o/r", "7", api=unreadable))
        self.assertTrue(pmb.TEAMMATE_HOLD.format(login="x").startswith("HOLD: "))

    def test_an_agents_revert_is_handed_to_autoland_and_a_teammates_is_not(self) -> None:
        # Goal base-batch-reverts-culprit: "reverts it with no person". The label is next_autoland's hand-off.
        calls = []
        line = pmb.hand_off("o/r", 12, "", api=lambda path, **kw: calls.append((path, kw)))
        self.assertEqual(calls, [("repos/o/r/issues/12/labels", {"method": "POST", "fields": {"labels": ["ready-to-land", "nightly-blocker"]}})])
        self.assertIn("ready-to-land", line)
        calls.clear()
        self.assertIn("Held for lucasr1b", pmb.hand_off("o/r", 12, "lucasr1b", api=lambda path, **kw: calls.append(path)))
        self.assertEqual(calls, [])

        def refused(path, **kw):
            raise RuntimeError("gh api: 403")

        self.assertIn("normal landing", pmb.hand_off("o/r", 12, "", api=refused))

    def test_a_revert_owns_its_takeback_so_risk_evidence_passes(self) -> None:
        # All 8 batch reverts and swap-outs of 11-22..27 went red on risk evidence ("takes back a recent change") and never merged.
        import importlib.util
        spec = importlib.util.spec_from_file_location("risk_tier", pmb.ROOT / "scripts" / "ci" / "risk_tier.py")
        rt = importlib.util.module_from_spec(spec)
        sys.modules.setdefault("risk_tier", rt)
        spec.loader.exec_module(rt)
        for piece in ("", "cmux-tui/crates/acpmux"):
            body = "\n\n".join(["Reverts #57280.", *pmb.takes_back_line("57280", "web / Web tests 1/2", "feat-cmux-next", piece)])
            self.assertEqual(rt.unowned_takebacks(body, [57280]), [])
        self.assertEqual(pmb.takes_back_line("", "j", "b"), [])
        self.assertEqual(rt.unowned_takebacks("Reverts #57280.", [57280]), [57280])

    def _conflict_api(self, tip_conclusion: str, comments=()):
        calls = []
        job = "web / Web tests 1/2"

        def api(path, **kw):
            calls.append((path, kw))
            if "/workflows/" in path:
                return {"workflow_runs": [
                    {"id": 90, "display_title": "batch next", "status": "completed", "head_sha": "b" * 40, "created_at": "2"},
                    {"id": 50, "display_title": "batch next", "status": "completed", "head_sha": "a" * 40, "created_at": "1"},
                ]}
            if path.startswith("repos/o/r/actions/runs/90/jobs"):
                return {"jobs": [{"name": job, "status": "completed", "conclusion": tip_conclusion}]}
            if path.endswith("/comments?per_page=100"):
                return list(comments)
            if kw.get("method") == "POST":
                return {"html_url": "https://x/c/1"}
            return {}

        args = Namespace(repo="o/r", branch="feat-cmux-next", origin="60", job=job, manifest=str(pmb.MANIFEST), good="c" * 40,
                         server_url="https://github.com", run_id="70", dry_run=False)
        return api, calls, args

    def test_a_conflicted_revert_already_fixed_forward_stops_quietly(self) -> None:
        # Goal base-batch-reverts-culprit: b672c956's revert conflicted because #59537 had fixed it forward.
        api, calls, args = self._conflict_api("success")
        line = pmb.revert_conflict(args, "d" * 40, "123", [], api=api)
        self.assertIn("fixed forward, nothing to revert", line)
        self.assertFalse([c for c in calls if c[1].get("method") == "POST"])

    def test_a_conflicted_revert_still_red_tells_the_culprits_pr_once(self) -> None:
        api, calls, args = self._conflict_api("failure")
        # Fleet source bundles and shallow checkouts need not contain a parent.
        culprit = "d" * 40
        with mock.patch.object(pmb, "git", return_value="abc1234 Fix forward\n") as history:
            line = pmb.revert_conflict(args, culprit, "123", ["scripts/ci/post_merge_batch.py"], api=api)
        history.assert_called_once_with("log", "--format=%h %s", f"{culprit}..HEAD", "--", "scripts/ci/post_merge_batch.py")
        posts = [c for c in calls if c[1].get("method") == "POST"]
        self.assertEqual([p[0] for p in posts], ["repos/o/r/issues/123/comments"])
        body = posts[0][1]["fields"]["body"]
        self.assertIn(pmb.CONFLICT_MARK.format(culprit=culprit, job=args.job), body)
        self.assertIn("`web / Web tests 1/2`", body)
        self.assertIn("abc1234 Fix forward", body)
        self.assertIn("told #123's owner", line)
        mark = pmb.CONFLICT_MARK.format(culprit=culprit, job=args.job)
        api, calls, args = self._conflict_api("failure", comments=[{"body": mark}])
        self.assertIn("already told", pmb.revert_conflict(args, culprit, "123", [], api=api))
        self.assertFalse([c for c in calls if c[1].get("method") == "POST"])


class PushTest(unittest.TestCase):
    """GitHub's workflow-scope check timing out is retried; any other refusal is not."""

    def pusher(self, errors):
        calls = []

        def run(*argv):
            calls.append(argv)
            if errors:
                raise RuntimeError(errors.pop(0))
            return ""

        return run, calls

    def test_a_timed_out_workflow_check_is_retried(self) -> None:
        run, calls = self.pusher(["! [remote rejected] HEAD -> x (Unable to determine if workflow can be created or updated due to timeout; `workflows` scope may be required.)"] * 2)
        waits = []
        pmb.push_branch("u", "HEAD:refs/heads/x", run=run, sleep=waits.append)
        self.assertEqual((len(calls), waits), (3, [15, 45]))

    def test_other_refusals_and_a_lasting_timeout_raise(self) -> None:
        run, calls = self.pusher(["! [remote rejected] (protected branch)"])
        with self.assertRaises(RuntimeError):
            pmb.push_branch("u", "r", run=run, sleep=lambda s: None)
        self.assertEqual(len(calls), 1)
        run, calls = self.pusher(["due to timeout"] * 9)
        with self.assertRaises(RuntimeError):
            pmb.push_branch("u", "r", run=run, sleep=lambda s: None)
        self.assertEqual(len(calls), 4)


class StartBranchTest(unittest.TestCase):
    """The revert branch is created by API at the tip; one left by an earlier try is reused."""

    def test_creates_the_ref_at_the_tip(self) -> None:
        calls = []
        pmb.start_branch("o/r", "revert/x", "abc", api=lambda path, **kw: calls.append((path, kw)))
        with mock.patch.dict(os.environ, {"PUSH_TOKEN": "push", "GH_TOKEN": "job"}):
            pmb.start_branch("o/r", "revert/y", "abc", api=lambda path, **kw: calls.append((path, kw)))
        self.assertEqual(calls[0][0], "repos/o/r/git/refs")
        self.assertEqual(calls[0][1]["fields"], {"ref": "refs/heads/revert/x", "sha": "abc"})
        self.assertEqual(calls[1][1]["tokens"], ["push"])

    def test_an_existing_branch_is_reused_and_other_errors_raise(self) -> None:
        def exists(path, **kw):
            raise RuntimeError("gh api POST repos/o/r/git/refs: Reference already exists (HTTP 422)")

        pmb.start_branch("o/r", "revert/x", "abc", api=exists)

        def denied(path, **kw):
            raise RuntimeError("gh api POST repos/o/r/git/refs: Resource not accessible by integration (HTTP 403)")

        with self.assertRaises(RuntimeError):
            pmb.start_branch("o/r", "revert/x", "abc", api=denied, sleep=lambda s: None)

    def test_a_github_5xx_is_retried_then_raises(self) -> None:
        tries, waits = [], []

        def flaky(path, **kw):
            tries.append(1)
            if len(tries) < 2:
                raise RuntimeError("gh api POST repos/o/r/git/refs: gh: Server Error (HTTP 502)")

        pmb.start_branch("o/r", "revert/x", "abc", api=flaky, sleep=waits.append)
        self.assertEqual((len(tries), waits), (2, [15]))

        def down(path, **kw):
            raise RuntimeError("gh: Server Error (HTTP 502)")

        with self.assertRaises(RuntimeError):
            pmb.start_branch("o/r", "revert/x", "abc", api=down, sleep=lambda s: None)


class PushTokenTest(unittest.TestCase):
    """The swap-out, probe or revert branch is created and pushed with the workflows-write token when the job has one
    (a ref at a feat-cmux-next commit needs it, drill 9); else with the contents-write token, and a diff that
    touches .github/workflows/** then stops with the command and the issue to fix it, never a skip.
    The routing App had no Workflows permission, so a combined contents+workflows mint failed every revert job
    (run 45021631601, hq#18499)."""

    ENV = {"PUSH_TOKEN": "contents", "WORKFLOWS_TOKEN": "workflows", "GH_TOKEN": "job"}

    def test_any_diff_takes_the_workflows_token_when_minted(self) -> None:
        # A ref at a feat-cmux-next commit needs workflows write whatever the diff: drill 9 run 45096141472 got
        # HTTP 403 creating its piece probe branch with the contents token.
        with mock.patch.dict(os.environ, self.ENV):
            self.assertEqual(pmb.push_token([".github/post-merge-drill-red", "webviews/src/pages/a.tsx"]), "workflows")
            self.assertEqual(pmb.push_token([]), "workflows")

    def test_a_diff_with_no_workflow_file_falls_back_to_the_contents_token(self) -> None:
        with mock.patch.dict(os.environ, {"PUSH_TOKEN": "contents", "GH_TOKEN": "job"}, clear=True):
            self.assertEqual(pmb.push_token([".github/post-merge-drill-red", "webviews/src/pages/a.tsx"]), "contents")
            self.assertEqual(pmb.push_token([]), "contents")
        with mock.patch.dict(os.environ, {"GH_TOKEN": "job"}, clear=True):
            self.assertEqual(pmb.push_token(["a.txt"]), "job")

    def test_a_workflow_file_takes_the_workflows_token(self) -> None:
        with mock.patch.dict(os.environ, self.ENV):
            self.assertEqual(pmb.push_token(["a.txt", ".github/workflows/x.yml"]), "workflows")

    def test_a_workflow_file_with_no_workflows_token_stops_with_the_fix(self) -> None:
        with mock.patch.dict(os.environ, {"PUSH_TOKEN": "contents", "GH_TOKEN": "job"}, clear=True):
            with self.assertRaises(pmb.WorkflowsTokenMissing) as caught:
                pmb.push_token([".github/workflows/x.yml"], command="git push origin abc:refs/heads/swapout/x")
        text = str(caught.exception)
        self.assertIn("hq#18499", text)
        self.assertIn(".github/workflows/x.yml", text)
        self.assertIn("git push origin abc:refs/heads/swapout/x", text)

    def test_the_push_url_takes_the_chosen_token(self) -> None:
        self.assertEqual(pmb.push_url("https://x-access-token:{token}@github.com/o/r.git", "t"), "https://x-access-token:t@github.com/o/r.git")
        self.assertEqual(pmb.push_url("origin", "t"), "origin")

    def test_start_branch_uses_the_token_it_is_given(self) -> None:
        calls = []
        pmb.start_branch("o/r", "swapout/x", "abc", api=lambda path, **kw: calls.append(kw), token="contents")
        self.assertEqual(calls[0]["tokens"], ["contents"])

    def test_the_workflow_mints_contents_and_workflows_tokens_apart(self) -> None:
        steps = {s.get("id"): s for s in yaml.safe_load(WORKFLOW.read_text())["jobs"]["revert"]["steps"] if s.get("id")}
        push, wf = steps["push-token"], steps["workflows-token"]
        self.assertEqual(push["with"].get("permission-contents"), "write")
        self.assertNotIn("permission-workflows", push["with"])
        self.assertEqual(wf["with"].get("permission-workflows"), "write")
        self.assertTrue(wf.get("continue-on-error"))
        run = next(s for s in yaml.safe_load(WORKFLOW.read_text())["jobs"]["revert"]["steps"] if "post_merge_batch.py revert" in str(s.get("run")))
        self.assertIn("steps.workflows-token.outputs.token", run["env"]["WORKFLOWS_TOKEN"])
        self.assertIn("{token}", run["run"])

class DispatchProbeRetryTests(unittest.TestCase):
    probe = pmb.Probe("web", "web / Web tests (2/4)", "web-tests", "f" * 40, "a" * 40, "b" * 40, "1")
    title = f"probe web web-tests at {'f' * 40}"

    def fake(self, answers: list, listed: list[dict] | None = None):
        calls: list[str] = []

        def api(path, method="GET", **_):
            calls.append(method)
            if method == "GET":
                return {"workflow_runs": listed or []}
            answer = answers.pop(0)
            if answer:
                raise RuntimeError(f"gh api POST {path}: {answer}")
            return None
        return api, calls

    def test_a_5xx_is_retried_until_the_dispatch_goes_through(self) -> None:
        api, calls = self.fake(["gh: Failed to run workflow dispatch (HTTP 500)", "gh: Server Error (HTTP 502)", None])
        waits: list[float] = []
        with unittest.mock.patch("sys.stderr"):
            pmb.dispatch_probe("o/r", "feat-cmux-next", self.probe, api=api, sleep=waits.append)
        self.assertEqual((calls, waits), (["POST", "GET", "POST", "GET", "POST"], [15, 45]))

    def test_a_5xx_whose_run_started_is_not_dispatched_again(self) -> None:
        api, calls = self.fake(["gh: Server Error (HTTP 502)"], listed=[{"display_title": self.title, "status": "queued"}])
        with unittest.mock.patch("sys.stderr"):
            pmb.dispatch_probe("o/r", "feat-cmux-next", self.probe, api=api, sleep=lambda s: None)
        self.assertEqual(calls, ["POST", "GET"])

    def test_other_errors_and_a_lasting_5xx_raise(self) -> None:
        api, calls = self.fake(["gh: Not Found (HTTP 404)"])
        with self.assertRaises(RuntimeError):
            pmb.dispatch_probe("o/r", "feat-cmux-next", self.probe, api=api, sleep=lambda s: None)
        self.assertEqual(calls, ["POST"])
        api, calls = self.fake(["gh: Server Error (HTTP 502)"] * 3)
        with self.assertRaises(RuntimeError), unittest.mock.patch("sys.stderr"):
            pmb.dispatch_probe("o/r", "feat-cmux-next", self.probe, api=api, sleep=lambda s: None)
        self.assertEqual(calls.count("POST"), 3)


class DispatchBudgetTests(unittest.TestCase):
    def test_dispatch_with_job_quota_spent(self) -> None:
        jobs = yaml.safe_load(WORKFLOW.read_text())["jobs"]
        dispatches = (
            ("judge-early", "post_merge_batch.py judge", "probe"),
            ("judge", "post_merge_batch.py judge", "probe"),
            ("judge", "post_merge_batch.py tick", "batch"),
            ("revert", "post_merge_batch.py revert", "probe"),
        )
        for job, command, mode in dispatches:
            with self.subTest(job=job, mode=mode):
                steps = jobs[job]["steps"]
                dispatch = next(step for step in steps if command in step.get("run", ""))
                mint = next((step for step in steps if step.get("id") == "dispatch-token"), {})
                tokens = {
                    "${{ github.token }}": "job",
                    "${{ steps.app-token.outputs.token || github.token }}": "revert",
                    "${{ steps.dispatch-token.outputs.token || github.token }}": "app" if mint else "job",
                }
                env = {name: tokens[expr] for name, expr in dispatch["env"].items()
                       if name in {"DISPATCH_TOKEN", "GH_TOKEN"}}
                sent: list[str] = []

                def run_api(argv, *, env, **_):
                    self.assertEqual(argv[2:5], ["-X", "POST", f"repos/o/r/actions/workflows/{pmb.WORKFLOW}/dispatches"])
                    token = env["GH_TOKEN"]
                    sent.append(token)
                    if token == "job":
                        return subprocess.CompletedProcess(argv, 1, "", "API rate limit exceeded for installation")
                    return subprocess.CompletedProcess(argv, 0, "", "")

                def api(*args, **kwargs):
                    return pmb.gh_api(*args, **kwargs, run=run_api, clock=lambda: 1000.0, reset_at=lambda: 1400.0)

                with mock.patch.dict(os.environ, env, clear=True), \
                        mock.patch.dict(pmb.API_WAIT_BUDGET, seconds=900), \
                        mock.patch.dict(pmb.JUDGE_DEFER, seconds=180):
                    if mode == "probe":
                        pmb.dispatch_probe("o/r", "feat-cmux-next", DispatchProbeRetryTests.probe, api=api)
                    else:
                        api(f"repos/o/r/actions/workflows/{pmb.WORKFLOW}/dispatches", method="POST")
                self.assertEqual(sent, ["app"])
                self.assertEqual(mint["with"]["repositories"], "${{ github.event.repository.name }}")
                self.assertEqual({key: value for key, value in mint["with"].items() if key.startswith("permission-")},
                                 {"permission-actions": "write"})
                self.assertIn("github.ref_name == 'feat-cmux-next'", mint["if"])
                self.assertTrue(mint["continue-on-error"])


class EarlyJudgeTest(unittest.TestCase):
    """cmux#71098: a red's range was named a median 7.1 h after its culprit landed, 2.1 h of it the batch waiting on
    pr-pipeline-linux before its judge started. judge-early judges the fast suites as they end and starts their bisects."""

    def setUp(self) -> None:
        self.workflow = yaml.safe_load(WORKFLOW.read_text())
        self.jobs = self.workflow["jobs"]
        self.early = self.workflow["env"]["POST_MERGE_EARLY_SUITES"].split(",")

    def test_the_filter_keeps_only_and_drops_skip(self) -> None:
        verdicts = {"web / lint": ("web", "failure"), "pr-pipeline-linux / linux": ("pr-pipeline-linux", "failure"),
                    "tooling-tests / t": ("tooling-tests", "success")}
        self.assertEqual(pmb.judged_suites(verdicts), verdicts)
        self.assertEqual(set(pmb.judged_suites(verdicts, only="web, tooling-tests")), {"web / lint", "tooling-tests / t"})
        self.assertEqual(set(pmb.judged_suites(verdicts, skip="web,tooling-tests")), {"pr-pipeline-linux / linux"})

    def judge(self, **filters) -> dict:
        args = Namespace(mode="batch", manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id="70",
                         sha="f" * 40, reds_dir="", dry_run=True, summary=None, github_output=None, **filters)
        jobs = [{"name": "web / lint", "status": "completed", "conclusion": "failure"},
                {"name": "pr-pipeline-linux / linux", "status": "completed", "conclusion": "failure"}]
        seen: dict = {}

        def new_reds(sha, verdicts, *a, **k):
            seen["new"] = dict(verdicts)
            return [], []

        def stuck_reds(sha, verdicts, *a, **k):
            seen["stuck"] = dict(verdicts)
            return []

        with mock.patch.object(pmb, "run_jobs", return_value=jobs), mock.patch.object(pmb, "list_runs", return_value=[]), \
                mock.patch.object(pmb, "failing_steps", return_value={}), mock.patch.object(pmb, "new_reds", new_reds), \
                mock.patch.object(pmb, "with_deeper_runs", return_value=[]), mock.patch.object(pmb, "stuck_reds", stuck_reds), \
                mock.patch("sys.stderr"):
            self.assertEqual(pmb.cmd_judge(args), 0)
        self.assertEqual(seen["new"], seen["stuck"])
        return seen["new"]

    def test_the_early_and_final_judges_split_the_reds_between_them(self) -> None:
        early = ",".join(self.early)
        self.assertEqual(set(self.judge(suites=early, skip_suites="")), {"web / lint"})
        self.assertEqual(set(self.judge(suites="", skip_suites=early)), {"pr-pipeline-linux / linux"})
        # judge-early failed or was skipped: the final judge reads every suite, as before.
        self.assertEqual(set(self.judge(suites="", skip_suites="")), {"web / lint", "pr-pipeline-linux / linux"})

    def test_the_cli_takes_both_lists(self) -> None:
        with mock.patch.object(pmb, "cmd_judge", return_value=0) as judge:
            pmb.main(["judge", "--run-id", "1", "--suites", "web", "--skip-suites", "drill"])
        self.assertEqual((judge.call_args.args[0].suites, judge.call_args.args[0].skip_suites), ("web", "drill"))

    def test_judge_early_needs_exactly_its_suites_and_judges_only_those(self) -> None:
        suites = pmb.load_manifest()
        self.assertLessEqual(set(self.early), set(suites))
        self.assertNotIn("pr-pipeline-linux", self.early)
        job = self.jobs["judge-early"]
        self.assertEqual(set(job["needs"]), {"plan", *self.early})
        run = next(st for st in job["steps"] if st.get("id") == "judge")["run"]
        self.assertIn('--suites "$POST_MERGE_EARLY_SUITES"', run)
        self.assertIn("inputs.mode != 'probe'", job["if"])
        # Off unless the variable is '1': the bare `vars.POST_MERGE_EARLY_JUDGE != '0'` it shipped with (#71327)
        # read the unset variable as 0, so it never ran; this keeps that, opt-in, without the bare-zero read
        # (tests/test_ci_ios_fast_verdict.py test_no_new_switch_reads_unset_as_zero).
        self.assertIn("format('{0}', vars.POST_MERGE_EARLY_JUDGE) == '1'", job["if"])
        self.assertIn("!cancelled()", job["if"])

    def test_the_final_judge_skips_them_only_after_judge_early_succeeded(self) -> None:
        job = self.jobs["judge"]
        self.assertIn("judge-early", job["needs"])
        step = next(st for st in job["steps"] if st.get("id") == "judge")
        self.assertEqual(step["env"]["SKIP_SUITES"],
                         "${{ inputs.mode != 'probe' && needs.judge-early.result == 'success' && env.POST_MERGE_EARLY_SUITES || '' }}")
        self.assertIn('--skip-suites "$SKIP_SUITES"', step["run"])
        # judge-early's own verdict never gates the final one: it still runs when judge-early failed.
        self.assertNotIn("judge-early", job["if"])

    def test_only_the_final_judge_ticks_defers_and_counts_as_judged(self) -> None:
        early = self.jobs["judge-early"]
        self.assertNotIn("name", early)
        text = str(early["steps"])
        self.assertNotIn("post_merge_batch.py tick", text)
        self.assertNotIn("post-merge-judge-deferred", text)
        self.assertNotIn("outputs", early)
        self.assertNotIn("judge-early", str(self.jobs["revert"].get("needs")))


class JudgeEarlierRunUnreadableTest(unittest.TestCase):
    """Batch 46199718366's judge died on one earlier run's jobs read (HTTP 502, then a dropped stream) and judged nothing."""

    def judge(self, bad: int):
        args = Namespace(mode="batch", manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id="70",
                         sha="f" * 40, reds_dir="", dry_run=True, summary=None, github_output=None)
        seen: list = []

        def run_jobs(repo, rid, api=None):
            if int(rid) == bad:
                raise RuntimeError(f"gh api GET repos/o/r/actions/runs/{rid}/jobs: stream error: stream ID 1; CANCEL; received from peer")
            return []

        def new_reds(sha, verdicts, runs, jobs_of, *a, **k):
            seen.append(jobs_of(60))
            return [], []

        with mock.patch.object(pmb, "run_jobs", run_jobs), mock.patch.object(pmb, "list_runs", return_value=[]), \
                mock.patch.object(pmb, "new_reds", new_reds), mock.patch.object(pmb, "stuck_reds", return_value=[]), \
                mock.patch.object(pmb, "red_states", return_value=""), mock.patch("sys.stderr"):
            return pmb.cmd_judge(args), seen

    def test_an_unreadable_earlier_run_reads_as_unjudged(self) -> None:
        code, seen = self.judge(60)
        self.assertEqual(code, 0)
        self.assertEqual(seen, [({}, False)])

    def test_an_unreadable_own_run_still_fails_the_judge(self) -> None:
        with self.assertRaises(RuntimeError):
            self.judge(70)

    def test_a_dropped_stream_is_a_transient_read(self) -> None:
        self.assertTrue(pmb.TRANSIENT_READ.search("gh api GET x: stream error: stream ID 1; CANCEL; received from peer"))


class JudgeOriginUnreadableTest(unittest.TestCase):
    def judge(self, tries: int):
        args = Namespace(mode=pmb.PROBE, manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id="70",
                         sha="f" * 40, suite="web", job="web / Web tests (2/4)", only="web-tests", probe_sha="f" * 40,
                         good="a" * 40, bad="b" * 40, origin="60", tries=str(tries), pieces="", dry_run=False,
                         summary=None, github_output=None)
        sent: list = []

        def gh_api(path, *a, **k):
            raise RuntimeError(f"gh api {path}: API rate limit exceeded (HTTP 403)")

        with mock.patch.object(pmb, "run_jobs", return_value=[]), mock.patch.object(pmb, "gh_api", gh_api), \
                mock.patch.object(pmb, "dispatch_probe", lambda repo, branch, probe: sent.append(probe)), \
                mock.patch.object(pmb, "first_parent_range", return_value=[]):
            return pmb.cmd_judge(args), sent

    def test_an_unreadable_origin_runs_the_same_probe_again(self) -> None:
        code, sent = self.judge(0)
        self.assertEqual(code, 0)
        self.assertEqual([(p.sha, p.good, p.bad, p.origin, p.tries) for p in sent], [("f" * 40, "a" * 40, "b" * 40, "60", 1)])

    def test_an_origin_unreadable_past_the_retries_is_refused(self) -> None:
        code, sent = self.judge(pmb.MAX_PROBE_RETRIES)
        self.assertEqual((code, sent), (1, []))

    def test_an_unreadable_origin_with_a_verdict_judges_again_without_rendering(self) -> None:
        # Probe run 45955682014 (gallery-health at 72157adeb82, 11-27) had its verdict, could not read its origin,
        # and its retry 45961171063 rendered all 21 legs again. Its retry now reuses run 70's verdict.
        args = Namespace(mode=pmb.PROBE, manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id="70",
                         sha="f" * 40, suite="web", job="web / Web tests (2/4)", only="web-tests", probe_sha="f" * 40,
                         good="a" * 40, bad="b" * 40, origin="60", tries="0", pieces="", dry_run=False,
                         summary=None, github_output=None)
        sent: list = []

        def gh_api(path, *a, **k):
            raise RuntimeError(f"gh api {path}: API rate limit exceeded (HTTP 403)")

        jobs = [{"name": "web / Web tests (2/4)", "status": "completed", "conclusion": "failure"}]
        with mock.patch.object(pmb, "run_jobs", return_value=jobs), mock.patch.object(pmb, "gh_api", gh_api), \
                mock.patch.object(pmb, "dispatch_probe", lambda repo, branch, probe: sent.append(probe)), \
                mock.patch.object(pmb, "first_parent_range", return_value=[]):
            self.assertEqual(pmb.cmd_judge(args), 0)
        self.assertEqual([(p.sha, p.tries, p.reuse, p.inputs()["reuse"]) for p in sent], [("f" * 40, 1, "70", "70")])


class ReuseVerdictTest(unittest.TestCase):
    """A probe of a commit whose same probe already gave a verdict reads that verdict instead of running the suite."""
    job = "web / Web tests (2/4)"

    def plan(self, earlier: list[dict], **over):
        fields = dict(mode=pmb.PROBE, manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", sha="0" * 40,
                      suite="web", job=self.job, only="web-tests", probe_sha="e" * 40, good="a" * 40, pieces="",
                      confirm="", reuse="", summary=None)
        fields.update(over)
        out: dict = {}
        runs = [{"id": 100 + n, "status": r.get("status", "completed"), "display_title": f"{pmb.PROBE} web web-tests at {'e' * 40}"}
                for n, r in enumerate(earlier)]
        jobs = {100 + n: [{"name": self.job, "status": "completed", "conclusion": r["conclusion"]}] for n, r in enumerate(earlier)}
        with mock.patch.object(pmb, "list_runs", return_value=runs), \
                mock.patch.object(pmb, "run_jobs", lambda repo, rid: jobs.get(int(rid), [])), \
                mock.patch.object(pmb, "write_outputs", lambda path, values: out.update(values)):
            self.assertEqual(pmb.cmd_plan(Namespace(github_output=None, **fields)), 0)
        return out

    def test_a_known_verdict_is_reused_and_no_suite_runs(self) -> None:
        out = self.plan([{"conclusion": "failure"}])
        self.assertEqual((out["suites"].strip(), out["reuse"]), ("", "100"))

    def test_no_earlier_verdict_runs_the_suite(self) -> None:
        for earlier in ([], [{"conclusion": "cancelled"}], [{"conclusion": "failure", "status": "in_progress"}]):
            out = self.plan(earlier)
            self.assertEqual((out["suites"], out["reuse"]), (" web ", ""), earlier)

    def test_a_confirm_run_renders_again(self) -> None:
        out = self.plan([{"conclusion": "failure"}], confirm="red-1")
        self.assertEqual((out["suites"], out["reuse"]), (" web ", ""))

    def test_the_dispatch_named_run_wins(self) -> None:
        out = self.plan([], reuse="77")
        self.assertEqual((out["suites"].strip(), out["reuse"]), ("", "77"))

    def test_unreadable_earlier_runs_run_the_suite(self) -> None:
        out: dict = {}
        args = Namespace(mode=pmb.PROBE, manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", sha="0" * 40,
                         suite="web", job=self.job, only="web-tests", probe_sha="e" * 40, good="a" * 40, pieces="",
                         confirm="", reuse="", summary=None, github_output=None)
        with mock.patch.object(pmb, "list_runs", side_effect=RuntimeError("rate limited")), mock.patch("sys.stderr"), \
                mock.patch.object(pmb, "write_outputs", lambda path, values: out.update(values)):
            pmb.cmd_plan(args)
        self.assertEqual(out["suites"], " web ")

    def test_the_judge_reads_the_reused_runs_jobs(self) -> None:
        read: list[int] = []

        def run_jobs(repo, rid, api=None):
            read.append(int(rid))
            return [{"name": self.job, "status": "completed", "conclusion": "failure"}] if int(rid) == 100 else []

        args = Namespace(mode=pmb.PROBE, manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id="70",
                         sha="e" * 40, suite="web", job=self.job, only="web-tests", probe_sha="e" * 40, good="a" * 40,
                         bad="i" * 40, origin="60", tries="0", pieces="", confirm="", reuse="100", dry_run=True,
                         summary=None, github_output=None)
        out: dict = {}
        with mock.patch.object(pmb, "run_jobs", run_jobs), mock.patch.object(pmb, "gh_api", lambda *a, **k: {"id": 60}), \
                mock.patch.object(pmb, "list_runs", return_value=[]), mock.patch.object(pmb, "probe_refusal", return_value=""), \
                mock.patch.object(pmb, "suite_verdicts", lambda js, suites: {j["name"]: ("web", j["conclusion"]) for j in js}), \
                mock.patch.object(pmb, "write_outputs", lambda path, values: out.update(values)), \
                mock.patch.object(pmb, "first_parent_range", return_value=[c * 40 for c in "abcdefghi"]):
            self.assertEqual(pmb.cmd_judge(args), 0)
        self.assertEqual(read[0], 100)
        self.assertNotIn(70, read)


class JudgeProbeReadsItsOwnJobTest(unittest.TestCase):
    def test_the_origin_check_walks_back_only_to_the_probe_jobs_green(self) -> None:
        probe_job, other = "web / Web tests (2/4)", "web / web-typecheck"
        batch = lambda rid, sha: {"id": rid, "status": "completed", "head_sha": sha * 40, "display_title": f"{pmb.BATCH} at {sha * 40}"}
        runs = [batch(50, "5"), batch(40, "4"), batch(30, "3")]
        judge = {"name": "judge", "status": "completed", "conclusion": "success"}
        jobs = {60: [{"name": probe_job, "status": "completed", "conclusion": "failure"}, {"name": other, "status": "completed", "conclusion": "failure"}, judge],
                50: [{"name": probe_job, "status": "completed", "conclusion": "success"}, {"name": other, "status": "completed", "conclusion": "failure"}, judge],
                40: [{"name": probe_job, "status": "completed", "conclusion": "success"}, {"name": other, "status": "completed", "conclusion": "failure"}, judge],
                30: [{"name": probe_job, "status": "completed", "conclusion": "success"}, {"name": other, "status": "completed", "conclusion": "success"}, judge],
                70: [{"name": probe_job, "status": "completed", "conclusion": "failure"}]}
        read: list[int] = []

        def run_jobs(repo, rid, api=None):
            read.append(int(rid))
            return jobs[int(rid)]

        args = Namespace(mode=pmb.PROBE, manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id="70",
                         sha="6" * 40, suite="web", job=probe_job, only="web-tests", probe_sha="6" * 40,
                         good="5" * 40, bad="", origin="60", tries="0", pieces="", dry_run=True, summary=None, github_output=None)
        with mock.patch.object(pmb, "run_jobs", run_jobs), mock.patch.object(pmb, "list_runs", return_value=runs), \
                mock.patch.object(pmb, "gh_api", return_value=batch(60, "6")), \
                mock.patch.object(pmb, "first_parent_range", return_value=["6" * 40]), mock.patch("sys.stderr"):
            pmb.cmd_judge(args)
        self.assertNotIn(40, read)
        self.assertNotIn(30, read)


    def test_a_stuck_reds_later_probe_is_not_refused_for_its_own_chain_steps(self) -> None:
        # Probe run 45971486391 (11-27 09:10Z): batch 45965089670 dispatched web / Web tests (1/4) at 27712e0b, a
        # stuck red's culprit step past earlier chains' probes; its judge read those judged steps as finished bisects
        # (no chain_start), so stuck_reds dropped the job and the probe was refused as "not a new red".
        job = "web / Web tests (2/4)"
        batch = lambda rid, sha, at: {"id": rid, "status": "completed", "head_sha": sha * 40, "display_title": f"{pmb.BATCH} at {sha * 40}",
                                      "created_at": at, "path": f".github/workflows/{pmb.WORKFLOW}", "head_branch": "feat-cmux-next"}
        step = lambda rid, sha, at: {"id": rid, "status": "completed", "display_title": f"{pmb.PROBE} web web-tests at {sha * 40}", "created_at": at}
        judge = {"name": "judge", "status": "completed", "conclusion": "success"}
        red, green = {"name": job, "status": "completed", "conclusion": "failure"}, {"name": job, "status": "completed", "conclusion": "success"}
        runs = [step(56, "2", "2026-11-27T08:50:00Z"), step(55, "2", "2026-11-27T08:40:00Z"), step(54, "2", "2026-11-27T08:30:00Z"),
                step(53, "2", "2026-11-27T08:20:00Z"), batch(50, "5", "2026-11-27T08:00:00Z"), batch(30, "1", "2026-11-27T07:00:00Z")]
        jobs = {60: [red, judge], 50: [red, judge], 30: [green, judge], 70: [red], **{r: [red, judge] for r in (53, 54, 55, 56)}}
        commits = [c * 40 for c in "23456"]
        args = Namespace(mode=pmb.PROBE, manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id="70",
                         sha="4" * 40, suite="web", job=job, only="web-tests", probe_sha="4" * 40, good="3" * 40, bad="5" * 40,
                         origin="60", tries="0", pieces="", dry_run=True, summary=None, github_output=None)
        out: dict = {}
        with mock.patch.object(pmb, "run_jobs", lambda repo, rid, api=None: jobs.get(int(rid), [])), \
                mock.patch.object(pmb, "list_runs", return_value=runs), \
                mock.patch.object(pmb, "gh_api", return_value=batch(60, "6", "2026-11-27T09:00:00Z")), \
                mock.patch.object(pmb, "first_parent_range", lambda good, head: commits[commits.index(good) + 1:] if good in commits else commits), \
                mock.patch.object(pmb, "write_outputs", lambda path, values: out.update(values)), mock.patch("sys.stderr"):
            code = pmb.cmd_judge(args)
        self.assertEqual(code, 0)  # refused is 1; here the culprit step goes on to its confirm runs



class DeeperReachTest(unittest.TestCase):
    """Run 45971503699 (11-27): eight reds red on every batch run in the 24-batch reach, first red at 0e0818af (11-24),
    were "a known red, no bisect": stuck_reds had no last green. The judges now read further back for such a red."""
    job = "cmux-tui-sdks / protocol contract"
    suites = {"cmux-tui-sdks": pmb.Suite("cmux-tui-sdks", "s.yml", ["x/**"], {"protocol contract": "contract"})}

    def setUp(self) -> None:
        self.reach = [run(50, "5" * 40, "2026-11-27T08:00:00Z"), run(40, "4" * 40, "2026-11-26T08:00:00Z")]
        self.deep = [run(30, "3" * 40, "2026-11-25T08:00:00Z"), run(20, "2" * 40, "2026-11-24T08:00:00Z")]
        self.jobs = {50: ({self.job: ("cmux-tui-sdks", "failure")}, True), 40: ({self.job: ("cmux-tui-sdks", "failure")}, True),
                     30: ({self.job: ("cmux-tui-sdks", "failure")}, True), 20: ({self.job: ("cmux-tui-sdks", "success")}, True)}
        self.verdicts = {self.job: ("cmux-tui-sdks", "failure")}

    def test_a_red_with_no_green_in_reach_is_bisected_from_a_deeper_green(self) -> None:
        jobs_of = lambda rid: self.jobs[rid]
        self.assertEqual(pmb.stuck_reds("6" * 40, self.verdicts, self.reach, jobs_of, self.suites), [])
        self.assertEqual(pmb.unreached_reds("6" * 40, self.verdicts, self.reach, jobs_of), [self.job])
        asked: list = []

        def deeper(repo, branch, **kw):
            asked.append(kw)
            return self.reach + self.deep  # a mock that ignores the filter: the reach's own runs are not added twice
        with mock.patch.object(pmb, "list_runs", deeper):
            runs = pmb.with_deeper_runs("o/r", "feat", "6" * 40, self.verdicts, self.reach, jobs_of)
        self.assertEqual(asked, [{"batches": pmb.DEEP_LOOKBACK_BATCHES, "created_before": "2026-11-26T08:00:00Z"}])
        self.assertEqual([r["id"] for r in runs], [50, 40, 30, 20])
        self.assertEqual(pmb.stuck_reds("6" * 40, self.verdicts, runs, jobs_of, self.suites),
                         [(self.job, "cmux-tui-sdks", "2" * 40, "3" * 40)])

    def test_a_skipped_red_says_why(self) -> None:
        """Run 45987000605 said only "a known red, no bisect" for 23 of its 25 known reds."""
        jobs_of = lambda rid: self.jobs[rid]
        skipped: dict = {}
        self.assertEqual(pmb.stuck_reds("6" * 40, self.verdicts, self.reach, jobs_of, self.suites, skipped=skipped), [])
        self.assertEqual(list(skipped), [self.job])
        self.assertIn("no green batch run in reach (2 read)", skipped[self.job])
        note = f"`{self.job}` was already red on `44444444444` (run 40): a known red, no bisect."
        self.assertEqual(pmb.with_skip_reason(note, skipped), note[:-1] + ": " + skipped[self.job] + ".")
        self.assertEqual(pmb.with_skip_reason("`other / job` was already red: a known red, no bisect.", skipped),
                         "`other / job` was already red: a known red, no bisect.")

    # Gallop: batch run 46164328032 (11-28) named 23 reds "no green batch run in reach (82 read)" and bisected none.
    def gallop_probe(self, rid: int, sha: str, verdict: str, status: str = "completed") -> dict:
        self.jobs[rid] = ({self.job: ("cmux-tui-sdks", verdict)}, True)
        return run(rid, "9" * 40, "2026-11-27T09:00:00Z", status=status, title=f"probe cmux-tui-sdks {self.only()} at {sha}")

    def only(self) -> str:
        return self.suites["cmux-tui-sdks"].probe_only(self.job.partition(" / ")[2])

    def gallop(self, runs: list[dict], **kw):
        self.jobs[20] = ({self.job: ("cmux-tui-sdks", "failure")}, True)  # red on every batch run read
        back = lambda sha, n: f"{n:040x}" if sha == "2" * 40 else ""
        gallops: list = []
        skipped: dict = {}
        stuck = pmb.stuck_reds("6" * 40, self.verdicts, runs + self.reach + self.deep, lambda rid: self.jobs[rid],
                               self.suites, skipped=skipped, back=back, gallops=gallops, **kw)
        return stuck, gallops, skipped

    def test_a_red_with_no_green_in_reach_gallops_back_one_commit_first(self) -> None:
        stuck, gallops, skipped = self.gallop([])
        self.assertEqual(stuck, [])
        self.assertEqual(gallops, [(self.job, "cmux-tui-sdks", f"{1:040x}", "2" * 40, 1)])
        self.assertIn("galloping back 1 commits", skipped[self.job])
        with mock.patch.dict(os.environ, {"POST_MERGE_GALLOP": "0"}):
            stuck, gallops, skipped = self.gallop([])
        self.assertEqual((stuck, gallops), ([], []))
        self.assertNotIn("galloping", skipped[self.job])

    def test_a_red_gallop_doubles_the_distance(self) -> None:
        probes = [self.gallop_probe(61, f"{1:040x}", "failure"), self.gallop_probe(62, f"{2:040x}", "failure")]
        _, gallops, skipped = self.gallop(probes)
        self.assertEqual(gallops, [(self.job, "cmux-tui-sdks", f"{4:040x}", "2" * 40, 4)])
        self.assertIn("galloping back 4 commits", skipped[self.job])
        # A gallop probe still running starts no other.
        _, gallops, _ = self.gallop([self.gallop_probe(63, f"{4:040x}", "", status="in_progress")] + probes)
        self.assertEqual(gallops, [])

    def test_matrix_legs_red_since_one_commit_gallop_as_one(self) -> None:
        # 11-30: pr-pipeline-linux's six legs, all red since 8d6cb478ee5, each started a 40-108 min gallop probe per
        # batch run (37 probe runs, 2,134 runner-min that day).
        legs = [f"pr-pipeline-linux / linux ({i}/6)" for i in (1, 2, 3)]
        red = {leg: ("pr-pipeline-linux", "failure") for leg in legs}
        suites = {"pr-pipeline-linux": pmb.load_manifest()["pr-pipeline-linux"]}  # its legs probe linux-1..linux-6
        for rid in [r["id"] for r in self.reach + self.deep]:
            self.jobs[rid] = (dict(red), True)
        back = lambda sha, n: f"{n:040x}" if sha == "2" * 40 else ""

        def go(probes=()):
            gallops: list = []
            skipped: dict = {}
            pmb.stuck_reds("6" * 40, dict(red), list(probes) + self.reach + self.deep, lambda rid: self.jobs[rid],
                           suites, skipped=skipped, back=back, gallops=gallops)
            return gallops, skipped
        gallops, skipped = go()
        self.assertEqual(gallops, [(legs[0], "pr-pipeline-linux", f"{1:040x}", "2" * 40, 1)])
        for leg in legs[1:]:
            self.assertIn(f"galloping with its leg `{legs[0]}`", skipped[leg])
        with mock.patch.dict(os.environ, {"POST_MERGE_GALLOP_LEGS_ONE": "0"}):
            gallops, skipped = go()
        self.assertEqual([g[0] for g in gallops], legs, skipped)
        # Once the first leg's gallop is green, it bisects and the next leg gallops: no leg waits on another's bisect.
        self.jobs[71] = ({legs[0]: ("pr-pipeline-linux", "success")}, True)
        green = run(71, "9" * 40, "2026-11-27T09:00:00Z", title=f"probe pr-pipeline-linux linux-1 at {1:040x}")
        gallops, skipped = go([green])
        self.assertEqual([g[0] for g in gallops], [legs[1]])
        self.assertIn(legs[2], skipped)

    def test_a_green_gallop_is_bisected_like_a_stuck_red(self) -> None:
        probes = [self.gallop_probe(61, f"{1:040x}", "failure"), self.gallop_probe(62, f"{2:040x}", "success")]
        # The bisect's chain starts mid-range (stuck_chain_start), so the gallop probes are no finished bisects of it.
        stuck, gallops, _ = self.gallop(probes, chain_start=lambda good, bad: "c" * 40)
        self.assertEqual(gallops, [])
        self.assertEqual(stuck, [(self.job, "cmux-tui-sdks", f"{2:040x}", "2" * 40)])

    def test_the_gallop_stops_at_its_cap(self) -> None:
        probes = [self.gallop_probe(100 + k, f"{2 ** k:040x}", "failure") for k in range(20) if 2 ** k <= pmb.GALLOP_MAX_COMMITS]
        stuck, gallops, skipped = self.gallop(probes)
        self.assertEqual((stuck, gallops), ([], []))
        self.assertIn(f"no green galloping back {pmb.GALLOP_MAX_COMMITS} commits", skipped[self.job])

    def test_a_capped_gallop_keeps_the_reach_reason_and_starts_no_probe(self) -> None:
        self.jobs[20] = ({self.job: ("cmux-tui-sdks", "failure")}, True)
        stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        today = [run(200 + i, "9" * 40, stamp, title=f"probe cmux-tui-sdks {self.only()} at {i:040x}")
                 for i in range(pmb.DEFAULT_JOB_PROBES_PER_DAY)]
        for r in today:
            self.jobs[r["id"]] = ({}, True)
        real = pmb.stuck_reds

        def stuck(sha, verdicts, runs, jobs_of, suites, **kw):
            return real(sha, verdicts, runs, lambda rid: self.jobs.get(rid, ({}, True)), suites,
                        **{**kw, "back": lambda s, n: f"{n:040x}"})
        note = f"`{self.job}` was already red on `55555555555` (run 50): a known red, no bisect."
        dispatched: list = []
        summaries: list = []
        args = Namespace(manifest="m", mode="batch", reuse="", run_id=70, repo="o/r", branch="feat", sha="6" * 40,
                         reds_dir="", dry_run=False, summary=None, github_output=None)
        with mock.patch.object(pmb, "load_manifest", return_value=self.suites), \
                mock.patch.object(pmb, "run_jobs", return_value=[]), \
                mock.patch.object(pmb, "suite_verdicts", return_value=self.verdicts), \
                mock.patch.object(pmb, "list_runs", return_value=today + self.reach), \
                mock.patch.object(pmb, "with_deeper_runs", return_value=today + self.reach + self.deep), \
                mock.patch.object(pmb, "new_reds", return_value=([], [note])), \
                mock.patch.object(pmb, "stuck_reds", stuck), \
                mock.patch.object(pmb, "dispatch_probe", lambda repo, branch, probe: dispatched.append(probe)), \
                mock.patch.object(pmb, "summary", lambda path, text: summaries.append(text)), \
                mock.patch.object(pmb, "write_outputs", lambda path, values: None):
            self.assertEqual(pmb.cmd_judge(args), 0)
        self.assertEqual(dispatched, [])
        text = "\n".join(summaries)
        self.assertIn("no green batch run in reach", text)
        self.assertNotIn("galloping back", text)
        self.assertIn(f"cap {pmb.DEFAULT_JOB_PROBES_PER_DAY}", text)
        # Under the cap the same red's gallop probe is dispatched: the good-anchor probe at the gallop sha.
        summaries.clear()
        with mock.patch.object(pmb, "load_manifest", return_value=self.suites), \
                mock.patch.object(pmb, "run_jobs", return_value=[]), \
                mock.patch.object(pmb, "suite_verdicts", return_value=self.verdicts), \
                mock.patch.object(pmb, "list_runs", return_value=self.reach), \
                mock.patch.object(pmb, "with_deeper_runs", return_value=self.reach + self.deep), \
                mock.patch.object(pmb, "new_reds", return_value=([], [note])), \
                mock.patch.object(pmb, "stuck_reds", stuck), \
                mock.patch.object(pmb, "dispatch_probe", lambda repo, branch, probe: dispatched.append(probe)), \
                mock.patch.object(pmb, "summary", lambda path, text: summaries.append(text)), \
                mock.patch.object(pmb, "write_outputs", lambda path, values: None):
            self.assertEqual(pmb.cmd_judge(args), 0)
        self.assertEqual([(p.sha, p.good, p.bad) for p in dispatched], [(f"{1:040x}", f"{1:040x}", "2" * 40)])
        self.assertTrue(pmb.is_anchor(dispatched[0]))
        self.assertIn("galloping back 1 commits", "\n".join(summaries))

    def test_no_deeper_read_when_every_red_has_a_green_in_reach(self) -> None:
        self.jobs[40] = ({self.job: ("cmux-tui-sdks", "success")}, True)
        with mock.patch.object(pmb, "list_runs", side_effect=AssertionError("read deeper")):
            got = pmb.with_deeper_runs("o/r", "feat", "6" * 40, self.verdicts, self.reach, lambda rid: self.jobs[rid])
        self.assertEqual(got, self.reach)

    def test_list_runs_filters_by_creation(self) -> None:
        calls: list = []
        pmb.list_runs("o/r", "feat", api=lambda path, **_: calls.append(path) or {"workflow_runs": []}, batches=3,
                      created_before="2026-11-26T08:00:00Z")
        self.assertIn("&created=%3C2026-11-26T08:00:00Z", calls[0])


class KWayBisectTest(unittest.TestCase):
    """A k-way bisect (POST_MERGE_BISECT_WAYS): each round probes ways-1 points of good..bad at once."""

    def test_ways_default_and_bounds(self) -> None:
        for raw, want in (("", pmb.DEFAULT_BISECT_WAYS), ("2", 2), ("4", 4), ("1", 2), ("64", pmb.MAX_BISECT_WAYS), ("x", pmb.DEFAULT_BISECT_WAYS)):
            with self.subTest(raw=raw), mock.patch.dict(pmb.os.environ, {"POST_MERGE_BISECT_WAYS": raw}):
                self.assertEqual(pmb.bisect_ways(), want)

    def test_two_ways_is_the_binary_mid(self) -> None:
        for n in range(2, 40):
            commits = [f"{i:040x}" for i in range(n + 1)]  # commits[0] good, commits[-1] bad
            span = pmb.commits_between(commits, commits[0], commits[-1])
            self.assertEqual(pmb.round_points(commits, commits[0], commits[-1], 2), [span[(len(span) - 1) // 2]])

    def test_points_cut_the_range_evenly_and_never_take_bad(self) -> None:
        commits = [c * 40 for c in "abcdefghij"]  # a good, j bad: 9 commits
        self.assertEqual(pmb.round_points(commits, commits[0], commits[-1], 3), ["d" * 40, "g" * 40])  # b-d, e-g, h-j
        self.assertEqual(pmb.round_points(commits, commits[0], commits[-1], 4), ["d" * 40, "f" * 40, "h" * 40])
        self.assertEqual(pmb.round_points(commits, commits[0], "d" * 40, 8), ["b" * 40, "c" * 40])  # fewer commits than ways
        self.assertEqual(pmb.round_points(commits, "c" * 40, "d" * 40, 3), [])
        for ways in range(2, 9):
            for n in range(2, 10):
                points = pmb.round_points(commits, commits[0], commits[n], ways)
                self.assertNotIn(commits[n], points)
                self.assertEqual(len(points), len(set(points)))
                self.assertEqual(len(points), min(ways - 1, n - 1))

    def test_combine_takes_the_oldest_red_and_the_green_before_it(self) -> None:
        pts = ["c", "f", "h"]
        self.assertEqual(pmb.combine_round(pts, {"c": "success", "f": "failure", "h": "failure"}, "a", "j"), ("c", "f"))
        self.assertEqual(pmb.combine_round(pts, {"c": "failure", "f": "success"}, "a", "j"), ("a", "c"))
        self.assertEqual(pmb.combine_round(pts, {"c": "success", "f": "success", "h": "success"}, "a", "j"), ("h", "j"))
        self.assertEqual(pmb.combine_round(pts, {"c": "success", "f": "", "h": "failure"}, "a", "j"), ("c", "h"))  # f lost
        self.assertEqual(pmb.combine_round(pts, {"c": "skipped"}, "a", "j"), ("a", "j"))

    def test_the_judge_started_last_combines(self) -> None:
        self.assertEqual(pmb.round_combiner({"c": "2026-12-01T10:00:00Z", "f": ""}, "c"), "wait")
        self.assertEqual(pmb.round_combiner({"c": "2026-12-01T10:00:00Z", "f": "2026-12-01T10:05:00Z"}, "c"), "yield")
        self.assertEqual(pmb.round_combiner({"c": "2026-12-01T10:00:00Z", "f": "2026-12-01T10:05:00Z"}, "f"), "combine")
        tie = {"c": "2026-12-01T10:00:00Z", "f": "2026-12-01T10:00:00Z"}
        self.assertEqual([pmb.round_combiner(tie, sha) for sha in "cf"], ["yield", "combine"])

    def test_ways_travel_as_an_input_and_key_the_concurrency_group(self) -> None:
        probe = pmb.Probe("web", "web / Web tests (2/4)", "web-tests", "c" * 40, "a" * 40, "e" * 40, "60")
        self.assertNotIn("ways", probe.inputs())
        self.assertEqual(pmb.Probe(**{**probe.__dict__, "ways": 3}).inputs()["ways"], "3")
        self.assertEqual(pmb.probe_title(pmb.Probe(**{**probe.__dict__, "ways": 3})), pmb.probe_title(probe))
        doc = yaml.safe_load(WORKFLOW.read_text())
        self.assertIn("ways", doc[True]["workflow_dispatch"]["inputs"])
        self.assertIn("inputs.ways && format('-{0}', inputs.sha)", doc["concurrency"]["group"])
        self.assertIn('--ways "$WAYS"', WORKFLOW.read_text())
        self.assertIn("POST_MERGE_BISECT_WAYS: ${{ vars.POST_MERGE_BISECT_WAYS }}", WORKFLOW.read_text())

    JOB = "web / Web tests (2/4)"

    def judge(self, me: str, mine: str, my_start: str, other: str, other_job: dict, other_start: str, status: str = "in_progress"):
        """A 3-way round of a..e (points c and d): this run (70) probed me with verdict mine; the other point's run (101)
        had other_job and its judge started at other_start ("" not yet)."""
        commits = [c * 40 for c in "abcde"]
        title = pmb.probe_title(pmb.Probe("web", self.JOB, "web-tests", other * 40, "a" * 40, "e" * 40, "60"))
        judge = lambda at: [{"name": "judge", "status": "in_progress" if at else "queued", "started_at": at or None}]
        jobs = {70: [{"name": self.JOB, "status": "completed", "conclusion": mine}] + judge(my_start),
                101: [other_job] + judge(other_start)}
        runs = [{"id": 101, "display_title": title, "status": status, "created_at": "2026-12-01T09:00:00Z"}]
        args = Namespace(mode=pmb.PROBE, manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id="70",
                         sha=me * 40, suite="web", job=self.JOB, only="web-tests", probe_sha=me * 40, good="a" * 40, bad="e" * 40,
                         origin="60", tries="0", pieces="", ways="3", dry_run=False, summary=None, github_output=None)
        sent: list = []
        out: dict = {}
        with mock.patch.object(pmb, "run_jobs", lambda repo, rid: jobs.get(int(rid), [])), \
                mock.patch.object(pmb, "gh_api", lambda *a, **k: {"id": 60}), \
                mock.patch.object(pmb, "list_runs", return_value=runs), \
                mock.patch.object(pmb, "probe_refusal", return_value=""), \
                mock.patch.object(pmb, "suite_verdicts", lambda js, suites: {j["name"]: ("web", j["conclusion"]) for j in js if " / " in j["name"] and j.get("status") == "completed"}), \
                mock.patch.object(pmb, "dispatch_probe", lambda repo, branch, probe: sent.append(probe)), \
                mock.patch.object(pmb, "write_outputs", lambda path, values: out.update(values)), \
                mock.patch.object(pmb, "first_parent_range", return_value=commits), \
                mock.patch.dict(pmb.os.environ, {pmb.CONFIRM_STAGED_ENV: "0"}):
            self.assertEqual(pmb.cmd_judge(args), 0)
        return sent, out

    def done(self, conclusion: str) -> dict:
        return {"name": self.JOB, "status": "completed", "conclusion": conclusion}

    def test_a_point_waits_for_the_others_judge(self) -> None:
        sent, out = self.judge("c", "success", "2026-12-01T10:05:00Z", "d", {"name": self.JOB, "status": "in_progress"}, "")
        self.assertEqual((sent, out["culprit"]), ([], ""))

    def test_a_point_judged_first_leaves_the_round_to_the_last(self) -> None:
        sent, _ = self.judge("c", "success", "2026-12-01T10:00:00Z", "d", self.done("failure"), "2026-12-01T10:05:00Z")
        self.assertEqual(sent, [])

    def test_the_last_judge_names_the_culprit_and_confirms_it(self) -> None:
        # c green, d red: d is the culprit, c its parent; its confirm round runs as after a binary bisect.
        sent, out = self.judge("c", "success", "2026-12-01T10:05:00Z", "d", self.done("failure"), "2026-12-01T10:00:00Z")
        self.assertEqual(sorted((p.confirm, p.sha, p.good, p.bad, p.ways) for p in sent),
                         sorted((f"{side}-{n}", sha * 40, "c" * 40, "d" * 40, 0) for n in range(1, pmb.CONFIRM_RUNS + 1)
                                for side, sha in (("red", "d"), ("green", "c"))))
        self.assertEqual(out["culprit"], "")  # named once the confirm round agrees

    def test_the_last_judge_starts_the_next_round(self) -> None:
        # c red too: the culprit is in a..c, so the next round probes b alone (c is known red).
        sent, _ = self.judge("d", "failure", "2026-12-01T10:05:00Z", "c", self.done("failure"), "2026-12-01T10:00:00Z", status="completed")
        self.assertEqual([(p.sha, p.good, p.bad, p.ways) for p in sent], [("b" * 40, "a" * 40, "c" * 40, 3)])

    def test_a_round_with_no_verdict_runs_again(self) -> None:
        sent, _ = self.judge("c", "cancelled", "2026-12-01T10:05:00Z", "d", self.done("cancelled"), "2026-12-01T10:00:00Z", status="completed")
        self.assertEqual([(p.sha, p.tries) for p in sent], [("c" * 40, 1), ("d" * 40, 1)])


class KnownVerdictTest(unittest.TestCase):
    commits = [c * 40 for c in "abcdefghi"]  # a good ... i bad

    def judge(self, earlier: dict[str, str]):
        """A probe at e (good a, bad i) failed; earlier finished probe runs gave the verdicts in earlier."""
        a, e, i = "a" * 40, "e" * 40, "i" * 40
        job = "web / Web tests (2/4)"
        runs = [{"id": 100 + n, "status": "completed", "display_title": f"{pmb.PROBE} web web-tests at {sha * 40}"} for n, sha in enumerate(earlier)]
        jobs = {100 + n: [{"name": job, "conclusion": c}] for n, c in enumerate(earlier.values())}
        jobs[70] = [{"name": job, "conclusion": "failure"}]
        args = Namespace(mode=pmb.PROBE, manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id="70",
                         sha=e, suite="web", job=job, only="web-tests", probe_sha=e, good=a, bad=i, origin="60",
                         tries="0", pieces="", dry_run=False, summary=None, github_output=None)
        sent: list = []
        out: dict = {}
        with mock.patch.object(pmb, "run_jobs", lambda repo, rid: jobs.get(int(rid), [])), \
                mock.patch.object(pmb, "gh_api", lambda *a, **k: {"id": 60}), \
                mock.patch.object(pmb, "list_runs", return_value=runs), \
                mock.patch.object(pmb, "probe_refusal", return_value=""), \
                mock.patch.object(pmb, "suite_verdicts", lambda js, suites: {j["name"]: ("web", j["conclusion"]) for j in js}), \
                mock.patch.object(pmb, "dispatch_probe", lambda repo, branch, probe: sent.append(probe)), \
                mock.patch.object(pmb, "write_outputs", lambda path, values: out.update(values)), \
                mock.patch.object(pmb, "first_parent_range", return_value=self.commits):
            self.assertEqual(pmb.cmd_judge(args), 0)
        return sent, out

    def test_no_earlier_probe_dispatches_the_next_one(self) -> None:
        with mock.patch.dict(pmb.os.environ, {"POST_MERGE_BISECT_WAYS": "2"}):
            sent, out = self.judge({})
        self.assertEqual([p.sha for p in sent], ["c" * 40])  # b..e, its middle
        self.assertEqual(out["culprit"], "")
        sent, out = self.judge({})  # the default 3-way bisect: b..e's two thirds at once
        self.assertEqual([(p.sha, p.good, p.bad, p.ways) for p in sent], [("c" * 40, "a" * 40, "e" * 40, 3), ("d" * 40, "a" * 40, "e" * 40, 3)])

    def test_earlier_verdicts_are_read_instead_of_probed_again(self) -> None:
        # e failed (this run); c passed and d failed earlier: d is the culprit with no new probe.
        # It is confirmed before any revert: CONFIRM_RUNS more runs at d and at its parent c, staged: the first pair now.
        sent, out = self.judge({"c": "success", "d": "failure"})
        self.assertEqual(sorted((p.confirm, p.sha, p.good, p.bad) for p in sent),
                         sorted([("red-1", "d" * 40, "c" * 40, "d" * 40), ("green-1", "c" * 40, "c" * 40, "d" * 40)]))
        self.assertEqual(out["culprit"], "")
        with mock.patch.dict(pmb.os.environ, {pmb.CONFIRM_STAGED_ENV: "0"}):
            sent, out = self.judge({"c": "success", "d": "failure"})  # off: the whole round at once, as before
        self.assertEqual(sorted((p.confirm, p.sha, p.good, p.bad) for p in sent),
                         sorted((f"{side}-{n}", sha * 40, "c" * 40, "d" * 40) for n in range(1, pmb.CONFIRM_RUNS + 1)
                                for side, sha in (("red", "d"), ("green", "c"))))

    def test_an_earlier_probe_without_verdict_is_probed_again(self) -> None:
        with mock.patch.dict(pmb.os.environ, {"POST_MERGE_BISECT_WAYS": "2"}):
            sent, _ = self.judge({"c": "cancelled"})
        self.assertEqual([p.sha for p in sent], ["c" * 40])
        sent, _ = self.judge({"c": "cancelled"})
        self.assertEqual([p.sha for p in sent], ["c" * 40, "d" * 40])

    def test_an_earlier_skipped_probe_is_not_probed_again(self) -> None:
        sent, out = self.judge({"c": "skipped"})
        self.assertEqual((sent, out["culprit"]), ([], ""))


class FlakeAwareConfirmTest(unittest.TestCase):
    """Before a culprit's revert opens, it fails CONFIRM_RUNS more times and its parent passes CONFIRM_RUNS more times
    (Henderson et al., Flake Aware Culprit Finding, ICST 2023)."""

    job = "web / Web tests (2/4)"
    culprit, parent = "d" * 40, "c" * 40

    def judge(self, me: str, conclusion: str, others: dict[str, tuple[str, str]], run_id: int = 90):
        """The judge of confirm run me (verdict conclusion, run run_id); others: each other confirm run's
        (verdict, run status), by its label. Run ids follow the labels' order, so red-1 is the oldest."""
        labels = [p.confirm for p in pmb.confirm_probes(pmb.Probe("web", self.job, "web-tests", "", "", "", "60"), self.culprit, self.parent)]
        runs, jobs = [], {run_id: [{"name": self.job, "conclusion": conclusion}]}
        for n, label in enumerate(labels):
            if label not in others:
                continue
            verdict, status = others[label]
            sha = self.culprit if label.startswith("red") else self.parent
            rid = 80 + n
            runs.append({"id": rid, "status": status, "display_title": f"{pmb.PROBE} web web-tests at {sha} confirm {label}"})
            jobs[rid] = [{"name": self.job, "conclusion": verdict}] + ([{"name": "judge", "conclusion": "success"}] if status == "completed" else [])
        sha = self.culprit if me.startswith("red") else self.parent
        args = Namespace(mode=pmb.PROBE, manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id=str(run_id),
                         sha="f" * 40, suite="web", job=self.job, only="web-tests", probe_sha=sha, good=self.parent,
                         bad=self.culprit, origin="60", tries="0", pieces="", confirm=me, dry_run=False, summary=None,
                         github_output=None)
        sent: list = []
        out: dict = {}
        with mock.patch.object(pmb, "run_jobs", lambda repo, rid: jobs.get(int(rid), [])), \
                mock.patch.object(pmb, "gh_api", lambda *a, **k: {"id": 60}), \
                mock.patch.object(pmb, "list_runs", return_value=runs), \
                mock.patch.object(pmb, "probe_refusal", return_value=""), \
                mock.patch.object(pmb, "suite_verdicts", lambda js, suites: {j["name"]: ("web", j["conclusion"]) for j in js if j["name"] != "judge"}), \
                mock.patch.object(pmb, "dispatch_probe", lambda repo, branch, probe: sent.append(probe)):
            with mock.patch.object(pmb, "write_outputs", lambda path, values: out.update(values)):
                self.assertEqual(pmb.cmd_judge(args), 0)
        return sent, out

    def test_a_flaky_red_mid_bisect_is_caught_at_confirm_and_opens_no_revert(self) -> None:
        # The bisect named d off one flaky red run: d passes on a confirm run, so no revert, wherever that run lands.
        done = "completed"
        sent, out = self.judge("green-2", "success", {"red-1": ("success", done), "green-1": ("success", done), "red-2": ("failure", done)})
        self.assertEqual((sent, out["culprit"]), ([], ""))
        sent, out = self.judge("red-1", "success", {})
        self.assertEqual((sent, out["culprit"]), ([], ""))  # a disagreeing run decides at once, with the rest pending
        sent, out = self.judge("red-2", "failure", {"red-1": ("failure", done), "green-1": ("failure", done), "green-2": ("success", done)})
        self.assertEqual(out["culprit"], "")  # the parent failed again: the red is not d's

    def test_a_real_culprit_still_reverts_once(self) -> None:
        done = "completed"
        # The newest confirm run's judge, with the rest settled and agreeing: the revert opens.
        sent, out = self.judge("green-2", "success", {"red-1": ("failure", done), "green-1": ("success", done), "red-2": ("failure", done)})
        self.assertEqual(sent, [])
        self.assertEqual((out["culprit"], out["good"], out["job"], out["origin"]), (self.culprit, self.parent, self.job, "60"))
        # An older run's judge sees every verdict while the newest run's judge is still to come: it leaves it to that one.
        _, out = self.judge("red-1", "failure", {"green-1": ("success", "in_progress"), "red-2": ("failure", done), "green-2": ("success", "in_progress")}, run_id=70)
        self.assertEqual(out["culprit"], "")
        # A run still going with no verdict yet: wait.
        _, out = self.judge("green-2", "success", {"red-1": ("failure", done), "green-1": ("", "in_progress"), "red-2": ("failure", done)})
        self.assertEqual(out["culprit"], "")

    def test_a_staged_round_starts_its_later_runs_only_once_the_first_pair_agrees(self) -> None:
        done = "completed"
        # The first pair disagrees (the parent failed too): a flake, and red-2/green-2 never start.
        sent, out = self.judge("green-1", "failure", {"red-1": ("failure", done)}, run_id=95)
        self.assertEqual((sent, out["culprit"]), ([], ""))
        # The first pair agrees, the rest not started: the newest judge starts red-2 and green-2, no revert yet.
        sent, out = self.judge("green-1", "success", {"red-1": ("failure", done)}, run_id=95)
        self.assertEqual((sorted(p.confirm for p in sent), out["culprit"]), (["green-2", "red-2"], ""))
        self.assertEqual({p.confirm: p.sha for p in sent}, {"red-2": self.culprit, "green-2": self.parent})
        # Still running first pair: wait, nothing starts.
        sent, out = self.judge("red-1", "failure", {"green-1": ("", "in_progress")}, run_id=70)
        self.assertEqual((sent, out["culprit"]), ([], ""))
        # One later run started, the other missing: the missing one starts once the started ones agree.
        sent, out = self.judge("green-2", "success", {"red-1": ("failure", done), "green-1": ("success", done)})
        self.assertEqual(([p.confirm for p in sent], out["culprit"]), (["red-2"], ""))
        # Off: a missing run is waited on, as before.
        with mock.patch.dict(pmb.os.environ, {pmb.CONFIRM_STAGED_ENV: "0"}):
            sent, out = self.judge("green-1", "success", {"red-1": ("failure", done)}, run_id=95)
        self.assertEqual((sent, out["culprit"]), ([], ""))

    def test_a_confirm_run_with_no_verdict_runs_again(self) -> None:
        sent, out = self.judge("red-1", "cancelled", {})
        self.assertEqual([(p.confirm, p.sha, p.tries) for p in sent], [("red-1", self.culprit, 1)])
        self.assertEqual(out["culprit"], "")

    def test_the_guard_accepts_the_round_and_refuses_a_forged_one(self) -> None:
        g = GuardTest()
        ok = lambda sha, good, bad, c: g.refusal(pmb.Probe("s", "s / j", "j", sha, good, bad, "50", confirm=c))
        self.assertEqual(ok("c3", "c2", "c3", "red-1"), "")
        self.assertEqual(ok("c2", "c2", "c3", "green-2"), "")
        self.assertEqual(ok("g", "g", "c1", "green-1"), "")  # the culprit is the first covered commit: its parent is the last green
        self.assertIn("parent", ok("c1", "c1", "c3", "green-1"))
        self.assertIn("culprit or parent", ok("c4", "c2", "c3", "red-1"))
        self.assertIn("bad", ok("x", "x0", "x", "red-1"))


class EarlierConfirmRoundTest(unittest.TestCase):
    """A stuck red's re-bisect reaches the same culprit: its confirm round already finished, so it is read, not rendered
    again (web agent-pane-real-acpmux at 4dbaa78f, three identical rounds on 11-27)."""

    job = "web / Web tests (2/4)"
    culprit, parent = "d" * 40, "c" * 40

    def round_(self):
        return pmb.confirm_probes(pmb.Probe("web", self.job, "web-tests", "", "", "", "60"), self.culprit, self.parent)

    def runs(self, verdicts: dict[str, tuple[str, str]]):
        runs, jobs = [], {}
        for n, p in enumerate(self.round_()):
            if p.confirm not in verdicts:
                continue
            verdict, status = verdicts[p.confirm]
            rid = 100 - n
            runs.append({"id": rid, "status": status, "display_title": pmb.probe_title(p)})
            jobs[rid] = ({self.job: ("web", verdict)} if verdict else {}, status == "completed")
        return runs, (lambda rid: jobs[int(rid)])

    def test_a_finished_agreeing_round_names_the_culprit(self) -> None:
        done = "completed"
        runs, jobs_of = self.runs({"red-1": ("failure", done), "green-1": ("success", done), "red-2": ("failure", done), "green-2": ("success", done)})
        self.assertEqual(pmb.earlier_confirm_round(self.round_(), runs, jobs_of)[0], "culprit")

    def test_a_finished_round_with_a_disagreeing_run_is_a_flake(self) -> None:
        done = "completed"
        runs, jobs_of = self.runs({"red-1": ("failure", done), "green-1": ("success", done), "red-2": ("success", done), "green-2": ("success", done)})
        self.assertEqual(pmb.earlier_confirm_round(self.round_(), runs, jobs_of)[0], "flake")

    def test_a_missing_unfinished_or_verdictless_run_dispatches_the_round(self) -> None:
        done = "completed"
        for verdicts in ({"red-1": ("failure", done), "green-1": ("success", done), "red-2": ("failure", done)},
                         {"red-1": ("failure", done), "green-1": ("success", done), "red-2": ("failure", done), "green-2": ("", "in_progress")},
                         {"red-1": ("failure", done), "green-1": ("success", done), "red-2": ("failure", done), "green-2": ("cancelled", done)}):
            runs, jobs_of = self.runs(verdicts)
            with mock.patch.dict(pmb.os.environ, {pmb.CONFIRM_STAGED_ENV: "0"}):
                self.assertIsNone(pmb.earlier_confirm_round(self.round_(), runs, jobs_of))
        # Staged: the missing green-2 is a later run still to start, so the agreeing rest asks for it ("more").
        runs, jobs_of = self.runs({"red-1": ("failure", done), "green-1": ("success", done), "red-2": ("failure", done)})
        self.assertEqual(pmb.earlier_confirm_round(self.round_(), runs, jobs_of)[0], "more")

    def test_a_staged_round_that_stopped_at_its_first_pair_is_read(self) -> None:
        done = "completed"
        runs, jobs_of = self.runs({"red-1": ("failure", done), "green-1": ("failure", done)})
        self.assertEqual(pmb.earlier_confirm_round(self.round_(), runs, jobs_of)[0], "flake")
        runs, jobs_of = self.runs({"red-1": ("failure", done), "green-1": ("success", done)})
        self.assertEqual(pmb.earlier_confirm_round(self.round_(), runs, jobs_of)[0], "more")
        with mock.patch.dict(pmb.os.environ, {pmb.CONFIRM_STAGED_ENV: "0"}):
            self.assertIsNone(pmb.earlier_confirm_round(self.round_(), runs, jobs_of))

    def test_the_off_switch_renders_the_round_again(self) -> None:
        done = "completed"
        runs, jobs_of = self.runs({"red-1": ("failure", done), "green-1": ("success", done), "red-2": ("failure", done), "green-2": ("success", done)})
        with mock.patch.dict(pmb.os.environ, {pmb.CONFIRM_REUSE_ENV: "0"}):
            self.assertIsNone(pmb.earlier_confirm_round(self.round_(), runs, jobs_of))

    def test_the_workflow_passes_the_off_switch_to_the_judge(self) -> None:
        text = (pmb.ROOT / ".github" / "workflows" / "cmux-next-post-merge.yml").read_text()
        self.assertIn("POST_MERGE_CONFIRM_REUSE: ${{ vars.POST_MERGE_CONFIRM_REUSE }}", text)
        self.assertIn("POST_MERGE_CONFIRM_STAGED: ${{ vars.POST_MERGE_CONFIRM_STAGED }}", text)


class JudgeCheckoutTest(unittest.TestCase):
    """Judge job 141999376613 (11-30): a disk-floor prune emptied the checkout 16 min in, and stuck_chain_start's git
    read died with "not a git repository"; the next tick then ran a full batch again."""

    def judge_job(self) -> str:
        text = (pmb.ROOT / ".github" / "workflows" / "cmux-next-post-merge.yml").read_text()
        start = text.index("\n  judge:\n")
        return text[start:text.index("\n  revert:\n", start)]

    def test_the_judge_and_the_tick_run_from_a_copy_under_runner_temp(self) -> None:
        job = self.judge_job()
        copy = job.index('cp -al . "$RUNNER_TEMP/judge-root"')
        for command in ("post_merge_batch.py judge ", "post_merge_batch.py tick "):
            at = job.index(command)
            self.assertLess(copy, at, command)
            step = job[job.rindex("      - name:", 0, at):at]
            self.assertIn("working-directory: ${{ runner.temp }}/judge-root", step, command)

    def test_git_reads_run_where_the_script_lives(self) -> None:
        with mock.patch.object(pmb.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")) as run:
            pmb.git("rev-list", "a..b")
        self.assertEqual(run.call_args.kwargs["cwd"], pmb.ROOT)
        self.assertEqual(pmb.ROOT, Path(pmb.__file__).resolve().parents[2])


class SkippedProbeTest(unittest.TestCase):
    """Probes 716208d2c92 and d98c77aec8a (compile-fleet, 11-27): the job's own condition skipped it, and each ran three times."""

    def test_a_skipped_probe_is_not_retried(self) -> None:
        probe = pmb.Probe("s", "s / j", "j", "c1", "g", "c3", "1")
        self.assertEqual(pmb.next_step(probe, "skipped", ["c1", "c2", "c3"]), ("lost", None))

    def test_a_skip_behind_a_lost_job_is_no_verdict(self) -> None:
        probe = pmb.Probe("s", "s / j", "j", "c1", "g", "c3", "1")
        self.assertEqual(pmb.probe_conclusion({"s / j": ("s", "skipped"), "s / plan": ("s", "cancelled")}, probe), "")
        self.assertEqual(pmb.probe_conclusion({"s / j": ("s", "skipped"), "s / plan": ("s", "success")}, probe), "skipped")

    def test_a_matrix_leg_skipped_behind_a_lost_plan_is_no_verdict(self) -> None:
        # Probe run 45969411338: plan lost its runner (failure), the leg is listed by its bare name as skipped.
        probe = pmb.Probe("gallery-health", "gallery-health / health (0)", "health", "c6", "g", "c6", "1")
        lost = {"gallery-health / plan": ("gallery-health", "failure"), "gallery-health / health": ("gallery-health", "skipped")}
        self.assertEqual(pmb.probe_conclusion(lost, probe), "")
        ran = {"gallery-health / plan": ("gallery-health", "success"), "gallery-health / health (0)": ("gallery-health", "failure")}
        self.assertEqual(pmb.probe_conclusion(ran, probe), "failure")


class LoneJobProbeTest(unittest.TestCase):
    """A red job with no manifest id is probed alone first ('lone-<name>'), not with the whole suite: cmux-tui-spec's
    ~1 min `changes` check bisected with ~80 runner-min whole-suite runs (run 46048381428, 11-27), and
    webviews-test-history with three ~450 runner-min whole-web runs at one commit, none with a verdict."""

    suite = pmb.Suite("web", "ci-web.yml", ["web/**"], {"web-tests": "Web tests"})

    def judge(self, only: str, jobs: list[dict], tries: int = 0):
        origin = {"id": 60, "status": "completed", "head_sha": "6" * 40, "display_title": f"{pmb.BATCH} tick",
                  "path": f".github/workflows/{pmb.WORKFLOW}", "head_branch": "feat-cmux-next"}
        args = Namespace(mode=pmb.PROBE, manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id="70",
                         sha="6" * 40, suite="web", job="web / webviews-test-history", only=only, probe_sha="6" * 40,
                         good="5" * 40, bad="", origin="60", tries=str(tries), pieces="", dry_run=False, summary=None,
                         github_output=None)
        sent: list = []
        found = [("web / webviews-test-history", "web", "5" * 40)]
        with mock.patch.object(pmb, "run_jobs", return_value=jobs), mock.patch.object(pmb, "gh_api", return_value=origin), \
                mock.patch.object(pmb, "list_runs", return_value=[]), mock.patch.object(pmb, "new_reds", return_value=(found, [])), \
                mock.patch.object(pmb, "stuck_reds", return_value=[]), mock.patch.object(pmb, "first_parent_range", return_value=["6" * 40]), \
                mock.patch.object(pmb, "dispatch_probe", lambda repo, branch, probe: sent.append(probe)):
            return pmb.cmd_judge(args), sent

    def test_an_id_less_job_probes_alone(self) -> None:
        self.assertEqual(self.suite.probe_only("Web tests (2/4)"), "web-tests")
        self.assertEqual(self.suite.probe_only("webviews-test-history"), "lone-webviews-test-history")
        self.assertEqual(self.suite.probe_only("plan (changed Cargo workspaces)"), "lone-plan")
        with mock.patch.dict(os.environ, {"POST_MERGE_PROBE_WHOLE_SUITE": "1"}):
            self.assertEqual(self.suite.probe_only("webviews-test-history"), "")

    def test_a_lone_job_that_ran_gives_its_own_verdict(self) -> None:
        probe = pmb.Probe("web", "web / changes", "lone-changes", "c1", "g", "c3", "1")
        self.assertEqual(pmb.probe_conclusion({"web / changes": ("web", "failure")}, probe), "failure")
        self.assertEqual(pmb.probe_conclusion({"web / changes": ("web", "success"), "web / scope": ("web", "failure")}, probe), "success")
        # Not the suite's worst job: the lone job did not run, so there is no verdict.
        self.assertEqual(pmb.probe_conclusion({"web / scope": ("web", "failure")}, probe), "")

    def test_a_lone_job_that_did_not_run_falls_back_to_the_whole_suite_once(self) -> None:
        jobs = [{"name": "web / web-subarea-scope", "status": "completed", "conclusion": "success"},
                {"name": "web / webviews-test-history", "status": "completed", "conclusion": "skipped"}]
        code, sent = self.judge("lone-webviews-test-history", jobs)
        self.assertEqual(code, 0)
        self.assertEqual([(p.only, p.sha, p.tries) for p in sent], [("", "6" * 40, 0)])

    def test_a_lone_probe_that_never_reached_its_suite_retries_alone(self) -> None:
        # Run 46200001292: the probe's plan failed and no suite job ran; it is retried lone, not run as the whole suite.
        jobs = [{"name": "plan", "status": "completed", "conclusion": "failure"}]
        code, sent = self.judge("lone-webviews-test-history", jobs)
        self.assertEqual(code, 0)
        self.assertEqual([(p.only, p.tries) for p in sent], [("lone-webviews-test-history", 1)])

    def test_a_whole_suite_skip_with_nothing_lost_is_not_run_again(self) -> None:
        step = [{"name": "Test webviews", "conclusion": "failure"}]
        jobs = [{"name": "web / react-apps-check (5)", "status": "completed", "conclusion": "failure", "steps": step},
                {"name": "web / webviews-test-history", "status": "completed", "conclusion": "skipped"}]
        code, sent = self.judge("", jobs)
        self.assertEqual((code, sent), (0, []))

    def test_a_whole_suite_skip_behind_a_lost_runner_runs_again(self) -> None:
        jobs = [{"name": "web / react-apps-check (5)", "status": "completed", "conclusion": "failure", "steps": []},
                {"name": "web / webviews-test-history", "status": "completed", "conclusion": "skipped"}]
        code, sent = self.judge("", jobs)
        self.assertEqual([(p.only, p.tries) for p in sent], [("", 1)])


class FirstUnknownProbeTest(unittest.TestCase):
    """A stuck red's bisect starts again about hourly: its first probe skips the commits earlier bisects probed."""
    commits = [c * 40 for c in "bcdefghi"]  # good a, bad i

    def first(self, earlier: dict[str, str]):
        runs = [{"id": 100 + n, "status": "completed", "display_title": f"{pmb.PROBE} s j at {sha * 40}"} for n, sha in enumerate(earlier)]
        verdicts = {100 + n: ({"s / j": ("s", c)}, True) for n, c in enumerate(earlier.values())}
        start = pmb.stuck_probe("s / j", "s", "j", "a" * 40, "i" * 40, "1", self.commits)
        return pmb.first_unknown_probe(runs, start, self.commits, lambda rid: verdicts[rid])

    def test_no_earlier_probe_starts_mid_range(self) -> None:
        probe, notes = self.first({})
        self.assertEqual((probe.sha, notes), ("e" * 40, []))

    def test_known_verdicts_move_the_first_probe(self) -> None:
        # e failed earlier: b..e, its middle c; c passed earlier: d..e, its middle d.
        probe, notes = self.first({"e": "failure", "c": "success"})
        self.assertEqual((probe.sha, probe.good, probe.bad, len(notes)), ("d" * 40, "c" * 40, "e" * 40, 2))

    def test_a_known_verdict_that_ends_the_bisect_keeps_its_probe(self) -> None:
        probe, _ = self.first({"e": "failure", "c": "success", "d": "failure"})
        self.assertEqual(probe.sha, "d" * 40)  # its judge reads d as the culprit, as before

    def test_a_known_skip_dispatches_nothing(self) -> None:
        probe, notes = self.first({"e": "skipped"})
        self.assertIsNone(probe)
        self.assertEqual(len(notes), 1)


class KnownWholeSuiteSkipTest(unittest.TestCase):
    """A whole-suite probe whose red job its own condition skipped is known: the next batch's bisect does not run it again
    (`web / webviews-test-history` at 872d9a8096b ran the whole web suite three times, ~850 runner-min, 11-29/30)."""
    sha = "6" * 40

    def known(self, only: str, title_only: str, steps: list, lost: bool = False):
        probe = pmb.Probe(suite="web", job="web / webviews-test-history", only=only, sha=self.sha, good="1" * 40, bad="9" * 40, origin="1")
        runs = [{"id": 7, "status": "completed", "display_title": f"{pmb.PROBE} web {title_only} at {self.sha}"}]
        verdicts = {"web / react-apps-check (5)": ("web", "failure"), "web / webviews-test-history": ("web", "skipped")}
        failing = pmb.Steps({} if lost else {"web / react-apps-check (5)": frozenset(steps)})
        return pmb.known_verdict(runs, probe, lambda rid: (verdicts, True), lambda rid: failing)

    def test_a_whole_suite_skip_with_nothing_lost_is_known(self) -> None:
        self.assertEqual(self.known("", "all", ["Test webviews"])[0], "skipped")

    def test_a_lone_probe_reads_the_whole_suite_run_at_its_commit(self) -> None:
        self.assertEqual(self.known("lone-webviews-test-history", "all", ["Test webviews"])[0], "skipped")

    def test_a_skip_behind_a_lost_runner_is_not_known(self) -> None:
        self.assertIsNone(self.known("", "all", [], lost=True))

    def test_a_whole_suite_probe_does_not_read_a_lone_run(self) -> None:
        self.assertIsNone(self.known("", "lone-webviews-test-history", ["Test webviews"]))

    def test_a_known_whole_suite_skip_starts_no_bisect(self) -> None:
        commits = [c * 40 for c in "bcdefghi"]
        start = pmb.stuck_probe("web / webviews-test-history", "web", "lone-webviews-test-history", "a" * 40, "i" * 40, "1", commits)
        runs = [{"id": 7, "status": "completed", "display_title": f"{pmb.PROBE} web all at {start.sha}"}]
        verdicts = {"web / react-apps-check (5)": ("web", "failure"), "web / webviews-test-history": ("web", "skipped")}
        failing = pmb.Steps({"web / react-apps-check (5)": frozenset(["Test webviews"])})
        probe, notes = pmb.first_unknown_probe(runs, start, commits, lambda rid: (verdicts, True), lambda rid: failing)
        self.assertIsNone(probe)
        self.assertEqual(len(notes), 1)


class ListRunsLookbackTest(unittest.TestCase):
    """The judge pages past probes until it holds LOOKBACK_BATCHES batch runs older than its own run."""

    def runs_api(self, kinds: str, calls: list):
        runs = [{"id": 1000 - i, "display_title": f"{'batch' if k == 'b' else 'probe'} x", "created_at": f"2026-11-27T{23 - i // 60:02d}:{59 - i % 60:02d}:00Z"}
                for i, k in enumerate(kinds)]

        def api(path, **_kw):
            calls.append(path)
            page = int(path.rpartition("&page=")[2]) if "&page=" in path else 1
            return {"workflow_runs": runs[(page - 1) * pmb.RUNS_PAGE: page * pmb.RUNS_PAGE]}
        return api

    def test_pages_past_probes_to_the_batches_it_needs(self) -> None:
        calls: list = []
        # 250 runs, a batch every 50th; run 1000 (the judging batch) is excluded, so page 1 holds one older
        # batch run and three need page 2.
        api = self.runs_api("".join("b" if i % 50 == 0 else "p" for i in range(250)), calls)
        got = pmb.list_runs("o/r", "feat", api=api, before=1000, batches=3)
        self.assertEqual(len(calls), 2)
        self.assertEqual(sum(map(pmb.is_batch, got)), 3)
        self.assertTrue(all(r["id"] < 1000 for r in got))
        self.assertTrue(pmb.is_batch(got[-1]))

    def test_stops_at_the_last_page_and_at_the_page_cap(self) -> None:
        calls: list = []
        self.assertEqual(len(pmb.list_runs("o/r", "feat", api=self.runs_api("p" * 150, calls), batches=3)), 150)
        self.assertEqual(len(calls), 2)
        calls = []
        pmb.list_runs("o/r", "feat", api=self.runs_api("p" * 2000, calls), batches=3)
        self.assertEqual(len(calls), pmb.MAX_RUNS_PAGES)

    def test_one_page_without_batches(self) -> None:
        calls: list = []
        self.assertEqual(len(pmb.list_runs("o/r", "feat", api=self.runs_api("p" * 250, calls))), 100)
        self.assertEqual(len(calls), 1)


class RunJobsPagingTest(unittest.TestCase):
    """A run's jobs are read JOBS_PAGE a page; a page GitHub keeps answering with a 5xx is read in halves (2026-12-03:
    every tick failed on batch run 47012618671's 135 jobs at per_page=100, so no batch started for a day)."""

    def jobs_api(self, count: int, calls: list, fails_from: int | None = None, error: str = "gh: Server Error (HTTP 502)",
                 from_page: int = 1):
        jobs = [{"id": i, "name": f"job {i}"} for i in range(count)]

        def api(path, **_kw):
            calls.append(path)
            size = int(path.split("per_page=")[1].split("&")[0])
            page = int(path.rpartition("&page=")[2])
            if fails_from is not None and size >= fails_from and page >= from_page:
                raise RuntimeError(f"gh api GET {path}: {error}")
            return {"jobs": jobs[(page - 1) * size: page * size]}
        return api

    def test_reads_every_job_a_page_at_a_time(self) -> None:
        calls: list = []
        got = pmb.run_jobs("o/r", 7, api=self.jobs_api(135, calls))
        self.assertEqual([j["id"] for j in got], list(range(135)))
        self.assertEqual(len(calls), 3)
        self.assertTrue(all(f"per_page={pmb.JOBS_PAGE}&" in c for c in calls))

    def test_a_page_that_keeps_failing_is_read_in_halves(self) -> None:
        calls: list = []
        got = pmb.run_jobs("o/r", 47012618671, api=self.jobs_api(135, calls, fails_from=pmb.JOBS_PAGE))
        self.assertEqual([j["id"] for j in got], list(range(135)))
        self.assertIn(f"per_page={pmb.JOBS_PAGE // 2}&", calls[-1])

    def test_a_later_page_that_fails_starts_over_without_repeating_a_job(self) -> None:
        calls: list = []
        got = pmb.run_jobs("o/r", 7, api=self.jobs_api(135, calls, fails_from=pmb.JOBS_PAGE, from_page=2))
        self.assertEqual([j["id"] for j in got], list(range(135)))
        self.assertIn(f"per_page={pmb.JOBS_PAGE}&page=2", calls[1])
        self.assertIn(f"per_page={pmb.JOBS_PAGE // 2}&page=1", calls[2])

    def test_a_refusal_that_is_not_transient_is_raised(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "HTTP 404"):
            pmb.run_jobs("o/r", 7, api=self.jobs_api(135, [], fails_from=1, error="gh: Not Found (HTTP 404)"))

    def test_no_page_size_reads_it_gives_the_error(self) -> None:
        calls: list = []
        with self.assertRaisesRegex(RuntimeError, "HTTP 502"):
            pmb.run_jobs("o/r", 7, api=self.jobs_api(135, calls, fails_from=1))
        self.assertIn(f"per_page={pmb.JOBS_PAGE_MIN}&", calls[-1])

    def test_stops_at_the_cap(self) -> None:
        calls: list = []
        self.assertEqual(len(pmb.run_jobs("o/r", 7, api=self.jobs_api(2000, calls))), pmb.JOBS_MAX)
        # A halved size that does not divide the cap stops at it too (12 a page: 42 pages hold 504).
        got = pmb.run_jobs("o/r", 7, api=self.jobs_api(2000, [], fails_from=13))
        self.assertEqual([j["id"] for j in got], list(range(pmb.JOBS_MAX)))


class SameRedTest(unittest.TestCase):
    """A probe is red only when it reproduces the origin's red (its failing step), and a new red's matrix legs are one
    bisect (gallery-health run 45942875725: 22 legs red on gallery:build, probes failing on composer layout flakes)."""

    job = "gallery-health / health (3)"

    def probe(self, step: str = "Build gallery") -> "pmb.Probe":
        return pmb.Probe("gallery-health", self.job, "health", "e" * 40, "c" * 40, "d" * 40, "60", step=step)

    def failed(self, *steps: str, job: str = "gallery-health / health (3)") -> list:
        return [{"name": job, "status": "completed", "conclusion": "failure",
                 "steps": [{"name": n, "conclusion": "failure"} for n in steps] + [{"name": "Set up job", "conclusion": "success"}]}]

    def conclusion(self, probe, jobs) -> str:
        verdicts = {j["name"]: ("gallery-health", j["conclusion"]) for j in jobs}
        return pmb.probe_conclusion(verdicts, probe, pmb.failing_steps(jobs))

    def test_failure_on_the_origins_step_is_red(self) -> None:
        self.assertEqual(self.conclusion(self.probe(), self.failed("Build gallery")), "failure")
        # Legs merge: another leg of the same job failing the origin's step counts.
        jobs = self.failed("Judge the red states against the base") + self.failed("Build gallery", job="gallery-health / health (4)")
        verdicts = {j["name"]: ("gallery-health", j["conclusion"]) for j in jobs}
        p = self.probe()
        p.job = "gallery-health / health (9)"
        self.assertEqual(pmb.probe_conclusion(verdicts, p, pmb.failing_steps(jobs)), "failure")

    def test_failure_on_another_step_is_good_for_this_red(self) -> None:
        self.assertEqual(self.conclusion(self.probe(), self.failed("Judge the red states against the base")), "success")

    def test_no_origin_step_or_no_failed_step_keeps_the_old_verdict(self) -> None:
        self.assertEqual(self.conclusion(self.probe(""), self.failed("Judge the red states against the base")), "failure")
        self.assertEqual(self.conclusion(self.probe(), self.failed()), "failure")  # lost runner: no step to compare
        self.assertEqual(pmb.probe_conclusion({self.job: ("gallery-health", "failure")}, self.probe()), "failure")

    def test_the_step_travels_with_the_probe(self) -> None:
        p = self.probe("Build gallery|Other")
        self.assertEqual(p.inputs()["step"], "Build gallery|Other")
        self.assertNotIn("step", self.probe("").inputs())
        mid = pmb.Probe(p.suite, p.job, p.only, "c" * 40, "a" * 40, "e" * 40, p.origin, step=p.step)
        nxt = pmb.next_step(mid, "failure", ["a" * 40, "b" * 40, "c" * 40, "d" * 40, "e" * 40])
        self.assertEqual((nxt[0], nxt[1].step), ("probe", p.step))
        self.assertTrue(all(c.step == p.step for c in pmb.confirm_probes(p, "d" * 40, "c" * 40)))

    def test_confirm_round_reads_a_different_red_as_a_pass(self) -> None:
        p = self.probe()
        p.confirm = "red-1"
        title = lambda other: pmb.probe_title(other)
        others = pmb.confirm_probes(p, p.bad, p.good)
        runs = [{"id": 80 + n, "status": "completed", "display_title": title(o)} for n, o in enumerate(others) if o.confirm != "red-1"]
        steps = {80 + n: {self.job: frozenset({"Build gallery" if o.confirm.startswith("red") else "Judge the red states against the base"})}
                 for n, o in enumerate(others)}
        jobs_of = lambda rid: ({self.job: ("gallery-health", "failure")}, True)
        got, _ = pmb.judge_confirm(p, "failure", 90, runs, jobs_of, lambda rid: steps[rid])
        # Green runs fail on another step: they read as passes, so the round holds. Without steps they read as failures.
        self.assertEqual(got, "culprit")
        self.assertEqual(pmb.judge_confirm(p, "failure", 90, runs, jobs_of)[0], "flake")

    def test_matrix_legs_of_a_new_red_are_one_bisect(self) -> None:
        suites = {"gallery-health": pmb.Suite("gallery-health", "g.yml", ["x/**"], {"health": "health"}),
                  "web": pmb.Suite("web", "w.yml", ["web/**"], {"check": "check"})}
        legs = {f"gallery-health / health ({n})": ("gallery-health", "failure") for n in range(22)}
        verdicts = {**legs, "web / check": ("web", "failure")}
        runs = [run(1, "c" * 40, "2026-11-21T08:00:00Z")]
        older = {1: {**{k: ("gallery-health", "success") for k in legs}, "web / check": ("web", "success")}}
        found, _ = pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid], suites)
        self.assertEqual([f[0] for f in found], ["gallery-health / health (0)", "web / check"])
        self.assertEqual(len(pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid])[0]), 2)

    def test_the_workflow_passes_the_step_input(self) -> None:
        text = WORKFLOW.read_text()
        self.assertIn('--step "$STEP"', text)
        self.assertIn("STEP: ${{ inputs.step }}", text)


class RevertHoldTest(unittest.TestCase):
    """A stuck red whose post-merge revert is open is not bisected again: the bisect would name the same culprit."""

    CULPRIT = "7d02c95c0e47a36a9959689c8094e2c76d61baed"

    def revert(self, job: str, culprit: str, branch: str = "feat-cmux-next", hold: bool = False) -> dict:
        body = (pmb.TEAMMATE_HOLD.format(login="someone") + "\n\n" if hold else "") + \
            f"Reverts #57280 (`{culprit}`): the post-merge batch run x found `{job}` red on {branch}; ..."
        return {"title": pmb.revert_title("a.rows in Rust (#57280)", job, branch), "body": body}

    def test_open_reverts_reads_title_and_body(self):
        calls = []

        def api(path):
            calls.append(path)
            return {"items": [self.revert("cmux-tui-spec / changes (2)", self.CULPRIT, hold=True),
                              self.revert("web / web-typecheck", "a" * 40, branch="main"),
                              {"title": "post-merge batch: a red on other steps is another red", "body": ""}]}

        got = pmb.open_reverts("o/r", "feat-cmux-next", api=api)
        self.assertEqual(got, {"cmux-tui-spec / changes": {self.CULPRIT}})
        self.assertEqual(len(calls), 1)
        self.assertTrue(calls[0].startswith("search/issues?"))

    def test_held_only_when_culprit_in_range(self):
        reverts = {"cmux-tui-spec / changes": {self.CULPRIT}}
        span = lambda good, bad: ["b" * 40, self.CULPRIT, bad]
        self.assertEqual(pmb.held_by_revert("cmux-tui-spec / changes (1)", "g" * 40, "c" * 40, reverts, span), self.CULPRIT)
        self.assertEqual(pmb.held_by_revert("cmux-tui-spec / changes", "g" * 40, "c" * 40, reverts, lambda g, b: [b]), "")
        self.assertEqual(pmb.held_by_revert("web / web-tests", "g" * 40, "c" * 40, reverts, span), "")

    def test_off_switch(self):
        with mock.patch.dict(os.environ, {"POST_MERGE_REVERT_HOLD": "0"}):
            self.assertFalse(pmb.revert_hold_on())
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("POST_MERGE_REVERT_HOLD", None)
            self.assertTrue(pmb.revert_hold_on())

    def test_workflow_passes_the_switch_to_the_judge(self):
        text = (ROOT / ".github" / "workflows" / "cmux-next-post-merge.yml").read_text()
        self.assertIn("POST_MERGE_REVERT_HOLD: ${{ vars.POST_MERGE_REVERT_HOLD }}", text)


class JobProbeCapTest(unittest.TestCase):
    """A suite job with POST_MERGE_JOB_PROBES_PER_DAY probes in 24 h starts no new bisect from a batch run."""
    job = "web / Web tests (2/4)"

    def judge(self, probes: int, env: dict) -> tuple[list, list[str]]:
        now = pmb.datetime.now(pmb.timezone.utc)
        at = (now - pmb.timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
        old = (now - pmb.timedelta(hours=30)).strftime("%Y-%m-%dT%H:%M:%SZ")
        only = pmb.load_manifest()["web"].probe_only(self.job.partition(" / ")[2])  # web-tests-2 since cmux#66350's lone shard
        runs = [{"id": 500 + i, "display_title": f"{pmb.PROBE} web {only} at {'c' * 40} confirm red-1", "created_at": at,
                 "status": "completed"} for i in range(probes)]
        runs.append({"id": 400, "display_title": f"{pmb.PROBE} web {only} at {'c' * 40}", "created_at": old, "status": "completed"})
        with tempfile.NamedTemporaryFile("r", suffix=".md") as out:
            args = Namespace(mode="batch", manifest=str(pmb.MANIFEST), repo="o/r", branch="feat-cmux-next", run_id="70",
                             sha="f" * 40, reds_dir="", dry_run=False, summary=out.name, github_output=None)
            sent: list = []
            with mock.patch.dict(os.environ, env), mock.patch.object(pmb, "run_jobs", return_value=[]), \
                    mock.patch.object(pmb, "list_runs", return_value=runs), \
                    mock.patch.object(pmb, "new_reds", return_value=([(self.job, "web", "a" * 40)], [])), \
                    mock.patch.object(pmb, "stuck_reds", return_value=[]), \
                    mock.patch.object(pmb, "red_states", return_value=""), \
                    mock.patch.object(pmb, "dispatch_probe", lambda repo, branch, probe: sent.append(probe)):
                self.assertEqual(pmb.cmd_judge(args), 0)
            return sent, out.read().splitlines()

    def test_under_the_cap_bisects(self) -> None:
        sent, _ = self.judge(pmb.DEFAULT_JOB_PROBES_PER_DAY - 1, {})
        self.assertEqual([p.job for p in sent], [self.job])

    def test_at_the_cap_names_only(self) -> None:
        sent, lines = self.judge(pmb.DEFAULT_JOB_PROBES_PER_DAY, {})
        self.assertEqual(sent, [])
        self.assertTrue(any("named only, no new bisect" in line for line in lines), lines)

    def test_probes_older_than_a_day_do_not_count_and_the_var_sets_the_cap(self) -> None:
        self.assertEqual(len(self.judge(3, {pmb.JOB_PROBES_ENV: "4"})[0]), 1)
        self.assertEqual(self.judge(4, {pmb.JOB_PROBES_ENV: "4"})[0], [])

    def test_zero_turns_the_cap_off(self) -> None:
        sent, _ = self.judge(200, {pmb.JOB_PROBES_ENV: "0"})
        self.assertEqual(len(sent), 1)


def cargo_log(*failed: str, ok: tuple = ("hub::fine",)) -> str:
    """A cargo test log that fails the tests named failed."""
    lines = [f"running {len(failed) + len(ok)} tests", *[f"test {t} ... ok" for t in ok], *[f"test {t} ... FAILED" for t in failed],
             "", "failures:", ""]
    for t in failed:
        lines += [f"---- {t} stdout ----", f"thread '{t}' panicked at src/lib.rs:1:1:", "boom", ""]
    lines += ["failures:", *[f"    {t}" for t in failed], "",
              f"test result: FAILED. {len(ok)} passed; {len(failed)} failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s"]
    return "\n".join(lines)


class PerTestRedTest(unittest.TestCase):
    """A test job's red is its failing tests, not its step (11-28): cmux-tui-spec's acpmux tests job was red on its test
    step for 47 lib tests, so every later acpmux drift on the same step read as that known red, and the confirm round at
    d5ab54e9 called its culprit a flake because the parent's runs (46209027224, 46209030544) were red for the older tests."""

    job = "cmux-tui-spec / acpmux tests (lib, hub_integration)"
    suites = {"cmux-tui-spec": pmb.Suite("cmux-tui-spec", "cmux-tui-spec.yml", ["cmux-tui/**"], {"acpmux": "acpmux tests"})}

    def steps(self, *failed: str, step: str = "Run tests", log: str | None = "", job: str = "", reads: list | None = None):
        """One run's Steps: job failed on step with these tests (log None: unreadable)."""
        job = job or self.job
        text = cargo_log(*failed) if log == "" else log

        def read(job_id):
            if reads is not None:
                reads.append(job_id)
            return text
        jobs = [{"id": 7, "name": job, "status": "completed", "conclusion": "failure",
                 "steps": [{"name": step, "conclusion": "failure"}]}]
        return pmb.failing_steps(jobs, read)

    def setup_runs(self):
        verdicts = {self.job: ("cmux-tui-spec", "failure")}
        runs = [run(3, "b" * 40, "2026-11-21T10:00:00Z"), run(2, "c" * 40, "2026-11-21T08:00:00Z"),
                run(1, "d" * 40, "2026-11-21T06:00:00Z")]
        red = ({self.job: ("cmux-tui-spec", "failure")}, True)
        older = {3: red, 2: red, 1: ({self.job: ("cmux-tui-spec", "success")}, True)}
        return verdicts, runs, older

    def test_a_log_names_its_failing_tests_or_nothing(self) -> None:
        self.assertEqual(pmb.log_tests(cargo_log("acpmux::a", "acpmux::b")), frozenset({"acpmux::a", "acpmux::b"}))
        self.assertIsNone(pmb.log_tests(None))
        self.assertIsNone(pmb.log_tests("error[E0425]: cannot find value `x`\n"))  # a compile red: no tests ran
        cut = "running 2 tests\ntest acpmux::a ... FAILED\n"  # no `test result:` line: not whole
        self.assertIsNone(pmb.log_tests(cut))

    def test_a_new_failing_test_behind_a_known_red_is_a_new_red(self) -> None:
        verdicts, runs, older = self.setup_runs()
        theirs = {3: self.steps("acpmux::old"), 2: self.steps("acpmux::old"), 1: pmb.Steps()}
        tests: dict = {}
        found, notes = pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid], self.suites,
                                    self.steps("acpmux::old", "acpmux::new"), theirs.get, tests)
        self.assertEqual(found, [(self.job, "cmux-tui-spec", "b" * 40)])
        self.assertEqual(tests, {self.job: frozenset({"acpmux::new"})})
        self.assertEqual(notes, [])
        # It is new_reds' bisect, not also a stuck red's.
        self.assertEqual(pmb.stuck_reds("a" * 40, verdicts, runs, lambda rid: older[rid], self.suites,
                                        steps=self.steps("acpmux::old", "acpmux::new"), steps_of=theirs.get), [])

    def test_the_same_failing_tests_stay_a_known_red(self) -> None:
        verdicts, runs, older = self.setup_runs()
        theirs = {3: self.steps("acpmux::old", "acpmux::new"), 2: self.steps("acpmux::old"), 1: pmb.Steps()}
        found, notes = pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid], self.suites,
                                    self.steps("acpmux::new"), theirs.get, {})
        self.assertEqual(found, [])
        self.assertIn("known red", notes[0])

    def test_unknown_tests_keep_the_step_reading(self) -> None:
        verdicts, runs, older = self.setup_runs()
        for theirs in ({3: self.steps(log=None), 2: self.steps(log=None), 1: pmb.Steps()},  # unreadable earlier log
                       {3: {self.job: frozenset({"Run tests"})}, 2: {self.job: frozenset({"Run tests"})}, 1: {}}):  # no log reader
            found, notes = pmb.new_reds("a" * 40, verdicts, runs, lambda rid: older[rid], self.suites,
                                        self.steps("acpmux::new"), theirs.get, {})
            self.assertEqual(found, [])
            self.assertIn("known red", notes[0])
        # A job not named a test job never has its log read.
        reads: list = []
        mine = self.steps("acpmux::new", job="cmux-tui-spec / clippy", reads=reads)
        self.assertIsNone(mine.tests("cmux-tui-spec / clippy"))
        self.assertEqual(reads, [])

    def test_a_stuck_red_gets_its_green_where_its_tests_passed(self) -> None:
        # Run 3 and this run fail old and new; run 2 fails old only: new is stuck since run 3, green for it at run 2.
        verdicts, runs, older = self.setup_runs()
        theirs = {3: self.steps("acpmux::old", "acpmux::new"), 2: self.steps("acpmux::old"), 1: pmb.Steps()}
        tests: dict = {}
        stuck = pmb.stuck_reds("a" * 40, verdicts, runs, lambda rid: older[rid], self.suites,
                               steps=self.steps("acpmux::old", "acpmux::new"), steps_of=theirs.get, tests=tests)
        self.assertEqual(stuck, [(self.job, "cmux-tui-spec", "c" * 40, "b" * 40)])
        self.assertEqual(tests, {self.job: frozenset({"acpmux::new"})})

    def probe(self, confirm: str = "") -> "pmb.Probe":
        return pmb.Probe("cmux-tui-spec", self.job, "", "e" * 40, "c" * 40, "d" * 40, "60", confirm=confirm,
                         step=pmb.probe_step({self.job: frozenset({"Run tests"})}, self.job, frozenset({"acpmux::new"})))

    def test_a_probe_is_red_only_for_its_own_tests(self) -> None:
        verdicts = {self.job: ("cmux-tui-spec", "failure")}
        self.assertEqual(self.probe().step, "Run tests|test:acpmux::new")
        self.assertEqual(pmb.probe_conclusion(verdicts, self.probe(), self.steps("acpmux::old")), "success")
        self.assertEqual(pmb.probe_conclusion(verdicts, self.probe(), self.steps("acpmux::old", "acpmux::new")), "failure")
        # An unreadable log, or no test step at all, is judged by the step as before.
        self.assertEqual(pmb.probe_conclusion(verdicts, self.probe(), self.steps(log=None)), "failure")
        self.assertEqual(pmb.probe_conclusion(verdicts, self.probe(), self.steps(log=None, step="Build")), "success")

    def test_a_confirm_at_a_parent_red_for_older_tests_names_the_culprit(self) -> None:
        p = self.probe("red-1")
        others = pmb.confirm_probes(p, p.bad, p.good)
        runs = [{"id": 80 + n, "status": "completed", "display_title": pmb.probe_title(o)} for n, o in enumerate(others) if o.confirm != "red-1"]
        steps = {80 + n: self.steps("acpmux::old", "acpmux::new") if o.confirm.startswith("red") else self.steps("acpmux::old")
                 for n, o in enumerate(others)}
        jobs_of = lambda rid: ({self.job: ("cmux-tui-spec", "failure")}, True)
        self.assertEqual(pmb.judge_confirm(p, "failure", 90, runs, jobs_of, steps.get)[0], "culprit")
        # By step alone (the old reading) the parent's red was the culprit's: a flake.
        bare = {rid: {self.job: frozenset({"Run tests"})} for rid in steps}
        self.assertEqual(pmb.judge_confirm(pmb.Probe(**{**p.__dict__, "step": "Run tests"}), "failure", 90, runs, jobs_of, bare.get)[0], "flake")

    def test_a_runs_log_is_read_once_and_legs_merge(self) -> None:
        reads: list = []
        logs = {7: cargo_log("acpmux::a"), 8: cargo_log("acpmux::b")}
        jobs = [{"id": i, "name": f"cmux-tui-spec / acpmux tests ({leg})", "status": "completed", "conclusion": "failure",
                 "steps": [{"name": "Run tests", "conclusion": "failure"}]} for i, leg in ((7, "lib"), (8, "integration"))]
        steps = pmb.failing_steps(jobs, lambda i: reads.append(i) or logs[i])
        self.assertEqual(steps.tests(self.job), frozenset({"acpmux::a", "acpmux::b"}))
        self.assertEqual(steps.tests(self.job), frozenset({"acpmux::a", "acpmux::b"}))
        self.assertEqual(sorted(reads), [7, 8])
        self.assertEqual(dict(steps), {j["name"]: frozenset({"Run tests"}) for j in jobs})

    def test_a_long_test_list_leaves_the_step_alone(self) -> None:
        many = frozenset(f"acpmux::t{n:05d}_{'x' * 40}" for n in range(1000))
        self.assertEqual(pmb.probe_step({self.job: frozenset({"Run tests"})}, self.job, many), "Run tests")

    def test_an_unreadable_log_is_none(self) -> None:
        failed = lambda argv, **kw: subprocess.CompletedProcess(argv, 1, b"", b"HTTP 410")
        with mock.patch.object(pmb, "read_tokens", return_value=[""]):
            self.assertIsNone(pmb.job_log("o/r", 7, run=failed))
            ok = lambda argv, **kw: subprocess.CompletedProcess(argv, 0, "test result: ok".encode(), b"")
            self.assertEqual(pmb.job_log("o/r", 7, run=ok), "test result: ok")


if __name__ == "__main__":
    unittest.main()


class JudgeDeferTest(unittest.TestCase):
    """A judge rate limited past POST_MERGE_JUDGE_DEFER_SECONDS gives back its runner and the next tick reruns it
    alone (probe run 46538462440, 11-30 23:42Z: 14 min on a cmux-linux runner to sleep 832 s)."""

    def tearDown(self) -> None:
        pmb.JUDGE_DEFER["seconds"] = 0.0

    def test_a_long_wait_defers_instead_of_sleeping(self) -> None:
        pmb.JUDGE_DEFER["seconds"] = 180.0
        pmb.API_WAIT_BUDGET["seconds"] = 3900.0
        slept = []
        limited = lambda *a, **k: subprocess.CompletedProcess(a, 1, "", "API rate limit exceeded (HTTP 403)")  # noqa: E731
        with mock.patch("sys.stderr"), self.assertRaises(pmb.RateLimitDeferred) as ctx:
            pmb.gh_api("repos/o/r/actions/runs/1", run=limited, sleep=slept.append, clock=lambda: 1000.0,
                       reset_at=lambda: 1832.0, tokens=["a"])
        self.assertEqual(slept, [])
        self.assertEqual(ctx.exception.reset, 1832.0)
        self.assertNotIsInstance(ctx.exception, RuntimeError)

    def test_a_short_wait_still_sleeps(self) -> None:
        pmb.JUDGE_DEFER["seconds"] = 180.0
        pmb.API_WAIT_BUDGET["seconds"] = 3900.0
        slept, calls = [], []

        def run_(argv, **_):
            calls.append(argv)
            if len(calls) == 1:
                return subprocess.CompletedProcess(argv, 1, "", "API rate limit exceeded (HTTP 403)")
            return subprocess.CompletedProcess(argv, 0, '{"ok": 1}', "")

        with mock.patch("sys.stderr"):
            got = pmb.gh_api("repos/o/r/x", run=run_, sleep=slept.append, clock=lambda: 1000.0,
                             reset_at=lambda: 1060.0, tokens=["a"])
        self.assertEqual(got, {"ok": 1})
        self.assertEqual(slept, [65.0])

    def test_defer_seconds_reads_the_variable(self) -> None:
        self.assertEqual(pmb.defer_seconds(None), pmb.DEFER_DEFAULT_SECONDS)
        self.assertEqual(pmb.defer_seconds("0"), 0.0)
        self.assertEqual(pmb.defer_seconds("x"), pmb.DEFER_DEFAULT_SECONDS)

    def test_main_marks_the_deferral_for_the_workflow_step(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"RUNNER_TEMP": tmp}), \
                mock.patch("sys.stdout"):
            self.assertEqual(pmb.defer_judge(pmb.RateLimitDeferred("x", 1832.0)), pmb.DEFER_EXIT)
            self.assertTrue(Path(tmp, pmb.DEFER_MARK).exists())

    def test_the_workflow_step_names_the_deferral(self) -> None:
        doc = yaml.safe_load(WORKFLOW.read_text())
        steps = doc["jobs"]["judge"]["steps"]
        names = [st.get("name") for st in steps]
        self.assertIn(pmb.DEFER_STEP, names)
        step = steps[names.index(pmb.DEFER_STEP)]
        self.assertIn(pmb.DEFER_MARK, step["run"])
        judge = next(st for st in steps if st.get("id") == "judge")
        self.assertIn("POST_MERGE_JUDGE_DEFER_SECONDS", judge["env"])

    def test_the_tick_reruns_a_deferred_judge_alone_and_starts_no_batch(self) -> None:
        posts = []
        deferred = {"id": 77, "name": "judge", "conclusion": "failure",
                    "steps": [{"name": "Judge the run", "conclusion": "failure"},
                              {"name": pmb.DEFER_STEP, "conclusion": "failure"}]}
        jobs = {9: [deferred]}

        def api(path, method="GET", fields=None, **_):
            if method == "POST":
                posts.append(path)
                return None
            if path.endswith("/commits/feat-cmux-next"):
                return {"sha": "a" * 40}
            if "/runs/" in path and "/jobs" in path:
                return {"jobs": jobs.get(int(path.split("/runs/")[1].split("/")[0]), [])}
            return None

        batch = {**run(9, "b" * 40, ago(40)), "conclusion": "failure", "run_attempt": 1}
        args = Namespace(repo="o/r", branch="feat-cmux-next", window_minutes="120", dry_run=False)
        with mock.patch.object(pmb, "gh_api", api), mock.patch.object(pmb, "list_runs", lambda repo, branch: [batch]), \
                mock.patch("sys.stdout"):
            self.assertEqual(pmb.cmd_tick(args), 0)
        self.assertIn("repos/o/r/actions/jobs/77/rerun", posts)
        self.assertFalse([p for p in posts if pmb.WORKFLOW in p])

    def test_a_judge_that_failed_for_another_reason_is_not_rerun(self) -> None:
        jobs = [{"id": 5, "name": "judge", "conclusion": "failure",
                 "steps": [{"name": pmb.DEFER_STEP, "conclusion": "skipped"}]}]
        self.assertIsNone(pmb.deferred_judge(jobs))
        old = {**run(9, "b" * 40, ago(60 * 7)), "conclusion": "failure"}
        args = Namespace(repo="o/r", dry_run=True)
        got = pmb.rerun_deferred_judges(args, [old], datetime.now(timezone.utc), lambda rid: self.fail("read"))
        self.assertEqual(got, [old])
