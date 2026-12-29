#!/usr/bin/env python3
"""Policy tests for scripts/ci/shed_superseded_runs.py over fixture runs (no network)."""

from __future__ import annotations

import contextlib
import datetime as dt
import io
import os
import sys
import threading
import unittest
from pathlib import Path
from unittest import mock

import yaml


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
SCRIPT = ROOT / "scripts/ci/shed_superseded_runs.py"
WORKFLOW = ROOT / ".github/workflows/ci-shed-superseded-runs.yml"
if str(SCRIPT.parent) not in sys.path:
    sys.path.insert(0, str(SCRIPT.parent))
import shed_superseded_runs as shed  # noqa: E402

REPO = "manaflow-ai/cmux"
TIPS = {"feature": "tip", "feat-cmux-next": "base", "release/1.2": "rel"}
_ids = iter(range(1000, 100000))


def run(**over):
    base = {
        "id": next(_ids), "status": "queued", "run_attempt": 1, "event": "pull_request",
        "head_branch": "feature", "head_sha": "old", "name": "CI", "path": ".github/workflows/ci.yml",
        "created_at": "2026-11-19T20:00:00Z", "head_repository": {"full_name": REPO},
    }
    base.update(over)
    return base


def why(r, newer=()):
    """newer: other listed runs; a base run is superseded only behind a newer run of its own workflow."""
    return shed.verdict(r, REPO, TIPS, newest=shed.newest_base_runs([r, *newer]))


def newer_push(r):
    """A later push run of r's workflow on r's branch."""
    return run(head_branch=r["head_branch"], event="push", path=r["path"], name=r["name"], head_sha="later",
               created_at="2026-11-19T21:00:00Z")


