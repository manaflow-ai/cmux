#!/usr/bin/env python3
"""Tests for scripts/ci/owned_pool_rescue.py and ci-owned-pool-rescue.yml (no network)."""

from __future__ import annotations

import dataclasses
import datetime as dt
import importlib.util
import io
import json
import sys
import tempfile
import unittest
import unittest.mock
import urllib.error
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


rescue = load("owned_pool_rescue", ROOT / "scripts/ci/owned_pool_rescue.py")

MINI = "glaeda-std-xcode-26.6"
LIGHT = "glaeda-light-xcode-26.6"
BLACKSMITH = "blacksmith-6vcpu-macos-26"
START = dt.datetime(2026, 9, 24, 12, 0, tzinfo=dt.timezone.utc)
RUN_ID = 555
HEAD = "a" * 40


def stamp(seconds: float) -> str:
    return (START + dt.timedelta(seconds=seconds)).strftime("%Y-%m-%dT%H:%M:%SZ")


def job(name, *, status="queued", labels=(), created=0, runner=""):
    return {"name": name, "status": status, "labels": list(labels), "created_at": stamp(created),
            "runner_name": runner}


class Clock:
    def __init__(self):
        self.seconds = 0.0

    def now(self):
        return START + dt.timedelta(seconds=self.seconds)

    def sleep(self, seconds):
        self.seconds += seconds


class FakeAPI:
    """Jobs come from a function of elapsed seconds; every call is recorded."""

    def __init__(self, clock, jobs, *, marker=False, head=HEAD, state="open", settles_after=10,
                 attempt_after_cancel=1, finished=lambda seconds: False, rerun_jobs=None,
                 workflow=""):
        self.clock, self.jobs_at, self.marker = clock, jobs, marker
        # Jobs of attempt 2 onwards, as a function of seconds since that attempt began.
        self.rerun_jobs = rerun_jobs or (lambda seconds: [job("macos / tests", status="completed",
                                                              labels=[BLACKSMITH])])
        self.attempt, self.rerun_at = 1, 0.0
        self.head, self.state = head, state
        self.settles_after, self.attempt_after_cancel = settles_after, attempt_after_cancel
        self.finished = finished
        self.workflow = workflow
        self.calls: list[str] = []
        self.cancelled_at: float | None = None
        self.cancel_attempt = 0

    def run(self, run_id):
        self.calls.append("run")
        if self.cancelled_at is not None and self.cancel_attempt == self.attempt:
            done = self.clock.seconds - self.cancelled_at >= self.settles_after
            # attempt_after_cancel above 1: someone else re-ran it meanwhile.
            return {"status": "completed" if done else "in_progress",
                    "run_attempt": max(self.attempt, self.attempt_after_cancel) if done else self.attempt}
        if self.attempt > 1:
            jobs = self.rerun_jobs(self.clock.seconds - self.rerun_at)
            done = bool(jobs) and all(found.get("status") == "completed" for found in jobs)
            return {"status": "completed" if done else "in_progress", "run_attempt": self.attempt}
        return {"status": "completed" if self.finished(self.clock.seconds) else "in_progress", "run_attempt": 1}

    def jobs(self, run_id, attempt):
        self.calls.append("jobs" if attempt == 1 else f"jobs:{attempt}")
        if attempt > 1:
            return self.rerun_jobs(self.clock.seconds - self.rerun_at)
        return self.jobs_at(self.clock.seconds)

    def has_artifact(self, run_id, name):
        self.calls.append(f"artifact:{name}")
        return self.marker(name) if callable(self.marker) else self.marker

    def pool_snapshot(self, now):
        return None

    def pull(self, number):
        self.calls.append("pull")
        return {"state": self.state, "head": {"sha": self.head}}

    def pull_requests_for_commit(self, sha):
        self.calls.append("commit-pulls")
        return [{"number": 42}]

    def branch_head(self, branch):
        self.calls.append(f"branch:{branch}")
        return self.head

    def cancel(self, run_id):
        self.calls.append("cancel")
        self.cancelled_at, self.cancel_attempt = self.clock.seconds, self.attempt

    def force_cancel(self, run_id):
        self.calls.append("force-cancel")

    def rerun(self, run_id, next_attempt):
        self.calls.append("rerun")
        # The attempt the re-run starts.
        assert next_attempt == self.attempt + 1, (next_attempt, self.attempt)
        # cancelled_at stays for the assertions; the cancel was of the attempt before.
        self.attempt += 1
        self.rerun_at = self.clock.seconds

    def rerun_failed(self, run_id, next_attempt):
        self.calls.append("rerun-failed")
        assert next_attempt == self.attempt + 1, (next_attempt, self.attempt)
        self.attempt += 1
        self.cancelled_at, self.rerun_at = None, self.clock.seconds

    def workflow_file(self, path, ref):
        self.calls.append(f"workflow:{path}@{ref[:12]}")
        return self.workflow

    def rerun_job(self, run_id, job_id, next_attempt):
        self.calls.append(f"rerun-job:{job_id}")
        assert next_attempt == self.attempt + 1, (next_attempt, self.attempt)


def event(**overrides):
    run = {"id": RUN_ID, "path": ".github/workflows/ci.yml", "event": "pull_request", "run_attempt": 1,
           "head_sha": HEAD, "head_repository": {"full_name": "manaflow-ai/cmux"},
           "pull_requests": [{"number": 42}]}
    run.update(overrides)
    return {"workflow_run": run}


def run_main(api, clock, *, env_extra=None, payload=None):
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp, "event.json")
        path.write_text(json.dumps(payload or event()))
        summary = Path(tmp, "summary")
        # QUEUE_ROUNDS 0 keeps a CI run's budget the configured one; QueueBudget
        # covers the default, where the picker may queue on purpose.
        env = {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_EVENT_PATH": str(path),
               "GITHUB_STEP_SUMMARY": str(summary), "POOL_OWNED": "1", "QUEUE_ROUNDS": "0",
               **(env_extra or {})}
        with unittest.mock.patch("sys.stdout", io.StringIO()):
            code = rescue.main([], env, api=api, now=clock.now, sleep=clock.sleep)
        return code, summary.read_text() if summary.exists() else ""


def changes(done_at=30):
    return lambda seconds: job("changes", status="completed" if seconds >= done_at else "in_progress")


def persistent_run(*, compile_started_at=None, queued_at=40, done_at=None):
    def jobs(seconds):
        found = [changes()(seconds)]
        if seconds >= queued_at:
            started = compile_started_at is not None and seconds >= compile_started_at
            finished = done_at is not None and seconds >= done_at
            found.append(job("macos / macOS compile admission", labels=[MINI], created=queued_at,
                             status="completed" if finished else ("in_progress" if started else "queued"),
                             runner="mini-1" if started else ""))
        return found
    return jobs


def refused_job(name="macos / macOS compile admission", *, seconds=8, steps=None, labels=(MINI,)):
    found = job(name, status="completed", labels=labels, created=40, runner="mini-1")
    found.update(conclusion="failure", started_at=stamp(41), completed_at=stamp(41 + seconds),
                 steps=[{"name": "Set up job", "conclusion": "failure"}] if steps is None else steps)
    return found


def refusing_run(refused_at=60, **kwargs):
    def jobs(seconds):
        found = [changes()(seconds)]
        if seconds >= refused_at:
            found.append(refused_job(**kwargs))
        elif seconds >= 40:
            found.append(job("macos / macOS compile admission", labels=[MINI], created=40))
        return found
    return jobs


def setup_job(*, started=41, past_setup=False):
    """An owned job its runner took, still in glaeda's hook ("Set up runner") unless past_setup."""
    found = job("macos / macOS compile admission", status="in_progress", labels=[MINI], created=40, runner="mini-1")
    found.update(started_at=stamp(started), steps=[
        {"name": "Set up job", "status": "completed", "conclusion": "success"},
        {"name": "Set up runner", "status": "completed" if past_setup else "in_progress", "conclusion": None,
         "started_at": stamp(started + 3)},
        {"name": "Checkout", "status": "in_progress" if past_setup else "queued", "conclusion": None}])
    return found


class SetupWait(unittest.TestCase):
    def test_a_job_waiting_in_setup_is_watched_then_rescued(self):
        waiting = setup_job()
        self.assertTrue(rescue.in_setup(waiting))
        self.assertFalse(rescue.in_setup(setup_job(past_setup=True)))
        early = START + dt.timedelta(seconds=41 + rescue.REFUSAL_SECONDS + 60)
        self.assertFalse(rescue.accepted(waiting, early), "a job in setup has not been accepted yet")
        self.assertTrue(rescue.accepted(setup_job(past_setup=True), early))
        look = rescue.assess([changes()(60), waiting], now=early, budget_seconds=90)
        self.assertEqual((look.action, look.waiting), ("watch", True))
        # measured from the setup step the hook waits in, not from the job's start
        self.assertEqual(rescue.assess([changes()(60), waiting], budget_seconds=90,
                                       now=START + dt.timedelta(seconds=41 + rescue.SETUP_WAIT_SECONDS)).action,
                         "watch")
        late = START + dt.timedelta(seconds=44 + rescue.SETUP_WAIT_SECONDS)
        look = rescue.assess([changes()(60), waiting], now=late, budget_seconds=90)
        self.assertEqual(look.action, "rescue")
        self.assertIn("runner setup", look.reason)
        self.assertEqual(rescue.assess([changes()(60), setup_job(past_setup=True)], now=late,
                                       budget_seconds=90).action, "watch")
        # a job that entered setup late is judged before the watch ends, but not before the queued budget
        soon = START + dt.timedelta(seconds=44 + 300)
        self.assertEqual(rescue.assess([changes()(60), waiting], now=soon, budget_seconds=90,
                                       deadline=soon + dt.timedelta(seconds=rescue.END_MARGIN_SECONDS)).action,
                         "rescue")
        early_close = START + dt.timedelta(seconds=44 + 30)
        self.assertEqual(rescue.assess([changes()(60), waiting], now=early_close, budget_seconds=90,
                                       deadline=early_close).action, "watch")
        # a sibling still running is not cancelled for it, until the watch is about to end
        shard = job("macos / shard", status="in_progress", labels=[MINI], runner="mini-2")
        look = rescue.assess([changes()(60), waiting, shard], now=late, budget_seconds=90)
        self.assertEqual((look.action, look.waiting), ("watch", True))
        look = rescue.assess([changes()(60), waiting, shard], now=late, budget_seconds=90,
                             deadline=late + dt.timedelta(seconds=rescue.END_MARGIN_SECONDS - 1))
        self.assertEqual(look.action, "rescue")


class Refusal(unittest.TestCase):
    def test_missing_pinned_xcode_on_owned_runner_is_refused_even_after_helper_build(self):
        steps = [
            {"name": "Set up job", "conclusion": "success"},
            {"name": "Checkout", "conclusion": "success"},
            {"name": "Build helper", "conclusion": "success"},
            {"name": "Select helper Xcode", "conclusion": "failure"},
        ]
        failed = refused_job(seconds=rescue.REFUSAL_SECONDS + 500, steps=steps)
        self.assertTrue(rescue.refused(failed))
        self.assertEqual(rescue.assess([failed], now=START, budget_seconds=90).action, "refused")
        steps[-1]["name"] = "Select Xcode"
        self.assertTrue(rescue.refused(failed))
        self.assertFalse(rescue.refused({**failed, "labels": [BLACKSMITH]}))
        steps[-1]["name"] = "Build"
        self.assertFalse(rescue.refused(failed))

    def test_what_counts_as_a_refusal(self):
        self.assertTrue(rescue.refused(refused_job()))
        self.assertTrue(rescue.refused(refused_job(steps=[])))
        self.assertTrue(rescue.refused(refused_job(steps=[{"name": "Set up job", "conclusion": "success"},
                                                          {"name": "Runner hook", "conclusion": "failure"}])))
        # glaeda's hook fails "Set up runner"; `always()` steps still run and succeed
        # (run 36070154108, job 107869588013 on 2026-09-24).
        self.assertTrue(rescue.refused(refused_job(steps=[
            {"name": "Set up job", "conclusion": "success"},
            {"name": "Set up runner", "conclusion": "failure"},
            {"name": "Checkout", "conclusion": "skipped"},
            {"name": "Record compiled-product reuse metrics", "conclusion": "success"},
            {"name": "Record compile admission metrics", "conclusion": "failure"},
            {"name": "Report evidence collection outcomes", "conclusion": "success"},
            {"name": "Complete runner", "conclusion": "success"},
            {"name": "Complete job", "conclusion": "success"}])))
        # A step of the workflow ran, the job ran too long, it is not on an owned pool, or it did not fail.
        self.assertFalse(rescue.refused(refused_job(steps=[{"name": "Set up job", "conclusion": "success"},
                                                           {"name": "Checkout", "conclusion": "success"},
                                                           {"name": "Build", "conclusion": "failure"}])))
        self.assertFalse(rescue.refused(refused_job(seconds=rescue.REFUSAL_SECONDS + 1)))
        self.assertFalse(rescue.refused(refused_job(labels=(BLACKSMITH,))))
        self.assertFalse(rescue.refused({**refused_job(), "conclusion": "cancelled"}))

    def test_a_job_whose_runner_was_lost_counts_as_a_refusal_whatever_its_length(self):
        # PR 15160's run 36420353579: a fleet mini's runner took compile admission at 12:20:18
        # with its listener stopped; GitHub failed it at 12:30:18 ("The self-hosted
        # runner lost communication with the server") and it listed no step at all.
        lost = refused_job(seconds=600, steps=[])
        self.assertTrue(rescue.refused(lost))
        self.assertFalse(rescue.accepted(lost, START + dt.timedelta(hours=1)))
        # A job that ran its own steps and then failed is still the code's.
        self.assertFalse(rescue.refused(refused_job(seconds=600, steps=[
            {"name": "Set up job", "conclusion": "success"},
            {"name": "Checkout", "conclusion": "success"},
            {"name": "Build", "conclusion": "failure"}])))
        self.assertFalse(rescue.refused(refused_job(seconds=600, steps=[], labels=(BLACKSMITH,))))

    def test_a_lost_runner_is_rerun_once_the_run_finishes(self):
        clock = Clock()
        api = FakeAPI(clock, refusing_run(refused_at=0, seconds=600, steps=[]), marker=True,
                      finished=lambda seconds: True)
        target = rescue.sweep_target(listed(RUN_ID), "manaflow-ai/cmux", late=False)
        rescue.follow(api, target, seconds=90, queue_rounds="0",
                      now=clock.now, sleep=clock.sleep, log=lambda text: None)
        self.assertEqual(api.calls.count("rerun-failed"), 1)

    def test_a_refused_job_keeps_the_active_pr_run_intact(self):
        clock = Clock()
        api = FakeAPI(clock, refusing_run(), marker=True)
        code, summary = run_main(api, clock)
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn(f"refused by {MINI} at job start", summary)
        self.assertIn("current pull-request run is active", summary)

    def test_a_dispatch_reads_the_named_run_and_watches_it(self):
        # A dispatch passes only the run id; the run object the
        # API returns carries what a workflow_run event did.
        clock = Clock()
        api = FakeAPI(clock, refusing_run(), marker=True)
        live_run = api.run
        api.run = lambda run_id: {**event()["workflow_run"], **live_run(run_id)}
        code, summary = run_main(api, clock, env_extra={"WATCH_RUN_ID": str(RUN_ID)},
                                 payload={"inputs": {"run_id": str(RUN_ID)}})
        self.assertEqual(code, 0)
        self.assertEqual(api.calls[0], "run")
        self.assertIn(f"watching run {RUN_ID} of pull request #42", summary)
        self.assertNotIn("rerun-failed", api.calls)

    def test_a_dispatch_naming_another_run_does_nothing(self):
        for why, run in {
                "a push run": event(event="push")["workflow_run"],
                "a fork head": event(head_repository={"full_name": "someone/cmux"})["workflow_run"],
                "a retry": event(run_attempt=2)["workflow_run"],
                "another workflow": event(path=".github/workflows/other.yml")["workflow_run"]}.items():
            clock = Clock()
            api = FakeAPI(clock, refusing_run(), marker=True)
            api.run = lambda run_id, run=run: (api.calls.append("run"), run)[1]
            code, summary = run_main(api, clock, env_extra={"WATCH_RUN_ID": str(RUN_ID)})
            self.assertEqual(code, 0, why)
            self.assertEqual(api.calls, ["run"], why)
            self.assertIn("not watched:", summary, why)

    def test_a_dispatched_cmux_next_run_recovers_a_missing_pull_request(self):
        """GitHub can omit pull_requests after a PR closes; recover it by commit."""
        clock = Clock()
        api = FakeAPI(clock, refusing_run(), marker=True)
        live_run = api.run
        api.run = lambda run_id: {
            **event(path=rescue.CMUX_NEXT_WORKFLOW_PATH, pull_requests=[]) ["workflow_run"],
            **live_run(run_id),
        }
        code, summary = run_main(api, clock, env_extra={"WATCH_RUN_ID": str(RUN_ID)})
        self.assertEqual(code, 0)
        self.assertIn("commit-pulls", api.calls)
        self.assertIn("pull request #42", summary)

    def test_a_dispatch_with_a_bad_run_id_makes_no_request(self):
        clock = Clock()
        api = FakeAPI(clock, refusing_run(), marker=True)
        code, summary = run_main(api, clock, env_extra={"WATCH_RUN_ID": "1; rm"})
        self.assertEqual((code, api.calls), (0, []))
        self.assertIn("is not a number", summary)

    def test_a_refused_shard_waits_for_its_running_siblings_instead_of_cancelling_them(self):
        # Run 36198335113: shards 2/7 and 6/7 were refused while the other
        # shards and the CLI product tests ran fine. Cancelling to re-run the
        # refused ones killed the healthy jobs, and attempt 3 put all of them on
        # Blacksmith. GitHub refuses any re-run while the run is going, so wait.
        def jobs(seconds):
            sibling = job("macos / app-host unit tests (1/7)", labels=[MINI], created=40, runner="mini-2",
                          status="completed" if seconds >= 900 else "in_progress")
            sibling["started_at"] = stamp(41)
            if seconds >= 900:
                sibling.update(conclusion="success", completed_at=stamp(900))
            return [changes()(seconds), refused_job("macos / app-host unit tests (2/7)"), sibling]

        clock = Clock()
        api = FakeAPI(clock, jobs, marker=True, finished=lambda seconds: seconds >= 900)
        _, summary = run_main(api, clock)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("force-cancel", api.calls)
        self.assertEqual(api.calls.count("rerun-failed"), 1)
        self.assertGreaterEqual(api.rerun_at, 900)
        self.assertIn("waiting for the rest of the run to finish", summary)
        self.assertIn("re-ran the failed jobs", summary)

    def test_a_finished_run_with_a_refusal_needs_no_cancel(self):
        clock = Clock()
        api = FakeAPI(clock, refusing_run(), marker=True, finished=lambda seconds: seconds >= 60)
        _, summary = run_main(api, clock)
        self.assertNotIn("cancel", api.calls)
        self.assertEqual(api.calls[-1], "rerun-failed")
        self.assertIn("re-ran the failed jobs", summary)

    def test_a_refusal_is_retried_once_and_this_watch_leaves_attempt_2_to_the_sweeper(self):
        # A retry never loops: attempt 2 takes the owned label (not the refusing
        # runner's pin), the sweeper watches it, and its own rescue is attempt
        # 3, which every runs-on sends to retry_runner. This watch re-runs once.
        clock = Clock()
        api = FakeAPI(clock, refusing_run(), marker=True, finished=lambda seconds: seconds >= 60,
                      rerun_jobs=lambda seconds: [refused_job()])
        result, summary = run_main(api, clock)
        self.assertEqual(api.calls.count("rerun-failed"), 1)
        self.assertNotIn("jobs:2", api.calls)
        self.assertIn("attempt 2 goes back to the owned labels", summary)
        # Attempt 2's own rescue goes to Blacksmith.
        target = rescue.target_from_event(event(), "manaflow-ai/cmux")
        self.assertIn("attempt 3 takes retry_runner on Blacksmith",
                      rescue.next_attempt(dataclasses.replace(target, attempt=2)))

    def test_a_late_refusal_preserves_the_active_pr_and_watch_deadline(self):
        # A refusal near the deadline cannot justify cancelling a current PR.
        # Completed refusals still retry within the bounded watch.
        late = rescue.WATCH_LIMIT_SECONDS - 150

        def jobs(seconds):
            found = [changes()(seconds)]
            if seconds >= late:
                # A later job of the run, refused at start near the deadline.
                found.append(refused_job("macos / cli-product-tests"))
            if seconds >= 40:
                found.append(job("macos / macOS compile admission", labels=[MINI], created=40,
                                 status="in_progress", runner="mini-1"))
            return found

        clock = Clock()
        api = FakeAPI(clock, jobs, marker=True)
        _, summary = run_main(api, clock)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertNotIn("too little of the job left", summary)
        self.assertLess(clock.seconds, rescue.WATCH_LIMIT_SECONDS + rescue.RESCUE_GRACE_SECONDS)
        # And attempt 2 inherits what is left, not a fresh hour.
        clock = Clock()
        waiting = [job("macos / macOS compile admission", labels=[MINI], created=0, status="in_progress",
                       runner="mini-1")]
        api = FakeAPI(clock, refusing_run(refused_at=600), marker=True, finished=lambda seconds: seconds >= 610,
                      rerun_jobs=lambda seconds: waiting)
        run_main(api, clock)
        self.assertLessEqual(clock.seconds, rescue.WATCH_LIMIT_SECONDS + rescue.IDLE_POLL_SECONDS + 60)

    def test_a_refusal_on_a_moved_head_is_left_alone(self):
        clock = Clock()
        api = FakeAPI(clock, refusing_run(), marker=True, head="b" * 40)
        _, summary = run_main(api, clock)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn("not rescued", summary)


