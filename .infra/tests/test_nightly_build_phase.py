#!/usr/bin/env python3
"""scripts/ci/nightly-steps/build-phase.sh: every NIGHTLY Release build step prints one line per phase, so each run
log is its own profile (Leo, 2026-12-10: "can this go even faster? can't we incrementally build that?").

It fails when a phase line goes missing from app-build-release.sh, when the lib prints another format, or when it
stops running under /bin/bash 3.2 syntax (no EPOCHREALTIME)."""
from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT / 'scripts/ci/nightly-steps/build-phase.sh'
STEP = ROOT / 'scripts/ci/nightly-steps/app-build-release.sh'
PHASES = ('setup (FFI pin check, Swift defines, cache settings)', 'host build root (source clone, DerivedData decision)',
          'package cache seed', 'package preflight (xcodebuild -resolvePackageDependencies)',
          'xcodebuild (status $release_status)', 'xcodebuild retry (status $retry_status)')


class BuildPhase(unittest.TestCase):
    def test_each_phase_prints_its_seconds_and_the_steps(self):
        with tempfile.TemporaryDirectory() as temp:
            bin_dir = Path(temp)
            clock = bin_dir / 'clock'
            clock.write_text('100\n')
            # A fake date: each call reads the next time the test wrote.
            (bin_dir / 'date').write_text(f'#!/bin/sh\ncat {clock}\n')
            (bin_dir / 'date').chmod(0o755)
            script = (f'source {LIB}\n'
                      f'echo 103 > {clock}; nightly_phase "setup"\n'
                      f'echo 110 > {clock}; nightly_phase "xcodebuild (status 0)"\n')
            env = {**os.environ, 'PATH': f'{bin_dir}:{os.environ["PATH"]}'}
            out = subprocess.run(['bash', '-c', script], env=env, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL).stderr
        self.assertEqual(out.splitlines(), ['nightly build phase: setup took 3 s (at 3 s)',
                                            'nightly build phase: xcodebuild (status 0) took 7 s (at 10 s)'])

    def test_the_lib_uses_no_bash_4_or_5_features(self):
        # Its code lines only: the header names what it avoids.
        text = "\n".join(line for line in LIB.read_text().splitlines() if not line.lstrip().startswith("#"))
        for feature in ('EPOCHREALTIME', 'EPOCHSECONDS', 'declare -A', '${!', 'mapfile', 'readarray'):
            self.assertNotIn(feature, text)

    def test_the_release_step_times_every_phase_in_order(self):
        text = STEP.read_text()
        self.assertIn('source scripts/ci/nightly-steps/build-phase.sh', text)
        positions = [text.find(f'nightly_phase "{name}"') for name in PHASES]
        self.assertNotIn(-1, positions, dict(zip(PHASES, positions)))
        self.assertEqual(positions, sorted(positions))


if __name__ == '__main__':
    unittest.main()
