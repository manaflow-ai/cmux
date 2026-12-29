#!/usr/bin/env python3
"""The app FFI release's Linux control jobs take the nightly lane's reserved label first, never the bulk route alone.

2026-11-19: runs 44600407530 and 44612287186 sat in "place the build" on vars.LINUX_RUNNER (cmux-fleet-linux-x64,
2,600 PR jobs queued, 0 idle runners) for hours; no FFI release published and the pin guard went 30 h stale. The
placement, rescue, publish and re-pin jobs now ask for cmux-need-xl on attempts 1 and 2 (one-job JIT VMs
the HQ booter starts ahead of the PR lanes), by literal (the CI_RELEASE_PIN_SLOT switch was frozen on, cmux#53974).
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/app-ffi-release.yml"
REPIN = WORKFLOW.with_name("app-ffi-repin.yml")
LANE = "|| github.run_attempt <= 2 && 'cmux-need-xl'"
CONTROL_JOBS = ("placement", "rescue", "publish", "repin")


class FfiReleaseLinuxRoute(unittest.TestCase):
    def setUp(self) -> None:
        self.jobs = workflow_jobs.jobs(WORKFLOW)

    def test_control_jobs_take_the_nightly_lane_before_the_bulk_route(self) -> None:
        for name in CONTROL_JOBS:
            with self.subTest(job=name):
                runs_on = workflow_jobs.runs_on(self.jobs[name])
                self.assertIn(LANE, runs_on)
                self.assertLess(runs_on.index(LANE), runs_on.index("'cmux-linux'"))
                self.assertTrue(runs_on.startswith("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' ||"))

    def test_the_repin_workflow_takes_the_nightly_lane_first(self) -> None:
        runs_on = workflow_jobs.runs_on(workflow_jobs.jobs(REPIN)["repin"])
        self.assertIn(LANE, runs_on)
        self.assertLess(runs_on.index(LANE), runs_on.index("'cmux-linux'"))

    def test_the_repin_jobs_outlast_one_healthy_repin_and_abort_a_stalled_fetch(self) -> None:
        # One healthy re-pin took about 8 min after a 1.5 min checkout (run 44655157417); at 10 min four runs timed
        # out and re-dispatched themselves (2026-11-20).
        for job in (self.jobs["repin"], workflow_jobs.jobs(REPIN)["repin"]):
            self.assertGreaterEqual(int(job["timeout-minutes"]), 20)
            [step] = [s for s in job["steps"] if "publish-app-ffi-repin.sh" in str(s.get("run", ""))]
            self.assertEqual(step["env"]["GIT_HTTP_LOW_SPEED_LIMIT"], "1")
            self.assertEqual(step["env"]["GIT_HTTP_LOW_SPEED_TIME"], "60")

    def test_the_compare_only_shadow_takes_a_label_that_fits_its_ram(self) -> None:
        # cmux#77790 (Leo, 2026-12-08: "PUT THEM ON LINUX THEN WHY ARE THEY WAITING"): rustc of cmux-app-ffi peaks
        # past 8 GiB, so an owned light slot (MemoryMax 4 GiB) or the small overflow killed it (job 147579285205).
        # cmux-need-xl is the owned need label with a 32 GiB floor since #76467, no longer a lane reserved for the
        # nightly, and the overflow route takes only its large size.
        runs_on = self.jobs["macos-cross-shadow"]["runs-on"]
        if "'cmux-need-xl'" not in runs_on:
            self.assertNotIn("cmux-need-xl", runs_on)
            return
        self.assertIn("'cmux-need-xl'", runs_on)
        self.assertIn("vars.CI_OVERFLOW_LINUX_L", runs_on)
        self.assertNotIn("|| vars.CI_OVERFLOW_LINUX ||", runs_on)
        self.assertNotIn("'cmux-linux'", runs_on)


if __name__ == "__main__":
    unittest.main()
