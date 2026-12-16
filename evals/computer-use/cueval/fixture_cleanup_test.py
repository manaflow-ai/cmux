# SPDX-License-Identifier: MIT
"""Independent fixture cleanup stages, using only synthetic handles."""
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch

if __package__:
    from . import tasks
else:
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from cueval import tasks


class FixtureCleanupTests(unittest.TestCase):
    def setUp(self):
        self.env = tasks.TaskEnv.__new__(tasks.TaskEnv)
        self.env.stop_sampling = Mock()
        self.procs = [Mock(), Mock()]
        for proc in self.procs:
            proc.poll.return_value = None
            proc.wait.return_value = 0
        self.env.procs = self.procs
        self.env.apps = [{"app": "first-fixture"}, {"app": "second-fixture"}]
        p = patch.object(tasks.penv, "stop_app")
        self.stop_app = p.start()
        self.addCleanup(p.stop)

    def assert_remaining_cleanup(self):
        for proc in self.procs:
            proc.terminate.assert_called_once()
            proc.wait.assert_called_with(timeout=5)
        self.assertEqual(self.stop_app.call_args_list, [call(app) for app in self.env.apps])

    def test_clean_shutdown_attempts_each_handle(self):
        self.env.teardown()
        self.assert_remaining_cleanup()
        self.env.stop_sampling.assert_called_once()
        for proc in self.procs:
            proc.kill.assert_not_called()

    def test_sampler_failure_still_attempts_owned_fixture_cleanup(self):
        self.env.stop_sampling.side_effect = RuntimeError("fixture private details")
        with self.assertRaisesRegex(RuntimeError, "sampling: RuntimeError") as error:
            self.env.teardown()
        self.assertNotIn("private details", str(error.exception))
        self.assert_remaining_cleanup()

    def test_reap_failure_still_attempts_remaining_cleanup(self):
        self.procs[0].wait.side_effect = subprocess.TimeoutExpired("fixture", 5)
        with self.assertRaisesRegex(RuntimeError, "fixture 0 reap: TimeoutExpired"):
            self.env.teardown()
        self.procs[0].kill.assert_called_once()
        self.assertEqual(self.procs[0].wait.call_count, 2)
        self.assert_remaining_cleanup()

    def test_multiple_errors_are_reported_without_skipping_other_handles(self):
        self.procs[0].terminate.side_effect = OSError("private fixture detail")
        self.stop_app.side_effect = [ValueError("private fixture detail"), None]
        with self.assertRaisesRegex(RuntimeError, "fixture 0 terminate: OSError; app 0 cleanup: ValueError") as error:
            self.env.teardown()
        self.assertNotIn("private fixture detail", str(error.exception))
        self.assert_remaining_cleanup()


if __name__ == "__main__":
    unittest.main()
