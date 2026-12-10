#!/usr/bin/env python3
"""scripts/ci/nightly_build_state.py take_lease: a second job waits for the one-job tree's live holder, bounded by
the holder's own bound (its job's timeout-minutes) and its own, instead of failing at once; refused or still held
when the wait ends, it returns False and the job builds cold in its own workspace, never a red run.

Why: run 48282852235's nightly-next-prebuild failed at once on run 48277063102's live prebuild, which ended 3 min
later (2026-12-09)."""
from __future__ import annotations

import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('nightly_build_state', ROOT / 'scripts/ci/nightly_build_state.py')
state = importlib.util.module_from_spec(SPEC)
sys.modules['nightly_build_state'] = state
SPEC.loader.exec_module(state)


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

    def hold(self, **holder):
        (self.tree / state.ONE_JOB_LEASE).write_text(json.dumps({'tracking': 'other', 'run': '7', 'worker': 4242,
                                                                  **holder}))

    def lease(self) -> dict:
        return json.loads((self.tree / state.ONE_JOB_LEASE).read_text())

    def take(self, live, job='nightly-next-prebuild'):
        env = {'GITHUB_JOB': job, 'RUNNER_TRACKING_ID': 'mine', 'GITHUB_RUN_ID': '8'}
        with mock.patch.object(state.time, 'time', self.clock.time), \
                mock.patch.object(state.time, 'sleep', self.clock.sleep), \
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
        ticks = iter([True] * 18 + [False])
        self.assertTrue(self.take(lambda _pid: next(ticks)))
        self.assertEqual(self.clock.slept, 18 * state.LEASE_POLL_SECONDS)
        lease = self.lease()
        self.assertEqual((lease['tracking'], lease['run'], lease['job']), ('mine', '8', 'nightly-next-prebuild'))
        self.assertEqual(lease['deadline'], int(start) + 45 * 60)

    def test_the_wait_ends_at_the_holders_bound(self):
        self.hold(deadline=int(self.clock.now) + 600)
        self.assertFalse(self.take(lambda _pid: True))
        self.assertIn('held by run 7', self.said)
        self.assertIn('::warning', self.said)
        self.assertNotIn('::error', self.said)
        self.assertEqual(self.clock.slept, 600)
        self.assertEqual(self.lease()['run'], '7')

    def test_the_wait_ends_at_the_waiters_own_bound(self):
        self.hold(deadline=int(self.clock.now) + 6 * 3600)
        self.assertFalse(self.take(lambda _pid: True))
        self.assertIn('after waiting', self.said)
        self.assertIn('::warning', self.said)
        self.assertNotIn('::error', self.said)
        self.assertEqual(self.clock.slept, 45 * 60 - state.LEASE_WAIT_HEADROOM_SECONDS)

    def test_nightly_next_one_waits_longer_than_a_prebuild(self):
        self.hold(deadline=int(self.clock.now) + 2 * 3600)
        ticks = iter([True] * 360 + [False])  # an hour of polls
        self.take(lambda _pid: next(ticks), job='nightly-next-one')
        self.assertEqual(self.clock.slept, 3600)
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

    def test_the_lease_bounds_are_the_jobs_timeouts(self):
        workflow = (ROOT / '.github/workflows/nightly.yml').read_text()
        for job, minutes in state.LEASE_BOUND_MINUTES.items():
            header = workflow[workflow.index(f'\n  {job}:\n'):]
            header = header[:header.index('\n    steps:')]
            self.assertIn(f'\n    timeout-minutes: {minutes}\n', header, job)


if __name__ == '__main__':
    unittest.main()
