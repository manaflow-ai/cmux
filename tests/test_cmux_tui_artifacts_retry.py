#!/usr/bin/env python3
"""Retry policy for failed cmux-tui artifacts runs.

A run cannot rerun itself while it is in progress (GitHub answers 403 "This
workflow is already running"), so a separate workflow_run workflow reruns the
failed jobs of a completed run. It never retries an immutable R2 conflict: a
rebuild is not byte-identical, so a retry cannot succeed and only hides the
real failure. It retries only tree-publishing runs (feat-cmux-next's
workflow, with its tree preflight job); main's own artifacts runs are left as
they are.
"""
from __future__ import annotations

import importlib.util
import io
from pathlib import Path
import sys
import unittest
import unittest.mock
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/cmux_tui_artifacts_retry.py"
spec = importlib.util.spec_from_file_location("retry", SCRIPT)
retry = importlib.util.module_from_spec(spec)
sys.modules["retry"] = retry  # dataclasses resolve their module through sys.modules
spec.loader.exec_module(retry)


def run(**overrides):
    value = {"id": 1, "status": "completed", "conclusion": "failure", "run_attempt": 1,
             "event": "push", "head_branch": "feat-cmux-next"}
    value.update(overrides)
    return value


def job(job_id, conclusion):
    return {"id": job_id, "name": f"job {job_id}", "conclusion": conclusion}


def started(job_id, conclusion):
    """A job a runner took: it has a runner name and steps."""
    return {**job(job_id, conclusion), "runner_name": "cmux-need-l-3", "runner_id": 41,
            "steps": [{"name": "Set up job", "conclusion": "success"}]}


PREFLIGHT = {"id": 99, "name": "cmux-tui tree preflight", "conclusion": "success"}


def tree_jobs(*jobs):
    """A tree-publishing run: its jobs include the tree preflight."""
    return [PREFLIGHT, *jobs]


