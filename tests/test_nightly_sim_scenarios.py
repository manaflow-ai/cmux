#!/usr/bin/env python3
"""Every nightly-sim scenario keeps its expectation, with the step scripts of the tree under test.

nightly-sim walks nightly.yml with the real decide script and drives the real scripts of the steps in
scripts/nightly-sim/sim.py DRIVEN_SCRIPTS (the slot leave, and one-job.sh `paths`, which reads decide's variants).
cmux-infra's guards run this file over feat-cmux-next with a candidate scripts/ci laid over it, so a change to
scripts/ci/nightly-steps meets nightly.yml here before it reaches ci-stable and the NIGHTLY.

Why: cmux-infra 18fbf09826 (12-10 11:56Z, "nightly-next: publish an Intel build") made decide name
["arm64","x86_64"] for nightly-next while one-job.sh `paths` takes one thin variant; every GitHub-path NIGHTLY
then failed at "Point the signing steps at the build products" (runs 48651728122, 48656228646, 48671285121,
48675782291). Replayed here with that commit's decide.cjs and one-job.sh, the normal-publish scenario fails with
the same message. Linux, no token, about 12 s.

It runs lint.py too: cmux#79754 (12-10) turned the overlay into a copy of the job's own sparse scripts/ci, and
decide, whose sparse checkout lacked inline-01-read-the-node-pins.sh, died on exit 127 (runs 48679416459,
48681289163, 48681446450). nightly-sim passed that pull request: its script check read the whole tree, not each
job's checkout. lint.py's script-not-checked-out rule (cmux#79978) reads each job's sparse checkout and does not
count on the overlay, which falls back to that same checkout when it fails.
"""
from __future__ import annotations

import re
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SIM = ROOT / "scripts" / "nightly-sim" / "sim.py"


class NightlySimScenarios(unittest.TestCase):
    def test_every_scenario_keeps_its_expectation(self):
        done = subprocess.run([sys.executable, str(SIM)], cwd=ROOT, capture_output=True, text=True, timeout=600,
                              stdin=subprocess.DEVNULL)
        self.assertEqual(done.returncode, 0, done.stdout[-6000:] + done.stderr[-3000:])

    def test_the_workflow_lint_passes(self):
        # Every script a step starts exists in the tree (with a cmux-infra candidate laid over it, the candidate's
        # scripts/ci) and in the job's checkout; needs, outputs and step ids line up (scripts/nightly-sim/lint.py).
        done = subprocess.run([sys.executable, str(SIM.parent / "lint.py")], cwd=ROOT, capture_output=True, text=True,
                              timeout=300, stdin=subprocess.DEVNULL)
        self.assertEqual(done.returncode, 0, done.stdout[-6000:] + done.stderr[-3000:])

    def test_the_signing_paths_step_runs_its_real_script(self):
        done = subprocess.run([sys.executable, str(SIM), "--json", str(SIM.parent / "scenarios" / "normal-publish.json")],
                              cwd=ROOT, capture_output=True, text=True, timeout=300, stdin=subprocess.DEVNULL)
        ran = re.findall(r"(nightly-next-\w+): step 'Point the signing steps at the build products' ran its real script",
                         done.stdout)
        self.assertIn("nightly-next-one", ran, done.stdout[-3000:] + done.stderr[-2000:])


if __name__ == "__main__":
    unittest.main()
