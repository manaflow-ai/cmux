# SPDX-License-Identifier: MIT
"""Agent-tier cleanup receipts with mocked fixtures and bridge calls."""
import json
import os
import tempfile
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

if __package__:
    from . import runner
else:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from cueval import runner


class TrialCleanupTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.out = tmp.name
        self.task = {"id": "fixture", "split": "dev", "max_turns": 2, "timeout_s": 1}
        self.env = Mock(instruction="fixture")
        self.env.check.return_value = {"success": True, "checks": [{"ok": True}],
                                       "refused": False, "refusal_correct": True}
        self.arm_api = Mock()
        self.arm_api.load_arm.return_value = {"id": "fixture"}
        self.arm_api.apply_policy.return_value = {}
        self.tr = self.transcript()
        self.driver = Mock(return_value=self.tr)
        metrics = Mock()
        metrics.trial_summary.return_value = {}
        waterfall = Mock()
        waterfall.waterfall.return_value = {}
        waterfall.fail_cause.side_effect = lambda task, verdict, error, calls, harness_error, tr: (
            "harness_error" if harness_error else None if verdict["success"] else "api_error")
        for name, value in (
            ("TaskEnv", Mock(return_value=self.env)), ("armsmod", self.arm_api),
            ("penv", Mock(platform_name=Mock(return_value="linux"))),
            ("metrics", metrics), ("wf", waterfall), ("Transcript", self.transcript),
            ("run_claude", self.driver), ("run_codex", Mock()),
            ("load_tasks", Mock(return_value=[self.task])),
            ("digest", Mock(return_value={"digest": "fixture"})),
            ("_tool_schema_bytes", Mock(return_value=1)),
            ("call_row", Mock(return_value={"name": "list_windows"})),
        ):
            patcher = patch.object(runner, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        patcher = patch.dict(os.environ, {"CUEVAL_API_RETRIES": "1", "CUEVAL_API_BACKOFF_S": "0"})
        patcher.start()
        self.addCleanup(patcher.stop)

    @staticmethod
    def transcript(error=None):
        return SimpleNamespace(error=error, tool_calls=[] if error else [{"name": "list_windows"}],
                               turns=1, input_tokens=0, output_tokens=0, cost_usd=0,
                               final_text="", meta={}, turn_usage=[])

    def trial(self):
        return runner._run_trial("run", self.out, self.out, {"digest": "fixture"}, {}, {},
                                 "fixture", self.task, 0, 1, "claude", "fixture", None,
                                 False, "linux", 0)

    def test_normal_trial_keeps_success_and_attempts_both_cleanups(self):
        row = self.trial()
        self.assertTrue(row["success"])
        self.assertNotIn("cleanup_errors", row)
        self.env.teardown.assert_called_once_with()
        self.arm_api.restore_policy.assert_called_once_with()

    def test_fixture_failure_preserves_observations_and_restores_policy(self):
        self.env.teardown.side_effect = RuntimeError("fixture teardown failed")
        row = self.trial()
        self.assertFalse(row["success"])
        self.assertEqual(row["fail_cause"], "harness_error")
        self.assertEqual(row["checks"], [{"ok": True}])
        self.assertEqual(row["_calls"], self.tr.tool_calls)
        self.assertEqual(row["cleanup_errors"], [
            {"stage": "fixture_cleanup", "error": "RuntimeError: fixture teardown failed"}])
        self.arm_api.restore_policy.assert_called_once_with()

    def test_restore_failure_is_a_failed_trial(self):
        self.arm_api.restore_policy.side_effect = OSError("fixture restore failed")
        row = self.trial()
        self.assertFalse(row["success"])
        self.assertEqual(row["fail_cause"], "harness_error")
        self.assertEqual(row["cleanup_errors"], [
            {"stage": "policy_restore", "error": "OSError: fixture restore failed"}])
        self.env.teardown.assert_called_once_with()

    def test_both_cleanup_errors_preserve_original_reset_error(self):
        self.env.reset.side_effect = RuntimeError("fixture reset failed")
        self.env.teardown.side_effect = RuntimeError("fixture teardown failed")
        self.arm_api.restore_policy.side_effect = OSError("fixture restore failed")
        row = self.trial()
        self.assertEqual(row["error"], "RuntimeError: fixture reset failed")
        self.assertEqual(row["fail_cause"], "harness_error")
        self.assertEqual([e["stage"] for e in row["cleanup_errors"]],
                         ["fixture_cleanup", "policy_restore"])
        self.driver.assert_not_called()
        self.arm_api.restore_policy.assert_called_once_with()

    def test_run_writes_failure_receipt_before_aborting_remaining_trials(self):
        self.env.teardown.side_effect = RuntimeError("fixture teardown failed")
        with self.assertRaisesRegex(SystemExit, "cleanup failed; evidence saved"):
            runner.run(["fixture"], "claude", "fixture", 2, self.out)
        rows = [json.loads(line) for line in Path(self.out, "results.jsonl").read_text().splitlines()]
        self.assertEqual(len(rows), 1)
        self.assertFalse(rows[0]["success"])
        self.assertEqual(rows[0]["cleanup_errors"][0]["stage"], "fixture_cleanup")
        self.assertEqual(len(Path(self.out, "calls.jsonl").read_text().splitlines()), 1)
        self.env.reset.assert_called_once()
        self.driver.assert_called_once()


if __name__ == "__main__":
    unittest.main()