class RetryPolicyTests(unittest.TestCase):
    def test_failed_run_reruns_failed_jobs(self):
        decision = retry.decide(run(), tree_jobs(job(1, "success"), job(2, "failure")), {2: []})
        self.assertEqual(decision.action, "rerun-failed-jobs")

    @staticmethod
    def failed_at(job_id, step):
        return {**job(job_id, "failure"), "steps": [{"name": "Set up job", "conclusion": "success"},
                                                    {"name": step, "conclusion": "failure"}]}

    def test_the_same_failure_on_two_attempts_is_not_retried_again(self):
        previous = tree_jobs(self.failed_at(2, "cargo build"))
        decision = retry.decide(run(run_attempt=2), tree_jobs(self.failed_at(2, "cargo build")), {2: []},
                                previous=previous)
        self.assertEqual(decision.action, "skip")
        self.assertIn("failed the same way", decision.reason)

    def test_a_new_failure_on_the_retry_is_retried(self):
        previous = tree_jobs(self.failed_at(2, "upload to R2"))
        decision = retry.decide(run(run_attempt=2), tree_jobs(self.failed_at(2, "cargo build")), {2: []},
                                previous=previous)
        self.assertEqual(decision.action, "rerun-failed-jobs")

    def test_a_first_failure_is_retried_once(self):
        decision = retry.decide(run(), tree_jobs(self.failed_at(2, "cargo build")), {2: []}, previous=None)
        self.assertEqual(decision.action, "rerun-failed-jobs")

    def test_immutable_conflict_is_never_retried(self):
        annotations = {2: [{"title": "immutable-r2-conflict", "message": "manifest.json differs"}]}
        decision = retry.decide(run(), tree_jobs(job(2, "failure"), job(3, "failure")), {**annotations, 3: []})
        self.assertEqual(decision.action, "refuse")
        self.assertIn("immutable", decision.reason)
        self.assertIn("job 2", decision.reason)

    def test_a_missing_local_action_is_not_retried(self):
        # nightly-next run 49101962571 (2026-12-13): the tree preflight's checkout left out
        # .github/actions/ci-infra-lay; attempt 2 failed identically.
        note = {"title": "", "message": "Can't find 'action.yml', 'action.yaml' or 'Dockerfile' under "
                "'/w/cmux/cmux/.github/actions/ci-infra-lay'. Did you forget to run actions/checkout before "
                "running your local action?"}
        decision = retry.decide(run(head_branch="nightly-next"), tree_jobs(job(2, "failure"), job(3, "failure")),
                                {2: [note], 3: []})
        self.assertEqual(decision.action, "skip")
        self.assertIn("job 2", decision.reason)
        self.assertIn("SAME_FAILURE_SKIP", decision.reason)
        other = retry.decide(run(head_branch="nightly-next"), tree_jobs(job(2, "failure")),
                             {2: [{"title": "", "message": "Process completed with exit code 1."}]})
        self.assertEqual(other.action, "rerun-failed-jobs")

    def test_a_missing_sparse_source_path_is_not_retried(self):
        log = "error: cmux-tui/crates/cmux-rd-host is missing\n"
        jobs = tree_jobs(job(2, "failure"))
        self.assertEqual(retry.missing_checkout_path_failure(jobs, lambda current: log), ["job 2"])
        decision = retry.decide(run(head_branch="nightly-next"), jobs, {},
                                missing_checkout_red=["job 2"])
        self.assertEqual(decision.action, "skip")
        self.assertIn("SAME_FAILURE_SKIP", decision.reason)
        self.assertEqual(retry.missing_checkout_path_failure(
            jobs, lambda current: "error: a temporary worker file is missing\n"), [])

    def test_attempt_cap(self):
        self.assertEqual(retry.decide(run(run_attempt=3), tree_jobs(job(2, "failure")), {2: []}).action, "skip")

    def test_only_completed_failures(self):
        for overrides in ({"conclusion": "success"}, {"conclusion": "cancelled"}, {"status": "in_progress", "conclusion": None}):
            with self.subTest(overrides=overrides):
                self.assertEqual(retry.decide(run(**overrides), tree_jobs(job(2, "failure")), {2: []}).action, "skip")

    def test_run_without_a_tree_preflight_is_not_retried(self):
        # main's cmux-tui artifacts workflow has the same name but publishes no tree.
        decision = retry.decide(run(), [job(1, "success"), job(2, "failure")], {2: []})
        self.assertEqual(decision.action, "skip")
        self.assertIn("tree", decision.reason)

    def published_with_daemon(self, *steps, conclusion="failure"):
        return tree_jobs(
            {"id": 7, "name": "publish tree-addressed cmux-tui", "conclusion": "success"},
            {"id": 8, "name": "publish the Mac live update", "conclusion": "success"},
            {"id": 9, "name": "cmux_next_ daemon tests", "conclusion": conclusion,
             "steps": [{"name": name, "conclusion": state} for name, state in steps]},
            {"id": 10, "name": "mark the published tree as daemon-tested", "conclusion": "skipped"},
        )

    def test_runner_shutdown_after_publication_retries_only_daemon_job(self):
        # Run 46018008596: the only annotation was "The operation was canceled."
        jobs = self.published_with_daemon(("cargo test cmux_next_", "cancelled"), ("Complete job", "success"))
        jobs.append(job(11, "failure"))  # A recovered build leg must not run again.
        base = "https://api.github.com/repos/owner/repo"
        for dry_run in (False, True):
            with self.subTest(dry_run=dry_run):
                replies = [run(), {"jobs": jobs}, [{"message": "The operation was canceled."}], [], None]
                with patch.dict("os.environ", GH_TOKEN="test"), patch.object(retry, "_api", side_effect=replies) as api:
                    args = ["--repo", "owner/repo", "--run-id", "1"] + (["--dry-run"] if dry_run else [])
                    self.assertEqual(retry.main(args), 0)
                posts = [c.args[1] for c in api.call_args_list if c.args[0] == "POST"]
                self.assertEqual(posts, [] if dry_run else [base + "/actions/jobs/9/rerun"])

    def test_runner_loss_retry_stops_after_one_attempt_and_respects_conflicts(self):
        jobs = self.published_with_daemon(("cargo test cmux_next_", "cancelled"))
        for attempt in (2, 3):
            with self.subTest(attempt=attempt):
                self.assertEqual(retry.decide(run(run_attempt=attempt), jobs, {}).action, "skip")
        self.assertEqual(retry.decide(run(conclusion="cancelled"), jobs, {}).action, "skip")
        self.assertEqual(retry.decide(run(), jobs, {9: [{"title": "immutable-r2-conflict"}]}).action, "refuse")

    def test_disconnected_runner_reported_only_in_annotations(self):
        notes = {9: [{"message": "The self-hosted runner: worker-7 lost communication with the server."}]}
        decision = retry.decide(run(), self.published_with_daemon(), notes)
        self.assertEqual((decision.action, decision.job_id), ("rerun-job", 9))

    def test_daemon_failure_needs_runner_loss_evidence(self):
        for jobs in (
            self.published_with_daemon(("cargo test cmux_next_", "failure")),
            self.published_with_daemon(("cargo test cmux_next_", "failure"), ("cleanup", "cancelled")),
            self.published_with_daemon(("cargo test cmux_next_", "cancelled"), conclusion="timed_out"),
            self.published_with_daemon(("cargo test cmux_next_", "cancelled"), conclusion="cancelled"),
            self.published_with_daemon(),
        ):
            with self.subTest(daemon=jobs[3]):
                self.assertEqual(retry.decide(run(), jobs, {9: [{"message": "The operation was canceled."}]}).action,
                                 "skip")

    def test_missing_mac_live_delivery_is_retried_after_tree_publication(self):
        published = {"id": 7, "name": "publish tree-addressed cmux-tui", "conclusion": "success"}
        delivery = {"id": 8, "name": "publish the Mac live update", "conclusion": "failure"}
        jobs = tree_jobs(published, delivery)
        self.assertEqual(retry.decide(run(), jobs, {}).action, "rerun-failed-jobs")
        self.assertEqual(retry.decide(run(run_attempt=3), jobs, {}).action, "skip")
        self.assertEqual(retry.decide(run(), jobs, {8: [{"title": "immutable-r2-conflict"}]}).action,
                         "refuse")

    def test_successful_mac_delivery_does_not_retry_a_recovered_build(self):
        published = {"id": 7, "name": "publish tree-addressed cmux-tui", "conclusion": "success"}
        delivery = {"id": 8, "name": "publish the Mac live update", "conclusion": "success"}
        self.assertEqual(retry.decide(run(), tree_jobs(published, delivery, job(1, "failure")), {}).action,
                         "skip")

    def test_run_whose_tree_published_is_not_retried(self):
        # feat's macOS fallback publishes the tree although the Linux-cross legs failed.
        for name in ("publish tree-addressed cmux-tui", "publish pull request tree-addressed cmux-tui"):
            with self.subTest(name=name):
                published = {"id": 7, "name": name, "conclusion": "success"}
                decision = retry.decide(run(), tree_jobs(job(2, "failure"), published), {2: []})
                self.assertEqual(decision.action, "skip")
                self.assertIn("published", decision.reason)

    def test_only_feat_nightly_next_and_pin_pushes_are_retried(self):
        # The runs nightly-next promotes from, and nightly-next's own run (it signs the Linux release file the
        # linux-nightly channel follows; 2026-11-27 run 45981368445 failed once and was never retried); a lane
        # branch or PR red is usually a real failure.
        for overrides, action in (
            ({"head_branch": "nightly-next"}, "rerun-failed-jobs"),
            ({"event": "workflow_dispatch", "head_branch": "nightly-next"}, "skip"),
            ({"head_branch": "cmux-tui-pin-0123456789ab"}, "rerun-failed-jobs"),
            ({"head_branch": "op-next-theme/accent"}, "skip"),
            ({"event": "pull_request_target", "head_branch": "op-next-theme/accent"}, "skip"),
            ({"event": "workflow_dispatch"}, "skip"),
        ):
            with self.subTest(overrides=overrides):
                self.assertEqual(retry.decide(run(**overrides), tree_jobs(job(2, "failure")), {2: []}).action, action)

    def test_failure_without_a_failed_job_is_not_retried(self):
        self.assertEqual(retry.decide(run(), tree_jobs(job(1, "success"), job(2, "skipped")), {}).action, "skip")

    def test_a_job_cancelled_by_its_timeout_is_retried(self):
        # 2026-11-13, run 43346255778: the macOS leg hit its 60 min timeout. It ended `cancelled`, the run
        # ended `failure`, no job had `failure`, and the run was left with its tree unpublished.
        for conclusion in ("cancelled", "timed_out"):
            with self.subTest(conclusion=conclusion):
                decision = retry.decide(run(), tree_jobs(job(1, "success"), job(2, conclusion), job(3, "skipped")), {})
                self.assertEqual(decision.action, "rerun-failed-jobs")
                self.assertIn("job 2", decision.reason)
        # A run that someone cancelled while a job ran ends `cancelled` and stays as it is.
        cancelled = retry.decide(run(conclusion="cancelled"), tree_jobs(started(2, "cancelled")), {})
        self.assertEqual(cancelled.action, "skip")

    def test_a_run_cancelled_before_a_runner_took_it_is_retried(self):
        # 2026-11-19, run 44445358522 (a6082e85): its tree preflight queued on cmux-need-l from
        # 02:34Z, the queue janitor cancelled it at 04:33Z with no runner, and nothing reran it, so the commit
        # never got a manifest or the mac-live.json `cmux app try` reads. The rerun is attempt 2 (Blacksmith).
        preflight = {**job(99, "cancelled"), "name": "cmux-tui tree preflight", "runner_name": "", "steps": []}
        decision = retry.decide(run(conclusion="cancelled"), [preflight, job(3, "skipped")], {})
        self.assertEqual(decision.action, "rerun-failed-jobs")
        self.assertIn("cmux-tui tree preflight", decision.reason)
        # A later job lost the queue after the preflight ran: the same.
        decision = retry.decide(run(conclusion="cancelled"), tree_jobs(job(2, "cancelled"), job(3, "skipped")), {})
        self.assertEqual(decision.action, "rerun-failed-jobs")
        self.assertEqual(retry.decide(run(conclusion="cancelled", run_attempt=3),
                                      tree_jobs(job(2, "cancelled")), {}).action, "skip")

    def test_a_cancelled_run_is_retried_only_when_no_cancelled_job_started(self):
        for jobs in (
            tree_jobs(job(2, "cancelled"), started(3, "cancelled")),  # one ran: someone stopped the run
            tree_jobs(job(2, "cancelled"), job(3, "failure")),        # a real failure rides along
            tree_jobs(job(2, "success")),                             # nothing cancelled
        ):
            with self.subTest(jobs=jobs):
                self.assertEqual(retry.decide(run(conclusion="cancelled"), jobs, {}).action, "skip")

    def test_a_superseded_cancelled_run_is_not_retried(self):
        # 2026-11-19: the lane label handed runners out oldest first to about 240 queued feat-cmux-next
        # push runs and channels/mac-live.json was 22 h behind the tip. A newer push's mac-live.json covers
        # an older commit (live_from), and supersede-feat-runs cancels such runs on purpose: none is rerun.
        jobs = tree_jobs(job(2, "cancelled"), job(3, "skipped"))
        cancelled = run(conclusion="cancelled", id=100, head_sha="a" * 40)
        newer = {"id": 200, "head_sha": "b" * 40}
        decision = retry.decide(cancelled, jobs, {}, newer)
        self.assertEqual(decision.action, "skip")
        self.assertIn("superseded", decision.reason)
        # The newest run itself, a same-commit newest run, or an unreadable newest run: retried as before.
        for newest in ({"id": 100, "head_sha": "a" * 40}, {"id": 200, "head_sha": "a" * 40}, None):
            with self.subTest(newest=newest):
                self.assertEqual(retry.decide(cancelled, jobs, {}, newest).action, "rerun-failed-jobs")
        # A failed run is superseded the same way (latest wins); with no newer push it is retried.
        failed = retry.decide(run(id=100, head_sha="a" * 40), tree_jobs(job(2, "failure")), {}, newer)
        self.assertEqual(failed.action, "skip")
        self.assertIn("superseded", failed.reason)
        for newest in ({"id": 100, "head_sha": "a" * 40}, None):
            with self.subTest(failed_newest=newest):
                self.assertEqual(retry.decide(run(id=100, head_sha="a" * 40), tree_jobs(job(2, "failure")), {},
                                              newest).action, "rerun-failed-jobs")
        # nightly-next and pin branches are not superseded by feat-cmux-next pushes.
        nightly = run(id=100, head_sha="a" * 40, head_branch="nightly-next")
        self.assertEqual(retry.decide(nightly, tree_jobs(job(2, "failure")), {}, newer).action, "rerun-failed-jobs")

    def test_a_cancelled_run_is_retried_only_on_feat_pushes(self):
        for overrides in ({"head_branch": "cmux-tui-pin-0123456789ab"}, {"head_branch": "op-next-theme/accent"},
                          {"event": "workflow_dispatch"}):
            with self.subTest(overrides=overrides):
                decision = retry.decide(run(conclusion="cancelled", **overrides), tree_jobs(job(2, "cancelled")), {})
                self.assertEqual(decision.action, "skip")
        # main's same-named workflow has no tree preflight.
        self.assertEqual(retry.decide(run(conclusion="cancelled"), [job(2, "cancelled")], {}).action, "skip")


