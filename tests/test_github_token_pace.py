"""github_token_pace.py: one pace for every GITHUB_TOKEN spender, read from the pool's own counter."""

from __future__ import annotations

import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "ci"))
import github_token_pace as pace  # noqa: E402

RESET = 1795885013  # the 2026-11-29T03:55:26Z hour's reset, give or take


def pool(used: int, limit: int = 5000, reset: int = RESET) -> dict[str, int]:
    return {"limit": limit, "used": used, "remaining": limit - used, "reset": reset}


class PaceLineTests(unittest.TestCase):
    def test_line_is_burst_plus_rate_and_fills_the_hour(self):
        opened = RESET - 3600
        self.assertEqual(pace.allowed(pool(0), opened), 200)
        self.assertEqual(pace.allowed(pool(0), opened + 300), 600)
        self.assertEqual(pace.allowed(pool(0), RESET), 5000)
        self.assertEqual(pace.allowed(pool(0), RESET + 900), 5000)

    def test_the_measured_burst_is_ahead_and_waits_at_rate(self):
        # 2,659 used 5 minutes in (run 46219794657): 2,059 ahead, about 26 minutes at 80 a minute.
        at = RESET - 3600 + 300
        self.assertEqual(pace.ahead(pool(2659), at), 2059)
        self.assertAlmostEqual(pace.seconds_ahead(pool(2659), at), 2059 * 60 / 80)
        self.assertEqual(pace.ahead(pool(500), at), 0)

    def test_never_waits_past_the_reset(self):
        self.assertLessEqual(pace.seconds_ahead(pool(5000), RESET - 60), 60)


class WaitTests(unittest.TestCase):
    def run_wait(self, reads, *, max_wait=600.0, start=RESET - 3600 + 300, env=None):
        clock = [float(start)]
        slept: list[float] = []
        lines: list[str] = []
        seq = iter(reads)

        def sleep(s):
            slept.append(s)
            clock[0] += s

        waited = pace.wait("wf/job", env if env is not None else {"JOB_TOKEN": "t"}, max_wait=max_wait,
                           read=lambda _t: next(seq), now=lambda: clock[0], sleep=sleep,
                           jitter=lambda: 5.0, out=lines.append)
        return waited, slept, lines

    def test_on_pace_does_not_sleep(self):
        waited, slept, lines = self.run_wait([pool(400)])
        self.assertEqual((waited, slept), (0.0, []))
        self.assertEqual(lines, [f"job-token-pace: wf/job at={RESET - 3300} used=400 allowed=600 ahead=0 waited=0"])

    def test_ahead_sleeps_its_share_plus_jitter_then_reads_again(self):
        waited, slept, lines = self.run_wait([pool(680), pool(686)])
        self.assertEqual(slept, [65.0])  # 80 ahead = 60 s, plus 5 s jitter
        self.assertEqual(lines, [f"job-token-pace: wf/job at={RESET - 3235} used=686 allowed=686 ahead=0 waited=65"])

    def test_bounded_by_max_wait(self):
        # 120 ahead is 90 s off the line: reachable inside 120, so it waits (90 + 5 jitter), clamped at the bound.
        waited, slept, _ = self.run_wait([pool(720), pool(800)] * 3, max_wait=120)
        self.assertLessEqual(waited, 120)
        self.assertEqual(slept[0], 95.0)

    def test_a_wait_that_cannot_reach_the_line_is_not_taken(self):
        # 2,059 ahead is about 26 minutes off the line: a 120 s sleep only holds the runner, so none is taken.
        waited, slept, lines = self.run_wait([pool(2659)], max_wait=120)
        self.assertEqual((waited, slept), (0.0, []))
        self.assertIn("ahead=2059 waited=0", lines[0])

    def test_the_reset_inside_the_bound_is_waited_for(self):
        # Spent, with the reset 60 s off: the wait reaches it, so the call does not meet a 403.
        waited, slept, _ = self.run_wait([pool(5000), pool(0, reset=RESET + 3600)], max_wait=120, start=RESET - 60)
        self.assertEqual(slept, [65.0])

    def test_unread_pool_or_no_token_never_waits(self):
        self.assertEqual(self.run_wait([None])[0], 0.0)
        self.assertEqual(self.run_wait([], env={})[0], 0.0)


class HoldTests(unittest.TestCase):
    def test_hold_writes_pace_held(self):
        with tempfile.NamedTemporaryFile("r+", suffix=".out") as out:
            env = {"JOB_TOKEN": "t", "GITHUB_OUTPUT": out.name}
            self.assertTrue(pace.hold("wf/job", env, read=lambda _t: pool(2659), now=lambda: RESET - 3300,
                                      out=lambda _l: None))
            self.assertFalse(pace.hold("wf/job", env, read=lambda _t: pool(100), now=lambda: RESET - 3300,
                                       out=lambda _l: None))
            self.assertEqual(open(out.name).read(), "pace_held=true\npace_held=false\n")


if __name__ == "__main__":
    unittest.main()
