#!/usr/bin/env python3
"""A job its Mac refused after a long wait gets the rescue's second try too (owned_pool_rescue.refused).

2026-12-13 to 25: of 240 jobs refused for memory, 34 had no second try because the hook took 10 to 30 minutes to refuse
them and the rescue knew a refusal only in the first six.
"""
from __future__ import annotations

import datetime as dt
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
import owned_pool_rescue as rescue  # noqa: E402

START = dt.datetime(2026, 12, 25, 21, 5, 19, tzinfo=dt.timezone.utc)


def job(minutes: float, *steps: tuple[str, str], conclusion: str = "failure", label: str = "mac-std") -> dict:
    return {"id": 1, "name": "cmux-next swift test", "labels": [label], "status": "completed", "conclusion": conclusion,
            "started_at": START.isoformat(), "completed_at": (START + dt.timedelta(minutes=minutes)).isoformat(),
            "steps": [{"name": name, "status": "completed", "conclusion": said} for name, said in steps]}


class LateRefusal(unittest.TestCase):
    def test_a_job_refused_in_its_setup_is_one_after_forty_minutes_too(self) -> None:
        late = job(41, ("Set up job", "success"), ("Set up runner", "failure"), ("Checkout", "skipped"), ("Metrics", "success"))
        self.assertTrue(rescue.refused(late))
        now = START + dt.timedelta(minutes=42)
        self.assertFalse(rescue.accepted(late, now))
        self.assertEqual(rescue.assess([late], now=now, budget_seconds=90).action, "refused")

    def test_a_red_of_the_jobs_own_steps_stays_its_own(self) -> None:
        for steps in ((("Set up runner", "success"), ("Checkout", "success"), ("Run tests", "failure")),
                      (("Set up runner", "success"), ("Checkout", "failure"))):
            self.assertFalse(rescue.refused(job(41, *steps)), steps)

    def test_a_cancelled_job_or_one_on_no_owned_mac_is_never_refused(self) -> None:
        setup = ("Set up runner", "failure")
        self.assertFalse(rescue.refused(job(41, setup, conclusion="cancelled")))
        self.assertFalse(rescue.refused(job(41, setup, label="ubuntu-24.04")))


if __name__ == "__main__":
    unittest.main()
