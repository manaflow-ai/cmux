#!/usr/bin/env python3
"""Detector: a non-tip feat-cmux-next re-run tests the daemon once the channel stalls.

2026-12-08/09: every tree's publisher was a re-run that skipped the daemon
tests, so the feat-cmux-next channel sat on 50f2741973ba for a day.
"""

from __future__ import annotations

import datetime as dt
import importlib.util
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("policy", ROOT / "scripts/ci/cmux_tui_rerun_daemon_policy.py")
policy = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(policy)
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
NOW = dt.datetime(2026, 12, 9, 18, 30, tzinfo=dt.timezone.utc)


def channel(committed_at):
    return lambda: {"commit": "50f2741973bad7e6267a63a50b5329e0f02a040e", "committed_at": committed_at}


class DecideTest(unittest.TestCase):
    def test_day_old_channel_tests(self):
        verdict, reason = policy.decide(120, read=channel("2026-12-08T11:03:40Z"), now=NOW)
        self.assertEqual(verdict, "test")
        self.assertIn("50f2741973ba", reason)

    def test_fresh_channel_skips(self):
        verdict, _ = policy.decide(120, read=channel("2026-12-09T17:45:00Z"), now=NOW)
        self.assertEqual(verdict, "skip")

    def test_epoch_committed_at(self):
        old = (NOW - dt.timedelta(minutes=121)).timestamp()
        self.assertEqual(policy.decide(120, read=channel(old), now=NOW)[0], "test")

    def test_unreadable_channel_tests(self):
        def boom():
            raise OSError("403")
        self.assertEqual(policy.decide(120, read=boom, now=NOW)[0], "test")
        self.assertEqual(policy.decide(120, read=channel(""), now=NOW)[0], "test")

    def test_zero_turns_it_off(self):
        self.assertEqual(policy.decide(0, read=channel("2026-12-08T11:03:40Z"), now=NOW)[0], "skip")


class WorkflowTest(unittest.TestCase):
    def test_rerun_skip_consults_the_channel(self):
        text = WORKFLOW.read_text()
        if "cmux_tui_rerun_daemon_policy.py" not in text:
            self.skipTest("the cmux workflow does not call the policy yet (cmux#78722 lands it)")
        step = text[text.index("id: daemon-policy"):]
        step = step[: step.index("daemon_tests=$daemon_tests")]
        self.assertIn("cmux_tui_rerun_daemon_policy.py", step)
        self.assertIn('"$rerun_verdict" != test', step)
        self.assertIn("|| echo test", step)

    def test_script_is_in_every_preflight_sparse_checkout(self):
        text = WORKFLOW.read_text()
        if "cmux_tui_rerun_daemon_policy.py" not in text:
            self.skipTest("the cmux workflow does not call the policy yet (cmux#78722 lands it)")
        self.assertEqual(text.count("            scripts/ci/cmux_tui_rerun_daemon_policy.py\n"), 3)
        self.assertNotIn("scripts/ci/cmux_tui_publisher_testing.py\n            scripts/ci/nightly_tree_source.py\n            scripts/ci/job_input_fingerprint.py", text)


if __name__ == "__main__":
    unittest.main()
