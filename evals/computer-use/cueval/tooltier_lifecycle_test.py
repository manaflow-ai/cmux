# SPDX-License-Identifier: MIT
"""Tool-tier lifecycle regressions using owned synthetic fixtures only."""
import json
import tempfile
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

if __package__:
    from . import tooltier
else:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from cueval import tooltier


class ToolTierLifecycleTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.out = self.temp.name
        self.env = Mock()
        self.client = Mock(server_info={"name": "fixture"})
        self.arm = {"id": "fixture", "adapter": "cmux"}
        self.arm_api = Mock()
        self.arm_api.load_arm.return_value = self.arm
        self.arm_api.apply_policy.return_value = {}
        self.case = SimpleNamespace(name="fixture_case", fn=Mock(return_value=(True, "ok")))
        self.spawn = Mock(return_value=self.client)
        for name, value in (("TaskEnv", Mock(return_value=self.env)),
                            ("McpClient", self.spawn), ("armsmod", self.arm_api),
                            ("Ctx", Mock()), ("_cases", lambda: [self.case])):
            patcher = patch.object(tooltier, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def run_case(self):
        rows = tooltier.run("fixture", self.out)
        persisted = [json.loads(line) for line in
                     Path(self.out, "tool-tier.jsonl").read_text().splitlines()]
        self.assertEqual(rows, persisted)
        return rows

    def assert_failure(self, rows, stage):
        self.assertIn(stage, [row["case"] for row in rows if not row["ok"]])

    def test_reset_failure_still_tears_down_partial_fixtures(self):
        self.env.reset.side_effect = RuntimeError("fixture reset failed")
        self.assert_failure(self.run_case(), "fixture_setup")
        self.env.teardown.assert_called_once()
        self.spawn.assert_not_called()

    def test_refused_deny_list_skips_and_runs_the_other_cases(self):
        self.arm_api.apply_policy.side_effect = tooltier.PolicyRefused("cannot deny ['EvalSettings'] on this Mac: userOnly")
        rows = self.run_case()
        by_case = {row["case"]: row for row in rows}
        self.assertIn("userOnly", by_case["policy_setup"]["skipped"])
        self.assertTrue(by_case["fixture_case"]["ok"])
        self.spawn.assert_called_once()
        self.arm_api.restore_policy.assert_called_once()

    def test_a_skipped_case_is_not_scored_as_passed(self):
        self.case.fn.side_effect = tooltier.Skip("needs cmux on a macOS display")
        (row,) = self.run_case()
        self.assertFalse(row["ok"])
        self.assertEqual(row["skipped"], "needs cmux on a macOS display")

    def test_policy_failure_still_tears_down_and_restores(self):
        self.arm_api.apply_policy.side_effect = RuntimeError("fixture policy failed")
        self.assert_failure(self.run_case(), "policy_setup")
        self.env.teardown.assert_called_once()
        self.arm_api.restore_policy.assert_called_once()
        self.spawn.assert_not_called()

    def test_spawn_failure_retains_startup_evidence(self):
        self.spawn.side_effect = OSError("fixture bridge failed")
        self.assert_failure(self.run_case(), "server_starts")
        self.env.teardown.assert_called_once()
        self.arm_api.restore_policy.assert_called_once()
        self.case.fn.assert_not_called()

    def test_initialize_failure_is_reported_and_cleaned_up(self):
        self.client.initialize.side_effect = RuntimeError("fixture initialize failed")
        self.assert_failure(self.run_case(), "server_starts")
        self.client.close.assert_called_once()
        self.env.teardown.assert_called_once()
        self.case.fn.assert_not_called()

    def test_cleanup_failures_do_not_skip_remaining_cleanup_or_evidence(self):
        self.client.close.side_effect = RuntimeError("fixture close failed")
        self.env.teardown.side_effect = RuntimeError("fixture teardown failed")
        self.arm_api.restore_policy.side_effect = RuntimeError("fixture restore failed")
        rows = self.run_case()
        self.assertTrue(rows[0]["ok"])
        for stage in ("server_cleanup", "fixture_cleanup", "policy_restore"):
            self.assert_failure(rows, stage)
        self.client.close.assert_called_once()
        self.env.teardown.assert_called_once()
        self.arm_api.restore_policy.assert_called_once()

    def test_normal_run_has_only_registered_cases(self):
        rows = self.run_case()
        self.assertEqual([row["case"] for row in rows], ["fixture_case"])
        self.assertTrue(rows[0]["ok"])
        self.client.close.assert_called_once()
        self.env.teardown.assert_called_once()


if __name__ == "__main__":
    unittest.main()
