#!/usr/bin/env python3
"""A signed pair-e2e step waits in the fleet queue to IOS_VERIFY_QUEUE_TIMEOUT_S, cut to leave its run time before
JOB_END_EPOCH, then is cancelled and parks as queued: run 46309866218 held a mac-gateway runner 150 min with none."""
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402

STEP = {"name": "pair", "mode": "pair-e2e", "worker": None, "args": []}


def dispatch(env: dict, code: int):
    seen = {"cancel": []}

    def stream(cmd, tag, env=None):
        seen["cmd"] = cmd
        return code, "step abcdef0123 still queued\n"
    with mock.patch.dict(ios_verify.os.environ, env, clear=False), \
            mock.patch.object(ios_verify, "stream", stream), \
            mock.patch.object(ios_verify, "has_agent_account", lambda: True), \
            mock.patch.object(ios_verify, "detach_on", lambda: False), \
            mock.patch.object(ios_verify, "xcode_label", lambda: None), \
            mock.patch.object(ios_verify, "step_key", lambda *a: "k"), \
            mock.patch.object(ios_verify, "cancel_signed", lambda *a: seen["cancel"].append(a)):
        run = ios_verify.dispatch_step(dict(STEP), "a" * 40, 1, False)
    return run, seen


class SignedQueueBound(unittest.TestCase):
    def test_signed_step_gets_a_queue_timeout(self):
        with mock.patch.dict(ios_verify.os.environ, {}, clear=False):
            ios_verify.os.environ.pop("JOB_END_EPOCH", None)
            run, seen = dispatch({"IOS_VERIFY_QUEUE_TIMEOUT_S": "3600"}, 0)
        cmd = seen["cmd"]
        self.assertIn("--sign-in", cmd)
        self.assertEqual(cmd[cmd.index("--queue-timeout") + 1], "3600")
        self.assertEqual(run["result"], "pass")
        self.assertEqual(seen["cancel"], [])

    def test_still_queued_signed_step_is_cancelled_and_parks(self):
        run, seen = dispatch({"IOS_VERIFY_QUEUE_TIMEOUT_S": "3600"}, 75)
        self.assertEqual(run["result"], "queued")
        self.assertEqual(len(seen["cancel"]), 1)
        self.assertEqual(seen["cancel"][0][0], "abcdef0123")

    def test_bound_leaves_run_time_before_the_job_ends(self):
        with mock.patch.dict(ios_verify.os.environ, {"JOB_END_EPOCH": str(10_000 + 4500 + 1200)}):
            self.assertEqual(ios_verify.signed_queue_bound(3600, now=10_000), 1200)
        with mock.patch.dict(ios_verify.os.environ, {"JOB_END_EPOCH": "10000"}):
            self.assertEqual(ios_verify.signed_queue_bound(3600, now=10_000), ios_verify.SIGNED_QUEUE_MIN_S)
        with mock.patch.dict(ios_verify.os.environ, {"JOB_END_EPOCH": ""}):
            self.assertEqual(ios_verify.signed_queue_bound(3600), 3600)


if __name__ == "__main__":
    unittest.main()