class VerdictTests(unittest.TestCase):
    def test_superseded_queued_run_is_shed(self):
        self.assertEqual(why(run()), "superseded")
        self.assertEqual(why(run(event="push")), "superseded")

    def test_gone_branch_is_shed(self):
        self.assertEqual(why(run(head_branch="deleted")), "branch-gone")

    def test_current_head_is_kept(self):
        self.assertEqual(why(run(head_sha="tip")), "keep:current-pull_request")
        self.assertEqual(why(run(event="push", head_sha="tip")), "keep:current-push")

    def test_in_progress_and_retries_are_kept(self):
        self.assertEqual(why(run(status="in_progress")), "keep:status-in_progress")
        self.assertEqual(why(run(run_attempt=2)), "keep:attempt")

    def test_other_events_and_forks_are_kept(self):
        for event in ("schedule", "workflow_dispatch", "merge_group", "issue_comment"):
            self.assertTrue(why(run(event=event)).startswith("keep:event-"), event)
        self.assertEqual(why(run(head_repository={"full_name": "someone/cmux"})), "keep:fork")
        self.assertEqual(why(run(head_repository=None)), "keep:fork")

    def test_protected_branches_are_kept(self):
        for branch in ("master", "release/1.2", "nightly-next", "gh-pages", ""):
            for event in ("push", "pull_request", "workflow_run"):
                self.assertEqual(why(run(head_branch=branch, event=event)), "keep:protected-branch", branch)

    def test_lane_workflow_run_of_a_replaced_head_is_shed(self):
        self.assertEqual(why(run(event="workflow_run")), "superseded")
        self.assertEqual(why(run(event="workflow_run", head_sha="tip")), "keep:current-workflow_run")
        self.assertEqual(why(run(event="workflow_run", head_branch="deleted")), "branch-gone")

    def test_base_push_runs_are_shed_only_when_a_newer_push_replaced_them(self):
        base = dict(head_branch="feat-cmux-next", event="push")
        old = run(**base)
        self.assertEqual(why(old, [newer_push(old)]), "superseded-base")
        # The tip's own run is never touched: the newest head is always tested.
        self.assertEqual(why(run(**base, head_sha="base")), "keep:current-push")
        # Only push runs: any other base event answers one event, not one commit.
        for event in ("pull_request", "workflow_run", "schedule", "workflow_dispatch", "issue_comment"):
            self.assertEqual(why(run(head_branch="feat-cmux-next", event=event)), f"keep:event-{event}", event)
        # A base branch missing from the tips read is unread, never "gone".
        self.assertEqual(why(run(head_branch="main", event="push")), "keep:base-unread")
        self.assertEqual(why(run(**base, run_attempt=2)), "keep:attempt")
        self.assertEqual(why(run(**base, head_repository={"full_name": "someone/cmux"})), "keep:fork")

    def test_base_publishing_workflows_keep_every_push(self):
        base = dict(head_branch="feat-cmux-next", event="push")
        for path in shed.BASE_KEEP_PATHS:
            self.assertEqual(why(run(**base, path=path)), "keep:publishes-per-commit", path)
            # On a lane branch the same workflow is shed like any other.
            self.assertEqual(why(run(event="push", path=path)), "superseded", path)
        for name in ("Nightly NEXT", "Dev build", "Promote", "Release", "Publish"):
            self.assertEqual(why(run(**base, name=name)), "keep:protected-workflow", name)

    def test_base_range_workflows_keep_each_push_until_their_next_success(self):
        base = dict(head_branch="feat-cmux-next", event="push")
        for path in shed.BASE_RANGE_PATHS:
            old = run(**base, path=path, created_at="2026-12-07T20:02:17Z")
            newer = run(**base, path=path, head_sha="later", created_at="2026-12-07T20:03:42Z")
            self.assertEqual(why(old, [newer]), "keep:answers-every-push-since", path)
            # Range coverage only applies to the base branches whose later pushes it covers.
            self.assertEqual(why(run(event="push", path=path)), "superseded", path)


    def test_a_path_filtered_base_run_is_kept_until_its_own_workflow_runs_again(self):
        # 2026-11-29: cmux-mobile-ffi.yml runs only on its paths, so its runs are almost never at the tip. Each
        # unrelated merge shed its queued run (46232701513, 46233535519, 46234469660) and the FFI release never ran.
        ffi = dict(head_branch="feat-cmux-next", event="push", name="cmux-mobile-ffi",
                   path=".github/workflows/cmux-mobile-ffi.yml")
        old = run(**ffi, created_at="2026-11-29T06:15:59Z")
        newest = run(**ffi, created_at="2026-11-29T06:39:34Z")
        other = run(head_branch="feat-cmux-next", event="push", head_sha="base", created_at="2026-11-29T06:50:00Z")
        self.assertEqual(why(newest, [old, other]), "keep:newest-of-workflow")
        self.assertEqual(why(old, [newest, other]), "superseded-base")
        # Another branch's or another workflow's newer run does not supersede it.
        self.assertEqual(why(old, [other, run(**{**ffi, "head_branch": "main"}, created_at="2026-11-29T07:00:00Z")]),
                         "keep:newest-of-workflow")
        # Same created_at: the higher run id is the newer one.
        twin = run(**ffi, created_at="2026-11-29T06:15:59Z")
        self.assertEqual(why(old, [twin]), "superseded-base")
        self.assertEqual(why(twin, [old]), "keep:newest-of-workflow")
        # Lane branches are unchanged: the branch tip alone supersedes.
        self.assertEqual(why(run(event="push", path=ffi["path"])), "superseded")
        picks, counts = shed.plan([old, newest, other], REPO, TIPS, 10)
        self.assertEqual([(r["id"], w) for r, w in picks], [(old["id"], "superseded-base")])