COMPILE_LOG = ("2026-11-23T20:45:31.0255786Z error[E0599]: no method named `lock_or_recover` found for struct `ChatLocks`\n"
               "2026-11-23T20:45:31.0263638Z error: could not compile `acpmux` (lib) due to 1 previous error\n")
LEG = {"id": 5, "name": "build / build aarch64-unknown-linux-musl", "conclusion": "failure"}


class CompileErrorTests(unittest.TestCase):
    def test_compile_red_skips_the_rerun(self):
        decision = retry.decide(run(), tree_jobs(LEG), {5: []}, compile_red=True)
        self.assertEqual(decision.action, "skip")
        self.assertIn("compile error", decision.reason)
        self.assertEqual(retry.decide(run(), tree_jobs(LEG), {5: []}).action, "rerun-failed-jobs")

    def test_detector(self):
        self.assertTrue(retry.compile_error_failure([LEG], lambda job: COMPILE_LOG))
        for text in (None, COMPILE_LOG + "error: process didn't exit successfully (signal: 9, SIGKILL)\n",
                     "error[E0463]: can't find crate for `std`\nerror: could not compile `x`\n"):
            with self.subTest(text=text):
                self.assertFalse(retry.compile_error_failure([LEG], lambda job, t=text: t))
        # Only failed build legs count.
        self.assertFalse(retry.compile_error_failure([{**LEG, "name": "verify"}], lambda job: COMPILE_LOG))

    def _main(self, log_text):
        replies = [run(id=7, workflow_id=3), {"jobs": tree_jobs(LEG)}, [], {"workflow_runs": []}, None]
        with patch.dict("os.environ", GH_TOKEN="test"), patch.object(retry, "_api", side_effect=replies) as api, \
                patch.object(retry, "_log_text", lambda url, token: log_text):
            self.assertEqual(retry.main(["--repo", "o/r", "--run-id", "7"]), 0)
        return [c.args[1] for c in api.call_args_list if c.args[0] == "POST"]

    def test_main_holds_a_missing_sparse_source_path(self):
        missing = "2026-12-15T09:35:42.0000000Z error: cmux-tui/crates/cmux-rd-host is missing\n"
        self.assertEqual(self._main(missing), [])

    def test_main_holds_a_compile_red_run(self):
        self.assertEqual(self._main(COMPILE_LOG), [])

    def test_main_holds_compile_red_when_shell_echo_mentions_a_runner_fault(self):
        echoed_script = (
            "2026-12-01T17:23:23.2661000Z ##[group]Run cargo build\n"
            "2026-12-01T17:23:23.2672297Z \x1b[36;1m# rustc was SIGKILLed in an earlier run\x1b[0m\n"
            "2026-12-01T17:23:23.2679000Z ##[endgroup]\n"
        )
        self.assertEqual(self._main(echoed_script + COMPILE_LOG), [])

    def test_main_reruns_a_runner_fault_or_unreadable_log(self):
        killed = "error: process didn't exit successfully (signal: 9, SIGKILL)\n"
        for text in (killed, COMPILE_LOG + killed, None):
            with self.subTest(text=text):
                self.assertEqual(self._main(text), ["https://api.github.com/repos/o/r/actions/runs/7/rerun-failed-jobs"])

    def test_main_reruns_a_runner_fault_after_a_truncated_step_header(self):
        interrupted_header = (
            "2026-12-01T17:23:23.2661000Z ##[group]Run cargo build\n"
            "2026-12-01T17:23:23.2672297Z \x1b[36;1mcargo build\x1b[0m\n"
        )
        for message in ("The runner was killed", "  The runner was killed",
                        "##[error]The runner was killed", "##[error]\x1b[36;1mThe runner was killed\x1b[0m"):
            with self.subTest(message=message):
                killed = f"2026-12-01T17:23:23.2679000Z {message}\n"
                self.assertEqual(self._main(COMPILE_LOG + interrupted_header + killed),
                                 ["https://api.github.com/repos/o/r/actions/runs/7/rerun-failed-jobs"])


