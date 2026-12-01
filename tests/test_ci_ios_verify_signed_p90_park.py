#!/usr/bin/env python3
"""A fresh signed pair-e2e step is parked unsent when the simulator queue's p90 wait dwarfs its queue bound.

11-30, 1,000 runs of cmux-next-ios-verify-auto.yml (~4.3 h): 30 runs held a mac-gateway runner ~62 min each (1,952 of
3,138 dispatched runner-min), every one a signed step that waited its 3,600 s bound, was cancelled (losing its queue
place) and parked with nothing posted, while the controller reported a 16,649 s simulator p90. Now such a step is not
sent and the run parks at once; a key the controller already holds is still read, and an unread status sends it.
"""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_verify  # noqa: E402

SHA = "b" * 40
STEP = {"name": "sim 3/3: pair-e2e", "mode": "pair-e2e", "worker": None, "args": []}
NOW = 1_800_000_000


def status(p90):
    return lambda url: json.dumps({"step_queue_wait_p90_seconds": {"simulator": p90, "light": 1}}).encode()


class P90ParkTest(unittest.TestCase):
    def run_dispatch(self, p90, jobs, park="1"):
        cmds = []

        def stream(cmd, name, env=None):
            cmds.append(cmd)
            return 0, "ok"

        env = {"JOB_END_EPOCH": str(NOW + 145 * 60), "IOS_VERIFY_SIGNED_QUEUE_S": "3600",
               "IOS_VERIFY_SIGNED_P90_PARK": park}
        real = ios_verify.simulator_p90
        with mock.patch.object(ios_verify, "stream", stream), \
                mock.patch.object(ios_verify, "xcode_label", lambda: None), \
                mock.patch.object(ios_verify, "sign_in", lambda s: "agent" if s["mode"] == "pair-e2e" else None), \
                mock.patch.object(ios_verify, "head_jobs", lambda head: jobs), \
                mock.patch.object(ios_verify, "cancel_step", lambda i, why: True), \
                mock.patch.object(ios_verify, "simulator_p90", lambda: real(read=p90)), \
                mock.patch.object(ios_verify.time, "time", lambda: NOW), \
                mock.patch.dict(ios_verify.os.environ, env):
            run = ios_verify.dispatch_step(STEP, SHA, 1, False, "1", 600)
        return run, cmds

    def test_long_queue_parks_unsent(self) -> None:
        run, cmds = self.run_dispatch(status(16649), [])
        self.assertEqual(cmds, [])
        self.assertEqual(run["result"], "queued")
        self.assertIn("p90", run["tail"])

    def test_short_queue_sends(self) -> None:
        run, cmds = self.run_dispatch(status(1800), [])
        self.assertEqual(len(cmds), 1)
        self.assertIn("--sign-in", cmds[0])

    def test_unread_status_sends(self) -> None:
        def broken(url):
            raise OSError("down")
        run, cmds = self.run_dispatch(broken, [])
        self.assertEqual(len(cmds), 1)

    def test_garbage_status_sends(self) -> None:
        run, cmds = self.run_dispatch(lambda url: b"{}", [])
        self.assertEqual(len(cmds), 1)

    def test_unread_jobs_send(self) -> None:
        run, cmds = self.run_dispatch(status(16649), None)
        self.assertEqual(len(cmds), 1)

    def test_held_key_is_read_not_parked(self) -> None:
        with mock.patch.object(ios_verify, "sign_in", lambda s: "agent"):
            key = ios_verify.step_key(STEP, SHA, 1, False, "1")
        jobs = [{"id": "s1", "step_key": key, "state": "passed", "sign_in_taken": True}]
        run, cmds = self.run_dispatch(status(16649), jobs)
        self.assertEqual(len(cmds), 1)

    def test_off_without_the_flag(self) -> None:
        run, cmds = self.run_dispatch(status(16649), [], park="")
        self.assertEqual(len(cmds), 1)

    def test_futile_rule(self) -> None:
        self.assertTrue(ios_verify.signed_queue_futile(3600, 7201))
        self.assertFalse(ios_verify.signed_queue_futile(3600, 7200))
        self.assertFalse(ios_verify.signed_queue_futile(3600, None))
        self.assertFalse(ios_verify.signed_queue_futile(0, 99999))
        self.assertFalse(ios_verify.signed_queue_futile(None, 99999))


if __name__ == "__main__":
    unittest.main()