class RetiredRouteTests(unittest.TestCase):
    NEXT = ".github/workflows/cmux-next.yml"

    def test_tip_pr_run_of_a_retired_route_created_before_the_move_is_shed(self):
        r = run(head_sha="tip", path=self.NEXT, name="cmux-next \u00b7 abc", created_at="2026-11-25T00:17:22Z")
        self.assertEqual(why(r), "retired-route")
        self.assertEqual([w for _, w in shed.plan([r], REPO, TIPS, 10)[0]], ["retired-route"])

    def test_runs_after_the_move_other_workflows_events_and_retries_are_kept(self):
        self.assertEqual(why(run(head_sha="tip", path=self.NEXT, created_at="2026-11-25T01:00:00Z")),
                         "keep:current-pull_request")
        self.assertEqual(why(run(head_sha="tip", created_at="2026-11-25T00:17:22Z")), "keep:current-pull_request")
        self.assertEqual(why(run(head_sha="tip", path=self.NEXT, event="push", created_at="2026-11-25T00:17:22Z")),
                         "keep:current-push")
        self.assertEqual(why(run(head_branch="feat-cmux-next", head_sha="base", event="push", path=self.NEXT,
                                 created_at="2026-11-25T00:17:22Z")), "keep:current-push")
        self.assertEqual(why(run(head_sha="tip", path=self.NEXT, run_attempt=2, created_at="2026-11-25T00:17:22Z")),
                         "keep:attempt")

    def test_in_progress_retired_run_is_shed_only_when_unstarted(self):
        r = run(status="in_progress", head_sha="tip", path=self.NEXT, created_at="2026-11-25T00:17:22Z")
        self.assertEqual([x["id"] for x in shed.needs_jobs([r], REPO, TIPS, 5)], [r["id"]])
        self.assertEqual(shed.verdict(r, REPO, TIPS, {r["id"]: [job(), job(status="completed")]}), "retired-route")
        self.assertEqual(shed.verdict(r, REPO, TIPS, {r["id"]: [job(status="in_progress")]}), "keep:running")


def job(status="queued", **over):
    return {"status": status, "runner_id": None, "runner_name": None, "steps": [], **over}


class BaseAutofixCarrierTests(unittest.TestCase):
    """2026-11-24: cmux-next base autofix completed no run for 15 hours. Its run on a pushed commit waits up to 45
    minutes for that push's exports, then queues "action exports (Mac)"; by then base has moved, the run has nothing
    running, and each sweep cancelled it as superseded-base (run 45371841534, sweep 45378739122) although it carries
    the exports of every run that deferred to it."""

    PATH = ".github/workflows/cmux-next-base-autofix.yml"

    def carrier(self, **over):
        r = {
            "id": 45371841534, "status": "in_progress", "run_attempt": 1, "event": "push",
            "head_branch": "feat-cmux-next", "head_sha": "7e9b5a72dd", "name": "cmux-next base autofix",
            "path": self.PATH, "created_at": "2026-11-24T10:08:10Z",
            "head_repository": {"full_name": "manaflow-ai/cmux"},
        }
        r.update(over)
        return r

    def why(self, r, jobs=None):
        return shed.verdict(r, "manaflow-ai/cmux", {"feat-cmux-next": "newer-tip", "feature": "tip"}, jobs)

    def test_carrier_whose_mac_exports_wait_for_a_runner_is_kept_after_base_moves(self):
        r = self.carrier()
        done = {"status": "completed", "runner_id": 7, "steps": [{"name": "x"}]}
        waiting = {"status": "queued", "name": "action exports (Mac)", "runner_id": 0, "steps": []}
        pending = {"status": "queued", "name": "autofix feat-cmux-next", "runner_id": 0, "steps": []}
        jobs = {r["id"]: [dict(done, name="action areas the push touched"),
                          dict(done, name="exports from the push's generated files"), waiting, pending]}
        # The ordering that starved it: nothing of the run is running, and its commit is no longer the tip.
        self.assertTrue(shed.unstarted(jobs[r["id"]]))
        self.assertEqual(self.why(r, jobs), "keep:answers-every-push-since")
        self.assertEqual(self.why(self.carrier(status="queued")), "keep:answers-every-push-since")
        picks, counts = shed.plan([r, self.carrier(id=2, status="queued")], "manaflow-ai/cmux",
                                  {"feat-cmux-next": "newer-tip"}, 100, jobs)
        self.assertEqual((picks, counts), ([], {"keep:answers-every-push-since": 2}))

    def test_only_the_base_push_run_of_that_workflow_is_kept(self):
        # Another base push workflow in the same state is still shed, and so is this workflow on a lane branch.
        other = self.carrier(path=".github/workflows/ci.yml", name="CI", status="queued")
        later = dict(other, id=other["id"] + 1, created_at="2026-11-24T10:20:00Z")
        self.assertEqual(shed.verdict(other, "manaflow-ai/cmux", {"feat-cmux-next": "newer-tip"},
                                      newest=shed.newest_base_runs([other, later])), "superseded-base")
        self.assertEqual(self.why(self.carrier(head_branch="feature", status="queued")), "superseded")