class Scope(unittest.TestCase):
    def test_owned_pools_off_makes_no_request(self):
        for value in ("", "0"):
            clock = Clock()
            api = FakeAPI(clock, persistent_run())
            code, summary = run_main(api, clock, env_extra={"POOL_OWNED": value})
            self.assertEqual((code, api.calls), (0, []), value)
            self.assertIn("owned pools are off", summary)

    def test_invalid_budget_watches_nothing(self):
        for value in ("abc", "10", "601"):
            clock = Clock()
            api = FakeAPI(clock, persistent_run())
            code, summary = run_main(api, clock, env_extra={"RESCUE_SECONDS": value})
            self.assertEqual((code, api.calls), (0, []), value)
            self.assertIn("must be 30 to 600", summary)

    def test_budget_defaults_to_90(self):
        self.assertEqual(rescue.budget(""), 90)
        self.assertEqual(rescue.budget(" 120 "), 120)

    def test_only_attempt_1_of_a_same_repository_ci_pull_request(self):
        cases = {
            "not .github/workflows/ci.yml": event(path=".github/workflows/other.yml"),
            "not a pull request": event(event="push"),
            "fork head": event(head_repository={"full_name": "someone/cmux"}),
            "attempt 2": event(run_attempt=2),
            "exactly one pull request": event(pull_requests=[]),
        }
        for why, payload in cases.items():
            target = rescue.target_from_event(payload, "manaflow-ai/cmux")
            self.assertIsInstance(target, str, why)
        target = rescue.target_from_event(event(), "manaflow-ai/cmux")
        self.assertEqual((target.run_id, target.pr_number, target.head_sha), (RUN_ID, 42, HEAD))

    def test_only_owned_pool_labels_count(self):
        self.assertEqual(rescue.job_pool(job("x", labels=["self-hosted", MINI])), MINI)
        for labels in ([BLACKSMITH], ["ubuntu-24.04"], ["glaeda-mini"]):
            self.assertIsNone(rescue.job_pool(job("x", labels=labels)), labels)


class Watching(unittest.TestCase):
    def test_ephemeral_run_stops_after_the_marker_check(self):
        clock = Clock()
        api = FakeAPI(clock, lambda s: [changes()(s), job("macos / macOS compile admission", labels=[BLACKSMITH])])
        code, summary = run_main(api, clock)
        self.assertEqual(code, 0)
        self.assertEqual(api.calls, ["jobs", f"artifact:macos-pool-persistent-{RUN_ID}-1-"])
        self.assertIn("the run is on an ephemeral pool", summary)

    def test_jobs_late_placement_moved_are_watched_without_cancelling_the_pr(self):
        # The picker put everything on Blacksmith (no marker), so ci.yml started the watch
        # for late placement, which moved a shard onto an owned root runner that another
        # run took first.
        def jobs(seconds):
            found = [changes()(seconds),
                     job("macos / macOS compile admission", status="completed", labels=[BLACKSMITH], created=5),
                     job("macos / swift-package-tests", status="in_progress", labels=[BLACKSMITH], created=5,
                         runner="bs-1")]
            if seconds >= 600:
                found.append(job(rescue.LATE_JOB, status="completed", created=590))
                found.append(job("macos / app-host unit tests (1/7)", labels=[MINI], created=600))
            return found
        clock = Clock()
        api = FakeAPI(clock, jobs, marker=lambda name: name.startswith("macos-pool-late-"))
        _, summary = run_main(api, clock, env_extra={"RESCUE_SECONDS": "30", "QUEUE_ROUNDS": "",
                                                     "LATE_PLACEMENT": "1"})
        self.assertIn(f"artifact:macos-pool-late-{RUN_ID}-1", api.calls)
        self.assertNotIn("cancel", api.calls)
        # The picker's marker is read once, not on every look while admission runs.
        self.assertEqual(api.calls.count(f"artifact:macos-pool-persistent-{RUN_ID}-1-"), 1)

    def test_late_placement_that_moved_nothing_ends_the_watch(self):
        def jobs(seconds):
            found = [changes()(seconds),
                     job("macos / macOS compile admission", status="completed", labels=[BLACKSMITH], created=5),
                     job("macos / swift-package-tests", status="in_progress", labels=[BLACKSMITH], created=5,
                         runner="bs-1")]
            if seconds >= 300:
                found.append(job(rescue.LATE_JOB, status="completed", created=290))
            return found
        clock = Clock()
        api = FakeAPI(clock, jobs, marker=False)
        _, summary = run_main(api, clock, env_extra={"LATE_PLACEMENT": "1"})
        self.assertIn("late placement moved no job", summary)
        self.assertNotIn("cancel", api.calls)
        # Admission's minutes pass at IDLE_POLL_SECONDS: looks at 45, 165, 285 and 405 s.
        self.assertLessEqual(api.calls.count("jobs"), 5)

    def test_waits_for_the_picker_before_looking_for_the_marker(self):
        clock = Clock()
        api = FakeAPI(clock, lambda s: [changes(done_at=100)(s)])
        run_main(api, clock)
        self.assertEqual(api.calls.count("jobs"), 4)  # 45, 65, 85, 105 seconds
        self.assertEqual(sum(call.startswith("artifact:") for call in api.calls), 1)

    def test_persistent_run_that_starts_in_time_is_left_alone(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(compile_started_at=100, done_at=600), marker=True,
                      finished=lambda s: s >= 600)
        code, summary = run_main(api, clock)
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("the run finished", summary)

    def test_polls_slowly_once_nothing_waits(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(compile_started_at=50, done_at=20 * 60), marker=True,
                      finished=lambda s: s >= 20 * 60)
        run_main(api, clock)
        # 45 s first look, then one-minute looks until the run is done.
        self.assertLessEqual(api.calls.count("jobs"), 22)

    def test_watch_limit(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(compile_started_at=50), marker=True)
        code, summary = run_main(api, clock)
        self.assertEqual(code, 0)
        self.assertIn("watch limit reached", summary)
        self.assertNotIn("cancel", api.calls)


class QueueBudget(unittest.TestCase):
    """A CI run's owned job may wait up to the pool's expected wait (CI_PR_POOL_QUEUE_ROUNDS); the rescue waits it out."""

    def test_cmux_next_can_alarm_on_a_blacksmith_macos_job(self):
        queued = job("cmux-next generated files", labels=[BLACKSMITH], created=0)
        self.assertEqual(rescue.queued_pool(queued, include_blacksmith_macos=True), BLACKSMITH)
        self.assertIsNone(rescue.queued_pool(queued))

    def test_cmux_next_owned_queue_alarm_uses_the_twenty_minute_replacement_window(self):
        target = rescue.target_from_event(side_event(path=rescue.CMUX_NEXT_WORKFLOW_PATH), "manaflow-ai/cmux")
        queued = job("cmux-next macOS shard", labels=[MINI], created=0)
        before = rescue.assess([queued], now=START + dt.timedelta(seconds=rescue.OWNED_REPLACE_SECONDS - 1),
                               budget_seconds=30, placement_wait=True)
        after = rescue.assess([queued], now=START + dt.timedelta(seconds=rescue.OWNED_REPLACE_SECONDS),
                              budget_seconds=30, placement_wait=True)
        self.assertEqual(target.pr_number, 42)
        self.assertEqual(before.action, "watch")
        self.assertEqual(after.action, "rescue")
        self.assertIn(f"at least {rescue.OWNED_REPLACE_SECONDS}s", after.reason)

    def test_a_round_is_a_compile_admissions_length(self):
        self.assertEqual(rescue.queue_seconds(""), rescue.QUEUE_ROUND_SECONDS)
        self.assertEqual(rescue.queue_seconds(None), rescue.QUEUE_ROUND_SECONDS)
        self.assertEqual(rescue.queue_seconds("2"), 2 * rescue.QUEUE_ROUND_SECONDS)
        # 0 (the kill switch: owned only with machines free now) and invalid values add nothing.
        for value in ("0", "-1", "x"):
            self.assertEqual(rescue.queue_seconds(value), 0, value)

    def test_rounds_are_capped_so_the_rescue_can_still_fire(self):
        cap = rescue.MAX_QUEUE_ROUNDS
        self.assertEqual(cap, 3)
        self.assertEqual(rescue.queue_seconds("50"), cap * rescue.QUEUE_ROUND_SECONDS)
        self.assertEqual(pool_rounds("50"), cap)
        # The longest budget, with its first look and a poll, still ends inside the watch.
        longest = rescue.MAX_BUDGET_SECONDS + rescue.queue_seconds("50")
        self.assertEqual(longest, 3300)
        self.assertLess(longest + rescue.FIRST_LOOK_SECONDS + rescue.POLL_SECONDS, rescue.WATCH_LIMIT_SECONDS)
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True)
        _, summary = run_main(api, clock, env_extra={"RESCUE_SECONDS": "600", "QUEUE_ROUNDS": "50"})
        self.assertIn(f"for at least {longest}s", summary)
        self.assertNotIn("cancel", api.calls)

    def test_a_shard_queued_behind_a_later_run_is_not_rescued(self):
        # Run A took free minis; run B came later and took the idle ones A's
        # shards would have used (nothing is reserved). A's job waits 5 minutes
        # behind B's: well within the pool's expected wait, so A is left alone.
        # CI_OWNED_POOL_RESCUE_SECONDS is 30 on manaflow-ai/cmux (2026-09-25).
        clock = Clock()
        api = FakeAPI(clock, persistent_run(compile_started_at=40 + 300), marker=True)
        code, summary = run_main(api, clock, env_extra={"RESCUE_SECONDS": "30", "QUEUE_ROUNDS": ""})
        self.assertEqual(code, 0)
        self.assertIn(f"budget {30 + rescue.QUEUE_ROUND_SECONDS}s", summary)
        self.assertNotIn("cancel", api.calls)

    def test_a_ci_job_waiting_past_the_budget_reports_without_cancellation(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True)
        code, summary = run_main(api, clock, env_extra={"RESCUE_SECONDS": "30", "QUEUE_ROUNDS": ""})
        self.assertNotIn("cancel", api.calls)
        budget = 30 + rescue.QUEUE_ROUND_SECONDS
        self.assertIn(f"for at least {budget}s", summary)
        self.assertLess(clock.seconds, 40 + budget + rescue.POLL_SECONDS + 1)

    def test_a_late_shard_is_judged_before_the_watch_ends(self):
        # 600 s configured plus 3 rounds is 3300 s, but a shard queued 25
        # minutes in would outlast the 3600 s watch. Its budget is cut to end
        # END_MARGIN_SECONDS before the watch (counted from when the watch
        # first saw it queued), and it is rescued inside the watch.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(queued_at=1500), marker=True)
        _, summary = run_main(api, clock, env_extra={"RESCUE_SECONDS": "600", "QUEUE_ROUNDS": "3"})
        self.assertNotIn("cancel", api.calls)
        self.assertLess(clock.seconds, rescue.WATCH_LIMIT_SECONDS)
        budget = int(summary.split("for at least ")[1].split("s")[0])
        self.assertLess(budget, rescue.WATCH_LIMIT_SECONDS - 1500 - rescue.END_MARGIN_SECONDS + 1)
        self.assertLess(budget, 3300)
        # An early job keeps its whole budget.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True)
        _, summary = run_main(api, clock, env_extra={"RESCUE_SECONDS": "600", "QUEUE_ROUNDS": "3"})
        self.assertIn("for at least 3300s", summary)

    def test_a_job_budget_never_drops_below_the_configured_one(self):
        start = START
        deadline = start + dt.timedelta(seconds=rescue.WATCH_LIMIT_SECONDS)
        late = job("macos / app-host 1", labels=[MINI], created=3550)
        self.assertEqual(rescue.job_budget(late, 930, deadline=deadline, floor_seconds=30), 30)
        early = job("macos / app-host 1", labels=[MINI], created=100)
        self.assertEqual(rescue.job_budget(early, 930, deadline=deadline, floor_seconds=30), 930)
        self.assertEqual(rescue.job_budget(early, 930, deadline=None, floor_seconds=30), 930)

    def test_with_queueing_off_the_rescue_fires_at_30_seconds(self):
        # Rounds 0: the picker takes an owned pool only with machines free now.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True)
        _, summary = run_main(api, clock, env_extra={"RESCUE_SECONDS": "30", "QUEUE_ROUNDS": "0"})
        self.assertIn("for at least 30s", summary)
        self.assertLess(clock.seconds, 40 + 30 + rescue.POLL_SECONDS + 1)

    def test_only_ci_and_test_ios_runs_get_the_expected_wait(self):
        # The iOS kit's picker places with machines free now only.
        for payload in (e2e_event(path=".github/workflows/cmux-next-ios-kit.yml"),):
            clock = Clock()
            api = FakeAPI(clock, lambda s: [e2e_runner()(s)])
            _, summary = run_main(api, clock, payload=payload,
                                  env_extra={"RESCUE_SECONDS": "30", "QUEUE_ROUNDS": ""})
            self.assertIn("(budget 30s)", summary, payload["workflow_run"]["path"])
        # ios_runner_pool.py queues within CI_PR_POOL_QUEUE_ROUNDS.
        for payload in (e2e_event(path=".github/workflows/test-ios.yml"), event(path=".github/workflows/test-ios.yml")):
            clock = Clock()
            api = FakeAPI(clock, lambda s: [e2e_runner()(s)])
            _, summary = run_main(api, clock, payload=payload,
                                  env_extra={"RESCUE_SECONDS": "30", "QUEUE_ROUNDS": "2"})
            self.assertIn(f"(budget {30 + 2 * rescue.QUEUE_ROUND_SECONDS}s", summary)

    def test_the_workflow_passes_the_rounds_and_ci_uploads_no_queue_marker(self):
        doc = yaml.safe_load((ROOT / ".github/workflows/ci-owned-pool-rescue.yml").read_text())
        step = doc["jobs"]["rescue"]["steps"][-1]
        self.assertEqual(step["env"]["QUEUE_ROUNDS"], "${{ vars.CI_PR_POOL_QUEUE_ROUNDS }}")
        self.assertEqual(step["env"]["SIDE_RESCUE_SECONDS"], "${{ vars.CI_OWNED_POOL_RESCUE_SECONDS }}")
        self.assertNotIn("macos-pool-queued", (ROOT / ".github/workflows/ci.yml").read_text())


