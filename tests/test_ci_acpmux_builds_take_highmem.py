#!/usr/bin/env python3
"""Detector: the cmux-tui spec jobs that compile the whole acpmux lib take cmux-gcp-highmem-jit-x64.

The acpmux lib test rustc peaks at 18.3 GB RSS at CARGO_BUILD_JOBS=1. Owned hosts also serve the nightly and build
JIT labels, and they size a job they have no measure of at 8 GiB. Spec run 47353327200 (2026-12-04) ran acpmux tests
and the acpmux simulation on owned hosts under the nightly label, and the kernel SIGKILLed the acpmux rustc in both,
so both checks were red on feat-cmux-next. cmux-gcp-highmem-jit-x64 is one job on a 62-64 GB VM on GCP and has a
32 GiB floor on an owned host.

Rule: each job in HEAVY names cmux-gcp-highmem-jit-x64 in runs-on and no smaller Linux label (SMALL).
Run: python3 tests/test_ci_acpmux_builds_take_highmem.py
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HIGHMEM = "cmux-gcp-highmem-jit-x64"
SMALL = re.compile(r"cmux-gcp-nightly-jit-x64|cmux-gcp-build-jit-x64|cmux-fleet-linux-x64|'cmux-linux'|RUNNER_POOLS")
HEAVY = {
    ".github/workflows/cmux-tui-spec.yml": ("acpmux-protocol-ir", "acpmux-tests", "acpmux-sim"),
}


def runs_on(text: str, job: str) -> str:
    """The runs-on line of top-level job JOB (two-space indented key under jobs:)."""
    m = re.search(rf"^  {re.escape(job)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", text, re.M | re.S)
    if not m:
        return ""
    line = re.search(r"^    runs-on:(.*)$", m.group(1), re.M)
    return line.group(1).split(" #", 1)[0] if line else ""


def problems(path: str, text: str, jobs: tuple[str, ...]) -> list[str]:
    out = []
    for job in jobs:
        expr = runs_on(text, job)
        if not expr:
            out.append(f"{path}: job {job} has no runs-on")
        elif HIGHMEM not in expr or SMALL.search(expr):
            out.append(f"{path}: job {job} runs-on {expr.strip()} (want {HIGHMEM}, no smaller Linux label)")
    return out


class AcpmuxBuildsTakeHighmem(unittest.TestCase):
    def test_acpmux_jobs_take_the_highmem_vm(self) -> None:
        found = []
        for path, jobs in HEAVY.items():
            found += problems(path, (ROOT / path).read_text(), jobs)
        self.assertEqual(found, [])

    def test_detector_sees_a_smaller_label(self) -> None:
        bad = ("jobs:\n  acpmux-tests:\n    runs-on: ${{ github.ref == 'refs/heads/feat-cmux-next' && "
               "'cmux-gcp-nightly-jit-x64' || 'cmux-gcp-build-jit-x64' }}\n    steps: []\n")
        self.assertEqual(len(problems("x.yml", bad, ("acpmux-tests",))), 1)
        good = "jobs:\n  acpmux-tests:\n    runs-on: ${{ 'cmux-gcp-highmem-jit-x64' }}\n    steps: []\n"
        self.assertEqual(problems("x.yml", good, ("acpmux-tests",)), [])
        self.assertEqual(len(problems("x.yml", good, ("gone",))), 1)


if __name__ == "__main__":
    unittest.main()
