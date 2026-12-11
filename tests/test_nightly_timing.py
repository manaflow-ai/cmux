#!/usr/bin/env python3
"""nightly.yml's timing against the accepted numbers (scripts/ci/nightly_timing.py check).

Leo, 2026-12-11 ~02:10Z: "perhaps we ought to also have runner simulators that go faster-than-real time." The job
graph of the checkout's nightly.yml is played 4,000 times with each job's recorded queue, run time and failure rate
(scripts/ci/nightly_timing_history.json, 514 NIGHTLY build runs 12-04..12-11). A change that adds a need on the
publish path, a slow step to it, or a job that fails often fails here when the p90 wall to the publish grows past
10% (120 s at least) or the share of runs that reach it green falls 3 points. About 1 s. Output is relative only.
"""
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
r = subprocess.run([sys.executable, str(ROOT / "scripts" / "ci" / "nightly_timing.py"), "check"], cwd=ROOT,
                   capture_output=True, text=True)
sys.stdout.write(r.stdout)
sys.stderr.write(r.stderr[-2000:])
sys.exit(r.returncode)
