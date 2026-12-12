#!/usr/bin/env python3
"""NO_RUN_CANCEL: no job of a channel run waits in a job-level concurrency group shared across runs.

GitHub keeps one pending job per concurrency group and cancels it when a newer run's job joins the group, and a
job cancelled that way cancels its whole run. A channel run's point or journey job that waited in a group per ref
took the run's builds with it mid-compile, so on a busy branch no run reached the channel. The channel's writers
are kept apart by cmux-machine-channel-point.sh's compare-and-swap instead.
"""
from __future__ import annotations

import pathlib
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
CHANNEL = ROOT / ".github/workflows/cmux-machine-channel.yml"
JOURNEY = ROOT / ".github/workflows/cloud-machine-channel-journey.yml"
POINT = ROOT / "scripts/ci/cmux-machine-channel-point.sh"

# Jobs that run after a build has started (or beside it) on a push, where a cancel costs the run's builds.
CHANNEL_JOBS = ("point-x86_64", "point-linux")
JOURNEY_JOBS = ("machine-channel-journey-baseline", "machine-channel-journey", "machine-channel-settle")


def shared_group(job: dict) -> str | None:
    """The job's concurrency group when one run's job can share it with another run's on a push, else None."""
    c = job.get("concurrency")
    if not c:
        return None
    group = c if isinstance(c, str) else str(c.get("group", ""))
    return None if "github.run_id" in group and "github.ref" not in group else group


class NoRunCancel(unittest.TestCase):
    def test_the_channel_points_share_no_group_across_runs(self):
        jobs = yaml.safe_load(CHANNEL.read_text())["jobs"]
        for name in CHANNEL_JOBS:
            self.assertIsNone(shared_group(jobs[name]), name)

    def test_the_called_journey_jobs_share_no_group_across_runs(self):
        jobs = yaml.safe_load(JOURNEY.read_text())["jobs"]
        for name in JOURNEY_JOBS:
            self.assertIsNone(shared_group(jobs[name]), name)

    def test_the_point_script_still_writes_by_compare_and_swap(self):
        # What keeps two points apart now: the channel is replaced only over the bytes this run read, and forward.
        text = POINT.read_text()
        self.assertIn("--replace-sha256", text)
        self.assertIn("newer", text)

    def test_the_detector_sees_a_group_per_ref(self):
        self.assertIsNotNone(shared_group({"concurrency": {"group": "x-${{ github.ref }}"}}))
        self.assertIsNotNone(shared_group({"concurrency": {"group": "x-${{ github.event_name == 'push' && github.ref || format('run-{0}', github.run_id) }}"}}))
        self.assertIsNone(shared_group({"concurrency": {"group": "x-${{ github.run_id }}"}}))
        self.assertIsNone(shared_group({}))


if __name__ == "__main__":
    unittest.main()