def pool_rounds(value):
    return rescue.parse_queue_rounds(value)


class Rescuing(unittest.TestCase):
    def test_a_queued_job_never_cancels_the_current_pr_run(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True)
        code, summary = run_main(api, clock)
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn(f"queued on {MINI} for at least 90s", summary)
        self.assertIn("current pull-request run is active", summary)
        self.assertLess(clock.seconds, 40 + 90 + rescue.POLL_SECONDS + 1)

    def follow_attempt_2(self, api, clock, *, full_rerun=True, queue_rounds="0"):
        """The sweeper's watch of attempt 2 (sweep_target() on a listed re-run)."""
        api.attempt = 2
        target = rescue.sweep_target(dict(event()["workflow_run"], run_attempt=2), "manaflow-ai/cmux",
                                     late=False, full_rerun=full_rerun)
        with unittest.mock.patch("sys.stdout", io.StringIO()):
            lines = []
            outcome = rescue.follow(api, target, seconds=90, queue_rounds=queue_rounds, now=clock.now,
                                    sleep=clock.sleep, log=lines.append)
        return outcome, "\n".join(lines)

    def test_a_full_re_run_is_watched_the_attempt_1_way(self):
        # The full re-run runs `changes` again. Its macOS jobs are created only
        # once the picker has chosen, so the first look at attempt 2 sees
        # `changes` alone; the watch must wait for the picker and read
        # attempt 2's own marker, then move a job stuck on the fleet to Blacksmith.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=lambda name: True, rerun_jobs=persistent_run())
        outcome, log = self.follow_attempt_2(api, clock)
        self.assertEqual(outcome, "done")
        self.assertIn(f"artifact:{rescue.MARKER_PREFIX}-{RUN_ID}-2-", api.calls)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn(f"queued on {MINI}", log)
        self.assertIn("current pull-request run is active", log)
        # Attempt 2 without its own marker waits for late-placement's, then stops.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=lambda name: name.endswith("-1-"),
                      rerun_jobs=lambda seconds: [changes()(seconds),
                                                  job(rescue.LATE_JOB, status="completed", created=40)])
        outcome, _ = self.follow_attempt_2(api, clock)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn(f"artifact:{rescue.LATE_MARKER_PREFIX}-{RUN_ID}-2", api.calls)
        self.assertEqual(outcome, "stopped: late placement moved no job onto a persistent pool")

    def test_a_full_re_run_is_watched_past_its_accepted_admission(self):
        # Attempt 2's first looks see only admission, running on the fleet; its
        # shard is created once admission finishes, and is stuck there.
        clock = Clock()

        def rerun_jobs(seconds):
            found = [changes()(seconds)]
            if seconds >= 40:
                admission = job("macos / macOS compile admission", labels=[LIGHT], created=40,
                                status="in_progress" if seconds < 300 else "completed", runner="mini-1")
                admission.update(started_at=stamp(40), conclusion=None if seconds < 300 else "success")
                found.append(admission)
            if seconds >= 300:
                found.append(job("macos / app-host shard 1", labels=[LIGHT], created=300))
            return found

        api = FakeAPI(clock, persistent_run(), marker=lambda name: True, rerun_jobs=rerun_jobs)
        outcome, log = self.follow_attempt_2(api, clock)
        self.assertEqual(outcome, "done")
        self.assertNotIn("the fleet accepted the retry", log)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn(f"queued on {LIGHT}", log)

    def test_a_re_run_of_failed_jobs_waits_for_a_late_placement_that_re_ran(self):
        # Attempt 1's admission failed on Blacksmith; attempt 2 re-runs it
        # there, and late-placement after it may move the shards onto the fleet.
        clock = Clock()

        def rerun_jobs(seconds):
            done = seconds >= 300
            found = [job(rescue.ADMISSION_JOB, labels=[BLACKSMITH], created=0, runner="bs-1",
                         status="completed" if done else "in_progress")]
            if seconds >= 300:
                # Created as admission finishes.
                late = job(rescue.LATE_JOB, created=300, status="completed" if seconds >= 320 else "queued")
                late.update(started_at=stamp(301), conclusion="success" if seconds >= 320 else None)
                found.append(late)
            if seconds >= 330:
                found.append(job("macos / app-host shard 1", labels=[MINI], created=330))
            # A Linux job keeps the re-run going until its shard queues.
            return found + [job("linux-preflight", status="in_progress", labels=["blacksmith-4vcpu-ubuntu-2404"])]

        api = FakeAPI(clock, persistent_run(), marker=lambda name: True, rerun_jobs=rerun_jobs)
        outcome, log = self.follow_attempt_2(api, clock, full_rerun=False)
        self.assertEqual(outcome, "done")
        self.assertIn(f"artifact:{rescue.LATE_MARKER_PREFIX}-{RUN_ID}-2", api.calls)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn(f"queued on {MINI}", log)
        # Nothing re-ran late-placement and nothing asked for the fleet: the first look decides.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), rerun_jobs=lambda seconds: [
            job("macos / tests", status="in_progress", labels=[BLACKSMITH], created=0, runner="bs-1")])
        outcome, _ = self.follow_attempt_2(api, clock, full_rerun=False)
        self.assertEqual(outcome, "stopped: no job of this attempt asked for a persistent pool")

    def test_a_re_run_of_a_failed_owned_admission_waits_for_its_shards(self):
        # The bot's attempt 2 re-runs a failed admission on the root label. Past the refusal window every owned
        # job counts as accepted, but this attempt's shards exist only after its admission: the watch goes on
        # and rescues a shard stuck on the owned label.
        clock = Clock()
        root = "glaeda-root-std-xcode-26.6"

        def rerun_jobs(seconds):
            admission = job(rescue.ADMISSION_JOB, labels=[root], created=0, runner="mini-1",
                            status="completed" if seconds >= 900 else "in_progress")
            admission.update(started_at=stamp(5))
            found = [admission]
            if seconds >= 900:
                late = job(rescue.LATE_JOB, created=900, status="completed" if seconds >= 920 else "queued")
                late.update(started_at=stamp(901), conclusion="success" if seconds >= 920 else None)
                found.append(late)
            if seconds >= 930:
                found.append(job("macos / app-host shard 1", labels=[MINI], created=930))
            return found + [job("linux-preflight", status="in_progress", labels=["blacksmith-4vcpu-ubuntu-2404"])]

        api = FakeAPI(clock, persistent_run(), marker=lambda name: True, rerun_jobs=rerun_jobs)
        outcome, log = self.follow_attempt_2(api, clock, full_rerun=False)
        self.assertEqual(outcome, "done")
        self.assertNotIn("the fleet accepted the retry", log)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn(f"queued on {MINI}", log)
        # A failed-only re-run whose admission passed in attempt 1 stays
        # watched until that retry completes.
        clock = Clock()
        def retry(seconds):
            shard = job("macos / app-host shard 1", labels=[MINI], created=0, runner="mini-1",
                        status="completed" if seconds >= 80 else "in_progress")
            shard.update(started_at=stamp(5))
            if seconds >= 80:
                shard["conclusion"] = "success"
            return [shard]
        api = FakeAPI(clock, persistent_run(), rerun_jobs=retry)
        outcome, _ = self.follow_attempt_2(api, clock, full_rerun=False)
        self.assertEqual(outcome, "stopped: the run finished")

    def test_a_re_run_gets_the_queue_allowance_of_attempt_1(self):
        # A re-run of failed jobs queues on the owned labels like attempt 1's jobs, so a job waiting within the
        # rounds is left where it is.
        clock = Clock()
        rerun = lambda seconds: [job("macos / app-host shard 1", labels=[MINI], created=0,
                                     status="queued" if seconds < 600 else "in_progress",
                                     runner="" if seconds < 600 else "mini-1"),
                                 job("macos / macOS status", created=0, status="queued" if seconds < 900 else "completed",
                                     labels=[BLACKSMITH])]
        api = FakeAPI(clock, persistent_run(), rerun_jobs=rerun)
        outcome, log = self.follow_attempt_2(api, clock, full_rerun=False, queue_rounds="1")
        self.assertIn(f"budget {90 + rescue.QUEUE_ROUND_SECONDS}s", log)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertTrue(outcome.startswith("stopped"), outcome)

    def test_budget_variable_moves_the_deadline(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(compile_started_at=200), marker=True, finished=lambda s: s >= 400)
        run_main(api, clock, env_extra={"RESCUE_SECONDS": "300"})
        self.assertNotIn("cancel", api.calls)

    def test_newer_head_or_closed_pr_is_not_rerun(self):
        for kwargs, why in (({"head": "b" * 40}, "newer head"), ({"state": "closed"}, "closed")):
            clock = Clock()
            api = FakeAPI(clock, persistent_run(), marker=True, **kwargs)
            code, summary = run_main(api, clock)
            self.assertEqual(code, 0)
            self.assertNotIn("cancel", api.calls, why)
            self.assertIn("not rescued", summary)

    def test_someone_else_reran_first(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True)
        api.run = lambda run_id: {"status": "in_progress", "run_attempt": 2}
        target = rescue.Target(run_id=RUN_ID, attempt=1, head_sha=HEAD, pr_number=42)
        summary = rescue.rescue(api, target, now=clock.now, sleep=clock.sleep, log=lambda _: None)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("someone else already re-ran", summary)

    def test_an_open_pr_is_not_cancelled_even_if_a_push_would_follow(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True)
        heads = iter([HEAD, "b" * 40])
        original = api.pull
        api.pull = lambda number: {**original(number), "head": {"sha": next(heads)}}
        _, summary = run_main(api, clock)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("current pull-request run is active", summary)

    def test_a_rerun_by_someone_else_during_the_cancel_is_left_alone(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True, settles_after=10_000)
        original = api.run
        api.run = lambda run_id: ({"status": "queued", "run_attempt": 2} if api.cancelled_at is not None
                                  else original(run_id))
        code, summary = run_main(api, clock, payload=main_event())
        self.assertEqual(code, 0)
        self.assertNotIn("force-cancel", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("someone else already re-ran", summary)

    def test_a_transient_read_error_does_not_end_the_watch(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True)
        original, failures = api.jobs, iter([True, False])

        def flaky(run_id, attempt):
            if clock.seconds > 60 and next(failures, False):
                raise rescue.urllib.error.URLError("502")
            return original(run_id, attempt)
        api.jobs = flaky
        code, summary = run_main(api, clock)
        self.assertEqual(code, 0)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("retrying", summary)

    def test_wait_counts_from_first_sight_when_created_at_is_early(self):
        clock = Clock()
        # The record claims it queued at 0 s, but the job first appears at 300 s.
        jobs = lambda s: [changes()(s)] + ([job("late consumer", labels=[MINI], created=0)] if s >= 300 else [])
        api = FakeAPI(clock, jobs, marker=True)
        run_main(api, clock)
        self.assertGreaterEqual(clock.seconds, 300 + 90)

    def test_a_slow_cancel_is_waited_out_and_re_run(self):
        # Run 36074561333: a Mac mid-compile took over 5 minutes to settle
        # after a force-cancel, and a 180 s wait left the run cancelled for good.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True, settles_after=330)
        code, _ = run_main(api, clock, payload=main_event())
        self.assertEqual(code, 0)
        self.assertGreaterEqual(api.calls.count("force-cancel"), 1)
        self.assertIn("rerun", api.calls)

    def test_no_cancel_starts_without_time_to_settle_and_re_run(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True)
        target = rescue.Target(run_id=555, attempt=1, head_sha=HEAD, pr_number=7)
        deadline = clock.now() + rescue.dt.timedelta(
            seconds=rescue.CANCEL_WAIT_SECONDS + rescue.RERUN_MARGIN_SECONDS - 1)
        result = rescue.rescue(api, target, now=clock.now, sleep=clock.sleep, log=lambda _: None,
                               deadline=deadline)
        self.assertEqual(result, "not rescued: too little of the job left to cancel and re-run")
        self.assertNotIn("cancel", api.calls)

    def test_a_refused_force_cancel_keeps_waiting(self):
        # The run can settle between the read and the POST, and GitHub then
        # refuses the force-cancel; the next read sees it finished.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True, settles_after=400)

        def refuse(run_id):
            api.calls.append("force-cancel")
            raise rescue.urllib.error.HTTPError("url", 409, "Conflict", {}, None)
        api.force_cancel = refuse
        code, _ = run_main(api, clock, payload=main_event())
        self.assertEqual(code, 0)
        self.assertGreaterEqual(api.calls.count("force-cancel"), 2)
        self.assertIn("rerun", api.calls)

    def test_force_cancel_again_then_give_up_only_at_the_wait_limit(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True, settles_after=10_000)
        code, summary = run_main(api, clock, payload=main_event())
        self.assertEqual(code, 1)
        self.assertGreater(api.calls.count("force-cancel"), 1)
        self.assertGreaterEqual(clock.seconds - api.cancelled_at, rescue.CANCEL_WAIT_SECONDS)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("did not finish", summary)


def e2e_event(**overrides):
    return event(**{"path": ".github/workflows/test-ios.yml", "event": "workflow_dispatch",
                     "pull_requests": [], **overrides})


def e2e_runner(done_at=30):
    return lambda seconds: job("runner", status="completed" if seconds >= done_at else "in_progress")


def kit_event(**overrides):
    return event(**{"path": ".github/workflows/cmux-next-ios-kit.yml", **overrides})


class Dispatch(unittest.TestCase):
    """A dispatch run whose runner job picked an owned pool (test-ios.yml here)."""

    def test_only_attempt_1_of_a_same_repository_dispatch(self):
        cases = {
            "not a dispatch": e2e_event(event="push"),
            "fork head": e2e_event(head_repository={"full_name": "someone/cmux"}),
            "attempt 2": e2e_event(run_attempt=2),
        }
        for why, payload in cases.items():
            self.assertIsInstance(rescue.target_from_event(payload, "manaflow-ai/cmux"), str, why)
        target = rescue.target_from_event(e2e_event(), "manaflow-ai/cmux")
        self.assertEqual((target.run_id, target.pr_number, target.e2e, target.picker_job),
                         (RUN_ID, 0, True, "runner"))
        self.assertEqual(target.watch_limit, rescue.E2E_WATCH_LIMIT_SECONDS)

    def test_kit_pull_request_and_push_are_watched_by_the_dispatch_rescue(self):
        target = rescue.target_from_event(kit_event(), "manaflow-ai/cmux")
        self.assertIsInstance(target, rescue.Target)
        self.assertEqual((target.pr_number, target.e2e, target.picker_job), (42, True, "runner"))
        push = rescue.target_from_event(kit_event(event="push", pull_requests=[]), "manaflow-ai/cmux")
        self.assertIsInstance(push, rescue.Target)
        self.assertEqual((push.pr_number, push.e2e, push.push_branch), (0, True, ""))

    def test_kit_push_preserves_branch_for_newer_push_rescue_guard(self):
        push = rescue.target_from_event(kit_event(event="push", head_branch="feat-cmux-next",
                                                   pull_requests=[]), "manaflow-ai/cmux")
        self.assertIsInstance(push, rescue.Target)
        self.assertEqual(push.push_branch, "feat-cmux-next")

    def test_ephemeral_e2e_run_stops_after_the_marker_check(self):
        clock = Clock()
        api = FakeAPI(clock, lambda s: [e2e_runner()(s)])
        code, summary = run_main(api, clock, payload=e2e_event())
        self.assertEqual(code, 0)
        self.assertEqual(api.calls, ["jobs", f"artifact:macos-pool-persistent-{RUN_ID}-1-"])
        self.assertIn("a dispatch of .github/workflows/test-ios.yml", summary)

    def test_a_stuck_kit_pull_request_reruns_after_owned_queue_stall(self):
        def jobs(seconds):
            found = [e2e_runner()(seconds)]
            if seconds >= 40:
                found.append(job("CmuxMobileKit tests (macOS swift test, iOS simulator)", labels=[MINI], created=40))
            return found
        clock = Clock()
        api = FakeAPI(clock, jobs, marker=True)
        code, summary = run_main(api, clock, payload=kit_event(), env_extra={"RESCUE_SECONDS": "600"})
        self.assertEqual(code, 0, summary)
        self.assertIn("rerun-failed", api.calls)
        self.assertIn("cancel", api.calls)
        self.assertIn("budget 180s", summary)

    def test_a_stuck_kit_push_superseded_by_a_newer_push_is_cancelled_without_rerun(self):
        payload = kit_event(event="push", head_branch="feat-cmux-next", pull_requests=[])

        def jobs(seconds):
            return [e2e_runner()(seconds),
                    job("CmuxMobileKit tests (macOS swift test, iOS simulator)", labels=[MINI], created=40)]

        clock = Clock()
        api = SupersedingAPI(clock, jobs, marker=True, newer=[RUN_ID + 1])
        code, summary = run_main(api, clock, payload=payload, env_extra={"RESCUE_SECONDS": "600"})
        self.assertEqual(code, 0, summary)
        self.assertIn("newer:feat-cmux-next", api.calls)
        self.assertIn("cancel", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("cancelled run", summary)

    def test_a_stuck_e2e_job_reruns_only_what_failed_without_a_pull_request(self):
        def jobs(seconds):
            found = [e2e_runner()(seconds)]
            if seconds >= 40:
                found.append(job("build", labels=[MINI], created=40))
            return found
        clock = Clock()
        api = FakeAPI(clock, jobs, marker=True)
        code, summary = run_main(api, clock, payload=e2e_event())
        self.assertEqual(code, 0)
        self.assertNotIn("pull", api.calls)
        # Only the failed and cancelled jobs re-run; attempt 2 is on Blacksmith: not watched.
        self.assertEqual(api.calls[-1], "rerun-failed")
        self.assertIn("cancel", api.calls)

    def test_a_refused_e2e_job_is_rerun(self):
        def jobs(seconds):
            found = [e2e_runner()(seconds)]
            if seconds >= 60:
                found.append(refused_job("build"))
            return found
        clock = Clock()
        api = FakeAPI(clock, jobs, marker=True, finished=lambda s: s >= 60)
        code, summary = run_main(api, clock, payload=e2e_event())
        self.assertEqual(code, 0)
        self.assertEqual(api.calls[-1], "rerun-failed")  # attempt 2 is on Blacksmith: not watched
        self.assertIn("refused", summary)

    def test_an_e2e_run_whose_build_passed_keeps_it(self):
        # Only the test job failed: re-running every job would compile again.
        def jobs(seconds):
            passed = dict(job("build", labels=[MINI], created=10, status="completed"), conclusion="success")
            found = [e2e_runner()(seconds), passed]
            if seconds >= 60:
                found.append(refused_job("test"))
            return found
        clock = Clock()
        api = FakeAPI(clock, jobs, marker=True, finished=lambda s: s >= 60)
        code, summary = run_main(api, clock, payload=e2e_event())
        self.assertEqual(code, 0)
        self.assertIn("rerun-failed", api.calls)
        self.assertNotIn("rerun", api.calls)

    def test_a_stuck_e2e_run_that_finished_otherwise_is_not_rerun(self):
        # A newer dispatch of the same group cancelled it; re-running it
        # would cancel that newer run in turn.
        def jobs(seconds):
            found = [e2e_runner()(seconds)]
            if seconds >= 40:
                found.append(job("build", labels=[MINI], created=40))
            return found
        clock = Clock()
        api = FakeAPI(clock, jobs, marker=True)
        target = rescue.target_from_event(e2e_event(), "manaflow-ai/cmux")
        api.finished = lambda seconds: True
        outcome = rescue.rescue(api, target, now=clock.now, sleep=clock.sleep, log=lambda text: None,
                                failed_only=True, refused=False)
        self.assertEqual(outcome, "not rescued: the run already finished")
        self.assertNotIn("rerun-failed", api.calls)


SIDE = "glaeda-side-std-xcode-26.6"


def side_event(**overrides):
    return event(**{"path": ".github/workflows/relay-tls.yml", **overrides})


def side_run(*, queued_at=0, started_at=None, gate_done_at=None, done_at=None):
    """relay-tls: an owned diagnostic job and a Blacksmith keychain job; optionally behind a Linux gate."""
    def jobs(seconds):
        found = []
        if gate_done_at is not None:
            found.append(job("changes", status="completed" if seconds >= gate_done_at else "in_progress"))
            if seconds < gate_done_at:
                return found
        started = started_at is not None and seconds >= started_at
        done = done_at is not None and seconds >= done_at
        owned = job("diagnostic-presentation", labels=[SIDE], created=queued_at,
                    status="completed" if done else ("in_progress" if started else "queued"),
                    runner="mini-1-glaeda-2" if started else "")
        if started:
            owned["started_at"] = stamp(started_at)
        if done:
            owned["conclusion"] = "success"
        found += [owned, job("system-keychain", labels=[BLACKSMITH],
                             status="completed" if done else "in_progress",
                             runner="bs")]
        return found
    return jobs


class SideLanes(unittest.TestCase):
    def test_cmux_next_pr_queue_rescue_retries_only_the_proven_placement_job(self):
        target = rescue.target_from_event(side_event(path=rescue.CMUX_NEXT_WORKFLOW_PATH), "manaflow-ai/cmux")
        placement = job(rescue.CMUX_NEXT_PLACEMENT_JOB, status="completed")
        placement.update(id=919, conclusion="success")
        queued = job("cmux-next macOS shard", labels=[MINI])
        clock = Clock()
        api = FakeAPI(clock, lambda _: [placement, queued],
                      workflow="jobs:\n  macos-placement:\n")
        result = rescue.rescue(api, target, now=clock.now, sleep=clock.sleep, log=lambda _: None,
                               placement=True)
        self.assertIn("re-ran placement job 919", result)
        self.assertIn("workflow:.github/workflows/cmux-next.yml@", " ".join(api.calls))
        self.assertIn("rerun-job:919", api.calls)
        self.assertNotIn("rerun", api.calls)

    def test_cmux_next_placement_retry_requires_the_attempt_two_route(self):
        workflow = "jobs:\n  macos-placement:\n"
        target = rescue.target_from_event(side_event(path=rescue.CMUX_NEXT_WORKFLOW_PATH), "manaflow-ai/cmux")
        attempt_two = dataclasses.replace(target, attempt=2)
        placement = job(rescue.CMUX_NEXT_PLACEMENT_JOB, status="completed")
        placement.update(id=920, conclusion="success")
        clock = Clock()
        api = FakeAPI(clock, lambda _: [placement], workflow=workflow)
        self.assertIsNone(rescue.placement_job_for_rescue(api, attempt_two, [placement], clock.sleep,
                                                           lambda _: None))
        api.workflow = workflow + rescue.CMUX_NEXT_ATTEMPT_3_PLACEMENT
        self.assertEqual(rescue.placement_job_for_rescue(api, attempt_two, [placement], clock.sleep,
                                                          lambda _: None), 920)

    def test_cmux_next_placement_retry_stops_at_attempt_three(self):
        target = rescue.target_from_event(side_event(path=rescue.CMUX_NEXT_WORKFLOW_PATH), "manaflow-ai/cmux")
        target = dataclasses.replace(target, attempt=3)
        placement = job(rescue.CMUX_NEXT_PLACEMENT_JOB, status="completed")
        placement.update(id=921, conclusion="success")
        api = FakeAPI(Clock(), lambda _: [placement], workflow="jobs:\n  macos-placement:\n")
        self.assertIsNone(rescue.placement_job_for_rescue(api, target, [placement], Clock().sleep,
                                                           lambda _: None))

    def test_cmux_next_setup_rescue_does_not_use_placement_retry(self):
        target = rescue.target_from_event(side_event(path=rescue.CMUX_NEXT_WORKFLOW_PATH), "manaflow-ai/cmux")
        clock = Clock()
        api = FakeAPI(clock, lambda _: [])
        with unittest.mock.patch.object(rescue, "watch", return_value=(
                "rescue", "cmux-next macOS shard waited in runner setup for capacity")), \
             unittest.mock.patch.object(rescue, "rescue", return_value="not rescued") as retry:
            self.assertEqual(rescue.follow(api, target, seconds=90, queue_rounds="0", now=clock.now,
                                           sleep=clock.sleep, log=lambda _: None), "done")
        self.assertFalse(retry.call_args.kwargs["placement"])

    def test_shared_dev_dispatch_keeps_completed_delivery_work(self):
        # Parse the actual shared-workflow event: this is a side lane, not E2E.
        for title_key in ("name", "display_title"):
            with self.subTest(title_key=title_key):
                payload = side_event(path=rescue.CMUX_NEXT_WORKFLOW_PATH,
                                     event="workflow_dispatch", pull_requests=[],
                                     **{title_key: f"cmux NEXT DEV daily · {HEAD}"})
                target = rescue.target_from_event(payload, "manaflow-ai/cmux")
                self.assertIsInstance(target, rescue.Target)
                self.assertTrue(target.side)
                self.assertFalse(target.e2e)
                clock = Clock()
                api = FakeAPI(clock, lambda _: [
                    {**job("dev-daily-build", status="completed", runner="mini"),
                     "conclusion": "success"},
                    job("dev-daily-publish", labels=[MINI]),
                ])
                result = rescue.rescue(api, target, now=clock.now, sleep=clock.sleep,
                                       log=lambda _: None)
                self.assertIn("started delivery work", result)
                self.assertNotIn("cancel", api.calls)
                self.assertNotIn("force-cancel", api.calls)
                self.assertNotIn("rerun", api.calls)
                self.assertNotIn("rerun-failed", api.calls)

    def test_shared_workflow_ordinary_dispatch_remains_rescuable(self):
        for title in ("", f"cmux-next · {HEAD}", f"cmux-next tip Swift suite · {HEAD}"):
            with self.subTest(title=title):
                target = rescue.target_from_event(side_event(
                    path=rescue.CMUX_NEXT_WORKFLOW_PATH, event="workflow_dispatch",
                    pull_requests=[], display_title=title), "manaflow-ai/cmux")
                self.assertFalse(rescue.is_delivery_target(target))
                clock = Clock()
                api = FakeAPI(clock, lambda _: [job("swift-test", labels=[MINI])])
                rescue.rescue(api, target, now=clock.now, sleep=clock.sleep, log=lambda _: None)
                self.assertIn("cancel", api.calls)
                self.assertIn("rerun", api.calls)

    def test_shared_workflow_pull_request_title_is_not_delivery(self):
        target = rescue.target_from_event(side_event(
            path=rescue.CMUX_NEXT_WORKFLOW_PATH,
            name=f"cmux NEXT DEV daily · {HEAD}",
            display_title=f"cmux NEXT DEV daily · {HEAD}"), "manaflow-ai/cmux")
        self.assertIsInstance(target, rescue.Target)
        self.assertFalse(rescue.is_delivery_target(target))

    def test_every_side_workflow_is_watched_like_a_pull_request(self):
        for path in sorted(rescue.SIDE_WORKFLOW_PATHS):
            target = rescue.target_from_event(side_event(path=path), "manaflow-ai/cmux")
            self.assertTrue(target.side, path)
            self.assertEqual((target.pr_number, target.watch_limit), (42, rescue.SIDE_WATCH_LIMIT_SECONDS))
        for why, payload in {"merge group": side_event(event="merge_group"),
                             "workflow_run": side_event(event="workflow_run"),
                             "pull_request_target": side_event(event="pull_request_target"),
                             "attempt 2": side_event(run_attempt=2),
                             "fork": side_event(head_repository={"full_name": "someone/cmux"}),
                             "fork push": side_event(event="push", head_repository={"full_name": "someone/cmux"}),
                             "not a side lane": side_event(path=".github/workflows/plain-paste-worker.yml")}.items():
            self.assertIsInstance(rescue.target_from_event(payload, "manaflow-ai/cmux"), str, why)
        artifacts_target = side_event(path=".github/workflows/cmux-tui-artifacts.yml", event="pull_request_target")
        self.assertIsInstance(rescue.target_from_event(artifacts_target, "manaflow-ai/cmux"), str)

    def test_a_marked_cmux_next_run_is_adopted_as_a_side_lane(self):
        # cmux-next.yml lives on feat-cmux-next only and uploads the watch marker itself.
        run = dict(side_event(path=".github/workflows/cmux-next.yml", head_branch="feat-cmux-next-x",
                              status="queued")["workflow_run"])
        target = rescue.sweep_target(run, "manaflow-ai/cmux", late=False)
        self.assertTrue(target.side)
        self.assertEqual((target.pr_number, target.watch_limit), (42, rescue.SIDE_WATCH_LIMIT_SECONDS))
        fork = dict(run, head_repository={"full_name": "someone/cmux"})
        self.assertIsInstance(rescue.sweep_target(fork, "manaflow-ai/cmux", late=False), str)

    def test_a_completed_failed_blacksmith_retry_is_not_watched_again(self):
        # The bot's attempt 3; a person's re-run stays minis-first and is watched at any attempt.
        run = dict(side_event(path=rescue.CMUX_NEXT_WORKFLOW_PATH, run_attempt=3,
                              status="completed", conclusion="failure",
                              triggering_actor={"login": rescue.RESCUE_ACTOR})["workflow_run"])
        self.assertFalse(rescue.owned_rerun(run))
        self.assertEqual(rescue.sweep_target(run, "manaflow-ai/cmux", late=False), "attempt 3")

        ordinary = dict(run, conclusion="failure", status="in_progress")
        self.assertIsInstance(rescue.target_from_event({"workflow_run": ordinary}, "manaflow-ai/cmux"), str)

    def test_trusted_non_pull_request_side_runs_are_watched_without_a_head(self):
        # A push, schedule or dispatch runs this repository's own branch: owned-eligible, and no
        # pull request head can move under it.
        for kind in ("push", "schedule", "workflow_dispatch"):
            for path in sorted(rescue.SIDE_WORKFLOW_PATHS):
                target = rescue.target_from_event(side_event(path=path, event=kind, pull_requests=[]),
                                                  "manaflow-ai/cmux")
                self.assertTrue(target.side, (kind, path))
                self.assertEqual((target.pr_number, target.e2e, target.main), (0, False, False))
        target = rescue.target_from_event(side_event(event="workflow_dispatch", pull_requests=[]), "manaflow-ai/cmux")
        clock = Clock()
        self.assertEqual(rescue.pull_moved(FakeAPI(clock, lambda s: []), target, clock.sleep, lambda text: None), "")

    def test_a_run_with_no_owned_job_stops_when_it_finishes(self):
        clock = Clock()
        api = FakeAPI(clock, lambda s: [job("system-keychain", labels=[BLACKSMITH], status="completed")])
        code, summary = run_main(api, clock, payload=side_event())
        self.assertEqual(code, 0)
        self.assertEqual(api.calls, ["jobs"])
        self.assertIn("no job of the run asked for a persistent pool", summary)
        self.assertNotIn("artifact", " ".join(api.calls))

    def test_the_watch_continues_after_the_fleet_accepts_the_side_job(self):
        clock = Clock()
        api = FakeAPI(clock, side_run(started_at=20, done_at=80), finished=lambda s: s >= 80)
        code, summary = run_main(api, clock, payload=side_event())
        self.assertEqual(code, 0)
        self.assertIn("the run finished", summary)
        self.assertNotIn("the fleet accepted", summary)
        self.assertNotIn("cancel", api.calls)
        self.assertGreaterEqual(clock.seconds, 80)

    def test_a_gated_side_job_is_found_after_its_gate(self):
        clock = Clock()
        api = FakeAPI(clock, side_run(queued_at=90, started_at=100, gate_done_at=90, done_at=140),
                      finished=lambda s: s >= 140)
        code, summary = run_main(api, clock, payload=side_event(path=".github/workflows/auth-refresh-tests.yml"))
        self.assertIn("a side-lane job asked for a persistent pool", summary)
        self.assertIn("the run finished", summary)
        self.assertNotIn("the fleet accepted", summary)

    def test_a_stuck_side_job_preserves_the_active_pr_run(self):
        clock = Clock()
        api = FakeAPI(clock, side_run())
        code, summary = run_main(api, clock, payload=side_event())
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertNotIn("rerun", api.calls)
        # Active PR side lanes obey the same no-cancellation rule.
        self.assertIn("current pull-request run is active", summary)
        self.assertNotIn("jobs:2", api.calls)

    def test_a_stuck_push_run_superseded_by_a_newer_push_is_not_cancelled(self):
        # 2026-10-07 00:20Z to 01:05Z: with a push about once a minute, this rescue
        # cancelled every cmux-next push run on feat-cmux-next while a newer push run
        # existed (run 37552678540: "cancelled but not re-run: a newer push run ...
        # covers the branch instead"), running jobs included, so no tip swift test
        # completed. cmux-next.yml queues each push Mac job in a group per branch
        # (one runs, one waits), so a newer push never makes this one cancel it.
        payload = side_event(path=".github/workflows/cmux-next.yml", event="push", pull_requests=[],
                             head_branch="feat-cmux-next")
        target = rescue.target_from_event(payload, "manaflow-ai/cmux")
        self.assertEqual(target.push_branch, "feat-cmux-next")
        clock = Clock()
        api = SupersedingAPI(clock, side_run(), newer=[RUN_ID + 7])
        code, summary = run_main(api, clock, payload=payload)
        self.assertEqual(code, 0)
        self.assertIn("newer:feat-cmux-next", api.calls)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("force-cancel", api.calls)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn(f"a newer push run on feat-cmux-next ({RUN_ID + 7})", summary)
        self.assertIn("never cancelled", summary)

    def test_a_refused_cmux_next_push_job_in_a_superseded_run_is_not_cancelled(self):
        # A mini refused a job, the run still goes at the watch's end, and a newer push
        # run exists: the running jobs finish, and the newer run covers the branch.
        payload = side_event(path=".github/workflows/cmux-next.yml", event="push", pull_requests=[],
                             head_branch="feat-cmux-next")
        clock = Clock()
        running = job("cmux-next Release compile (Xcode 26)", status="in_progress", labels=[SIDE],
                      runner="mini-2-glaeda-2")
        api = SupersedingAPI(clock, lambda seconds: [refused_job("cmux-next swift test", labels=(SIDE,)), running],
                             newer=[RUN_ID + 3])
        code, summary = run_main(api, clock, payload=payload)
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("force-cancel", api.calls)
        self.assertNotIn("rerun", api.calls)

    def test_a_refused_cmux_next_push_job_is_still_rerun(self):
        # The refusal re-run stays: with no newer push run, the finished run's
        # failed jobs are re-run, and nothing is cancelled.
        payload = side_event(path=".github/workflows/cmux-next.yml", event="push", pull_requests=[],
                             head_branch="feat-cmux-next")
        clock = Clock()
        api = SupersedingAPI(clock, lambda seconds: [refused_job("cmux-next swift test", labels=(SIDE,))],
                             finished=lambda seconds: True)
        code, summary = run_main(api, clock, payload=payload)
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertEqual(api.calls.count("rerun-failed"), 1)
        self.assertIn("re-ran the failed jobs", summary)

    def test_a_stuck_push_run_with_no_newer_push_is_rescued(self):
        # The branch head is no test: a head commit outside the workflow's paths has
        # no run, and the newest covering push run must still finish.
        payload = side_event(path=".github/workflows/cmux-next.yml", event="push", pull_requests=[],
                             head_branch="feat-cmux-next")
        clock = Clock()
        api = SupersedingAPI(clock, side_run(), head="0" * 40)
        code, summary = run_main(api, clock, payload=payload)
        self.assertEqual(code, 0)
        self.assertIn("newer:feat-cmux-next", api.calls)
        self.assertIn("rerun", api.calls)
        self.assertNotIn("branch:feat-cmux-next", api.calls)

    def test_schedule_and_dispatch_side_runs_are_never_superseded(self):
        for kind in ("schedule", "workflow_dispatch"):
            target = rescue.target_from_event(side_event(event=kind, pull_requests=[], head_branch="main"),
                                              "manaflow-ai/cmux")
            self.assertEqual(target.push_branch, "", kind)
            clock = Clock()
            api = SupersedingAPI(clock, lambda s: [], newer=[RUN_ID + 1])
            self.assertEqual(rescue.pull_moved(api, target, clock.sleep, lambda text: None), "", kind)
            self.assertNotIn("newer:main", api.calls, kind)

    def test_newer_push_runs_skips_cancelled_and_older_runs(self):
        api = rescue.GitHub("token", "manaflow-ai/cmux")
        seen = []
        runs = [{"id": RUN_ID + 3, "status": "queued", "event": "push"},
                {"id": RUN_ID + 2, "status": "completed", "conclusion": "success", "event": "push"},
                {"id": RUN_ID + 1, "status": "completed", "conclusion": "cancelled", "event": "push"},
                {"id": RUN_ID + 4, "status": "queued", "event": "workflow_dispatch"},
                {"id": RUN_ID, "status": "in_progress", "event": "push"},
                {"id": RUN_ID - 1, "status": "queued", "event": "push"}]
        api.request = lambda method, path, **_: seen.append((method, path)) or {"workflow_runs": runs}
        self.assertEqual(api.newer_push_runs(".github/workflows/cmux-next.yml", RUN_ID, "feat-cmux-next"),
                         [RUN_ID + 2, RUN_ID + 3])
        self.assertEqual(seen, [("GET", "/actions/workflows/cmux-next.yml/runs"
                                        "?branch=feat-cmux-next&event=push&per_page=20")])

    def test_cmux_next_queue_alarm_preserves_a_running_sibling(self):
        # Detect saturation even with a running sibling, then preserve the
        # active PR because Actions cannot re-admit a queued job in that run.
        def cmux_next(done_at):
            def jobs(seconds):
                test = job("cmux-next swift test", labels=[SIDE], status="in_progress", runner="mini-5-glaeda-3")
                test["started_at"] = stamp(5)
                if done_at is not None and seconds >= done_at:
                    test.update(status="completed", conclusion="success")
                return [test, job("cmux-next Release compile (Xcode 26)", labels=[SIDE], created=0)]
            return jobs

        payload = side_event(path=".github/workflows/cmux-next.yml")
        clock = Clock()
        api = FakeAPI(clock, cmux_next(done_at=None))
        code, summary = run_main(api, clock, payload=payload,
                                 env_extra={"SIDE_RESCUE_SECONDS": "30"})
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("overflowing the queued side jobs", summary)
        self.assertIn("no proven successful placement job", summary)

    def test_cmux_next_detects_queue_alarm_even_when_sibling_failed(self):
        # A failed checks sibling may be a base red. It must not suppress the
        # queue alarm; the active PR safety rule still forbids cancellation.
        def jobs(seconds):
            failed = job("cmux-next checks (god files, concurrency, crash safety, l10n)",
                         status="completed", labels=["blacksmith-4vcpu-ubuntu-2404"])
            failed.update(conclusion="failure", completed_at=stamp(1))
            queued = job("cmux-next fast tier", labels=[SIDE], created=0)
            return [failed, queued]

        clock = Clock()
        api = FakeAPI(clock, jobs, marker=True, settles_after=1)
        code, summary = run_main(api, clock, payload=side_event(path=rescue.CMUX_NEXT_WORKFLOW_PATH),
                                 env_extra={"SIDE_RESCUE_SECONDS": "30"})
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("no proven successful placement job", summary)

    def test_a_sibling_on_a_mini_does_not_hide_a_refusal_or_a_held_job(self):
        running = job("macos / shard 1", status="in_progress", labels=[MINI], runner="mini-2")
        running["started_at"] = stamp(5)
        stuck = job("macos / shard 2", labels=[MINI], created=0)
        late = START + dt.timedelta(seconds=44 + rescue.SETUP_WAIT_SECONDS)
        look = rescue.assess([running, stuck], now=late, budget_seconds=90)
        self.assertEqual((look.action, look.waiting), ("watch", True))
        self.assertIn("running on a persistent runner", look.reason)
        look = rescue.assess([running, stuck, refused_job("macos / shard 3")], now=late, budget_seconds=90)
        self.assertEqual(look.action, "refused")
        closing = late + dt.timedelta(seconds=rescue.END_MARGIN_SECONDS - 1)
        look = rescue.assess([running, stuck, setup_job()], now=late, budget_seconds=90, deadline=closing)
        self.assertEqual(look.action, "rescue")
        self.assertIn("runner setup", look.reason)

    def test_a_side_lane_retry_takes_blacksmith(self):
        target = rescue.target_from_event(side_event(), "manaflow-ai/cmux")
        self.assertIn("Blacksmith default", rescue.next_attempt(target))
        target = rescue.target_from_event(side_event(path=rescue.CMUX_NEXT_WORKFLOW_PATH), "manaflow-ai/cmux")
        self.assertIn("fast checks, a free owned Mac, then Blacksmith macOS", rescue.next_attempt(target))
        self.assertIn("fast checks, a free owned Mac, then Blacksmith macOS", rescue.next_attempt(dataclasses.replace(target, attempt=2)))

    def test_a_cmux_next_job_queued_past_the_ci_budget_is_not_cancelled(self):
        # 2026-10-06: main judged cmux-next on the 30 s CI budget and cancelled
        # 13 of 20 PR runs whose Mac jobs were queued minutes on the minis.
        clock = Clock()
        api = FakeAPI(clock, side_run(started_at=180, done_at=240), finished=lambda s: s >= 240)
        code, summary = run_main(api, clock, env_extra={"RESCUE_SECONDS": "30"},
                                 payload=side_event(path=".github/workflows/cmux-next.yml"))
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertIn("the run finished", summary)
        self.assertNotIn("the fleet accepted", summary)

    def test_side_lane_budget_is_the_five_minute_queue_alarm(self):
        self.assertEqual(rescue.SIDE_DEFAULT_BUDGET_SECONDS, 300)
        self.assertEqual(rescue.side_budget("30"), 300)

    def test_side_lane_bot_attempt_two_is_watched_but_three_is_not(self):
        # Bot attempt 3 drops the stale placement label and runs on Blacksmith,
        # so the sweeper must not issue a redundant attempt 4.
        path = ".github/workflows/cmux-next.yml"
        for attempt, watched in ((2, True), (3, False), (4, False)):
            self.assertEqual(rescue.owned_rerun({"path": path, "run_attempt": attempt,
                                                 "triggering_actor": {"login": rescue.RESCUE_ACTOR}}), watched, attempt)
        self.assertTrue(rescue.owned_rerun({"path": path, "run_attempt": 4,
                                           "triggering_actor": {"login": "teamleaderleo"}}))

    def follow_cmux_next_attempt_two(self, jobs):
        run = dict(side_event(path=".github/workflows/cmux-next.yml", run_attempt=2, status="in_progress",
                              triggering_actor={"login": rescue.RESCUE_ACTOR})["workflow_run"])
        target = rescue.sweep_target(run, "manaflow-ai/cmux", late=False)
        self.assertNotIsInstance(target, str)
        clock = Clock()
        api = FakeAPI(clock, lambda seconds: [], rerun_jobs=jobs)
        api.attempt = 2
        lines: list[str] = []
        outcome = rescue.follow(api, target, seconds=90, queue_rounds="0", now=clock.now, sleep=clock.sleep,
                                log=lines.append)
        return api, outcome, "\n".join(lines)

    def test_a_refusal_on_cmux_next_attempt_two_reruns_on_blacksmith(self):
        # Bot attempt 3 is already on Blacksmith, so a refusal on attempt 2
        # gets one failed-job retry there.
        passed = job("cmux-next swift test", status="completed", labels=[SIDE], runner="mini-1-glaeda-1")
        passed.update(conclusion="success", steps=[{"name": "Set up runner", "conclusion": "success"},
                                                   {"name": "Run package tests", "conclusion": "success"}])
        api, outcome, log = self.follow_cmux_next_attempt_two(
            lambda seconds: [passed, refused_job("cmux app scheme compile (Debug)", labels=(SIDE,))])
        self.assertEqual(api.calls.count("rerun-failed"), 1, log)
        self.assertNotIn("cancel", api.calls)
        self.assertIn("attempt 3 re-admits through fast checks, a free owned Mac, then Blacksmith macOS", log)

    def test_a_real_failure_on_cmux_next_attempt_two_is_not_rescued(self):
        # A failed job is never retried with a refusal in the same run.
        red = job("cmux-next swift test", status="completed", labels=[SIDE], runner="mini-1-glaeda-1")
        red.update(conclusion="failure", started_at=stamp(0), completed_at=stamp(900),
                   steps=[{"name": "Set up runner", "conclusion": "success"},
                          {"name": "Run package tests", "conclusion": "failure"}])
        api, outcome, log = self.follow_cmux_next_attempt_two(
            lambda seconds: [red, refused_job("cmux app scheme compile (Debug)", labels=(SIDE,))])
        self.assertNotIn("rerun-failed", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("also failed for a reason that is not a refusal", outcome)

    def test_a_cmux_next_attempt_two_on_blacksmith_gets_no_redundant_rerun(self):
        # A Blacksmith macOS queue is also an alarm for cmux-next. A job kept from
        # attempt 1 still names the mini label, but the new attempt's queued Mac
        # job is re-admitted after five minutes.
        kept = job("cmux-next swift test", status="completed", labels=[SIDE], runner="mini-1-glaeda-1")
        kept.update(conclusion="success", started_at=stamp(-3600), completed_at=stamp(-1800))

        def jobs(seconds):
            moved = job("cmux app scheme compile (Debug)", labels=[BLACKSMITH], created=0,
                        status="completed" if seconds >= 1800 else "queued")
            if seconds >= 1800:
                moved["conclusion"] = "success"
            return [kept, moved]

        api, outcome, log = self.follow_cmux_next_attempt_two(jobs)
        self.assertNotIn("cancel", api.calls, log)
        self.assertNotIn("rerun-failed", api.calls, log)
        self.assertIn("queued on blacksmith-6vcpu-macos-26", log)

    def test_a_bot_attempt_three_is_outside_the_owned_pool_sweep(self):
        self.assertFalse(rescue.owned_rerun({"path": rescue.CMUX_NEXT_WORKFLOW_PATH, "run_attempt": 3,
                                             "triggering_actor": {"login": rescue.RESCUE_ACTOR}}))

    def test_every_attempt_side_workflows_are_followed_through_bot_attempt_three(self):
        for path in sorted(rescue.OWNED_EVERY_ATTEMPT_PATHS):
            with self.subTest(path=path):
                for attempt, expected in ((2, True), (3, True), (4, False)):
                    self.assertEqual(rescue.owned_rerun({
                        "path": path,
                        "run_attempt": attempt,
                        "triggering_actor": {"login": rescue.RESCUE_ACTOR},
                    }), expected, (path, attempt))

    def test_a_refused_side_job_is_rerun(self):
        def jobs(seconds):
            return [refused_job("diagnostic-presentation", labels=(SIDE,)) if seconds >= 60 else
                    job("diagnostic-presentation", labels=[SIDE], created=0)]
        clock = Clock()
        api = FakeAPI(clock, jobs, finished=lambda s: s >= 60)
        code, summary = run_main(api, clock, payload=side_event())
        self.assertIn("rerun-failed", api.calls)
        self.assertIn("refused", summary)
        # Other side lanes take their Blacksmith default on attempt 2.
        self.assertIn("attempt 2 takes the side lane's Blacksmith default", summary)

    def test_a_late_refusal_after_an_accepted_job_is_rerun(self):
        """A gated sibling may be refused after the first side job was accepted."""
        def jobs(seconds):
            accepted = job("cmux-next fast tier", labels=[SIDE],
                           status="completed" if seconds >= 120 else "in_progress",
                           runner="mini-1-glaeda-3")
            accepted["started_at"] = stamp(20)
            if accepted["status"] == "completed":
                accepted["conclusion"] = "success"
            found = [accepted]
            if seconds >= 140:
                found.append(refused_job("cmux-next Swift canary", labels=(SIDE,)))
            return found

        clock = Clock()
        api = FakeAPI(clock, jobs, finished=lambda s: s >= 180)
        code, summary = run_main(api, clock, payload=side_event(path=rescue.CMUX_NEXT_WORKFLOW_PATH))
        self.assertEqual(code, 0)
        self.assertEqual(api.calls.count("rerun-failed"), 1)
        self.assertIn("refused", summary)


TRUSTED = "glaeda-trusted-std-xcode-26.6"


def nightly_event(**overrides):
    return event(**{"path": ".github/workflows/nightly.yml", "event": "push", "head_branch": "main",
                    "pull_requests": [], **overrides})


def nightly_run(*, queued_at=15, started_at=None, refused_at=None):
    """nightly.yml: decide, then the app build on the trusted pool beside a Blacksmith helper build."""
    def jobs(seconds):
        found = [job("decide", status="completed", labels=[BLACKSMITH])]
        if seconds < queued_at:
            return found
        if refused_at is not None and seconds >= refused_at:
            app = refused_job("build-nightly-app", labels=(TRUSTED,))
        else:
            started = started_at is not None and seconds >= started_at
            app = job("build-nightly-app", labels=[TRUSTED], created=queued_at,
                      status="in_progress" if started else "queued", runner="cmux75-glaeda" if started else "")
            if started:
                app["started_at"] = stamp(started_at)
        return found + [app, job("build-nightly-ghostty-cli-helper", labels=["blacksmith-6vcpu-macos-26"],
                                 status="in_progress", runner="bs")]
    return jobs


class SupersedingAPI(FakeAPI):
    def __init__(self, *args, newer=(), **kwargs):
        super().__init__(*args, **kwargs)
        self.newer = list(newer)

    def newer_push_runs(self, path, run_id, branch):
        self.calls.append(f"newer:{branch}")
        return self.newer


class NightlyAPI(FakeAPI):
    def __init__(self, *args, newer=(), **kwargs):
        super().__init__(*args, **kwargs)
        self.newer = list(newer)

    def newer_unfinished_runs(self, path, run_id, branch):
        self.calls.append(f"newer:{branch}")
        return self.newer


class Nightly(unittest.TestCase):
    """nightly.yml's app build takes the trusted owned pool on attempt 1 of main's push and schedule runs."""

    def test_only_attempt_1_of_main_s_own_push_or_schedule_run(self):
        for kind in ("push", "schedule"):
            target = rescue.target_from_event(nightly_event(event=kind), "manaflow-ai/cmux")
            self.assertEqual((target.nightly, target.side, target.main, target.e2e, target.pr_number),
                             (True, True, False, False, 0), kind)
        cases = {
            "dispatch": nightly_event(event="workflow_dispatch"),
            "release candidate branch": nightly_event(head_branch="rc/1.2"),
            "fork head": nightly_event(head_repository={"full_name": "someone/cmux"}),
            "attempt 2": nightly_event(run_attempt=2),
        }
        for why, payload in cases.items():
            self.assertIsInstance(rescue.target_from_event(payload, "manaflow-ai/cmux"), str, why)

    def test_next_push_is_watched_and_superseded_only_by_next(self):
        payload = nightly_event(head_branch="nightly-next")
        target = rescue.target_from_event(payload, "manaflow-ai/cmux")
        self.assertIsInstance(target, rescue.Target)
        self.assertEqual(target.push_branch, "nightly-next")
        clock = Clock()
        api = NightlyAPI(clock, nightly_run(), newer=[RUN_ID + 7])
        _, summary = run_main(api, clock, payload=payload, env_extra={"RESCUE_SECONDS": "30"})
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn("newer:nightly-next", api.calls)
        self.assertNotIn("newer:main", api.calls)
        self.assertIn("started delivery work", summary)

    def test_finished_visual_router_does_not_protect_an_unstarted_build(self):
        clock = Clock()
        def jobs(_seconds):
            return [job("decide", status="completed"),
                    job("route-visual-gate-nightly", status="completed", runner="mini"),
                    job("build-nightly-app", status="queued")]
        api = NightlyAPI(clock, jobs, head="b" * 40)
        target = rescue.Target(RUN_ID, 1, HEAD, 0, side=True, nightly=True,
                               path=rescue.NIGHTLY_WORKFLOW_PATH, event="push",
                               push_branch="nightly-next")
        result = rescue.rescue(api, target, now=clock.now, sleep=clock.sleep,
                               log=lambda _: None)
        self.assertIn("cancelled", result)
        self.assertIn("cancel", api.calls)

    def test_completed_build_protects_a_later_queued_signer(self):
        clock = Clock()
        def jobs(_seconds):
            return [job("decide", status="completed"),
                    {**job("build-nightly-app", status="completed", runner="mini"), "conclusion": "success"},
                    job("sign-nightly-identity", status="queued", labels=["blacksmith-6vcpu-macos-26"])]
        api = NightlyAPI(clock, jobs)
        target = rescue.Target(RUN_ID, 1, HEAD, 0, side=True, nightly=True,
                               path=rescue.NIGHTLY_WORKFLOW_PATH, event="push")
        result = rescue.rescue(api, target, now=clock.now, sleep=clock.sleep,
                               log=lambda _: None)
        self.assertIn("started delivery work", result)
        self.assertNotIn("cancel", api.calls)

    def test_a_next_run_whose_head_is_no_longer_the_tip_is_never_rerun(self):
        # nightly-next pushes share one job-level build slot, which the workflow-level
        # pending check cannot see: a rerun of an older run would rejoin the slot and
        # replace the newest push's waiting build. The branch head decides instead.
        clock = Clock()
        api = NightlyAPI(clock, nightly_run(refused_at=60), finished=lambda s: s >= 200, head="b" * 40)
        _, summary = run_main(api, clock, payload=nightly_event(head_branch="nightly-next"))
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn("branch:nightly-next", api.calls)
        self.assertIn("nightly-next has moved on", summary)

    def test_next_refusal_moves_failed_jobs_to_blacksmith(self):
        clock = Clock()
        api = NightlyAPI(clock, nightly_run(refused_at=60), finished=lambda s: s >= 200)
        code, summary = run_main(api, clock, payload=nightly_event(head_branch="nightly-next"))
        self.assertEqual(code, 0)
        self.assertIn("rerun-failed", api.calls)
        self.assertIn("Blacksmith", summary)

    def test_the_trusted_pool_is_an_owned_label_only_here(self):
        self.assertEqual(rescue.job_pool({"labels": [TRUSTED]}), TRUSTED)
        # The nightly slot nightly-next's build picker offers first (also when it cannot read the runners).
        self.assertEqual(rescue.job_pool({"labels": ["glaeda-nightly-std-xcode-26.6"]}), "glaeda-nightly-std-xcode-26.6")
        # nightly.yml asks for the pool and one runner's own label together.
        self.assertEqual(rescue.job_pool({"labels": [TRUSTED, "glaeda-runner-cmux75-glaeda"]}), TRUSTED)
        self.assertEqual(rescue.job_pool({"labels": ["glaeda-root-trusted-std-xcode-26.6"]}),
                         "glaeda-root-trusted-std-xcode-26.6")
        # NEXT's all-nightly reservation is not a normal persistent pool, but
        # its queued app build is still eligible for the nightly rescue.
        for label in ("glaeda-nightly-only-m4pro", "glaeda-nightly-only-m4pro-builder",
                      "glaeda-nightly-only-xl-builder"):
            self.assertEqual(rescue.job_pool({"labels": [label]}), label)
        self.assertIsNone(rescue.job_pool({"labels": ["glaeda-trusted"]}))
        # The pickers never hand it out: it is not a pull request pool.
        self.assertFalse(rescue.persistent(TRUSTED))

    def test_the_fast_lane_is_an_owned_pool(self):
        # cmux-next.yml's fast tier runs on CI_FAST_LANE_RUNNER, a reserved glaeda-fast-* runner.
        self.assertEqual(rescue.job_pool({"labels": ["glaeda-fast-std-xcode-26.6"]}),
                         "glaeda-fast-std-xcode-26.6")

    def test_the_session_lane_is_an_owned_pool(self):
        # cmux-next.yml's generated files run on CI_SESSION_LANE_RUNNER, a glaeda-session-* runner.
        self.assertEqual(rescue.job_pool({"labels": ["glaeda-session-light-xcode-26.6"]}),
                         "glaeda-session-light-xcode-26.6")

    def test_the_marker_listing_pages_past_the_window_by_the_id_order_skew(self):
        api = rescue.GitHub("token", "manaflow-ai/cmux")
        start = dt.datetime(2026, 9, 27, 12, 0, tzinfo=dt.timezone.utc)
        oldest = start - dt.timedelta(minutes=150)

        def marker(run_id, minutes_ago):
            return {"workflow_run": {"id": run_id},
                    "created_at": (start - dt.timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")}

        # Ordered by id, not upload time: page two ends past the window but
        # under the skew, and page three still holds a marker inside it (run
        # 7, like run 36322763980 listed behind markers 78 minutes older).
        pages = {1: [marker(1, 0), marker(2, 60)], 2: [marker(3, 120), marker(4, 170)],
                 3: [marker(5, 200), marker(7, 140)], 4: [marker(8, 260), marker(9, 300)],
                 5: [marker(10, 330)]}
        paths, logs = [], []

        def request(method, path, **_):
            paths.append(path)
            page = int(path.rsplit("page=", 1)[1])
            if page in failing:
                raise urllib.error.URLError("down")
            return {"artifacts": pages[page]}

        failing = set()
        api.request = request
        found = [run_id for run_id, _ in api.marked_runs("owned-pool-watch", 2, oldest, 5, log=logs.append)]
        # Page four ends 90 minutes past the window, so the listing stops there.
        self.assertIn(7, found)
        self.assertEqual(found, [1, 2, 3, 4, 5, 7, 8, 9])
        self.assertEqual(len(paths), 4)
        # No window reads one page, as before.
        paths.clear()
        self.assertEqual(len(api.marked_runs("owned-pool-watch", 2)), 2)
        self.assertEqual(len(paths), 1)
        # A later page that cannot be read keeps the pages before it, and says so.
        failing = {3}
        self.assertEqual([r for r, _ in api.marked_runs("owned-pool-watch", 2, oldest, 5, log=logs.append)],
                         [1, 2, 3, 4])
        self.assertIn("could not read page 3", logs[-1])
        failing = {1}
        with self.assertRaises(urllib.error.URLError):
            api.marked_runs("owned-pool-watch", 2, oldest, 5)
        # Reaching the page cap short of the window is logged.
        failing = set()
        api.marked_runs("owned-pool-watch", 2, oldest, 2, log=logs.append)
        self.assertIn("without reaching", logs[-1])

    def test_owned_reruns_lists_cmux_next_attempt_two(self):
        """A sweep that adopted cmux-next attempt 1 by its marker returns after starting the re-run, and the run
        is already in `seen`, so attempt 2 is found only through this listing."""
        api = rescue.GitHub("token", "manaflow-ai/cmux")
        workflows = {"ci.yml": [], "cmux-next.yml": [
            {"id": RUN_ID, "path": ".github/workflows/cmux-next.yml", "event": "pull_request", "run_attempt": 2,
             "triggering_actor": {"login": rescue.RESCUE_ACTOR}}],
                     "cmux-next-car-guards.yml": [
            {"id": RUN_ID + 1, "path": ".github/workflows/cmux-next-car-guards.yml", "event": "push", "run_attempt": 2,
             "triggering_actor": {"login": rescue.RESCUE_ACTOR}}]}

        def request(method, path, **_):
            name = path.split("/actions/workflows/")[1].split("/")[0]
            return {"workflow_runs": workflows.get(name, []) if "status=queued" in path else []}

        api.request = request
        self.assertEqual(api.owned_reruns(20), [(RUN_ID, 2), (RUN_ID + 1, 2)])

    def test_newer_unfinished_runs_reads_one_page_of_main_s_nightly_runs(self):
        api = rescue.GitHub("token", "manaflow-ai/cmux")
        seen = []
        runs = [{"id": RUN_ID + 2, "status": "pending", "event": "push"},
                {"id": RUN_ID + 1, "status": "completed", "event": "push"},
                {"id": RUN_ID, "status": "in_progress", "event": "push"},
                {"id": RUN_ID - 1, "status": "pending", "event": "push"},
                # The daily build and a full dispatch wait in the same `full` group.
                {"id": RUN_ID + 3, "status": "pending", "event": "schedule"},
                {"id": RUN_ID + 6, "status": "pending", "event": "workflow_dispatch"},
                # The six-hourly cache seed runs in its own group, never pending behind this run.
                {"id": RUN_ID + 4, "status": "in_progress", "event": "schedule"},
                {"id": RUN_ID + 5, "status": "queued", "event": "workflow_dispatch"}]
        api.request = lambda method, path, **_: seen.append((method, path)) or {"workflow_runs": runs}
        self.assertEqual(api.newer_unfinished_runs(rescue.NIGHTLY_WORKFLOW_PATH, RUN_ID, "main"),
                         [RUN_ID + 2, RUN_ID + 3, RUN_ID + 6])
        self.assertEqual(seen, [("GET", "/actions/workflows/nightly.yml/runs?branch=main&per_page=20")])

    def test_a_run_with_no_trusted_job_stops_when_it_finishes(self):
        clock = Clock()
        api = NightlyAPI(clock, lambda s: [job("decide", status="completed", labels=[BLACKSMITH])])
        code, summary = run_main(api, clock, payload=nightly_event())
        self.assertEqual(code, 0)
        self.assertIn("no job of the run asked for a persistent pool", summary)

    def test_the_watch_does_not_end_early_once_a_trusted_mini_takes_the_build(self):
        clock = Clock()
        api = NightlyAPI(clock, nightly_run(started_at=30))
        code, summary = run_main(api, clock, payload=nightly_event())
        self.assertEqual(code, 0)
        self.assertIn("main's nightly build", summary)
        self.assertIn("watch limit reached", summary)
        self.assertNotIn("the fleet accepted", summary)
        self.assertNotIn("cancel", api.calls)

    def test_the_build_may_wait_one_round_behind_a_seed(self):
        clock = Clock()
        api = NightlyAPI(clock, nightly_run(started_at=15 + 600))
        code, summary = run_main(api, clock, payload=nightly_event(), env_extra={"RESCUE_SECONDS": "30"})
        self.assertEqual(code, 0)
        self.assertIn(f"budget {30 + rescue.QUEUE_ROUND_SECONDS}s", summary)
        self.assertNotIn("cancel", api.calls)

    def test_a_stuck_build_moves_to_blacksmith_keeping_what_passed(self):
        clock = Clock()
        api = NightlyAPI(clock, nightly_run())
        code, summary = run_main(api, clock, payload=nightly_event(), env_extra={"RESCUE_SECONDS": "30"})
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertEqual(api.calls[-1], "jobs")
        self.assertIn("started delivery work", summary)
        self.assertNotIn("rerun", api.calls)
        self.assertNotIn("pull", api.calls)
        self.assertIn(f"queued on {TRUSTED}", summary)

    def test_a_stuck_build_behind_which_a_newer_nightly_waits_is_cancelled_not_rerun(self):
        # nightly.yml never cancels in progress: the newer run is pending behind
        # this one, and a re-run would join the group and cancel it.
        clock = Clock()
        api = NightlyAPI(clock, nightly_run(), newer=[RUN_ID + 7])
        _, summary = run_main(api, clock, payload=nightly_event(), env_extra={"RESCUE_SECONDS": "30"})
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn("a newer nightly run on main", summary)

    def test_a_refused_build_is_rerun_once_the_run_finishes(self):
        clock = Clock()
        api = NightlyAPI(clock, nightly_run(refused_at=60), finished=lambda s: s >= 200)
        code, summary = run_main(api, clock, payload=nightly_event())
        self.assertEqual(code, 0)
        self.assertIn("waiting for the rest of the run to finish", summary)
        self.assertNotIn("cancel", api.calls)
        self.assertEqual(api.calls[-1], "rerun-failed")
        self.assertGreaterEqual(clock.seconds, 200)
        # A newer nightly run builds main's newer HEAD instead: left as it is.
        clock = Clock()
        api = NightlyAPI(clock, nightly_run(refused_at=60), finished=lambda s: s >= 200, newer=[RUN_ID + 1])
        _, summary = run_main(api, clock, payload=nightly_event())
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn("not rescued", summary)

    def gate_run(self, gate_status="queued", *, app_status="completed"):
        """A nightly-next run whose app build is done and whose visual gate asks for a session runner."""
        def jobs(seconds):
            app = job("build-nightly-app", labels=[TRUSTED], status=app_status, created=15,
                      runner="cmux75-glaeda" if app_status != "queued" else "")
            if app_status == "completed":
                app.update(conclusion="success", started_at=stamp(16))
            gate = (refused_job("visual-gate-nightly", labels=(SESSION,)) if gate_status == "refused" else
                    job("visual-gate-nightly", labels=[SESSION], status=gate_status, created=20,
                        runner="mini-2-session" if gate_status == "in_progress" else ""))
            if gate_status == "in_progress":
                gate["started_at"] = stamp(21)
            return [job("decide", status="completed", labels=[BLACKSMITH]), app, gate,
                    job("build-sign-notarize-nightly", labels=["macos-26"], status="in_progress", runner="gh")]
        return jobs

    def test_a_queued_visual_gate_never_cancels_the_run(self):
        # Cancelling would kill build-sign-notarize-nightly's notarization: only the app build is judged.
        clock = Clock()
        api = NightlyAPI(clock, self.gate_run())
        code, summary = run_main(api, clock, payload=nightly_event(head_branch="nightly-next"),
                                 env_extra={"RESCUE_SECONDS": "30"})
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertNotIn("visual-gate-nightly", summary)

    def test_a_refused_visual_gate_is_not_rerun(self):
        clock = Clock()
        api = NightlyAPI(clock, self.gate_run("refused"), finished=lambda s: s >= 200)
        code, summary = run_main(api, clock, payload=nightly_event(head_branch="nightly-next"))
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertNotIn("refused", summary)

    def test_a_running_visual_gate_does_not_hold_a_stuck_app_build(self):
        clock = Clock()
        api = NightlyAPI(clock, self.gate_run("in_progress", app_status="queued"))
        code, summary = run_main(api, clock, payload=nightly_event(head_branch="nightly-next"),
                                 env_extra={"RESCUE_SECONDS": "30"})
        self.assertEqual(code, 0)
        self.assertNotIn("cancel", api.calls)
        self.assertIn(f"build-nightly-app queued on {TRUSTED}", summary)

    def test_only_the_app_build_or_the_trusted_pool_is_judged(self):
        self.assertTrue(rescue.nightly_watched({"name": "build-nightly-app", "labels": ["macos-26"]}))
        self.assertTrue(rescue.nightly_watched({"name": "other", "labels": [TRUSTED]}))
        self.assertFalse(rescue.nightly_watched({"name": "visual-gate-nightly", "labels": [SESSION]}))
        self.assertFalse(rescue.nightly_watched({"name": "visual-gate-nightly",
                                                 "labels": ["glaeda-gui-std-xcode-26.6"]}))
        # decide on the nightly slot is judged, so a busy slot moves it to Blacksmith Linux on the re-run.
        self.assertTrue(rescue.nightly_watched({"name": "decide", "labels": ["glaeda-nightly-std-xcode-26.6"]}))
        self.assertTrue(rescue.nightly_watched({"name": "decide", "labels": ["gcp-linux-control"]}))
        self.assertFalse(rescue.nightly_watched({"name": "decide", "labels": ["blacksmith-32vcpu-ubuntu-2404"]}))
        self.assertFalse(rescue.nightly_watched({"name": "other", "labels": ["glaeda-nightly-std-xcode-26.6"]}))

    def test_the_all_nightly_reservation_is_judged(self):
        self.assertTrue(rescue.nightly_watched({"name": "build-nightly-app",
                                                 "labels": ["glaeda-nightly-only-m4pro"]}))
        self.assertTrue(rescue.nightly_watched({"name": "decide",
                                                "labels": ["glaeda-nightly-only-xl-builder"]}))
        self.assertFalse(rescue.nightly_watched({"name": "other",
                                                  "labels": ["glaeda-nightly-only-xl-builder"]}))

    def test_a_queued_all_nightly_build_enters_the_rescue_watch(self):
        clock = Clock()

        def jobs(_seconds):
            return [job("decide", status="completed", labels=[BLACKSMITH]),
                    job("build-nightly-app", labels=["glaeda-nightly-only-m4pro"], status="queued")]

        api = NightlyAPI(clock, jobs, head=HEAD)
        _, summary = run_main(api, clock, payload=nightly_event(head_branch="nightly-next"),
                              env_extra={"RESCUE_SECONDS": "30"})
        self.assertIn("queued on glaeda-nightly-only-m4pro", summary)
        self.assertIn("cancel", api.calls)

    def test_nightly_control_runner_is_rescued_but_hosted_labels_are_not(self):
        control = {"name": "decide", "labels": ["gcp-linux-control"], "status": "queued"}
        self.assertEqual(rescue.queued_pool(control), "gcp-linux-control")
        self.assertIsNone(rescue.queued_pool({**control, "labels": ["ubuntu-24.04"]}))


SESSION = "glaeda-session-std-xcode-26.6"
IOS_SIM = "glaeda-ios-sim"
SIM_FIRST = "glaeda-sim-xcode-26.6"


class IOSDispatch(unittest.TestCase):
    """test-ios.yml and ios-screenshots.yml dispatches are watched like an E2E run."""

    def test_ios_dispatches_are_targets(self):
        for path in (".github/workflows/test-ios.yml", ".github/workflows/cmux-next-ios-kit.yml"):
            target = rescue.target_from_event(e2e_event(path=path), "manaflow-ai/cmux")
            self.assertEqual((target.pr_number, target.e2e, target.picker_job, target.path),
                             (0, True, "runner", path))
            self.assertIsInstance(rescue.target_from_event(e2e_event(path=path, run_attempt=2),
                                                           "manaflow-ai/cmux"), str)
        # test-ios.yml pull request runs are watched too, against their pull request.
        target = rescue.target_from_event(event(path=".github/workflows/test-ios.yml"), "manaflow-ai/cmux")
        self.assertEqual((target.pr_number > 0, target.e2e, target.picker_job), (True, True, "runner"))
        self.assertIsInstance(rescue.target_from_event(
            event(path=".github/workflows/ios-screenshots.yml"), "manaflow-ai/cmux"), str)
        # Screenshots, the Iroh release gate and the DEV daily take a controller grant (cmux#75690): no picker job,
        # no marker, so they are left to the controller on every event and attempt.
        for path in rescue.CONTROLLER_GRANT_WORKFLOW_PATHS:
            for payload in (e2e_event(path=path), e2e_event(path=path, run_attempt=2), event(path=path)):
                reason = rescue.target_from_event(payload, "manaflow-ai/cmux")
                self.assertIsInstance(reason, str, path)
                self.assertIn("controller grant", reason, path)
        # Signing and streamed validation never take an owned Mac, so they are never watched.
        for path in (".github/workflows/ios-testflight.yml", ".github/workflows/ios-streamed-validate.yml"):
            self.assertIsInstance(rescue.target_from_event(e2e_event(path=path), "manaflow-ai/cmux"), str)

    def test_a_job_waiting_for_the_simulator_label_moves_to_blacksmith(self):
        # No idle mini carries glaeda-ios-sim yet: the job queues on the owned
        # labels and is re-run on retry_runs_on after the budget.
        def jobs(seconds):
            found = [e2e_runner()(seconds)]
            if seconds >= 40:
                found.append(job("ios-simulator-build", labels=[MINI, IOS_SIM], created=40))
            return found
        clock = Clock()
        api = FakeAPI(clock, jobs, marker=True)
        code, summary = run_main(api, clock, payload=e2e_event(path=".github/workflows/test-ios.yml"))
        self.assertEqual(code, 0)
        self.assertNotIn("pull", api.calls)
        self.assertEqual(api.calls[-1], "rerun-failed")  # attempt 2 is on Blacksmith: not watched
        self.assertIn("a dispatch of .github/workflows/test-ios.yml", summary)
        self.assertIn(f"queued on {MINI}", summary)

    def test_a_job_on_the_sim_first_label_is_owned(self):
        # glaeda#1983's sim-first runner: requested alone, it is still an owned label to watch.
        self.assertEqual(rescue.job_pool(job("x", labels=[SIM_FIRST])), SIM_FIRST)
        self.assertEqual(rescue.queued_pool(job("x", labels=[SIM_FIRST])), SIM_FIRST)
        self.assertIsNone(rescue.job_pool(job("x", labels=["glaeda-sim-xcode"])))

    def test_a_job_waiting_on_the_sim_first_label_moves_to_blacksmith(self):
        # The picker put the simulator job on the sim-first label and no runner took it.
        def jobs(seconds):
            found = [e2e_runner()(seconds)]
            if seconds >= 40:
                found.append(job("ios-simulator", labels=[SIM_FIRST], created=40))
            return found
        clock = Clock()
        api = FakeAPI(clock, jobs, marker=True)
        code, summary = run_main(api, clock, payload=e2e_event(path=".github/workflows/test-ios.yml"))
        self.assertEqual(code, 0)
        self.assertEqual(api.calls[-1], "rerun-failed")
        self.assertIn(f"queued on {SIM_FIRST}", summary)

    def test_a_controller_grant_dispatch_is_left_to_the_controller(self):
        # ios-screenshots.yml's capture job takes a per-run grant label (cmux#75690) and has no runner job: the
        # watch must not wait for a picker that never runs, nor cancel or re-run anything.
        def jobs(seconds):
            return [job("screenshots", labels=["cmux-555-1-mac", "cmux-sim-1"], created=0)]
        for path in rescue.CONTROLLER_GRANT_WORKFLOW_PATHS:
            clock = Clock()
            api = FakeAPI(clock, jobs, marker=True)
            code, summary = run_main(api, clock, payload=e2e_event(path=path))
            self.assertEqual(code, 0, path)
            self.assertEqual(api.calls, [], path)
            self.assertIn("controller grant", summary, path)
            self.assertLess(clock.seconds, 1, path)

    def test_a_pull_request_waiting_for_the_simulator_label_is_not_cancelled(self):
        # The same wait on a pull request run: check its head and preserve it.
        def jobs(seconds):
            found = [e2e_runner()(seconds)]
            if seconds >= 40:
                found.append(job("ios-simulator-build", labels=[MINI, IOS_SIM], created=40))
            return found
        clock = Clock()
        api = FakeAPI(clock, jobs, marker=True)
        code, summary = run_main(api, clock, payload=event(path=".github/workflows/test-ios.yml"))
        self.assertEqual(code, 0)
        self.assertIn("pull", api.calls)
        self.assertNotIn("rerun-failed", api.calls)
        self.assertIn("pull request #42's .github/workflows/test-ios.yml", summary)


def main_event(**overrides):
    return event(**{"event": "workflow_dispatch", "head_branch": "main", "pull_requests": [], **overrides})


class MainDispatch(unittest.TestCase):
    """Main's full-suite dispatch of ci.yml is watched like a pull request run, against main's HEAD."""

    def test_only_attempt_1_of_a_same_repository_dispatch_on_main(self):
        cases = {
            "another branch": main_event(head_branch="topic"),
            "fork head": main_event(head_repository={"full_name": "someone/cmux"}),
            "attempt 2": main_event(run_attempt=2),
            "another workflow": main_event(path=".github/workflows/nightly.yml"),
        }
        for why, payload in cases.items():
            self.assertIsInstance(rescue.target_from_event(payload, "manaflow-ai/cmux"), str, why)
        target = rescue.target_from_event(main_event(), "manaflow-ai/cmux")
        self.assertEqual((target.run_id, target.pr_number, target.main, target.e2e, target.picker_job),
                         (RUN_ID, 0, True, False, "changes"))
        self.assertEqual(target.watch_limit, rescue.WATCH_LIMIT_SECONDS)

    def test_an_ephemeral_main_run_stops_after_the_marker_check(self):
        clock = Clock()
        api = FakeAPI(clock, lambda seconds: [changes()(seconds)])
        code, summary = run_main(api, clock, payload=main_event())
        self.assertEqual(code, 0)
        self.assertEqual(api.calls, ["jobs", f"artifact:macos-pool-persistent-{RUN_ID}-1-"])
        self.assertIn("main's full-suite dispatch", summary)

    def test_a_stuck_main_run_is_cancelled_and_rerun_on_blacksmith(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True)
        code, summary = run_main(api, clock, payload=main_event())
        self.assertEqual(code, 0)
        self.assertNotIn("pull", api.calls)
        self.assertIn("branch:main", api.calls)
        self.assertEqual(api.calls[-1], "rerun")
        self.assertIn("cancel", api.calls)

    def test_a_stuck_main_run_is_cancelled_not_rerun_once_main_moves(self):
        # The stuck run holds main's concurrency group; cancelling it lets the
        # dispatcher start the new HEAD when it completes.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True, head="b" * 40)
        _, summary = run_main(api, clock, payload=main_event())
        self.assertIn("cancel", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("main has moved on", summary)
        self.assertIn("not re-run", summary)
        # Main moving during the cancel: cancelled, and its completion dispatches the new HEAD.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True)
        heads = iter([HEAD, "b" * 40])
        api.branch_head = lambda branch: next(heads)
        _, summary = run_main(api, clock, payload=main_event())
        self.assertIn("cancel", api.calls)
        self.assertNotIn("rerun", api.calls)
        self.assertIn("cancelled but not re-run", summary)

    def test_a_dispatch_naming_main_s_run_watches_it(self):
        # A dispatch may name main's run too; the run the API returns is
        # main's dispatch.
        clock = Clock()
        api = FakeAPI(clock, refusing_run(), marker=True)
        live_run = api.run
        api.run = lambda run_id: {**main_event()["workflow_run"], **live_run(run_id)}
        code, summary = run_main(api, clock, env_extra={"WATCH_RUN_ID": str(RUN_ID)},
                                 payload={"inputs": {"run_id": str(RUN_ID)}})
        self.assertEqual(code, 0)
        self.assertEqual(api.calls[0], "run")
        self.assertIn(f"watching run {RUN_ID} of main's full-suite dispatch", summary)
        self.assertIn("rerun-failed", api.calls)

    def test_a_main_run_gets_the_expected_owned_wait(self):
        # The picker places main like a pull request, queue rounds included.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(compile_started_at=40 + 600), marker=True)
        code, summary = run_main(api, clock, payload=main_event(),
                                 env_extra={"RESCUE_SECONDS": "30", "QUEUE_ROUNDS": ""})
        self.assertEqual(code, 0)
        self.assertIn(f"budget {30 + rescue.QUEUE_ROUND_SECONDS}s", summary)
        self.assertNotIn("cancel", api.calls)

    def test_a_refused_main_job_reruns_the_failed_jobs(self):
        clock = Clock()
        api = FakeAPI(clock, refusing_run(), marker=True)
        code, summary = run_main(api, clock, payload=main_event())
        self.assertEqual(code, 0)
        self.assertIn("rerun-failed", api.calls)
        self.assertNotIn("pull", api.calls)
        self.assertIn("refused", summary)
        # Cancelled at once, not held: a failed main run opens the red-CI issue.
        self.assertIn("cancel", api.calls)
        self.assertNotIn("waiting for the rest of the run", summary)
        self.assertLess(clock.seconds, 600)
        # Even once main moved: a fleet refusal must not leave main's run red.
        clock = Clock()
        api = FakeAPI(clock, refusing_run(), marker=True, head="b" * 40)
        code, summary = run_main(api, clock, payload=main_event())
        self.assertEqual(code, 0)
        self.assertIn("rerun-failed", api.calls)

    def test_a_stuck_later_main_attempt_is_cancelled_not_rerun_once_main_moves(self):
        # Attempt 2 re-runs its failed jobs when stuck, but a stuck job is no
        # refusal: main having moved, the run is only cancelled.
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True, head="b" * 40,
                      rerun_jobs=lambda seconds: [job("macos / tests", labels=[LIGHT])])
        api.attempt = 2
        target = rescue.Target(run_id=RUN_ID, attempt=2, head_sha=HEAD, pr_number=0, main=True)
        result = rescue.rescue(api, target, now=clock.now, sleep=clock.sleep, log=lambda _: None,
                               failed_only=True)
        self.assertEqual(result, f"cancelled run {RUN_ID}, not re-run: main has moved on, and "
                                 "ci-main-full-suite.yml dispatches its new HEAD once this run completes")
        self.assertNotIn("rerun-failed", api.calls)

    def test_a_moved_main_run_someone_re_ran_is_not_cancelled(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True, head="b" * 40,
                      rerun_jobs=lambda seconds: [job("macos / tests", labels=[BLACKSMITH])])
        api.attempt = 2
        target = rescue.Target(run_id=RUN_ID, attempt=1, head_sha=HEAD, pr_number=0, main=True)
        result = rescue.rescue(api, target, now=clock.now, sleep=clock.sleep, log=lambda _: None)
        self.assertEqual(result, "not rescued: someone else already re-ran the run")
        self.assertNotIn("cancel", api.calls)

    def test_an_unreadable_moved_main_run_is_neither_cancelled_nor_blamed_on_a_re_run(self):
        clock = Clock()
        api = FakeAPI(clock, persistent_run(), marker=True, head="b" * 40,
                      rerun_jobs=lambda seconds: [job("macos / tests", labels=[BLACKSMITH])])
        api.run = lambda run_id: {}
        target = rescue.Target(run_id=RUN_ID, attempt=1, head_sha=HEAD, pr_number=0, main=True)
        result = rescue.rescue(api, target, now=clock.now, sleep=clock.sleep, log=lambda _: None)
        self.assertTrue(result.startswith("not rescued: the run could not be read"), result)
        self.assertNotIn("cancel", api.calls)



class SweepAPI:
    """The sweeper's own reads: marker listings and the runs they name."""

    def __init__(self, runs, *, picker=(), late=(), created=0, attempt_jobs=None):
        self.runs = {run["id"]: run for run in runs}
        self.marked = {rescue.WATCH_MARKER: list(picker), rescue.LATE_WATCH_MARKER: list(late)}
        self.created, self.remaining, self.limit, self.reads = created, "900", "1000", []
        self.attempt_jobs = attempt_jobs or {}

    def jobs(self, run_id, attempt):
        return self.attempt_jobs.get(run_id, [])

    def marked_runs(self, name, count, oldest=None, pages=1, log=None):
        return [(run_id, START + dt.timedelta(seconds=self.created)) for run_id in self.marked[name]][:count * pages]

    def owned_reruns(self, count):
        return [(run["id"], int(run["run_attempt"])) for run in self.runs.values()
                if run.get("status") != "completed" and rescue.owned_rerun(run)][:count]

    def run(self, run_id):
        self.reads.append(run_id)
        return self.runs[run_id]


def listed(run_id, **overrides):
    run = dict(event(id=run_id)["workflow_run"])
    run.update(overrides)
    return run


class Sweeper(unittest.TestCase):
    def sweep(self, api, *, follow=None, ticks=3, light_retry=False):
        clock, watched = Clock(), []

        def fake_follow(client, target, **kwargs):
            watched.append((target.run_id, target.attempt, target.full_rerun) if light_retry
                           else (target.run_id, target.attempt, target.late))
            return follow(kwargs["sleep"]) if follow else "stopped: the run finished"

        with unittest.mock.patch.object(rescue, "follow", fake_follow):
            outcomes = rescue.sweep(api, "manaflow-ai/cmux", seconds=90, queue_rounds="0", light_retry=light_retry,
                                    now=clock.now, log=lambda text: None, sweep_seconds=ticks * 60,
                                    tick_seconds=60, wait=clock.sleep)
        return sorted(watched), outcomes

    def test_pull_recovery_failure_does_not_stop_other_watches_and_retries(self):
        api = SweepAPI([listed(1, path=rescue.CMUX_NEXT_WORKFLOW_PATH, pull_requests=[]), listed(2)], picker=[1, 2])
        recover = rescue.recover_cmux_next_pull
        attempts = []

        def recovery(client, run, sleep, log):
            if run["id"] == 1:
                attempts.append(1)
                if len(attempts) == 1:
                    raise urllib.error.URLError("unavailable")
                return {**run, "pull_requests": [{"number": 42}]}
            return recover(client, run, sleep, log)

        with unittest.mock.patch.object(rescue, "recover_cmux_next_pull", side_effect=recovery):
            watched, outcomes = self.sweep(api)
        self.assertEqual(watched, [(1, 1, False), (2, 1, False)])
        self.assertEqual(len(attempts), 2)

    def test_unmarked_side_discovery_pages_and_includes_pull_requests(self):
        api = rescue.GitHub("test-token", "manaflow-ai/cmux")
        workflow = ".github/workflows/relay-tls.yml"
        first = [listed(1, path=workflow, created_at=stamp(0), event="push")]
        second = [listed(2, path=workflow, created_at=stamp(0), event="pull_request")]
        requests = []

        def request(method, path):
            requests.append(path)
            if "status=queued" in path:
                if "&page=1" in path:
                    return {"workflow_runs": first}
                if "&page=2" in path:
                    return {"workflow_runs": second}
            return {"workflow_runs": []}

        with unittest.mock.patch.object(rescue, "SIDE_WORKFLOW_PATHS", {workflow}), \
                unittest.mock.patch.object(api, "request", side_effect=request):
            runs = api.side_runs(START, 1)
        self.assertEqual([run["id"] for run in runs], [1, 2])
        self.assertEqual(len(requests), 4)
        self.assertTrue(all("/actions/runs?" in path for path in requests))
        self.assertTrue(all("created=" in path for path in requests))

    def test_snapshot_download_failure_is_unavailable_health(self):
        api = rescue.GitHub("test-token", "manaflow-ai/cmux")
        for error in (RuntimeError("artifact download failed (410)"), rescue.zipfile.BadZipFile("truncated artifact")):
            with self.subTest(error=type(error).__name__), unittest.mock.patch.object(
                    api._snapshot_client, "snapshot", side_effect=error):
                self.assertIsNone(api.pool_snapshot(START))

    def test_watches_each_marked_run_once(self):
        runs = [listed(1),
                listed(2, path=".github/workflows/test-ios.yml", event="workflow_dispatch", pull_requests=[]),
                listed(3, head_repository={"full_name": "someone/cmux"})]  # a fork never takes the fleet
        api = SweepAPI(runs, picker=[1, 2, 3])
        watched, outcomes = self.sweep(api)
        # Listed on every tick, read and watched once.
        self.assertEqual(watched, [(1, 1, False), (2, 1, False)])
        self.assertEqual(sorted(api.reads), [1, 2, 3])
        self.assertEqual(outcomes, {"stopped": 2})

    def test_late_placement_and_the_picker_marker(self):
        api = SweepAPI([listed(1), listed(2)], picker=[1], late=[1, 2])
        # A run the picker marked is watched the ordinary way even when late placement moved jobs too.
        self.assertEqual(self.sweep(api)[0], [(1, 1, False), (2, 1, True)])

    def test_watches_attempt_2_and_a_persons_re_run_on_any_attempt(self):
        # A re-run of failed jobs goes back to the minis with no marker of its own: attempt 2 whoever
        # started it (the failure attribution's, say), and a person's on any attempt.
        person, bot = {"login": "teamleaderleo"}, {"login": rescue.RESCUE_ACTOR}
        api = SweepAPI([listed(1, run_attempt=3, triggering_actor=person),
                        listed(2, run_attempt=3, triggering_actor=bot),
                        listed(3, run_attempt=2, triggering_actor=person, status="completed", conclusion="success"),
                        listed(4, run_attempt=2, triggering_actor=bot),
                        listed(5, run_attempt=2, path=".github/workflows/test-e2e.yml", triggering_actor=bot)])
        self.assertEqual(self.sweep(api, ticks=1)[0], [(1, 3, False), (4, 2, False)])

    def test_resumes_the_attempt_a_rescue_re_ran(self):
        api = SweepAPI([listed(1, run_attempt=2), listed(2, run_attempt=3, triggering_actor={"login": rescue.RESCUE_ACTOR})],
                       picker=[1, 2])
        # The bot's attempt 3 and later take Blacksmith: nothing to watch.
        self.assertEqual(self.sweep(api)[0], [(1, 2, False)])

    def test_a_finished_run_only_when_it_failed_since_the_last_sweeper(self):
        recent, old = stamp(-10 * 60), stamp(-rescue.SWEEP_FINISHED_SECONDS - 60)
        runs = [listed(1, status="completed", conclusion="success", updated_at=recent),
                listed(2, status="completed", conclusion="failure", updated_at=old),
                listed(3, status="completed", conclusion="failure", updated_at=recent),
                listed(4, status="in_progress")]
        # Only a recent failure can be a refusal nobody re-ran; a run in flight is watched as ever.
        self.assertEqual(self.sweep(SweepAPI(runs, picker=[1, 2, 3, 4]))[0], [(3, 1, False), (4, 1, False)])

    def test_a_resumed_full_re_run_waits_for_its_picker_and_late_placement(self):
        # An attempt's listing names every job with its run_attempt; one a re-run of failed jobs kept started
        # before the listing created it (rescue.carried()).
        full = [dict(job("changes", status="completed", created=100), run_attempt=2, started_at=stamp(101))]
        failed_only = [{"name": "changes", "status": "completed", "labels": [], "run_attempt": 2,
                        "started_at": stamp(5), "runner_name": ""}]
        api = SweepAPI([listed(1, run_attempt=2, run_started_at=stamp(50)),
                        listed(2, run_attempt=2, run_started_at=stamp(50))], picker=[1, 2],
                       attempt_jobs={1: full, 2: failed_only})
        self.assertEqual(self.sweep(api)[0], [(1, 2, True), (2, 2, False)])

    def test_leaves_runs_past_the_longest_watch(self):
        api = SweepAPI([listed(1)], picker=[1], created=-rescue.SWEEP_MAX_AGE_SECONDS - 60)
        self.assertEqual(self.sweep(api)[0], [])

    def test_a_handover_stops_watches(self):
        def forever(sleep):
            while True:
                sleep(0.01)
        watched, outcomes = self.sweep(SweepAPI([listed(1)], picker=[1]), follow=forever, ticks=1)
        self.assertEqual(watched, [(1, 1, False)])
        self.assertEqual(outcomes, {"handed over": 1})

    def test_one_runs_bug_ends_only_its_watch(self):
        def broken(sleep):
            raise KeyError("run")
        _, outcomes = self.sweep(SweepAPI([listed(1), listed(2)], picker=[1, 2]), follow=broken)
        self.assertEqual(outcomes, {"error": 2})

    def test_a_refusal_found_after_the_run_finished_is_re_run(self):
        # A run refused while no sweeper ran: the next one still finds its marker.
        clock = Clock()
        api = FakeAPI(clock, refusing_run(refused_at=0), marker=True, finished=lambda seconds: True)
        target = rescue.sweep_target(listed(RUN_ID), "manaflow-ai/cmux", late=False)
        outcome = rescue.follow(api, target, seconds=90, queue_rounds="0",
                                now=clock.now, sleep=clock.sleep, log=lambda text: None)
        self.assertEqual(api.calls.count("rerun-failed"), 1)
        self.assertNotIn("cancel", api.calls)
        # The sweeper's listing, not this watch, follows the re-run.
        self.assertEqual(outcome, "done")

    def test_main_sweeps_when_asked(self):
        clock = Clock()
        with unittest.mock.patch.object(rescue, "sweep", return_value={"done": 1, "stopped": 4}), \
                tempfile.TemporaryDirectory() as tmp, unittest.mock.patch("sys.stdout", io.StringIO()):
            summary = Path(tmp, "summary")
            env = {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_STEP_SUMMARY": str(summary),
                   "POOL_OWNED": "1", "SWEEP": "1"}
            code = rescue.main([], env, api=SweepAPI([]), now=clock.now, sleep=clock.sleep)
            text = summary.read_text()
        self.assertEqual(code, 0)
        self.assertIn("swept: 1 done, 4 stopped", text)

class Tokens(unittest.TestCase):
    """The workflow keeps Actions reads on its existing token."""

    def open_with(self, fail_first_read=False, code=401):
        seen = []

        class Response(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        def urlopen(request, timeout):
            seen.append((request.get_method(), request.headers["Authorization"]))
            if fail_first_read and len(seen) == 1:
                raise rescue.urllib.error.HTTPError(request.full_url, code, "refused", {}, None)
            return Response(b"{}")
        return seen, unittest.mock.patch.object(rescue.urllib.request, "urlopen", urlopen)

    def test_reads_use_the_app_token_and_writes_keep_github_token(self):
        seen, patch = self.open_with()
        with patch:
            api = rescue.GitHub("repo-token", "o/r", read_token="app-token")
            api.run(1)
            api.rerun_failed(1, 2)
            api.cancel(1)
        # A re-run started by the App would not be github-actions[bot], which
        # ci-macos.yml's attempt-2 routing requires.
        self.assertEqual(seen, [("GET", "Bearer app-token"), ("POST", "Bearer repo-token"),
                                ("POST", "Bearer repo-token")])

    def test_an_expired_app_token_falls_back_for_the_rest_of_the_watch(self):
        seen, patch = self.open_with(fail_first_read=True)
        with patch:
            api = rescue.GitHub("repo-token", "o/r", read_token="app-token")
            api.run(1)
            api.run(1)
        self.assertEqual(seen, [("GET", "Bearer app-token"), ("GET", "Bearer repo-token"),
                                ("GET", "Bearer repo-token")])

    def test_a_read_the_app_may_not_make_uses_github_token_once(self):
        seen, patch = self.open_with(fail_first_read=True, code=403)
        with patch:
            api = rescue.GitHub("repo-token", "o/r", read_token="app-token")
            api.pull(1)
            api.run(1)
        # 403: this read lacks a permission; the next read still tries the App.
        self.assertEqual(seen, [("GET", "Bearer app-token"), ("GET", "Bearer repo-token"),
                                ("GET", "Bearer app-token")])

    def test_without_an_app_token_everything_uses_github_token(self):
        seen, patch = self.open_with()
        with patch:
            rescue.GitHub("repo-token", "o/r").run(1)
        self.assertEqual(seen, [("GET", "Bearer repo-token")])

    def test_the_workflow_reuses_the_workflow_token_for_actions_reads(self):
        steps = yaml.safe_load((ROOT / ".github/workflows/ci-owned-pool-rescue.yml").read_text(
            encoding="utf-8"))["jobs"]["rescue"]["steps"]
        self.assertFalse(any(step.get("id") == "read-token" for step in steps))
        watch = next(step for step in steps if step.get("name") == "Watch runs on persistent pools")
        self.assertEqual(
            watch["env"]["READ_TOKEN"],
            "${{ steps.cmux-bot-token.outputs.token || github.token }}",
        )
        self.assertEqual(watch["env"]["GH_TOKEN"], "${{ steps.cmux-bot-token.outputs.token || github.token }}")


class Workflow(unittest.TestCase):
    def setUp(self):
        self.text = (ROOT / ".github/workflows/ci-owned-pool-rescue.yml").read_text(encoding="utf-8")
        self.doc = yaml.safe_load(self.text)

    def test_default_branch_code_with_actions_write_only_in_the_job(self):
        self.assertEqual(self.doc["permissions"], {})
        job = self.doc["jobs"]["rescue"]
        self.assertEqual(job["permissions"], {"actions": "write", "contents": "read", "pull-requests": "read"})
        checkout = job["steps"][0]
        self.assertEqual(checkout["with"], {"ref": "main", "persist-credentials": False})

    def test_runs_when_dispatched_or_for_a_screenshots_or_nightly_run(self):
        triggers = self.doc[True]
        self.assertEqual(sorted(triggers), ["schedule", "workflow_dispatch", "workflow_run"])
        self.assertIs(triggers["workflow_dispatch"]["inputs"]["run_id"]["required"], False)
        # release.yml calls ios-screenshots.yml with contents: read only, so
        # it cannot upload through a job asking for more. Side lanes also wake
        # this watcher directly so a late runner-hook refusal is retried.
        self.assertEqual(triggers["workflow_run"]["types"], ["requested", "completed"])
        self.assertEqual(
            set(triggers["workflow_run"]["workflows"]),
            {"iOS App Store screenshots", "Nightly macOS build", "CI", "iOS simulator tests", "Iroh release gate",
             "Agent brand icons", "Auth and session lifecycle", "cmux-next base autofix", "cmux-next batch queue",
             "cmux-next frame pacing", "cmux-next media", "cmux-next PR autofix (advisory)", "cmux-next CEF shim C++ tests",
             "cmux-next", "cmux-tui artifacts", "cmux NEXT DEV daily", "cmux-next-ios kit tests",
             "cmux-next", "cmux-tui", "IROH v2", "Relay TLS system trust", "reload-build",
             "SSH remote daemon", "Terminal hang diagnostics", "Feed reply provider verification",
             "cmux-next car guards", "cmux-rd Windows host", "macOS cross-compile parity",
             "nightly-next launch smoke", "cmux NEXT Stable",
             "Cloud chat proof (staging and production, tagged DEV app)"},
        )
        paths = self.doc["env"]["SOURCE_WORKFLOW_PATHS"].split()
        self.assertEqual(
            set(paths),
            {rescue.NIGHTLY_WORKFLOW_PATH, rescue.CI_WORKFLOW_PATH, *rescue.DISPATCH_WORKFLOW_PATHS,
             *rescue.CONTROLLER_GRANT_WORKFLOW_PATHS, *rescue.SIDE_WORKFLOW_PATHS},
        )
        # workflow_run matches by display name: each source's `name:` is listed, and nothing else.
        names = {yaml.safe_load((ROOT / path).read_text(encoding="utf-8"))["name"] for path in paths}
        self.assertEqual(set(triggers["workflow_run"]["workflows"]), names)
        condition = self.doc["jobs"]["rescue"]["if"]
        for part in ("vars.CI_PR_POOL_OWNED == '1'", "(vars.CI_OWNED_POOL_RESCUE || '1') != '0'",
                     "github.event.workflow_run.path == '.github/workflows/ci.yml'",
                     "github.event.workflow_run.path == '.github/workflows/test-ios.yml'",
                     "github.event.workflow_run.path == '.github/workflows/iroh-release-gate.yml'",
                     "github.event.workflow_run.path != '.github/workflows/nightly.yml'",
                     "github.event.workflow_run.path == '.github/workflows/ios-screenshots.yml'",
                     "github.event.workflow_run.path == '.github/workflows/nightly.yml'",
                     "github.event.workflow_run.head_repository.full_name == github.repository",
                     "github.event_name != 'workflow_run' || github.event.action != 'completed' || github.event.workflow_run.conclusion == 'failure'"):
            self.assertIn(part, condition)
        # The NEXT trigger is branch based, rather than gated on the legacy
        # trusted-pool variables; dedicated all-nightly labels use a separate
        # reservation and must still wake the rescue.
        self.assertIn("github.event.workflow_run.head_branch == 'nightly-next' && github.event.workflow_run.event == 'push'",
                      condition)
        self.assertNotIn("startsWith(vars.CI_NIGHTLY_NEXT_TRUSTED_POOL", condition)
        step = self.doc["jobs"]["rescue"]["steps"][-1]
        self.assertEqual(step["env"]["WATCH_RUN_ID"], "${{ inputs.run_id }}")
        self.assertIn("inputs.run_id || github.event.workflow_run.id", self.doc["concurrency"]["group"])

    def test_one_sweeper_at_a_time_from_the_cron(self):
        self.assertEqual(self.doc[True]["schedule"], [{"cron": "17 */2 * * *"}])
        sweeper = "(github.event_name == 'schedule' || github.event_name == 'workflow_dispatch' && !inputs.run_id)"
        self.assertIn(sweeper + " && 'owned-pool-sweeper'", self.doc["concurrency"]["group"])
        # A queued sweeper waits for the running one, so a rescue it started is never killed;
        # a single run's watch still cancels its predecessor.
        self.assertEqual(self.doc["concurrency"]["cancel-in-progress"], "${{ !" + sweeper + " }}")
        env = self.doc["jobs"]["rescue"]["steps"][-1]["env"]
        self.assertEqual(env["SWEEP"], "${{ " + sweeper + " && '1' || '' }}")

    def test_runs_the_rescue_script(self):
        step = self.doc["jobs"]["rescue"]["steps"][-1]
        self.assertEqual(step["run"], "python3 scripts/ci/owned_pool_rescue.py")
        self.assertEqual(step["env"]["RESCUE_SECONDS"], "${{ vars.CI_OWNED_POOL_RESCUE_SECONDS }}")
        self.assertEqual(step["env"]["POOL_OWNED"], "${{ vars.CI_PR_POOL_OWNED }}")

    def test_polls_from_an_ephemeral_runner(self):
        # Never from an owned pool it may rescue (the queue JIT label is one-job VMs, as on main), and never only
        # from GitHub-hosted: a GitHub billing block must not stop the rescue.
        self.assertEqual(
            workflow_jobs.runs_on_cells(self.doc["jobs"]["rescue"]),
            ['${{ github.repository_owner != \'manaflow-ai\' && \'ubuntu-24.04\' || \'cmux-need-gate-queue\' }}'],
        )

    def test_marker_steps_never_fail_the_changes_job(self):
        steps = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text())["jobs"]["changes"]["steps"]
        for name in ("Mark a run on a persistent macOS pool", "Upload the persistent pool marker"):
            step = next(step for step in steps if step.get("name") == name)
            self.assertIs(step.get("continue-on-error"), True, name)

    def test_pickers_mark_the_runs_the_sweeper_watches(self):
        # No source workflow dispatches a watch or holds actions: write for it.
        for path in (".github/workflows/ci.yml", ".github/workflows/test-ios.yml"):
            text = (ROOT / path).read_text(encoding="utf-8")
            self.assertNotIn("owned-pool-watch", yaml.safe_load(text)["jobs"], path)
            self.assertNotIn("gh workflow run ci-owned-pool-rescue.yml", text, path)
        for path, job, marker, name in (
                (".github/workflows/ci.yml", "changes", "steps.macos-pool-marker.outputs.path", rescue.WATCH_MARKER),
                (".github/workflows/test-ios.yml", "runner", "steps.marker.outputs.path", rescue.WATCH_MARKER)):
            steps = yaml.safe_load((ROOT / path).read_text(encoding="utf-8"))["jobs"][job]["steps"]
            upload = next(step for step in steps if (step.get("with") or {}).get("name") == name)
            self.assertIn(marker, upload["if"], path)
            # Fail-safe: a missing marker only means the run is not watched.
            self.assertIs(upload.get("continue-on-error"), True, path)
            self.assertIn("actions/upload-artifact@", upload["uses"], path)
            if path in (".github/workflows/ci.yml", ".github/workflows/ci-macos.yml"):
                # The others' marker step already runs on attempt 1 only.
                self.assertIn("github.run_attempt == 1", upload["if"], path)

    def test_job_timeout_covers_the_watch_and_the_cancel_wait(self):
        timeout = self.doc["jobs"]["rescue"]["timeout-minutes"] * 60
        self.assertGreaterEqual(timeout, rescue.JOB_TIMEOUT_SECONDS)
        # A sweeper adopts runs, then gives a rescue under way its grace, within a hosted job's 6 hours.
        self.assertLessEqual(rescue.SWEEP_SECONDS + rescue.RESCUE_GRACE_SECONDS,
                             timeout - rescue.JOB_TIMEOUT_MARGIN_SECONDS)
        self.assertLessEqual(timeout, 6 * 60 * 60)
        watch = max(rescue.WATCH_LIMIT_SECONDS, rescue.E2E_WATCH_LIMIT_SECONDS)
        # A cancel starts only with CANCEL_WAIT + RERUN_MARGIN left of the grace.
        self.assertGreater(rescue.RESCUE_GRACE_SECONDS, rescue.CANCEL_WAIT_SECONDS + rescue.RERUN_MARGIN_SECONDS)
        self.assertLessEqual(watch + rescue.RESCUE_GRACE_SECONDS,
                             rescue.JOB_TIMEOUT_SECONDS - rescue.JOB_TIMEOUT_MARGIN_SECONDS)


if __name__ == "__main__":
    unittest.main(verbosity=2)