class UnstartedTests(unittest.TestCase):
    def test_only_a_run_with_nothing_running_or_claimed_is_unstarted(self):
        self.assertTrue(shed.unstarted([job("completed"), job()]))
        self.assertTrue(shed.unstarted([job(), job()]))
        self.assertFalse(shed.unstarted([]))  # nothing read: not known to be unstarted
        self.assertFalse(shed.unstarted([job("completed")]))  # nothing left to stop
        self.assertFalse(shed.unstarted([job(), job("in_progress")]))
        self.assertFalse(shed.unstarted([job(runner_id=7)]))
        self.assertFalse(shed.unstarted([job(runner_name="r")]))
        self.assertFalse(shed.unstarted([job(steps=[{"name": "Set up job"}])]))
        self.assertFalse(shed.unstarted([job("waiting")]))

    def test_in_progress_run_is_shed_only_with_its_jobs_read_and_unstarted(self):
        r = run(status="in_progress")
        self.assertEqual(shed.verdict(r, REPO, TIPS), "keep:status-in_progress")
        self.assertEqual(shed.verdict(r, REPO, TIPS, {}), "keep:status-in_progress")
        self.assertEqual(shed.verdict(r, REPO, TIPS, {r["id"]: [job("completed"), job()]}), "superseded")
        self.assertEqual(shed.verdict(r, REPO, TIPS, {r["id"]: [job(), job("in_progress")]}), "keep:running")
        tip = run(status="in_progress", head_sha="tip")
        self.assertEqual(shed.verdict(tip, REPO, TIPS, {tip["id"]: [job()]}), "keep:current-pull_request")
        for status in ("completed", "waiting", "requested", "pending"):
            self.assertEqual(why(run(status=status)), f"keep:status-{status}", status)

    def test_needs_jobs_reads_only_in_progress_runs_it_would_shed_oldest_first_under_the_cap(self):
        a = run(status="in_progress", created_at="2026-11-19T20:03:00Z")
        b = run(status="in_progress", created_at="2026-11-19T20:01:00Z")
        c = run(status="in_progress", created_at="2026-11-19T20:02:00Z", head_branch="feat-cmux-next", event="push")
        kept = [newer_push(c), run(status="in_progress", head_sha="tip"), run(), run(status="in_progress", name="Nightly NEXT"),
                run(status="in_progress", head_branch="feat-cmux-next", event="workflow_run")]
        got = shed.needs_jobs([a, b, c, a, *kept], REPO, TIPS, 300)
        self.assertEqual([r["id"] for r in got], [b["id"], c["id"], a["id"]])
        self.assertEqual([r["id"] for r in shed.needs_jobs([a, b, c, kept[0]], REPO, TIPS, 2)], [b["id"], c["id"]])
        # Without a newer run of its workflow, the base run is not shed, so its jobs are not read.
        self.assertEqual([r["id"] for r in shed.needs_jobs([a, b, c], REPO, TIPS, 300)], [b["id"], a["id"]])
        self.assertEqual(shed.needs_jobs([a, b], REPO, TIPS, 0), [])
        self.assertEqual(shed.needs_jobs([a, b], REPO, TIPS, -1), [])

    def test_protected_workflows_are_kept(self):
        for name in ("Web validation", "Nightly NEXT", "Dev build", "Promote", "Release", "TestFlight",
                     "App Store upload", "Deploy web", "Publish", "Sign and notarize"):
            self.assertEqual(why(run(name=name)), "keep:protected-workflow", name)
        self.assertEqual(why(run(path=".github/workflows/nightly-next-tick.yml")), "keep:protected-workflow")
        self.assertEqual(why(run(path=".github/workflows/web-validation.yml")), "keep:protected-workflow")