def gate(job_id, conclusion, step=None, status="completed"):
    """The daemon gate's job; STEP is what its test step ended with."""
    return {"id": job_id, "name": "cmux_next_ daemon tests", "status": status, "conclusion": conclusion,
            "steps": [{"name": "cargo test cmux_next_", "conclusion": step}] if step else []}


class GateWithoutResultTests(unittest.TestCase):
    """2026-12-24: runs 51525616646, 51577525231 and 51691423636 were refused for low disk before any test and 51598997100
    was cancelled. Each was skipped as superseded, and nothing looked whether the newer push had tested anything."""

    PUBLISHED = {"id": 7, "name": "publish tree-addressed cmux-tui", "conclusion": "success"}
    BASE = "https://api.github.com/repos/o/r/actions"

    def main(self, gate_job, newer=(), code=0, preflight="success", **overrides):
        """Run main() on run 100 with GATE_JOB; NEWER is the gate job of each newer push. Returns what it posted."""
        jobs = [{**PREFLIGHT, "conclusion": preflight}, self.PUBLISHED, gate_job]
        this = run(**{"id": 100, "workflow_id": 3, "head_sha": "a" * 40, **overrides})
        runs = [{"id": 101 + i, "head_sha": f"{i:040x}"} for i in range(len(newer))][::-1]
        posts = []

        def api(method, url, token):
            if method == "POST":
                posts.append(url.removeprefix(self.BASE))
                return None
            if "/annotations" in url:
                return []
            if "/workflows/3/runs" in url:
                return {"workflow_runs": [*runs, this]}
            if "/attempts/" in url or "/runs/100/jobs" in url:
                return {"jobs": jobs}
            for i, other in enumerate(newer):
                if f"/runs/{101 + i}/jobs" in url:
                    return {"jobs": [PREFLIGHT] + ([other] if other else [])}
            return this

        self.out = io.StringIO()
        with patch.dict("os.environ", GH_TOKEN="test"), patch.object(retry, "_api", side_effect=api), \
                patch.object(retry, "_log_text", lambda url, token: ""), patch("sys.stdout", self.out):
            self.assertEqual(retry.main(["--repo", "o/r", "--run-id", "100"]), code, self.out.getvalue())
        return posts

    REFUSED = gate(9, "failure", "skipped")
    CANCELLED = gate(9, "cancelled")
    CUT = gate(9, "cancelled", "cancelled")

    def test_a_gate_without_a_result_is_repeated_once(self):
        for job in (self.REFUSED, self.CANCELLED, self.CUT):
            for conclusion in ("failure", "cancelled"):
                # A run cancelled before any runner took it is rerun whole already, at the newest commit.
                whole = job is self.CANCELLED and conclusion == "cancelled"
                with self.subTest(job=job, conclusion=conclusion):
                    self.assertEqual(self.main(job, conclusion=conclusion),
                                     ["/runs/100/rerun-failed-jobs" if whole else "/jobs/9/rerun"])

    def test_a_second_run_without_a_result_is_red(self):
        for attempt in (2, 3):
            with self.subTest(attempt=attempt):
                self.assertEqual(self.main(self.REFUSED, code=1, run_attempt=attempt), [])
                self.assertIn("::error title=daemon gate without a result::", self.out.getvalue())

    def test_a_newer_push_covers_it_only_with_a_result(self):
        tested, red = gate(9, "success", "success"), gate(9, "failure", "failure")
        marked, running = gate(9, "success", "skipped"), gate(9, None, status="in_progress")
        for newer in ([tested], [red], [marked], [running], [self.REFUSED, None, tested]):
            with self.subTest(covered_by=newer):
                self.assertEqual(self.main(self.REFUSED, newer), [])
        for newer in ([self.REFUSED], [self.CANCELLED, self.CUT], [gate(9, "skipped")], [None]):
            with self.subTest(not_covered_by=newer):
                self.assertEqual(self.main(self.REFUSED, newer), ["/jobs/9/rerun"])

    def test_a_gate_with_a_result_is_left_alone(self):
        for job in (gate(9, "failure", "failure"), gate(9, "success", "success"), gate(9, "skipped")):
            with self.subTest(job=job):
                self.assertEqual(self.main(job), [])

    def test_a_gate_skipped_by_a_failed_preflight_is_repeated_with_it(self):
        newer = [self.REFUSED]  # with no newer push the retry of failed jobs already covers it
        self.assertEqual(self.main(gate(9, "skipped"), newer, preflight="failure"), ["/runs/100/rerun-failed-jobs"])

    def test_only_feat_cmux_next_pushes(self):
        for overrides in ({"head_branch": "lane/x"}, {"event": "workflow_dispatch"}):
            with self.subTest(overrides=overrides):
                self.assertEqual(self.main(self.CANCELLED, conclusion="cancelled", **overrides), [])


