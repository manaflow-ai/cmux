#!/usr/bin/env python3
"""scripts/fuzz/macos-matrix/sweep.sh: with two lanes, every release runs once per run, and a later run of the
same WORK runs it again. Runs the real script with a stand-in tart, vm.sh, sw_vers and df."""
from __future__ import annotations

import json
import os
import pathlib
import shutil
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SWEEP = ROOT / "scripts/fuzz/macos-matrix/sweep.sh"

FAKE_VM = r"""#!/usr/bin/env bash
# Stand-in vm.sh: record the release, write a results archive with a PASS.
set -euo pipefail
major=""; res=""
while [[ $# -gt 0 ]]; do
  case "$1" in --majors) major=$2; shift 2 ;; --results) res=$2; shift 2 ;; *) shift ;; esac
done
echo "$major" >> "$RUNLOG"
sleep 0.3
d=$(mktemp -d); printf '{"%s": {"verdict": "PASS", "os": "%s"}}' "$major" "$major" > "$d/matrix.json"
tar czf "$res" -C "$d" matrix.json
"""


def executable(path: pathlib.Path, text: str) -> None:
    path.write_text(text)
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class SweepRunsEachReleaseOnce(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        here = self.tmp / "runner"
        here.mkdir()
        shutil.copy(SWEEP, here / "sweep.sh")
        releases = [{"version": v, "ref": f"img:{v}", "disk_gb": 1} for v in ("14.0", "14.1", "14.3", "14.4.1")]
        (here / "versions.json").write_text(json.dumps({"releases": releases}))
        executable(here / "vm.sh", FAKE_VM)
        bin_ = self.tmp / "bin"
        bin_.mkdir()
        executable(bin_ / "tart", "#!/bin/sh\nexit 0\n")
        executable(bin_ / "sw_vers", "#!/bin/sh\necho 26.5\n")
        # df -g WORK: a header and a row whose 4th column is the free GB.
        executable(bin_ / "df", "#!/bin/sh\necho 'Filesystem 1G-blocks Used Available'\necho 'disk 1000 10 990'\n")
        self.env = {**os.environ, "PATH": f"{bin_}:{os.environ['PATH']}", "TART_BIN": str(bin_ / "tart"),
                    "RUNLOG": str(self.tmp / "runs.log")}
        self.here, self.work = here, self.tmp / "work"
        (self.tmp / "new.zip").write_text("build")

    def sweep(self) -> list[str]:
        r = subprocess.run(["bash", str(self.here / "sweep.sh"), "run", "--build", str(self.tmp / "new.zip"),
                            "--suites", "basics", "--lanes", "2", "--floor-gb", "0", "--work", str(self.work)],
                           env=self.env, capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stderr[-2000:])
        return (self.tmp / "runs.log").read_text().split()

    def test_two_lanes_run_each_release_once(self) -> None:
        runs = self.sweep()
        self.assertEqual(sorted(runs), ["14.0", "14.1", "14.3", "14.4.1"], runs)

    def test_a_later_run_runs_them_again_and_a_dead_claim_frees_its_release(self) -> None:
        self.sweep()
        # A claim left by a lane that is gone (a stopped run) must not block the release.
        stale = self.work / "sweep/claims/14.3"
        stale.mkdir(parents=True, exist_ok=True)
        (stale / "pid").write_text("999999")
        runs = self.sweep()
        self.assertEqual(sorted(runs), sorted(["14.0", "14.1", "14.3", "14.4.1"] * 2), runs)
        self.assertEqual(list((self.work / "sweep/claims").iterdir()), [])


if __name__ == "__main__":
    unittest.main()