class BaseStartedTests(unittest.TestCase):
    """2026-12-05: every backend.yml push run on feat-cmux-next from 06:28Z to 12:34Z was cancelled. Run 47512106971
    finished its development deploy and gates, its next jobs waited for runners, a newer push was listed, and sweep
    47513346798 shed it as superseded-base; the newer run met the same end, so base had no backend verdict."""

    def backend(self, **over):
        # A base push workflow with no push group of its own; backend.yml itself is now kept outright (below).
        return run(**{"head_branch": "feat-cmux-next", "event": "push", "status": "in_progress", "name": "rust workspaces",
                      "path": ".github/workflows/rust-workspaces.yml", **over})

    def test_backend_push_runs_are_kept_even_when_no_job_has_a_runner(self):
        """2026-12-06 00:33Z to 02:26Z: cmux-linux wait was about 9 min, pushes landed every few minutes, and each
        backend.yml push run (47598225414 by the 02:33Z sweep) was shed with every job still queued. backend.yml's push
        concurrency group already keeps one running and the newest pending."""
        for status in ("queued", "in_progress"):
            r = run(head_branch="feat-cmux-next", event="push", status=status, name="backend",
                    path=".github/workflows/backend.yml")
            jobs = {r["id"]: [job(name="workerd-changes"), job(name="api-workerd-scope")]}
            self.assertEqual(shed.verdict(r, REPO, TIPS, jobs, shed.newest_base_runs([r, newer_push(r)])),
                             "keep:coalesces-its-own-pushes", status)
            picks, _ = shed.plan([r, newer_push(r)], REPO, TIPS, 10, jobs)
            self.assertEqual(picks, [], status)
        lane = run(head_branch="feature", event="push", status="queued", name="backend", path=".github/workflows/backend.yml")
        self.assertEqual(why(lane), "superseded")

    def test_a_base_push_run_with_a_finished_job_is_kept_behind_a_newer_push(self):
        r = self.backend()
        jobs = {r["id"]: [job("completed", name="deploy-development", runner_id=3), job(name="test")]}
        self.assertTrue(shed.unstarted(jobs[r["id"]]))  # nothing running: the old rule shed it
        self.assertEqual(shed.verdict(r, REPO, TIPS, jobs, shed.newest_base_runs([r, newer_push(r)])),
                         "keep:base-started")
        picks, counts = shed.plan([r, newer_push(r)], REPO, TIPS, 10, jobs)
        self.assertEqual(picks, [])
        self.assertEqual(counts["keep:base-started"], 1)

    def test_a_started_base_run_stuck_on_a_runner_past_the_cap_is_shed(self):
        """A started base run whose last job waits on a runner holds its group (no cancel on base, cmux#75047) for
        up to GitHub's 24 h queue limit; past BASE_STUCK_MINUTES behind a newer push of its workflow it is shed."""
        now = dt.datetime(2026, 12, 13, 4, 0, tzinfo=dt.timezone.utc)
        old, young = ((now - dt.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
                      for m in (shed.BASE_STUCK_MINUTES + 1, 5))
        r = self.backend()
        newest = shed.newest_base_runs([r, newer_push(r)])
        stuck = {r["id"]: [job("completed", runner_id=3, created_at=old), job(name="mac", created_at=old)]}
        self.assertEqual(shed.verdict(r, REPO, TIPS, stuck, newest, now), "superseded-base-stuck")
        picks, _ = shed.plan([r, newer_push(r)], REPO, TIPS, 10, stuck, now)
        self.assertEqual([w for _, w in picks], ["superseded-base-stuck"])
        waiting = {r["id"]: [job("completed", runner_id=3, created_at=old), job(name="mac", created_at=young)]}
        self.assertEqual(shed.verdict(r, REPO, TIPS, waiting, newest, now), "keep:base-started")
        self.assertEqual(shed.verdict(r, REPO, TIPS, stuck, shed.newest_base_runs([r]), now), "keep:base-started")
        running = {r["id"]: [job("in_progress", runner_id=3, created_at=old), job(created_at=old)]}
        self.assertEqual(shed.verdict(r, REPO, TIPS, running, newest, now), "keep:running")
        self.assertEqual(shed.verdict(r, REPO, TIPS, stuck, newest), "keep:base-started")  # no clock: never shed
        self.assertFalse(shed.base_stuck([job("completed", created_at=old), job(created_at=None)], now))

    def test_a_base_push_run_that_never_started_is_still_shed(self):
        r = self.backend()
        jobs = {r["id"]: [job(name="workerd-changes"), job(name="test")]}
        self.assertEqual(shed.verdict(r, REPO, TIPS, jobs, shed.newest_base_runs([r, newer_push(r)])),
                         "superseded-base")
        queued = self.backend(status="queued")
        self.assertEqual(why(queued, [newer_push(queued)]), "superseded-base")

    def test_lane_runs_with_finished_jobs_are_still_shed(self):
        r = run(status="in_progress")
        self.assertEqual(shed.verdict(r, REPO, TIPS, {r["id"]: [job("completed"), job()]}), "superseded")

    def test_base_started_reads_finished_and_claimed_jobs(self):
        self.assertFalse(shed.base_started(None))
        self.assertFalse(shed.base_started([job(), job()]))
        self.assertTrue(shed.base_started([job("completed"), job()]))
        self.assertTrue(shed.base_started([job(runner_name="r")]))
        self.assertTrue(shed.base_started([job(steps=[{"name": "Set up job"}])]))


class PlanTests(unittest.TestCase):
    def test_plan_caps_dedupes_and_orders_oldest_first(self):
        a = run(created_at="2026-11-19T20:03:00Z")
        b = run(created_at="2026-11-19T20:01:00Z")
        c = run(created_at="2026-11-19T20:02:00Z")
        keep = run(head_sha="tip")
        picks, counts = shed.plan([a, b, c, a, keep], REPO, TIPS, 2)
        self.assertEqual([r["id"] for r, _ in picks], [b["id"], c["id"]])
        self.assertEqual(counts, {"superseded": 3, "keep:current-pull_request": 1})

    def test_zero_cap_cancels_nothing(self):
        self.assertEqual(shed.plan([run()], REPO, TIPS, 0)[0], [])

    def test_plan_sheds_base_and_unstarted_runs_with_their_own_verdicts(self):
        base = run(head_branch="feat-cmux-next", event="push", created_at="2026-11-19T20:01:00Z")
        idle = run(status="in_progress", created_at="2026-11-19T20:02:00Z")
        busy = run(status="in_progress", created_at="2026-11-19T20:03:00Z")
        unread = run(status="in_progress", created_at="2026-11-19T20:04:00Z")
        later = newer_push(base)
        jobs = {idle["id"]: [job()], busy["id"]: [job("in_progress")]}
        picks, counts = shed.plan([base, idle, busy, unread, later], REPO, TIPS, 10, jobs)
        self.assertEqual([(r["id"], w) for r, w in picks], [(base["id"], "superseded-base"), (idle["id"], "superseded")])
        self.assertEqual(counts, {"superseded-base": 1, "superseded": 1, "keep:running": 1,
                                  "keep:status-in_progress": 1, "keep:newest-of-workflow": 1})


class WindowTests(unittest.TestCase):
    def test_windows_split_until_under_cap_and_cover_range(self):
        start = dt.datetime(2026, 11, 19, tzinfo=dt.timezone.utc)
        end = start + dt.timedelta(hours=24)
        # 5,000 runs spread evenly over the day.
        density = 5000 / (end - start).total_seconds()

        def total(lo, hi):
            return int(((hi - lo).total_seconds() + 1) * density)

        parts = sorted(shed.windows(start, end, total))
        self.assertGreater(len(parts), 5)
        self.assertTrue(all(total(lo, hi) <= shed.LIST_CAP for lo, hi in parts))
        self.assertEqual(parts[0][0], start)
        self.assertEqual(parts[-1][1], end)
        for (_, hi), (lo, _) in zip(parts, parts[1:]):
            self.assertEqual(lo - hi, dt.timedelta(seconds=1))

    def test_small_range_is_one_window(self):
        start = dt.datetime(2026, 11, 19, tzinfo=dt.timezone.utc)
        self.assertEqual(shed.windows(start, start + dt.timedelta(hours=1), lambda lo, hi: 10),
                         [(start, start + dt.timedelta(hours=1))])

    def test_oversized_second_is_reported_instead_of_truncated(self):
        start = dt.datetime(2026, 11, 19, tzinfo=dt.timezone.utc)
        with self.assertRaises(shed.WindowTooDense):
            shed.windows(start, start + dt.timedelta(seconds=1), lambda lo, hi: shed.LIST_CAP + 1)

    def test_ls_remote_parse(self):
        text = "abc\trefs/heads/feature\ndef\trefs/heads/a/b\n123\trefs/tags/v1\n"
        self.assertEqual(shed.parse_ls_remote(text), {"feature": "abc", "a/b": "def"})


class QueueReadTests(unittest.TestCase):
    def test_dense_window_skips_the_sweep(self):
        start = dt.datetime(2026, 11, 19, tzinfo=dt.timezone.utc)
        gh = shed.GitHub(REPO, "token")
        gh.queued_total = lambda lo, hi, status="queued": shed.LIST_CAP + 1
        self.assertEqual(gh.queued_runs(start, start + dt.timedelta(seconds=1)), ([], 1))


class WorkflowTests(unittest.TestCase):
    def setUp(self):
        self.doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        self.job = workflow_jobs.jobs(self.doc)["shed"]

    def test_scheduled_every_ten_minutes_and_dispatchable(self):
        on = self.doc.get("on", self.doc.get(True))
        self.assertEqual(on["schedule"], [{"cron": "*/10 * * * *"}])
        self.assertIn("workflow_dispatch", on)

    def test_runs_on_owned_label_never_blacksmith_or_hosted(self):
        runs_on = workflow_jobs.single_runs_on(self.job)
        # A literal (cmux#53974): the queue-management label. GitHub's own machine only in another owner's copy of the repo.
        self.assertEqual(runs_on, "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-gate-queue' }}")
        self.assertNotIn("vars.", runs_on)
        for bad in ("blacksmith", "RUNNER_POOLS", "LINUX_RUNNER", "cmux-fleet-linux"):
            self.assertNotIn(bad, runs_on)

    def test_token_scope_and_serialized_sweeps(self):
        self.assertEqual(self.doc["permissions"], {})
        self.assertEqual(self.job["permissions"], {"actions": "write", "contents": "read"})
        self.assertEqual(workflow_jobs.environment_spec(self.job), {"name": "ci-bot", "deployment": False})
        self.assertEqual(self.doc["concurrency"]["cancel-in-progress"], False)

    def test_shed_uses_app_token_with_workflow_fallback(self):
        mint = next(step for step in self.job["steps"] if step.get("id") == "cmux-bot-token")
        self.assertEqual(mint["if"], "vars.CMUX_BOT_APP_ID != ''")
        self.assertTrue(mint["continue-on-error"])
        self.assertEqual(mint["with"]["permission-actions"], "write")
        self.assertEqual(mint["with"]["permission-contents"], "read")
        cancel = next(step for step in self.job["steps"] if step.get("name") == "Cancel queued runs nobody will read")
        self.assertEqual(cancel["env"]["GH_TOKEN"], "${{ steps.cmux-bot-token.outputs.token || github.token }}")


class SweepTests(unittest.TestCase):
    """main() over a fake GitHub: what the sweep cancels after its read right before each cancel."""

    def sweep(self, queued, jobs):
        cancelled: list[int] = []

        class FakeGitHub:
            calls = 0

            def __init__(self, repo, token):
                pass

            def branch_tips(self):
                return dict(TIPS)

            def queued_runs(self, since, until, status="queued"):
                return ([r for r in queued if r["status"] == status], 0)

            def run_jobs(self, run_id):
                return jobs.get(run_id)

            def cancel(self, run_id):
                cancelled.append(run_id)

        real, env = shed.GitHub, dict(os.environ)
        shed.GitHub = FakeGitHub
        os.environ.update({"GH_REPO": REPO, "GH_TOKEN": "x"})
        os.environ.pop("GITHUB_STEP_SUMMARY", None)
        try:
            with contextlib.redirect_stdout(io.StringIO()) as out:
                shed.main(["--spacing", "0"])
        finally:
            shed.GitHub = real
            os.environ.clear()
            os.environ.update(env)
        return cancelled, out.getvalue()

    def test_a_run_listed_queued_with_a_job_running_is_never_cancelled(self):
        # cmux run 45904512885 (cloud-move-kill.yml, PR #51760), 2026-11-26 22:58Z: listed queued on a superseded
        # head while its cut and pause-src drills ran mid-move on runners; the sweep cancelled it.
        drill, idle, unread = run(), run(), run()
        jobs = {drill["id"]: [{"name": "build", "status": "completed", "runner_name": "pool-1"},
                              {"name": "drill (cut)", "status": "in_progress", "runner_name": "pool-2"}],
                idle["id"]: [{"name": "build", "status": "queued", "runner_id": 0, "runner_name": None, "steps": []}],
                unread["id"]: None}
        cancelled, out = self.sweep([drill, idle, unread], jobs)
        self.assertEqual(cancelled, [idle["id"]])
        self.assertEqual(out.count("kept: a job started since the first read"), 2)

    def test_main_lists_statuses_and_reads_in_progress_jobs_concurrently_with_keepalive_pool(self):
        r1 = run(status="in_progress")
        r2 = run(status="in_progress")
        list_barrier = threading.Barrier(2, timeout=5)
        jobs_barrier = threading.Barrier(2, timeout=5)
        first_reads = set()
        first_lock = threading.Lock()
        cancelled: list[int] = []

        class ParallelFakeGitHub:
            calls = 0

            def __init__(self, repo, token):
                pass

            def branch_tips(self):
                return dict(TIPS)

            def queued_runs(self, since, until, status="queued"):
                list_barrier.wait()
                return ([r1, r2] if status == "in_progress" else [], 0)

            def run_jobs(self, run_id):
                wait = False
                with first_lock:
                    if run_id not in first_reads:
                        first_reads.add(run_id)
                        wait = True
                if wait:
                    jobs_barrier.wait()
                return [{"name": "build", "status": "queued", "runner_id": 0, "runner_name": None, "steps": []}]

            def cancel(self, run_id):
                cancelled.append(run_id)

        real, env = shed.GitHub, dict(os.environ)
        shed.GitHub = ParallelFakeGitHub
        os.environ.update({"GH_REPO": REPO, "GH_TOKEN": "x"})
        os.environ.pop("GITHUB_STEP_SUMMARY", None)
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                shed.main(["--spacing", "0"])
        finally:
            shed.GitHub = real
            os.environ.clear()
            os.environ.update(env)
        self.assertEqual(sorted(cancelled), sorted([r1["id"], r2["id"]]))

        gh = shed.GitHub(REPO, "tok")
        with mock.patch.object(shed._HTTP_POOL, "request", return_value=(200, b'{"ok": true}', {})) as pool_req:
            self.assertEqual(gh.request("GET", "/repos/manaflow-ai/cmux/actions/runs"), {"ok": True})
        pool_req.assert_called_once()


if __name__ == "__main__":
    unittest.main()
