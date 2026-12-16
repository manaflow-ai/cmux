#!/usr/bin/env python3
"""scripts/ci/nightly_build_state.py take_lease: a second job waits for the one-job tree's live holder, bounded by
the holder's own bound (its job's timeout-minutes) and its own, instead of failing at once; refused or still held
when the wait ends, it returns False and the job builds cold in its own workspace, never a red run.

Why: run 48282852235's nightly-next-prebuild failed at once on run 48277063102's live prebuild, which ended 3 min
later (2026-12-09)."""
from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts/ci'))
import nightly_build_state as state  # by name: one module object (tests/test_script_module_loads.py)


class Clock:
    """time.time and time.sleep for take_lease: sleeping moves the clock."""
    def __init__(self, now: float = 1_000_000.0):
        self.now, self.slept = now, 0.0

    def time(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.now += seconds
        self.slept += seconds


class LeaseWait(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.tree = Path(self.tmp.name)
        self.clock = Clock()

    def tearDown(self):
        self.tmp.cleanup()

    def own_clock(self):
        # Leave the process clock alone, including sleeps in unrelated worker threads.
        clock = mock.Mock(wraps=state.time, time=self.clock.time, sleep=self.clock.sleep)
        return mock.patch.object(state, 'time', clock)

    def hold(self, **holder):
        (self.tree / state.ONE_JOB_LEASE).write_text(json.dumps({'tracking': 'other', 'run': '7', 'worker': 4242,
                                                                  **holder}))

    def lease(self) -> dict:
        return json.loads((self.tree / state.ONE_JOB_LEASE).read_text())

    def take(self, live, job='nightly-next-prebuild'):
        env = {'GITHUB_JOB': job, 'RUNNER_TRACKING_ID': 'mine', 'GITHUB_RUN_ID': '8'}
        with self.own_clock(), \
                mock.patch.object(state, 'live_worker', side_effect=live), \
                mock.patch.object(state, 'worker_pid', return_value=99), \
                mock.patch.dict(os.environ, env), \
                mock.patch('builtins.print') as printed:
            took = state.take_lease(self.tree)
        self.said = ' '.join(str(a) for c in printed.call_args_list for a in c.args)
        return took

    def test_a_second_job_waits_for_a_live_holder_and_then_takes_the_tree(self):
        start = self.clock.now
        self.hold(deadline=int(start) + 3600)
        ticks = iter([True] * 6 + [False])
        self.assertTrue(self.take(lambda _pid: next(ticks)))
        self.assertEqual(self.clock.slept, 6 * state.LEASE_POLL_SECONDS)
        lease = self.lease()
        self.assertEqual((lease['tracking'], lease['run'], lease['job']), ('mine', '8', 'nightly-next-prebuild'))
        self.assertEqual(lease['deadline'], int(start) + 45 * 60)

    def test_the_wait_ends_at_the_holders_bound(self):
        self.hold(deadline=int(self.clock.now) + 90)
        self.assertFalse(self.take(lambda _pid: True))
        self.assertIn('held by run 7', self.said)
        self.assertIn('::warning', self.said)
        self.assertNotIn('::error', self.said)
        self.assertEqual(self.clock.slept, 90)
        self.assertEqual(self.lease()['run'], '7')

    def test_the_wait_ends_at_the_waiters_own_bound(self):
        self.hold(deadline=int(self.clock.now) + 6 * 3600)
        self.assertFalse(self.take(lambda _pid: True))
        self.assertIn('after waiting', self.said)
        self.assertIn('::warning', self.said)
        self.assertNotIn('::error', self.said)
        self.assertEqual(self.clock.slept, min(state.LEASE_WAIT_MAX_SECONDS,
                                               45 * 60 - state.LEASE_WAIT_HEADROOM_SECONDS))

    def test_no_job_waits_longer_than_the_cap_for_the_tree(self):
        # run 48757528629's nightly-next-build (6 h default bound) waited 2138 s, then built cold in 394 s
        for job in ('nightly-next-build', 'nightly-next-one', 'nightly-next-prebuild'):
            with self.subTest(job=job):
                self.clock = Clock()
                self.hold(deadline=int(self.clock.now) + 6 * 3600)
                self.assertFalse(self.take(lambda _pid: True, job=job))
                self.assertIn('after waiting', self.said)
                self.assertLessEqual(self.clock.slept, state.LEASE_WAIT_MAX_SECONDS)
                self.assertEqual(self.lease()['run'], '7')

    def test_a_holder_that_ends_within_the_cap_hands_the_tree_over(self):
        self.hold(deadline=int(self.clock.now) + 2 * 3600)
        ticks = iter([True] * 8 + [False])  # within the 120 s wait cap
        self.assertTrue(self.take(lambda _pid: next(ticks), job='nightly-next-one'))
        self.assertEqual(self.clock.slept, 8 * state.LEASE_POLL_SECONDS)
        self.assertEqual(self.lease()['job'], 'nightly-next-one')

    def test_a_holder_alive_past_its_bound_is_refused_at_once(self):
        self.hold(deadline=int(self.clock.now) - 1)
        self.assertFalse(self.take(lambda _pid: True))
        self.assertIn('past its own bound', self.said)
        self.assertIn('::warning', self.said)
        self.assertNotIn('::error', self.said)
        self.assertEqual(self.clock.slept, 0)

    def test_a_holder_with_no_recorded_bound_is_refused_at_once(self):
        self.hold()
        self.assertFalse(self.take(lambda _pid: True))
        self.assertIn('records no bound', self.said)
        self.assertIn('::warning', self.said)
        self.assertNotIn('::error', self.said)
        self.assertEqual(self.clock.slept, 0)

    def test_an_ended_holder_hands_the_tree_over_at_once(self):
        self.hold(deadline=int(self.clock.now) + 600)
        self.take(lambda _pid: False)
        self.assertEqual(self.clock.slept, 0)
        self.assertEqual(self.lease()['tracking'], 'mine')
        self.assertEqual(self.lease()['run'], '8')

    def test_prepare_builds_cold_in_its_own_workspace_and_leaves_the_kept_tree(self):
        home = self.tree / 'home'
        tree = home / state.STATE_ROOT / state.ONE_JOB_STATE
        (tree / 'kept' / 'DerivedData').mkdir(parents=True)
        holder = {'tracking': 'other', 'run': '7', 'worker': 4242}  # no recorded bound: refused at once
        (tree / state.ONE_JOB_LEASE).write_text(json.dumps(holder))
        workspace = self.tree / 'ws'
        (workspace / 'build-universal').mkdir(parents=True)
        env = {'CMUX_NIGHTLY_KEEP_STATE': '1', 'GITHUB_JOB': 'nightly-next-prebuild', 'RUNNER_TRACKING_ID': 'mine'}
        with mock.patch.object(state, 'live_worker', return_value=True), \
                mock.patch.object(state, 'worker_pid', return_value=99), \
                mock.patch.dict(os.environ, env), mock.patch('builtins.print'):
            self.assertFalse(state.prepare(workspace, home, 'r-glaeda-nightly-only-6', 'nightly-next', 'tc'))
        self.assertTrue((workspace / 'build-universal').is_dir())
        self.assertFalse((workspace / 'build-universal').is_symlink())
        self.assertTrue((tree / 'kept' / 'DerivedData').is_dir())
        self.assertEqual(json.loads((tree / state.ONE_JOB_LEASE).read_text()), holder)

    def test_concurrent_build_keeps_a_second_tree_warm_and_releases_only_its_own(self):
        home = self.tree / 'home'
        main = home / state.STATE_ROOT / state.ONE_JOB_STATE
        other = main.parent / state.OVERLAP_STATE
        main.mkdir(parents=True)
        holder = json.dumps({'tracking': 'other', 'run': '7', 'worker': 4242, 'deadline': 1003600})
        (main / state.ONE_JOB_LEASE).write_text(holder)
        env_file = self.tree / 'env'
        env = {'GITHUB_JOB': 'nightly-next-build', 'CMUX_NIGHTLY_KEEP_STATE': '1',
               'RUNNER_TRACKING_ID': 'mine', 'GITHUB_RUN_ID': '8', 'GITHUB_ENV': str(env_file),
               'GITHUB_WORKSPACE': str(self.tree), 'CMUX_NIGHTLY_DISK_FREE_GIB': '100'}
        with mock.patch.dict(os.environ, env), mock.patch.object(state.Path, 'home', return_value=home), \
                mock.patch.object(state, 'live_worker', return_value=True), \
                mock.patch.object(state, 'worker_pid', return_value=99), \
                self.own_clock(), \
                mock.patch.object(state, 'toolchain_identity', return_value='tc'), \
                mock.patch.object(state, 'input_key', return_value='key'), \
                mock.patch.object(state, 'prepare_incremental', return_value=None):
            self.assertEqual(state.main(['nightly_build_state.py', 'prepare', 'nightly-next']), 0)
            self.assertEqual(self.clock.slept, 0)
            exports = dict(line.split('=', 1) for line in env_file.read_text().splitlines())
            self.assertEqual(exports['CMUX_NIGHTLY_HOST_ROOT'], str(other / state.HOST_ROOT_NAME))
            self.assertEqual(exports['CMUX_NEXT_NOTICES_CACHE'], str(other / state.NOTICES_CACHE))
            self.assertIn(other, (self.tree / '.spm-cache').resolve().parents)
            self.assertIn(other, (self.tree / 'build-universal/CompilationCache.noindex').resolve().parents)
            self.assertEqual(other.stat().st_mode & 0o777, 0o700)
            self.assertIn(other, state.runner_state_roots(home, 'runner'))
            with mock.patch.dict(os.environ, exports):
                self.assertTrue(state.release_lease(home))
            self.assertEqual((other / state.ONE_JOB_LEASE).read_text(), '')
            self.assertEqual((main / state.ONE_JOB_LEASE).read_text(), holder)
            self.assertEqual(state.take_build_tree(main), other)
            self.assertEqual(self.clock.slept, 0)

    def test_prefer_primary_then_respect_low_disk_and_busy_overlap(self):
        primary = self.tree / state.ONE_JOB_STATE
        primary.mkdir()
        other = self.tree / state.OVERLAP_STATE
        env = {'GITHUB_JOB': 'nightly-next-build', 'RUNNER_TRACKING_ID': 'mine',
               'CMUX_NIGHTLY_DISK_FREE_GIB': '50'}
        with mock.patch.dict(os.environ, env), mock.patch.object(state, 'live_worker', return_value=True), \
                mock.patch.object(state, 'worker_pid', return_value=99), \
                self.own_clock():
            self.assertEqual(state.take_build_tree(primary), primary)
            self.assertFalse(other.exists())
            holder = json.dumps({'tracking': 'holder', 'worker': 42, 'deadline': 1003600})
            (primary / state.ONE_JOB_LEASE).write_text(holder)
            self.assertIsNone(state.take_build_tree(primary))
            self.assertFalse(other.exists())
            self.assertEqual(self.clock.slept, state.LEASE_WAIT_MAX_SECONDS)
            other.mkdir()
            (other / state.ONE_JOB_LEASE).write_text(holder)
            os.environ['CMUX_NIGHTLY_DISK_FREE_GIB'] = '100'
            self.assertIsNone(state.take_build_tree(primary))
            self.assertEqual(self.clock.slept, 2 * state.LEASE_WAIT_MAX_SECONDS)
            for tree in (primary, other):
                self.assertEqual((tree / state.ONE_JOB_LEASE).read_text(), holder)

    def test_a_first_overlap_needs_the_floor_plus_one_tree_not_twice_the_floor(self):
        """OVERLAP_HEADROOM: the builder had 74 GiB free and the old 2x40 GiB rule never made the overlap tree, so
        every build waited for the one before it."""
        primary = self.tree / state.ONE_JOB_STATE
        primary.mkdir()
        other = self.tree / state.OVERLAP_STATE
        holder = json.dumps({'tracking': 'holder', 'worker': 42, 'deadline': 1003600})
        (primary / state.ONE_JOB_LEASE).write_text(holder)
        floor = state.HOST_DISK_MIN_FREE_GIB + state.OVERLAP_TREE_GIB
        self.assertLess(floor, 74)
        env = {'GITHUB_JOB': 'nightly-next-build', 'RUNNER_TRACKING_ID': 'mine', 'CMUX_NIGHTLY_DISK_FREE_GIB': '74'}
        with mock.patch.dict(os.environ, env), mock.patch.object(state, 'live_worker', return_value=True), \
                mock.patch.object(state, 'worker_pid', return_value=99), self.own_clock():
            self.assertEqual(state.take_build_tree(primary), other)
            self.assertEqual(self.clock.slept, 0)
        (other / state.ONE_JOB_LEASE).unlink()
        other.rmdir()
        env['CMUX_NIGHTLY_DISK_FREE_GIB'] = str(floor - 1)
        with mock.patch.dict(os.environ, env), mock.patch.object(state, 'live_worker', return_value=True), \
                mock.patch.object(state, 'worker_pid', return_value=99), self.own_clock():
            self.assertIsNone(state.take_build_tree(primary))
            self.assertFalse(other.exists())

    def test_the_lease_bounds_are_the_jobs_timeouts(self):
        workflow = (ROOT / '.github/workflows/nightly.yml').read_text()
        for job, minutes in state.LEASE_BOUND_MINUTES.items():
            header = workflow[workflow.index(f'\n  {job}:\n'):]
            header = header[:header.index('\n    steps:')]
            self.assertIn(f'\n    timeout-minutes: {minutes}\n', header, job)


if __name__ == '__main__':
    unittest.main()
