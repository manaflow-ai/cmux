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
from unittest import mock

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


PREFLIGHT = {"id": 99, "name": "cmux-tui tree preflight", "conclusion": "success"}


def tree_jobs(*jobs):
    """A tree-publishing run: its jobs include the tree preflight."""
    return [PREFLIGHT, *jobs]


class RetryPolicyTests(unittest.TestCase):
    def test_failed_run_reruns_failed_jobs(self):
        decision = retry.decide(run(), tree_jobs(job(1, "success"), job(2, "failure")), {2: []})
        self.assertEqual(decision.action, "rerun-failed-jobs")

    def test_immutable_conflict_is_never_retried(self):
        annotations = {2: [{"title": "immutable-r2-conflict", "message": "manifest.json differs"}]}
        decision = retry.decide(run(), tree_jobs(job(2, "failure"), job(3, "failure")), {**annotations, 3: []})
        self.assertEqual(decision.action, "refuse")
        self.assertIn("immutable", decision.reason)
        self.assertIn("job 2", decision.reason)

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

    def test_run_whose_tree_published_is_not_retried(self):
        # feat's macOS fallback publishes the tree although the Linux-cross legs failed.
        for name in ("publish tree-addressed cmux-tui",):
            with self.subTest(name=name):
                published = {"id": 7, "name": name, "conclusion": "success"}
                decision = retry.decide(run(), tree_jobs(job(2, "failure"), published), {2: []})
                self.assertEqual(decision.action, "skip")
                self.assertIn("published", decision.reason)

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

    def test_only_feat_pushes_are_retried(self):
        # The runs nightly-next promotes from; a lane branch or PR red is usually a real failure.
        for overrides, action in (
            ({"head_branch": "cmux-tui-pin-0123456789ab"}, "skip"),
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
        # A run that someone cancelled ends `cancelled` and stays as it is.
        cancelled = retry.decide(run(conclusion="cancelled"), tree_jobs(job(2, "cancelled")), {})
        self.assertEqual(cancelled.action, "skip")

    def test_a_build_leg_that_failed_on_a_rerun_is_not_retried_again(self):
        # 2026-11-19: 58 of 67 build legs that failed on a rerun were rustc killed by SIGKILL; the third
        # attempt rebuilt on the same kind of runner and failed again.
        leg = {"id": 5, "name": "build / build aarch64-unknown-linux-musl", "conclusion": "failure"}
        publish = {"id": 6, "name": "publish tree-addressed cmux-tui", "conclusion": "skipped"}
        jobs = tree_jobs(leg, publish)
        self.assertEqual(retry.decide(run(), jobs, {5: []}).action, "rerun-failed-jobs")
        decision = retry.decide(run(run_attempt=2), jobs, {5: []})
        self.assertEqual(decision.action, "skip")
        self.assertIn("build / build aarch64-unknown-linux-musl", decision.reason)
        linux = {"id": 5, "name": "build-linux / build x86_64-unknown-linux-musl", "conclusion": "failure"}
        self.assertEqual(retry.decide(run(run_attempt=2), tree_jobs(linux, job(7, "failure")), {5: [], 7: []}).action,
                         "skip")

    def test_a_rerun_build_leg_its_vm_had_no_disk_for_is_retried(self):
        # Run 48855745452 (2026-12-11): pool-disk-need.sh --r2 ends a leg whose VM has no room for its R2 restore;
        # that says nothing of the commit, so the leg reruns on another VM past attempt 1, up to the cap.
        leg = {"id": 5, "name": "build-linux / build x86_64-unknown-linux-musl", "conclusion": "failure"}
        short = {5: [{"title": "pool-disk-short", "annotation_level": "failure",
                      "message": 'its restore would die "No space left on device"'}]}
        self.assertEqual(retry.decide(run(run_attempt=2), tree_jobs(leg), short).action, "rerun-failed-jobs")
        self.assertEqual(retry.decide(run(run_attempt=3), tree_jobs(leg), short).action, "skip")
        other = {"id": 6, "name": "build / build aarch64-apple-darwin", "conclusion": "failure"}
        self.assertEqual(retry.decide(run(run_attempt=2), tree_jobs(leg, other), {**short, 6: []}).action, "skip")

    def test_a_rerun_build_leg_that_timed_out_and_other_rerun_reds_are_still_retried(self):
        # #42380: a timed-out build leg is retried, or a nightly waits for a tree nobody builds.
        for conclusion in ("cancelled", "timed_out"):
            with self.subTest(conclusion=conclusion):
                leg = {"id": 5, "name": "build / build aarch64-apple-darwin", "conclusion": conclusion}
                self.assertEqual(retry.decide(run(run_attempt=2), tree_jobs(leg), {}).action, "rerun-failed-jobs")
        verify = {"id": 8, "name": "verify the CDN publication", "conclusion": "failure"}
        self.assertEqual(retry.decide(run(run_attempt=2), tree_jobs(verify), {8: []}).action, "rerun-failed-jobs")


COMPILE_LOG = ("2026-11-23T20:45:31.0255786Z error[E0599]: no method named `lock_or_recover` found for struct `ChatLocks`\n"
               "2026-11-23T20:45:31.0263638Z error: could not compile `acpmux` (lib) due to 1 previous error\n")
LEG = {"id": 5, "name": "build / build aarch64-unknown-linux-musl", "conclusion": "failure"}


class QueuedLegStallTests(unittest.TestCase):
    WATCH = {"id": 7, "name": retry.STALL_WATCH_JOB, "conclusion": "failure",
             "steps": [{"name": retry.STALL_WATCH_STEP, "conclusion": "failure"}]}

    def test_a_run_the_queued_leg_watch_cancelled_is_retried(self):
        for branch in ("nightly-next", "feat-cmux-next"):
            with self.subTest(branch=branch):
                decision = retry.decide(run(conclusion="cancelled", head_branch=branch),
                                        tree_jobs(self.WATCH, job(2, "cancelled")), {})
                self.assertEqual(decision.action, "rerun-failed-jobs")

    def test_a_cancel_without_the_marker_or_past_the_cap_stays(self):
        self.assertEqual(retry.decide(run(conclusion="cancelled", head_branch="nightly-next"),
                                      tree_jobs(job(2, "cancelled")), {}).action, "skip")
        self.assertEqual(retry.decide(run(conclusion="cancelled", head_branch="nightly-next", run_attempt=3),
                                      tree_jobs(self.WATCH, job(2, "cancelled")), {}).action, "skip")
        self.assertEqual(retry.decide(run(conclusion="cancelled", head_branch="lane/x"),
                                      tree_jobs(self.WATCH, job(2, "cancelled")), {}).action, "skip")


class CompileErrorTests(unittest.TestCase):
    def test_compile_red_skips_the_rerun(self):
        decision = retry.decide(run(), tree_jobs(LEG), {5: []}, compile_red=True)
        self.assertEqual(decision.action, "skip")
        self.assertIn("compile error", decision.reason)

    def test_other_failures_still_rerun(self):
        self.assertEqual(retry.decide(run(), tree_jobs(LEG), {5: []}).action, "rerun-failed-jobs")

    def _main(self, log_text):
        calls = []

        def api(method, url, token):
            calls.append((method, url))
            if url.endswith("/actions/runs/7"):
                return run(id=7)
            if "/jobs?" in url:
                return {"jobs": tree_jobs(LEG)}
            if "/annotations" in url:
                return []
            return None

        with mock.patch.object(retry, "_api", api), \
                mock.patch.object(retry, "_log_text", lambda url, token: log_text), \
                mock.patch.dict(retry.os.environ, {"GH_TOKEN": "t"}), \
                mock.patch("sys.stdout", new_callable=io.StringIO):
            self.assertEqual(retry.main(["--repo", "o/r", "--run-id", "7"]), 0)
        return [c for c in calls if c[0] == "POST"]

    def test_main_holds_a_compile_red_run(self):
        self.assertEqual(self._main(COMPILE_LOG), [])

    def test_main_reruns_when_the_log_is_not_a_compile_error_or_unreadable(self):
        for text in ("error: process didn't exit successfully (signal: 9, SIGKILL)\n", None):
            with self.subTest(text=text):
                self.assertEqual(len(self._main(text)), 1)


class RateLimitWaitTests(unittest.TestCase):
    # Run 46120896444: GET actions/runs answered a bare 403 and the failed publish stayed unretried.
    def test_rate_limit_403_waits_and_a_permission_403_does_not(self):
        self.assertEqual(retry._rate_limit_wait(403, {"Retry-After": "20"}, ""), 20)
        self.assertEqual(retry._rate_limit_wait(429, {}, "API rate limit exceeded"), 30)
        self.assertIsNone(retry._rate_limit_wait(403, {}, "Resource not accessible by integration"))
        self.assertIsNone(retry._rate_limit_wait(403, {"Retry-After": "3600"}, ""))
        self.assertIsNone(retry._rate_limit_wait(404, {"Retry-After": "5"}, ""))


class ConcurrencyAndPoolTests(unittest.TestCase):
    def test_main_fetches_run_jobs_and_failed_annotations_concurrently(self):
        import threading
        init_barrier = threading.Barrier(2, timeout=5.0)
        notes_barrier = threading.Barrier(2, timeout=5.0)
        jobs = [
            {"id": 1, "name": retry.TREE_PREFLIGHT_JOB, "conclusion": "success"},
            {"id": 2, "name": "build / build aarch64", "conclusion": "failure"},
            {"id": 3, "name": "build / build x86_64", "conclusion": "failure"},
        ]

        def fake_api(method, url, token):
            if url.endswith("/actions/runs/7"):
                init_barrier.wait()
                return {"status": "completed", "conclusion": "failure", "event": "push",
                        "head_branch": "feat-cmux-next", "run_attempt": 1}
            if "/jobs?" in url:
                init_barrier.wait()
                return {"jobs": jobs}
            if "/annotations?" in url:
                notes_barrier.wait()
                return []
            if method == "POST" and url.endswith("/rerun-failed-jobs"):
                return None
            raise AssertionError((method, url))

        with mock.patch.object(retry, "_api", fake_api), \
                mock.patch.object(retry, "_log_text", lambda url, token: "SIGKILL\n"), \
                mock.patch.dict(retry.os.environ, {"GH_TOKEN": "t"}), \
                mock.patch("sys.stdout", new_callable=io.StringIO):
            self.assertEqual(retry.main(["--repo", "o/r", "--run-id", "7"]), 0)

    def test_ios_macos_leg_state_uses_patched_deadline_http_and_parses_verdict(self):
        import ios_macos_leg as leg
        env = {"GH_TOKEN": "tok", "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "9", "GITHUB_RUN_ATTEMPT": "1"}
        payload = b'{"jobs":[{"name":"pr pipeline / ios macos","status":"completed","conclusion":"failure"}]}'
        with mock.patch.object(leg.deadline_http, "request", return_value=(200, payload, {})):
            self.assertEqual(leg.state(env), "failure")


if __name__ == "__main__":
    unittest.main(verbosity=2)
