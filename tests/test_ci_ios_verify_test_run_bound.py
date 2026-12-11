#!/usr/bin/env python3
"""An unsigned simulator test step declares its run time, so the 3x-p90 measured bound does not cut its UI suite.

cmux#80154 (12-11): steps 18b1fde770a6fe00f0c717b1 and eca86a1e passed kit tests and were cancelled in the UI suite at
34m0s, past the controller's 33m42s timeout-over-p90 bound, because ios_verify sent --timeout only for signed steps.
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
TEST_STEP = {"name": "sim 1/2: test", "mode": "test", "worker": None, "args": ["only=Kit", "ui=Flow", "video"]}


def sent(step: dict) -> list[str]:
    cmds = []

    def stream(cmd, name, env=None):
        cmds.append(cmd)
        return 0, "cmux-ci: step 0123456789abcdef01234567 passed"

    with mock.patch.object(ios_verify, "stream", stream), \
            mock.patch.object(ios_verify, "xcode_label", lambda: None), \
            mock.patch.object(ios_verify, "sign_in", lambda s: None), \
            mock.patch.object(ios_verify, "head_jobs", lambda head: []), \
            mock.patch.dict(ios_verify.os.environ, {"JOB_END_EPOCH": "", "IOS_VERIFY_DETACH": ""}):
        ios_verify.dispatch_step(step, SHA, 1, False, "1", 600)
    return cmds[0]


class TestRunBoundTest(unittest.TestCase):
    def test_unsigned_step_declares_its_run_time(self) -> None:
        cmd = sent(TEST_STEP)
        self.assertEqual(cmd.count("--timeout"), 1)
        self.assertEqual(int(cmd[cmd.index("--timeout") + 1]), ios_verify.TEST_RUN_S)

    def test_bound_covers_the_ui_suite_that_was_cut(self) -> None:
        # 34m0s is where the UI suite was cut; the declared bound must exceed it.
        self.assertGreater(ios_verify.TEST_RUN_S, 34 * 60)


if __name__ == "__main__":
    unittest.main()
