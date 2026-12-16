#!/usr/bin/env python3
"""hot-verify run_steps: an action the app took and is still running is a taken step, not a failed one.

Run: python3 -m unittest scripts/cmux-next/tests/test_look_run_steps.py
"""
from __future__ import annotations

import importlib.util
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

HERE = Path(__file__).resolve().parent
hv = sys.modules.get('hot_verify')  # one module object per file (tests/test_script_module_loads.py)
if hv is None:
    _spec = importlib.util.spec_from_file_location('hot_verify', HERE.parent / "hot-verify.py")
    hv = importlib.util.module_from_spec(_spec)
    sys.modules['hot_verify'] = hv
    _spec.loader.exec_module(hv)

# What action.run said for the default walk's Settings on cmux#85486's look (2026-12-16).
IN_PROGRESS = {"error": {"code": "timeout", "data": {"deadline_ms": 1999, "method": "action.run", "not_run": False,
                                                     "state": "in_progress", "waiting_on": ["handler@146"]},
                         "message": "action.run did not finish within 1999 ms"}}
NOT_RUN = {"error": {"code": "timeout", "data": {"deadline_ms": 1999, "method": "action.run", "not_run": True,
                                                 "state": "queued"}, "message": "action.run did not finish"}}


class RunStepsInProgress(unittest.TestCase):
    def walk(self, answer):
        slept = []
        with tempfile.TemporaryDirectory() as tmp, \
                unittest.mock.patch.object(hv, "rpc", return_value=answer), \
                unittest.mock.patch.object(hv.time, "sleep", side_effect=slept.append):
            steps = hv.run_steps([{"action": "openSettings", "name": "Settings"}], 1, "/nonexistent.sock",
                                 Path(tmp), Path(tmp), lambda pid, path: "fake")
        return steps[0], slept

    def test_an_in_progress_action_is_taken_and_waited_out(self):
        step, slept = self.walk(IN_PROGRESS)
        self.assertTrue(step["ok"])
        self.assertTrue(step["in_progress"])
        self.assertIn("in_progress", step["answer"])
        self.assertEqual(slept, [hv.IN_PROGRESS_SETTLE])

    def test_an_action_the_app_never_ran_still_fails(self):
        step, slept = self.walk(NOT_RUN)
        self.assertFalse(step["ok"])
        self.assertNotIn("in_progress", step)
        self.assertEqual(slept, [])

    def test_a_plain_error_still_fails(self):
        step, _ = self.walk({"error": {"code": "unknown_action", "message": "no such action"}})
        self.assertFalse(step["ok"])

    def test_the_default_walk_settings_step_is_an_action(self):
        self.assertIn({"action": "openSettings", "name": "Settings"}, hv.DEFAULT_WALK)


if __name__ == "__main__":
    unittest.main()
