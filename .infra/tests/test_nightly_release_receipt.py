#!/usr/bin/env python3
"""Read the ordinary Release step's check annotations without access to raw runner logs."""
import fcntl
from pathlib import Path
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tests'))
import test_nightly_build_state as fixtures  # noqa: E402


class ReleaseReceipt(unittest.TestCase):
    def setUp(self):
        self.fixture = fixtures.HostBuildRoot()
        self.addCleanup(self.fixture.doCleanups)
        self.fixture.setUp()
        self.root = self.fixture.root
        self.env = self.fixture.env
        self.env['GITHUB_ACTIONS'] = 'true'

    def test_held_lock_reports_slot_fallback(self):
        self.fixture.host.mkdir()
        with (self.fixture.host / 'lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            out = self.fixture.build('1')
        self.assertIn('::notice title=Nightly Release state::v=1 mode=fallback reason=lock_busy tree=slot', out)

    def test_release_annotations_select_only_host_state_and_never_copy_a_path(self):
        self.fixture.host = self.fixture.home / 'Library/Caches/cmux-nightly-next/one-job-overlap/host'
        self.env['CMUX_NIGHTLY_HOST_ROOT'] = str(self.fixture.host)

        def receipt(slot):
            lines = [line for line in self.fixture.build(slot).splitlines()
                     if line.startswith('::notice title=Nightly Release state::')]
            self.assertEqual(len(lines), 1)
            self.assertNotIn(str(self.root), lines[0])
            self.assertRegex(lines[0], r'tree=overlap load1_prepare=(?:[0-9]+[.][0-9]{2}|unknown) cpus=(?:[0-9]+|unknown)$')
            return lines[0]

        self.assertIn('v=1 mode=clean reason=no_prior_build', receipt('1'))
        self.fixture.commit({'Sources/a.swift': 'let a = 2\n'})
        self.assertIn('mode=incremental reason=kept', receipt('2'))
        self.fixture.commit({'cmux.xcodeproj/project.pbxproj': 'project\n'})
        changed = receipt('1')
        self.assertIn('reason=structure_changed', changed)
        self.assertNotIn('pbxproj', changed)

    def test_release_compile_annotation_uses_existing_phase_times_and_final_counters(self):
        log = self.root / 'build.log'
        summary = self.root / 'summary.md'
        env = {**self.env, 'GITHUB_STEP_SUMMARY': str(summary), 'GITHUB_ACTIONS': 'true'}
        steps = ROOT / 'scripts/ci/nightly-steps'
        # Real timers, with a deterministic clock. Ignore arbitrary strings in Xcode output.
        script = """
            set -euo pipefail
            clock=100
            date() { echo "$clock"; }
            source "$1/build-phase.sh"
            clock=103; nightly_phase "setup (FFI pin check, Swift defines, cache settings)"
            clock=108; nightly_phase "host build root (source clone, DerivedData decision)"
            clock=108; nightly_phase "package cache seed"
            clock=115; nightly_phase "package preflight (xcodebuild -resolvePackageDependencies)"
            clock=215; nightly_phase "xcodebuild (status 0)"
            bash "$1/release-build-summary.sh" "$2" fleet "$phase_setup" "$phase_host" "$phase_seed" "$phase_preflight" "$phase_build" "${phase_retry:-none}"
        """
        log.write_text('note: 5 hits / 7 cacheable tasks\n/Users/private -DPRIVATE 0/316 cacheable tasks\n')
        result = subprocess.run(['bash', '-c', script, 'bash', str(steps), str(log)], env=env,
                                check=True, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.stdout.strip(), '::notice title=Nightly Release compile::v=1 cache=fleet hits=0 tasks=316 '
                         'setup_s=3 host_s=5 seed_s=0 preflight_s=7 build_s=100 retry_s=none')
        for cache, counts, expected in [('disabled', 'unavailable', 'disabled hits=unknown tasks=unknown'),
                                        ('fallback', '19 hits / 20 cacheable tasks', 'local_retry hits=19 tasks=20'),
                                        ('unavailable', '5/3 cacheable tasks', 'local hits=unknown tasks=unknown')]:
            log.write_text(counts)
            out = subprocess.run(['bash', str(steps / 'release-build-summary.sh'), str(log), cache, '/Users/private'],
                                 env=env, check=True, capture_output=True, text=True, timeout=30).stdout
            self.assertIn('cache=' + expected + ' setup_s=unknown', out)
            self.assertNotIn('private', out)


if __name__ == '__main__':
    unittest.main()
