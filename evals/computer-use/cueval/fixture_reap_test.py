# SPDX-License-Identifier: MIT
"""Fixture process teardown regressions without desktop interaction."""
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch

if __package__:
    from . import tasks
else:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from cueval import tasks


class FixtureReapTests(unittest.TestCase):
    def env(self, *processes):
        env = tasks.TaskEnv.__new__(tasks.TaskEnv)
        env.procs = list(processes)
        env.apps = []
        env.stop_sampling = Mock()
        return env

    def test_graceful_shutdown_waits_once(self):
        proc = Mock()
        proc.poll.return_value = None
        proc.wait.return_value = 0
        env = self.env(proc)
        env.teardown()
        env.stop_sampling.assert_called_once()
        proc.terminate.assert_called_once_with()
        proc.wait.assert_called_once_with(timeout=5)
        proc.kill.assert_not_called()

    def test_already_exited_child_is_reaped_without_signalling(self):
        proc = Mock()
        proc.poll.return_value = 0
        proc.wait.return_value = 0
        self.env(proc).teardown()
        proc.terminate.assert_not_called()
        proc.kill.assert_not_called()
        proc.wait.assert_called_once_with(timeout=5)

    def test_forced_exit_is_reaped_before_next_fixture_cleanup(self):
        order = Mock()
        proc = order.proc
        proc.poll.return_value = None
        proc.wait.side_effect = [subprocess.TimeoutExpired("fixture", 5), -9]
        env = self.env(proc)
        env.apps = [{"app": "owned-fixture"}]
        with patch.object(tasks.penv, "stop_app", order.stop_app):
            env.teardown()
        self.assertEqual(order.mock_calls, [
            call.proc.poll(), call.proc.terminate(), call.proc.wait(timeout=5),
            call.proc.kill(), call.proc.wait(timeout=5),
            call.stop_app({"app": "owned-fixture"}),
        ])

    def test_forced_wait_timeout_is_not_reported_as_success(self):
        proc = Mock()
        proc.poll.return_value = None
        proc.wait.side_effect = subprocess.TimeoutExpired("fixture", 5)
        with self.assertRaisesRegex(RuntimeError, "fixture 0 reap: TimeoutExpired"):
            self.env(proc).teardown()
        proc.kill.assert_called_once_with()
        self.assertEqual(proc.wait.call_count, 2)


if __name__ == "__main__":
    unittest.main()
