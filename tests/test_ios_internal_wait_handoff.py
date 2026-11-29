#!/usr/bin/env python3
"""scripts/ci/ios_internal_wait_handoff.py: the INTERNAL signer starts with the run and waits for the
archive job's hand-off step (not the job's end), fails fast when the archive cannot come, and gives the
What to Test note a bounded grace (runs 46232340084, 46233472511, 2026-11-29)."""
from __future__ import annotations

import sys
import unittest
import urllib.error
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import ios_internal_wait_handoff as w  # noqa: E402


def archive(status="in_progress", conclusion=None, steps=()):
    return {"name": w.ARCHIVE_JOB, "status": status, "conclusion": conclusion,
            "steps": [{"name": n, "status": s, "conclusion": c} for n, s, c in steps]}


def notes(status="in_progress", conclusion=None, handed=False):
    steps = [{"name": w.NOTES_HANDOFF_STEP, "status": "completed", "conclusion": "success"}] if handed else []
    return {"name": w.NOTES_JOB, "status": status, "conclusion": conclusion, "steps": steps}


BUILDING = archive(steps=[("Archive", "in_progress", None)])
BUILT = archive(steps=[("Archive", "completed", "success"), (w.ARCHIVE_HANDOFF_STEP, "in_progress", None)])
HANDED = archive(steps=[("Archive", "completed", "success"), (w.ARCHIVE_HANDOFF_STEP, "completed", "success"),
                        ("Clear the hand-off and checkout copies", "in_progress", None)])


class Clock:
    def __init__(self):
        self.t = 0.0
        self.sleeps: list[float] = []

    def __call__(self):
        return self.t

    def sleep(self, s):
        self.sleeps.append(s)
        self.t += s


def run(seq, deadline=600.0, grace=90.0):
    clock, logs, it = Clock(), [], iter(seq)
    last = [None]

    def fetch():
        item = next(it, last[0])
        last[0] = item
        if isinstance(item, Exception):
            raise item
        return item

    code = w.wait(fetch, deadline_s=deadline, clock=clock, sleep=clock.sleep, log=logs.append, notes_grace_s=grace)
    return code, clock, logs


class WaitHandoff(unittest.TestCase):
    def test_returns_at_the_handoff_step_before_the_job_ends(self):
        code, clock, _ = run([[BUILDING], [BUILT], [HANDED, notes(handed=True)]])
        self.assertEqual(code, 0)
        self.assertEqual(clock.sleeps, [w.SLOW_POLL_S, w.FAST_POLL_S])

    def test_a_job_not_yet_listed_is_waited_for(self):
        code, _, _ = run([[], [notes()], [HANDED, notes("completed", "success")]])
        self.assertEqual(code, 0)

    def test_archive_job_failure_fails_fast(self):
        for job in (archive("completed", "failure"), archive("completed", "cancelled"),
                    archive("completed", "skipped"),
                    archive(steps=[("Archive", "completed", "failure"), ("Clear the hand-off and checkout copies", "in_progress", None)])):
            code, clock, logs = run([[BUILDING], [job]])
            self.assertEqual(code, 1, job)
            self.assertEqual(clock.t, w.SLOW_POLL_S)
            self.assertIn("::error::", logs[-1])

    def test_a_late_note_gets_a_bounded_grace(self):
        code, clock, logs = run([[HANDED, notes()]], grace=30.0)
        self.assertEqual(code, 0)
        self.assertLessEqual(clock.t, 30.0 + w.FAST_POLL_S)
        self.assertIn("::warning::", logs[-1])

    def test_a_failed_or_missing_note_does_not_hold_the_signer(self):
        for jobs in ([HANDED, notes("completed", "failure")], [HANDED]):
            code, clock, _ = run([jobs])
            self.assertEqual((code, clock.t), (0, 0.0))

    def test_api_errors_are_retried_until_the_deadline(self):
        code, _, logs = run([urllib.error.URLError("boom"), [HANDED]])
        self.assertEqual(code, 0)
        code, _, logs = run([urllib.error.URLError("boom")], deadline=60.0)
        self.assertEqual(code, 1)
        self.assertIn("no archive hand-off within 60 s", logs[-1])

    def test_reads_stay_few(self):
        # A 6-minute archive and a 45-second hand-off: about 20 reads of the shared GITHUB_TOKEN budget.
        seq = [[BUILDING]] * int(360 / w.SLOW_POLL_S) + [[BUILT]] * int(45 / w.FAST_POLL_S) + [[HANDED]]
        code, clock, _ = run(seq)
        self.assertEqual(code, 0)
        self.assertLessEqual(len(clock.sleeps) + 1, 30)


if __name__ == "__main__":
    unittest.main()
