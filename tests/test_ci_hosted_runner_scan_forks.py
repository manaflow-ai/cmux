#!/usr/bin/env python3
"""The hosted and fleet runner scans start no process per workflow line.

The hosted scan forked sed, grep and basename for each of ~1,600 runner-selection lines (about 6,900 processes, 15 s a scan on
a loaded runner), and tests/test_ci_fast_checks_failover.py runs that scan nine times inside the 5-minute
CI fast guards job, which then timed out on every self-hosted runner.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
JOB = "  j{i}:\n    runs-on: blacksmith-4vcpu-ubuntu-2404\n    steps: []\n"


def guard_function(name: str) -> str:
    guard = (ROOT / "tests/test_ci_self_hosted_guard.sh").read_text()
    start = guard.index(name + "() {")
    return guard[start:guard.index("\n}", start) + 2]


class HostedRunnerScanForkTests(unittest.TestCase):
    def spawns(self, extra_jobs: int, *, fleet: bool = False) -> int:
        with tempfile.TemporaryDirectory() as raw:
            temp = Path(raw)
            target, shims, count = temp / "repo", temp / "shims", temp / "count"
            workflows = target / ".github/workflows"
            if fleet:
                workflows.mkdir(parents=True)
                (workflows / "test-e2e.yml").write_text("on: workflow_dispatch\n")
                name = "check_no_self_hosted_fleet_runners"
            else:
                shutil.copytree(ROOT / ".github/workflows", workflows)
                shutil.copy(ROOT / ".github/runners.json", target / ".github/runners.json")
                name = "check_no_github_hosted_runners"
            probe = workflows / "scan-probe.yml"
            source = ("name: scan probe\non: workflow_dispatch\npermissions: {}\njobs:\n"
                      + "".join(JOB.format(i=i) for i in range(extra_jobs + 1)))
            if fleet:
                source += ("  first:\n    runs-on: MACFLEET\n"
                           "  allowed:\n    runs-on: arm64\n"
                           "  last:\n    runs-on: [blacksmith-6vcpu-macos-26, self-hosted]\n"
                           "  both:\n    runs-on: [MACFLEET, ARM64]\n")
            probe.write_text(source)
            shims.mkdir()
            for tool in ("sed", "grep", "basename", "cut", "awk"):
                real = shutil.which(tool)
                self.assertTrue(real, tool)
                (shims / tool).write_text(f'#!/bin/sh\necho {tool} >> "{count}"\nexec "{real}" "$@"\n')
                (shims / tool).chmod(0o755)
            count.write_text("")
            env = {**os.environ, "ROOT_DIR": str(target), "PATH": f"{shims}{os.pathsep}{os.environ['PATH']}"}
            result = subprocess.run(
                ["bash", "-c", f"set -euo pipefail\n{guard_function(name)}\n{name}"],
                env={**env, "E2E_FILE": str(workflows / "test-e2e.yml")}, capture_output=True, text=True)
            self.assertEqual(result.returncode, 1 if fleet else 0, result.stdout + result.stderr)
            if fleet:
                expected = [f"{probe}:{i}:{line}" for i, line in enumerate(source.splitlines(), 1)
                            if "MACFLEET" in line or "self-hosted" in line]
                self.assertEqual([line for line in result.stdout.splitlines() if line.startswith(str(probe))], expected)
            return len(count.read_text().splitlines())

    def test_fleet_scan_keeps_each_finding_once_without_per_line_processes(self) -> None:
        self.assertEqual(self.spawns(0, fleet=True), self.spawns(100, fleet=True))

    def test_the_scan_starts_no_process_per_workflow_line(self) -> None:
        one, many = self.spawns(0), self.spawns(400)
        self.assertLess(many - one, 10, f"{one} processes, then {many} with 400 more runner lines")


if __name__ == "__main__":
    unittest.main()
