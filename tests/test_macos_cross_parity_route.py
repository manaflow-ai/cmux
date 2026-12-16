#!/usr/bin/env python3
"""The parity workflow's Linux build runs on a label whose runners start jobs.

macos-cross-parity.yml's "build on Linux and compare" named cmux-need-l. On
2026-12-12 no job on that label started in 24 hours (every one of its 99 jobs
in the controller feed was skipped), and run 48973383662's compare job waited
with 0 runners for over 45 minutes across two attempts. A literal runs-on label
never moves to another pool, so the job takes cmux-need-build-l: the same
16-core, 64 GiB size, the build VM of its own that the other heavy cargo
builds use, which started 31 jobs in the same 24 hours (p90 wait 157 s).
"""
from __future__ import annotations

import unittest
from pathlib import Path


import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "macos-cross-parity.yml"
LIVE = ROOT / ".github" / "live-runner-labels.txt"


def upstream_label(runs_on: str) -> str:
    """The label the expression gives for an upstream branch: its last quoted fallback."""
    tail = runs_on.rsplit("||", 1)[-1].strip().removesuffix("}}").strip()
    return tail.strip("'")


class ParityLinuxBuildRoute(unittest.TestCase):
    def setUp(self) -> None:
        self.runs_on = workflow_jobs.single_runs_on(workflow_jobs.jobs(WORKFLOW)["linux-build"])

    def test_upstream_route_is_the_build_vm_label(self) -> None:
        self.assertEqual(upstream_label(self.runs_on), "cmux-need-build-l")

    def test_never_the_idle_lane_build_label(self) -> None:
        self.assertNotIn("'cmux-need-l'", self.runs_on)

    def test_label_is_in_the_live_set(self) -> None:
        live = {line.strip() for line in LIVE.read_text(encoding="utf-8").splitlines()
                if line.strip() and not line.startswith("#")}
        self.assertIn(upstream_label(self.runs_on), live)


if __name__ == "__main__":
    unittest.main()
