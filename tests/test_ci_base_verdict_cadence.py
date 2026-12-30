#!/usr/bin/env python3
"""The coalesced base workflows that judge the feat-cmux-next tip give a verdict within a bound each.

What went wrong (2026-12-13): `gh run list -b feat-cmux-next -L 60` of "cmux-next live-code seed" listed 58 cancelled
runs, 2 running, and no success or failure; "cmux-next base linux" listed 54 cancelled, 2 failed, 4 running. The
cancelled runs are push runs a newer push replaced while they were pending (RFD 0045, tests/test_ci_push_runs_coalesce.py),
and that part is meant. The starving part is the run that does start: it holds the run's group for its whole run time,
so the next verdict comes one run time later, whatever base-coalesce's window says.

- live-code seed: one push group, a 60-minute window, and a seed job of its own branch-wide group. Its runs took 61,
  63, 78, 98 and 117 min (runs 49115447246, 49121562868, 49099156883, 49096195340, 49104926050): verdicts at 11:43,
  11:54, 13:36, 14:29 and 15:31Z, and run 49128098107 still had none at 17:00Z.
- base linux: two lanes (cmux#81758) and a 30-minute window, with runs of 62 to 87 min on a red base (run 49127249584:
  87). Verdicts 10:21-16:49Z came 19 to 56 min apart (mean 39): two lanes cannot start a run every window when a run
  takes longer than two windows.

The rule this checks, per workflow: a window of at most 20 min (the first push of a window comes a few minutes after it
opens, and run times vary by about 10 min either way, so 20 leaves the 30-minute bound room), and enough run-number
lanes that a lane is free at each window: lanes x window >= the slowest observed run. Every job-level group that
holds a lane splits by the same lanes: one job group shared by the lanes queues their jobs behind each other, and a
newer pending job replaces (cancels) the older pending one.

base linux is capped instead (AT_ONCE, 2026-12-26). Enough lanes for every window meant a new run every 20 minutes while
several older ones were still at work, each on five Linux machines for up to 110 minutes, and jobs that a release or a
pull request waits for queued behind them. It runs two at a time, so a verdict lands about every slowest / 2 minutes.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cmux_next_expr  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

BOUND_MINUTES = 30
MAX_WINDOW_MINUTES = 20
# workflow file -> (the slowest observed push run on feat-cmux-next, in minutes, and the run that took it)
CADENCE = {
    "cmux-next-live-code-seed.yml": (117, "run 49104926050, a cold owned Mac, 2026-12-13"),
}
# workflow file -> (runs at once, the bound on the minutes between two verdicts, the slowest observed run, that run)
AT_ONCE = {
    "cmux-next-base-linux.yml": (2, 80, 110, "run 51776664938, 6a7620d6, a red base, 2026-12-25"),
}


def load(name: str) -> dict:
    return yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))


def context(run_number: int, **extra) -> dict:
    ctx = {"github.event_name": "push", "github.ref": "refs/heads/feat-cmux-next", "github.ref_name": "feat-cmux-next",
           "github.sha": "a" * 40, "github.run_id": str(5000 + run_number), "github.run_attempt": "1",
           "github.run_number": str(run_number), "github.repository_owner": "manaflow-ai"}
    ctx.update(extra)
    return ctx


def render(group, run_number: int, **extra) -> str:
    return str(cmux_next_expr.evaluate(str(group), context(run_number, **extra)))


def lanes_of(group, **extra) -> dict[str, set[int]]:
    out: dict[str, set[int]] = {}
    for n in range(1, 101):
        out.setdefault(render(group, n, **extra), set()).add(n)
    return out


class BaseVerdictCadence(unittest.TestCase):
    def test_a_verdict_at_least_every_30_minutes(self):
        for name, (slowest, evidence) in CADENCE.items():
            with self.subTest(workflow=name):
                doc = load(name)
                hold = int(doc["jobs"]["coalesce"]["with"]["hold_minutes"])
                lanes = lanes_of(doc["concurrency"]["group"])
                self.assertLessEqual(hold, MAX_WINDOW_MINUTES,
                                     f"{name}: a {hold}-minute window leaves no room under {BOUND_MINUTES} min for the gap "
                                     "to the window's first push and run-time jitter")
                self.assertGreaterEqual(len(lanes) * hold, slowest,
                                        f"{name}: {len(lanes)} lane(s) x {hold} min < its slowest run, {slowest} min "
                                        f"({evidence}): every lane is busy when a window opens and the window "
                                        "starts nothing")

    def test_a_capped_workflow_runs_that_many_at_once_and_still_gives_a_verdict(self):
        for name, (runs, bound, slowest, evidence) in AT_ONCE.items():
            with self.subTest(workflow=name):
                doc = load(name)
                hold = int(doc["jobs"]["coalesce"]["with"]["hold_minutes"])
                self.assertEqual(len(lanes_of(doc["concurrency"]["group"])), runs, f"{name}: runs at once")
                self.assertIs(doc["concurrency"]["cancel-in-progress"], False, f"{name}: a started run always finishes")
                self.assertLessEqual(slowest / runs + hold, bound,
                                     f"{name}: {runs} at once with a {hold}-minute window and runs of up to {slowest} "
                                     f"min ({evidence}) leave more than {bound} min between two verdicts")

    def test_lanes_take_turns_by_run_number(self):
        for name in (*CADENCE, *AT_ONCE):
            with self.subTest(workflow=name):
                lanes = lanes_of(load(name)["concurrency"]["group"])
                sizes = sorted(len(v) for v in lanes.values())
                self.assertEqual(sizes[0], sizes[-1], f"{name}: uneven lanes {sizes}")
                for group in lanes:
                    self.assertIn("feat-cmux-next", group)

    def test_job_groups_split_by_the_same_lanes(self):
        for name in (*CADENCE, *AT_ONCE):
            with self.subTest(workflow=name):
                doc = load(name)
                lanes = lanes_of(doc["concurrency"]["group"])
                for job_name, job in (doc.get("jobs") or {}).items():
                    conc = (job or {}).get("concurrency")
                    if not isinstance(conc, dict):
                        continue
                    group = str(conc.get("group", ""))
                    if "github.sha" in group:
                        continue  # one group per tip (the record job): no two lanes share a tip's run
                    group = group.replace("${{ matrix.key }}", "leg")
                    job_lanes = lanes_of(group)
                    for members in lanes.values():
                        self.assertEqual(len({render(group, n) for n in members}), 1,
                                         f"{name} job {job_name}: one run lane spans several job groups")
                    self.assertEqual(len(job_lanes), len(lanes),
                                     f"{name} job {job_name}: {len(job_lanes)} job group(s) for {len(lanes)} run "
                                     "lanes: the lanes' jobs queue behind each other and a newer pending job "
                                     "replaces the older one")


if __name__ == "__main__":
    unittest.main(verbosity=2)