class RateLimitTests(unittest.TestCase):
    """11-29 run 46307670379: the first GET died on a 403 with 0 of 5000 left and a reset two minutes off."""

    @staticmethod
    def refusal(code=403, **headers):
        import email.message
        import io
        import urllib.error
        msg = email.message.Message()
        for key, value in headers.items():
            msg[key] = value
        return urllib.error.HTTPError("https://api.github.com/x", code, "Forbidden", msg,
                                      io.BytesIO(b'{"message": "API rate limit exceeded for installation."}'))

    @staticmethod
    def ok():
        response = unittest.mock.MagicMock()
        response.__enter__.return_value.read.return_value = b'{"id": 1}'
        return response

    def limited(self, reset_in=120):
        return self.refusal(**{"x-ratelimit-remaining": "0", "x-ratelimit-reset": str(1_000_000 + reset_in)})

    def test_waits_for_the_named_reset_once_then_sends_again(self):
        with patch.object(retry.urllib.request, "urlopen", side_effect=[self.limited(), self.ok()]) as opened, \
                patch.object(retry.time, "time", return_value=1_000_000.0), \
                patch.object(retry.time, "sleep") as slept:
            self.assertEqual(retry._api("GET", "https://api.github.com/repos/o/r/actions/runs/1", "t"), {"id": 1})
        self.assertEqual(opened.call_count, 2)
        self.assertEqual([c.args[0] for c in slept.call_args_list], [120 + retry.RESET_SLACK_S])

    def test_a_reset_past_the_job_deadline_fails_named_without_another_call(self):
        # The real time.sleep stays in place: job_deadline.sleep checks the deadline only before a real sleep,
        # and this wait does not fit, so it exits before sleeping.
        with patch.object(retry.urllib.request, "urlopen", side_effect=[self.limited(reset_in=1800)]) as opened, \
                patch.object(retry.time, "time", return_value=1_000_000.0), \
                patch.dict("os.environ", {"JOB_END_EPOCH": str(1_000_000 + 300)}), \
                patch("sys.stderr") as err:
            with self.assertRaises(SystemExit):
                retry._api("GET", "https://api.github.com/repos/o/r/actions/runs/1", "t")
        self.assertEqual(opened.call_count, 1)
        written = "".join(c.args[0] for c in err.write.call_args_list)
        self.assertIn("::error title=GitHub rate limit::", written)
        self.assertIn("rate-limited until", written)

    def test_a_permission_403_is_raised_not_waited_on(self):
        denied = self.refusal(**{"x-ratelimit-remaining": "4000", "x-ratelimit-reset": "1000120"})
        with patch.object(retry.urllib.request, "urlopen", side_effect=[denied]) as opened, \
                patch.object(retry.time, "sleep") as slept:
            with self.assertRaises(retry.urllib.error.HTTPError):
                retry._api("GET", "https://api.github.com/repos/o/r/actions/runs/1", "t")
        self.assertEqual(opened.call_count, 1)
        slept.assert_not_called()

    def test_retry_after_is_honored_and_other_codes_are_not_rate_limits(self):
        self.assertEqual(retry.rate_limit_wait(self.refusal(429, **{"retry-after": "30"}), 0.0), 30.0)
        self.assertIsNone(retry.rate_limit_wait(self.refusal(500, **{"x-ratelimit-remaining": "0"}), 0.0))

    def test_the_workflow_records_its_deadline_and_has_room_to_wait(self):
        text = (Path(__file__).resolve().parents[1] / ".github/workflows/cmux-tui-artifacts-retry.yml").read_text()
        self.assertIn("timeout-minutes: 15", text)
        self.assertIn("bash scripts/ci/job_deadline.sh --set 15", text)


if __name__ == "__main__":
    unittest.main()
