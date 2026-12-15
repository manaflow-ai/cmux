#!/usr/bin/env python3
"""The queued-leg watch's cancel goes on the watch's CI pool token before the job token.

On 2026-12-14 the cmux-tui feed's stalled-leg cancel ran on the job token alone, whose hour every workflow in the
repository shares and which was spent, so the run was never cancelled, the retry never ran, and the
feat-cmux-next channel fell over an hour behind main.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-tui-artifacts.yml"
STEP = "- name: Cancel the run so the retry reruns the stalled leg"
POOL = "steps.watch-token.outputs." + "token"
JOB = "github." + "token"


def cancel_step() -> str:
    text = WORKFLOW.read_text()
    start = text.index(STEP)
    rest = text[start + len(STEP):]
    nxt = re.search(r"\n      - name: |\n  [a-z0-9_-]+:\n", rest)
    return text[start: start + len(STEP) + (nxt.start() if nxt else len(rest))]


class QueuedLegWatchCancelTokenTests(unittest.TestCase):
    def test_cancel_reads_the_pool_token_first(self) -> None:
        step = cancel_step()
        self.assertIn(POOL, step, "the cancel never tries the watch's pool token")
        self.assertLess(step.index(POOL), step.index(JOB), "the job token must be the fallback, not the first tried")

    def test_cancel_fails_loud_when_no_token_cancels(self) -> None:
        self.assertIn("exit 1", cancel_step())


if __name__ == "__main__":
    unittest.main()
