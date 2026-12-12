#!/usr/bin/env python3
"""scripts/ci/cmux_machine_channel_lane.py pick: a free build lane, else the one that frees first (FREE_LANE)."""

from __future__ import annotations

import importlib.util
import sys
import unittest
import urllib.error
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("lane", ROOT / "scripts/ci/cmux_machine_channel_lane.py")
lane = importlib.util.module_from_spec(spec)
sys.modules["lane"] = lane
spec.loader.exec_module(lane)

OWN = 999


def job(n, status, started="", target="x86_64"):
    return {"name": f"build-machine-channel {target} lane {n} / build {target}-unknown-linux-musl", "status": status,
            "started_at": started or None, "created_at": "2026-11-27T13:00:00Z"}


class Fake:
    def __init__(self, jobs_by_run):
        self.jobs_by_run = jobs_by_run
        self.calls = []

    def __call__(self, path):
        self.calls.append(path)
        if path.startswith("actions/workflows/"):
            return {"workflow_runs": [{"id": r} for r in self.jobs_by_run]}
        run = int(path.split("/")[2])
        return {"jobs": self.jobs_by_run[run]}


class Pick(unittest.TestCase):
    def pick(self, jobs_by_run, run_number=7):
        return lane.pick(Fake(jobs_by_run), "feat-cmux-next", OWN, run_number)

    def test_nothing_in_flight_takes_lane_0(self):
        self.assertEqual(self.pick({}), 0)

    def test_free_lane_beats_parity(self):
        # Parity would send run 7 to lane 1, which is busy; lane 2 is idle.
        runs = {1: [job(0, "in_progress", "2026-11-27T13:00:00Z")],
                2: [job(1, "in_progress", "2026-11-27T13:05:00Z")]}
        self.assertEqual(self.pick(runs), 2)

    def test_all_busy_takes_the_oldest_build(self):
        runs = {1: [job(0, "in_progress", "2026-11-27T13:06:00Z")],
                2: [job(1, "in_progress", "2026-11-27T13:01:00Z")],
                3: [job(2, "in_progress", "2026-11-27T13:10:00Z")]}
        self.assertEqual(self.pick(runs), 1)

    def test_a_lane_with_a_waiting_build_is_passed_over(self):
        runs = {1: [job(0, "in_progress", "2026-11-27T13:06:00Z")],
                2: [job(1, "in_progress", "2026-11-27T13:01:00Z")],
                3: [job(2, "in_progress", "2026-11-27T13:10:00Z")],
                4: [job(1, "pending")]}
        self.assertEqual(self.pick(runs), 0)

    def test_queued_for_a_runner_holds_its_lane(self):
        runs = {1: [job(0, "queued")], 2: [job(1, "in_progress", "2026-11-27T13:01:00Z")]}
        self.assertEqual(self.pick(runs), 2)

    def test_aarch64_breaks_ties_between_idle_x86_lanes(self):
        runs = {1: [job(0, "completed"), job(0, "in_progress", target="aarch64")]}
        api = Fake(runs)
        self.assertEqual(lane.pick(api, "feat-cmux-next", OWN, 7), 1)
        self.assertEqual(len(api.calls), 2)

    def test_first_x86_build_does_not_wait_to_avoid_a_busy_aarch64_lane(self):
        runs = {1: [job(0, "in_progress", target="aarch64")],
                2: [job(1, "in_progress")],
                3: [job(2, "pending")]}
        self.assertEqual(self.pick(runs), 0)

    def test_finished_jobs_and_own_run_do_not_hold(self):
        runs = {1: [job(0, "completed"), job(0, "completed", target="aarch64")],
                OWN: [job(0, "queued")]}
        self.assertEqual(self.pick(runs), 0)

    def test_pull_request_names_have_no_lane(self):
        self.assertIsNone(lane.job_lane("build-machine-channel / build x86_64-unknown-linux-musl"))
        self.assertIsNone(lane.job_lane("does the machine channel need this commit"))
        self.assertEqual(lane.job_lane("build-machine-channel x86_64 lane 2 / select binary targets"), ("x86_64", 2))

    def test_read_failure_falls_back_to_parity(self):
        def broken(path):
            raise urllib.error.URLError("down")
        self.assertEqual(lane.pick(broken, "feat-cmux-next", OWN, 8), 8 % lane.LANES)

    def test_workflow_groups_and_names_carry_the_lane(self):
        wf = (ROOT / ".github/workflows/cmux-machine-channel.yml").read_text()
        self.assertIn("scripts/ci/cmux_machine_channel_lane.py pick", wf)
        self.assertIn("format('build-machine-channel x86_64 lane {0}', needs.plan.outputs.lane)", wf)
        self.assertIn("lane{1}', github.ref, needs.plan.outputs.lane)", wf)
        self.assertNotIn("GITHUB_RUN_NUMBER % 2", wf)
        self.assertIn(f"GITHUB_RUN_NUMBER % {lane.LANES}", wf)


class QuotaFallback(unittest.TestCase):
    """QUOTA_FALLBACK: a spent App quota asks once on the run token, at once, instead of run_number % 3."""

    def serve(self, refuse):
        seen = []

        def request(req, seconds, **kw):
            tok = req.get_header("Authorization").split()[-1]
            seen.append((tok, kw.get("tries")))
            if tok in refuse:
                raise urllib.error.HTTPError(req.full_url, refuse[tok], "", {}, None)
            return 200, b'{"workflow_runs": []}', {}

        old = lane.gh_http.request
        lane.gh_http.request = request
        self.addCleanup(setattr, lane.gh_http, "request", old)
        return seen

    def test_a_rate_limited_app_token_asks_the_run_token_once(self):
        seen = self.serve({"app": 403})
        api = lane.github_api("o/r", "app", "run")
        self.assertEqual(lane.pick(api, "feat-cmux-next", OWN, 7), 0)
        self.assertEqual(seen, [("app", 1), ("run", 1)])

    def test_both_spent_still_falls_back_to_parity(self):
        self.serve({"app": 429, "run": 403})
        api = lane.github_api("o/r", "app", "run")
        self.assertEqual(lane.pick(api, "feat-cmux-next", OWN, 7), 7 % lane.LANES)

    def test_no_fallback_keeps_the_retrying_read(self):
        seen = self.serve({})
        lane.github_api("o/r", "app")("x")
        self.assertEqual(seen, [("app", lane.gh_http.TRIES)])

    def test_workflow_passes_the_run_token_to_the_lane_and_twin_reads_only(self):
        wf = (ROOT / ".github/workflows/cmux-machine-channel.yml").read_text()
        self.assertIn("RUN_TOKEN: ${{ github.token }}", wf)
        for script in ("cmux_machine_channel_lane.py pick", "cmux_machine_channel_twin.py find"):
            line = next(l for l in wf.splitlines() if script in l)
            self.assertIn('GH_FALLBACK_TOKEN="$RUN_TOKEN"', line)
        line = next(l for l in wf.splitlines() if "cmux_machine_channel_pr_head.py find" in l)
        self.assertNotIn("FALLBACK", line)  # the 25-min poll stays on the App's budget


if __name__ == "__main__":
    unittest.main()
