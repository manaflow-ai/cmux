#!/usr/bin/env python3
"""The GitHub-hosted runner scan in tests/test_ci_self_hosted_guard.sh starts no process per workflow line.

It forked sed, grep and basename for each of ~1,600 runner-selection lines (about 6,900 processes, 15 s a scan on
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


def guard_function() -> str:
    guard = (ROOT / "tests/test_ci_self_hosted_guard.sh").read_text()
    return guard.split("check_no_github_hosted_runners() {", 1)[1].split("\ncheck_no_self_hosted_fleet_runners() {", 1)[0]


class HostedRunnerScanForkTests(unittest.TestCase):
    def spawns(self, extra_jobs: int) -> int:
        with tempfile.TemporaryDirectory() as raw:
            temp = Path(raw)
            target, shims, count = temp / "repo", temp / "shims", temp / "count"
            shutil.copytree(ROOT / ".github/workflows", target / ".github/workflows")
            shutil.copy(ROOT / ".github/runners.json", target / ".github/runners.json")
            (target / ".github/workflows/scan-probe.yml").write_text(
                "name: scan probe\non: workflow_dispatch\npermissions: {}\njobs:\n"
                + "".join(JOB.format(i=i) for i in range(extra_jobs + 1)))
            shims.mkdir()
            for tool in ("sed", "grep", "basename", "cut", "awk"):
                real = shutil.which(tool)
                self.assertTrue(real, tool)
                (shims / tool).write_text(f'#!/bin/sh\necho {tool} >> "{count}"\nexec "{real}" "$@"\n')
                (shims / tool).chmod(0o755)
            count.write_text("")
            env = {**os.environ, "ROOT_DIR": str(target), "PATH": f"{shims}{os.pathsep}{os.environ['PATH']}"}
            result = subprocess.run(
                ["bash", "-c", "set -euo pipefail\ncheck_no_github_hosted_runners() {" + guard_function()
                 + "\ncheck_no_github_hosted_runners"], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            return len(count.read_text().splitlines())

    def test_the_scan_starts_no_process_per_workflow_line(self) -> None:
        one, many = self.spawns(0), self.spawns(400)
        self.assertLess(many - one, 10, f"{one} processes, then {many} with 400 more runner lines")


if __name__ == "__main__":
    unittest.main()
