#!/usr/bin/env python3
"""A hung or failed `ios-live lease drop` keeps the slot test's verdict (cmux#71236).

2026-12-01: `ios-live lease drop` ran past its 300 s timeout after the slot test had finished; the exception escaped
`slot_step`'s finally and the whole proof died with no verdict posted. The lease ends at its own expiry, so a failed
drop only holds the slot until then. (scripts/ci/ios_sim_run.py has the same guard on its own slot run.)
"""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402

STEP = {"name": "sim 1/2: test only=A ui=B", "mode": "test", "worker": None,
        "args": ["test", "only=A", "ui=B", "video"]}
HEAD = "a" * 40


def done_line(rc: int, dest: str) -> str:
    return (f"ios-live: test 20261201T130000Z-1 on slot-host/2 at {HEAD[:12]}: test only=A\n"
            f"ios-live: test 20261201T130000Z-1 exit {rc}; waited 0.1 s for the slot, ran 41.0 s; "
            f"end to end 50.2 s; evidence: {dest}\n")


class LeaseDrop(unittest.TestCase):
    def slot_step_when_drop_raises(self, error: Exception) -> dict | None:
        def run(cmd, **kw):
            if cmd[1:3] == ["lease", "drop"]:
                raise error
            return subprocess.CompletedProcess(cmd, 0, "", "")

        def stream(cmd, tag, env=None, timeout=None):
            return 1, done_line(1, "artifacts/none")
        runner_patch = (mock.patch.object(ios_verify, "run_bounded", run)
                        if hasattr(ios_verify, "run_bounded")
                        else mock.patch.object(ios_verify.subprocess, "run", run))
        with tempfile.NamedTemporaryFile() as live, \
                mock.patch.object(ios_verify, "IOS_LIVE", Path(live.name)), \
                runner_patch, \
                mock.patch.object(ios_verify, "stream", stream):
            return ios_verify.slot_step(dict(STEP), HEAD, 7)

    def test_a_hung_drop_keeps_the_verdict(self):
        got = self.slot_step_when_drop_raises(subprocess.TimeoutExpired(["ios-live", "lease", "drop"], 300))
        self.assertIsNotNone(got)
        self.assertEqual(got["result"], "fail")
        self.assertEqual(got["exit"], 1)

    def test_a_drop_that_cannot_start_keeps_the_verdict(self):
        got = self.slot_step_when_drop_raises(OSError("ios-live missing"))
        self.assertIsNotNone(got)
        self.assertEqual(got["exit"], 1)


if __name__ == "__main__":
    unittest.main()
