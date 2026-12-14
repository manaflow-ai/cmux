#!/usr/bin/env python3
"""A signed-in pair-e2e step no longer holds the verify job's gateway Mac runner to its 150 min timeout.

11-29 20Z to 11-30 01Z every 150 min cancel of cmux-next-ios-verify-auto.yml was a signed pair-e2e step: cmux-ci
--sign-in needs the client attached until the worker takes its session, so ios_verify sent it no --queue-timeout.
Jobs 141488172290 and 141493600213 queued 140+ min and never ran; 141518316374 was taken after 102 min and cut 36 min
into its test. cmux#69034 bounds its run and a fixed queue wait and cancels it at the bound; this clamps that wait to leave its
build and run before JOB_END_EPOCH, and has the next run send a fresh key, since the controller answers an old key
with its cancelled step (main.go existingStep/archivedStep), which read as a fail.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_verify  # noqa: E402

SHA = "a" * 40
STEP = {"name": "sim 3/3: pair-e2e", "mode": "pair-e2e", "worker": None, "args": ["reconnect-drops=10,60"]}
NOW = 1_800_000_000


def key(attempt: str = "1") -> str:
    with mock.patch.object(ios_verify, "sign_in", lambda s: "agent"):
        return ios_verify.step_key(STEP, SHA, 1, False, attempt)


class Harness(unittest.TestCase):
    def run_dispatch(self, code: int, end: int | None, jobs: list[dict] | None = None, out: str | None = None):
        seen = {"cmds": [], "cancelled": []}

        def stream(cmd, name, env=None):
            seen["cmds"].append(cmd)
            return code, out if out is not None else "cmux-ci: step 0123456789abcdef01234567 is still queued"

        env = {"JOB_END_EPOCH": "" if end is None else str(end), "IOS_VERIFY_SIGNED_QUEUE_S": ""}
        with mock.patch.object(ios_verify, "stream", stream), \
                mock.patch.object(ios_verify, "xcode_label", lambda: None), \
                mock.patch.object(ios_verify, "sign_in", lambda s: "agent" if s["mode"] == "pair-e2e" else None), \
                mock.patch.object(ios_verify, "head_jobs", lambda head: jobs), \
                mock.patch.object(ios_verify, "cancel_step", lambda i, why: seen["cancelled"].append(i) or True), \
                mock.patch.object(ios_verify.time, "time", lambda: NOW), \
                mock.patch.dict(ios_verify.os.environ, env):
            run = ios_verify.dispatch_step(STEP, SHA, 1, False, "1", 600)
        return run, seen


class SignedBoundTest(Harness):
    def test_bound_leaves_the_run_inside_the_job(self) -> None:
        # 150 min job, verify started 5 min in: 145 min left, 60 of them kept for the build and test.
        run, seen = self.run_dispatch(0, NOW + 145 * 60, jobs=[])
        cmd = seen["cmds"][0]
        self.assertEqual(int(cmd[cmd.index("--queue-timeout") + 1]), 145 * 60 - ios_verify.SIGNED_RUN_S - ios_verify.SIGNED_BUILD_S)
        self.assertIn("--sign-in", cmd)
        self.assertEqual(run["result"], "pass")
        self.assertEqual(seen["cancelled"], [])

    def test_fixed_bound_from_69034_still_applies(self) -> None:
        # IOS_VERIFY_SIGNED_QUEUE_S (cmux#69034) caps the wait when the deadline leaves more.
        self.assertEqual(ios_verify.signed_queue_bound(NOW, {"JOB_END_EPOCH": str(NOW + 145 * 60),
                                                             "IOS_VERIFY_SIGNED_QUEUE_S": "1800"}), 1800)
        self.assertEqual(ios_verify.signed_queue_bound(NOW, {"IOS_VERIFY_SIGNED_QUEUE_S": "1800"}), 1800)

    def test_no_time_left_sends_nothing_and_parks(self) -> None:
        run, seen = self.run_dispatch(0, NOW + ios_verify.SIGNED_RUN_S + ios_verify.SIGNED_BUILD_S - 60, jobs=[])
        self.assertEqual(seen["cmds"], [])
        self.assertEqual(run["result"], "queued")

    def test_a_signed_step_that_fails_is_still_a_fail(self) -> None:
        # The bound changes only how long it may queue: a step that ran and exited 1 is the verdict.
        run, seen = self.run_dispatch(1, NOW + 145 * 60, jobs=[], out="cmux-ci: step 0123456789abcdef01234567 failed")
        self.assertEqual(run["result"], "fail")
        self.assertEqual(seen["cancelled"], [])

    def test_no_deadline_waits_as_before(self) -> None:
        run, seen = self.run_dispatch(0, None, jobs=None)
        self.assertNotIn("--queue-timeout", seen["cmds"][0])
        self.assertEqual(run["result"], "pass")

    def test_bound_reads_the_deadline(self) -> None:
        self.assertIsNone(ios_verify.signed_queue_bound(NOW, {"JOB_END_EPOCH": ""}))
        self.assertEqual(ios_verify.signed_queue_bound(NOW, {"JOB_END_EPOCH": str(NOW + 7200)}),
                         7200 - ios_verify.SIGNED_RUN_S - ios_verify.SIGNED_BUILD_S)


class SignedKeyTest(Harness):
    def sent_key(self, jobs: list[dict]) -> tuple[str, list[str]]:
        _, seen = self.run_dispatch(0, NOW + 145 * 60, jobs=jobs)
        cmd = seen["cmds"][0] if seen["cmds"] else []
        return (cmd[cmd.index("--key") + 1] if cmd else ""), seen["cancelled"]

    def test_cancelled_key_is_not_sent_again(self) -> None:
        # The controller answers a key with its cancelled step (existingStep/archivedStep): that would read a fail.
        k, cancelled = self.sent_key([{"id": "c1", "step_key": key("1"), "state": "cancelled"}])
        self.assertEqual(k, key("1-signed1"))
        self.assertEqual(cancelled, [])

    def test_orphaned_queued_step_is_cancelled(self) -> None:
        # Left queued by a job cut at 150 min: no client follows it, so taken it would build and fail unsigned.
        k, cancelled = self.sent_key([{"id": "q1", "step_key": key("1"), "state": "queued"}])
        self.assertEqual(k, key("1-signed1"))
        self.assertEqual(cancelled, ["q1"])

    def test_finished_with_its_session_is_the_verdict(self) -> None:
        for state in ("done", "failed"):
            k, _ = self.sent_key([{"id": "d1", "step_key": key("1"), "state": state, "sign_in_taken": True}])
            self.assertEqual(k, key("1"), state)

    def test_running_with_its_session_is_followed(self) -> None:
        k, cancelled = self.sent_key([{"id": "r1", "step_key": key("1"), "state": "running", "sign_in_taken": True}])
        self.assertEqual(k, key("1"))
        self.assertEqual(cancelled, [])

    def test_failed_without_its_session_is_sent_again(self) -> None:
        k, _ = self.sent_key([{"id": "f1", "step_key": key("1"), "state": "failed"}])
        self.assertEqual(k, key("1-signed1"))

    def test_spent_keys_are_an_error_not_a_fail(self) -> None:
        jobs = [{"id": f"c{n}", "step_key": key("1" if n == 0 else f"1-signed{n}"), "state": "cancelled"}
                for n in range(ios_verify.RESUBMITS + 1)]
        run, seen = self.run_dispatch(0, NOW + 145 * 60, jobs=jobs)
        self.assertEqual(seen["cmds"], [])
        self.assertEqual(run["result"], "error")

    def test_unread_jobs_keep_the_key(self) -> None:
        k, _ = self.sent_key(None)
        self.assertEqual(k, key("1"))


if __name__ == "__main__":
    unittest.main()
