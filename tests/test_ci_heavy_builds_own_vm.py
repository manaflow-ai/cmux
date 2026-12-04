#!/usr/bin/env python3
"""Detector: the heavy credentialed cargo builds run on a VM of their own (cmux-gcp-build-jit-x64).

cmux-fleet-linux-x64 and the RUNNER_POOLS Linux pools are also served by low-priority container runners on busy
shared VMs. There the Cloud journey's seed and journey, the Migrate journey and the vault proof (each a ~14 GiB
cmux-tui build) ran 3-4x slower and were cancelled at timeout-minutes: 11-28/29, 18 of ~160 such jobs in 24 h,
~11.5 runner-hours. cmuxterm-hq runner_pool.py's BUILD_JIT_LABEL row is one job on one 31 GiB VM.

Rule: each job in HEAVY names cmux-gcp-build-jit-x64 in runs-on and no shared Linux label (SHARED).
Run: python3 tests/test_ci_heavy_builds_own_vm.py
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUILD_LABEL = "cmux-gcp-build-jit-x64"
SHARED = re.compile(r"cmux-fleet-linux-x64|'cmux-linux'|RUNNER_POOLS|LINUX_RUNNER")
HEAVY = {
    ".github/workflows/vault-e2e.yml": ("proof",),
    # Inference gateway E2E: a debug cmux-tui build whose acpmux lib rustc peaks at 11-14 GiB; an 8 GiB pool slot
    # SIGKILLed it (run 47235511266, 2026-12-04).
    ".github/workflows/gateway-e2e.yml": ("e2e",),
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
        elif BUILD_LABEL not in expr or SHARED.search(expr):
            out.append(f"{path}: job {job} runs-on {expr.strip()} (want {BUILD_LABEL}, no shared Linux label)")
    return out


class HeavyBuildsOwnVm(unittest.TestCase):
    def test_heavy_jobs_take_the_build_vm(self) -> None:
        found = []
        for path, jobs in HEAVY.items():
            found += problems(path, (ROOT / path).read_text(), jobs)
        self.assertEqual(found, [])

    def test_detector_sees_a_shared_label(self) -> None:
        bad = "jobs:\n  seed:\n    runs-on: ${{ fromJSON(vars.RUNNER_POOLS).linux_16 }}\n    steps: []\n"
        self.assertEqual(len(problems("x.yml", bad, ("seed",))), 1)
        good = bad.replace("${{ fromJSON(vars.RUNNER_POOLS).linux_16 }}", f"'{BUILD_LABEL}' # frozen-label: x")
        self.assertEqual(problems("x.yml", good, ("seed",)), [])
        self.assertEqual(len(problems("x.yml", good, ("gone",))), 1)


if __name__ == "__main__":
    unittest.main()
