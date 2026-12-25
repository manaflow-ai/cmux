# SPDX-License-Identifier: MIT
"""Restoration failure receipts using synthetic commands only."""
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch

if __package__:
    from . import arms
else:
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from cueval import arms


class PolicyRestoreTests(unittest.TestCase):
    def setUp(self):
        self.pending = []
        p = patch.object(arms, "_MACOS_RESTORE", self.pending)
        p.start()
        self.addCleanup(p.stop)
        p = patch.object(arms.subprocess, "run")
        self.run = p.start()
        self.addCleanup(p.stop)

    def test_no_pending_restore_runs_nothing(self):
        arms.restore_policy()
        self.run.assert_not_called()

    def test_successful_command_clears_record(self):
        self.pending.append(["fixture-restore"])
        self.run.return_value = Mock(returncode=0)
        arms.restore_policy()
        self.assertEqual(self.pending, [])
        self.run.assert_called_once_with(["fixture-restore"], capture_output=True, text=True)

    def test_nonzero_exit_keeps_record_and_reports_failure(self):
        self.pending.extend([["earlier-fixture"], ["fixture-private"]])
        self.run.return_value = Mock(returncode=17, stderr="private fixture data")
        with self.assertRaisesRegex(RuntimeError, "exited 17; recovery remains pending") as error:
            arms.restore_policy()
        self.assertEqual(self.pending, [["earlier-fixture"], ["fixture-private"]])
        self.assertNotIn("private fixture data", str(error.exception))
        self.assertNotIn("fixture-private", str(error.exception))
        self.run.assert_called_once_with(["fixture-private"], capture_output=True, text=True)

    def test_spawn_failure_retains_record(self):
        self.pending.append(["fixture-restore"])
        self.run.side_effect = OSError("private fixture path")
        with self.assertRaisesRegex(RuntimeError, "OSError.*recovery remains pending") as error:
            arms.restore_policy()
        self.assertEqual(self.pending, [["fixture-restore"]])
        self.assertNotIn("private fixture path", str(error.exception))

    def test_successful_entries_removed_before_later_failure(self):
        self.pending.extend([["fixture-first"], ["fixture-last"]])
        self.run.side_effect = [Mock(returncode=0), Mock(returncode=1, stderr="fixture error")]
        with self.assertRaisesRegex(RuntimeError, "exited 1"):
            arms.restore_policy()
        self.assertEqual(self.pending, [["fixture-first"]])
        self.assertEqual(self.run.call_args_list, [
            call(["fixture-last"], capture_output=True, text=True),
            call(["fixture-first"], capture_output=True, text=True),
        ])


if __name__ == "__main__":
    unittest.main()
