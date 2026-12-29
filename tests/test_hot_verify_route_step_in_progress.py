#!/usr/bin/env python3
"""A look's route step that is still running is not a failed step (scripts/cmux-next/hot-verify.py arrive).

cmux#79690 (2026-12-11 and 2026-12-12): the agent-chat route's first step, `cmux workspace new --focus`, answered
`{"error": {"code": "timeout", "data": {"method": "action.run", "not_run": false, "state": "in_progress"}}}`:
action.run replies after about 2 s while the action goes on. arrive() stopped there, the look shot Chief Home, and
ui_shot_check failed the look three times ("the look shot Chief Home ... but the change shows agent-chat"), so the
PR's cmux/ui-proof went red on a look that never reached its screen. A step the app says it is still running is
waited out and the route goes on; a step the app did not run (`not_run: true`) or any other error still stops it.

    python3 tests/test_hot_verify_route_step_in_progress.py
"""
from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
hv = sys.modules.get('hot_verify')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
if hv is None:
    _hv_spec = importlib.util.spec_from_file_location('hot_verify', ROOT / "scripts/cmux-next/hot-verify.py")
    hv = importlib.util.module_from_spec(_hv_spec)
    sys.modules['hot_verify'] = hv
    _hv_spec.loader.exec_module(hv)


def timeout_reply(not_run: bool) -> str:
    return json.dumps({"error": {"code": "timeout", "data": {
        "deadline_ms": 1999, "method": "action.run", "not_run": not_run, "state": "in_progress",
        "waiting_on": ["handler@2", "open#1 new-tab@82", "work@87", "open now: #1"]},
        "message": "action.run did not finish within 2 s"}})


STEPS = [{"cmux": ["workspace", "new", "--focus", "--name", "Agent chat"], "wait": 1.5},
         {"cmux": ["agent", "new-chat", "--cwd", "/tmp"], "wait": 5}]
SIDE = SimpleNamespace(app=lambda: Path("/nonexistent/Copy.app"), env=lambda: {})


class RouteStepInProgress(unittest.TestCase):
    def run_route(self, first: subprocess.CompletedProcess) -> tuple[bool, dict, list]:
        ok = subprocess.CompletedProcess([], 0, stdout="OK\n", stderr="")
        calls = []

        def fake_run(argv, **_kwargs):
            calls.append(argv)
            return first if len(calls) == 1 else ok

        info = {"passes": [], "arrived": False, "note": None}
        with mock.patch.object(hv.subprocess, "run", side_effect=fake_run), mock.patch.object(hv.time, "sleep"):
            got = hv.arrive("before", STEPS, "/tmp/none.sock", SIDE, info)
        return got, info, calls

    def test_a_step_still_in_progress_goes_on_to_the_next(self) -> None:
        first = subprocess.CompletedProcess([], 1, stdout="", stderr=timeout_reply(not_run=False) + "\n")
        got, info, calls = self.run_route(first)
        self.assertTrue(got, info)
        self.assertTrue(info["arrived"])
        self.assertEqual(len(calls), 2, "the route stopped at a step the app was still running")
        self.assertTrue(info["passes"][0]["steps"][0].get("in_progress"))

    def test_an_rpc_step_still_in_progress_goes_on(self) -> None:
        steps = [{"rpc": "action.run", "params": {"id": "newWorkspace"}}, STEPS[1]]
        info = {"passes": [], "arrived": False, "note": None}
        reply = json.loads(timeout_reply(not_run=False))
        done = subprocess.CompletedProcess([], 0, stdout="OK\n", stderr="")
        with mock.patch.object(hv, "rpc", return_value=reply), \
                mock.patch.object(hv.subprocess, "run", return_value=done) as ran, \
                mock.patch.object(hv.time, "sleep"):
            got = hv.arrive("before", steps, "/tmp/none.sock", SIDE, info)
        self.assertTrue(got, info)
        self.assertEqual(ran.call_count, 1)

    def test_a_step_the_app_did_not_run_still_stops_the_route(self) -> None:
        first = subprocess.CompletedProcess([], 1, stdout="", stderr=timeout_reply(not_run=True))
        got, info, calls = self.run_route(first)
        self.assertFalse(got)
        self.assertFalse(info["arrived"])
        self.assertEqual(len(calls), 1)
        self.assertIn("workspace new", info["note"])

    def test_any_other_error_still_stops_the_route(self) -> None:
        first = subprocess.CompletedProcess([], 1, stdout="", stderr="Error: no such workspace action\n")
        got, info, calls = self.run_route(first)
        self.assertFalse(got)
        self.assertEqual(len(calls), 1)



    def test_human_readable_cli_action_timeout_is_still_running(self):
        stderr = (
            "waiting for the cmux app to run agent new-chat (2 s of 45 s)\n"
            "action.run did not finish within 1999 ms\n"
            "idempotency key: mutation_8d302cf4f788c01f36ca2e9f5df226ff\n"
            "The change may still apply. To retry it safely, run the same command with --idempotency-key mutation_8d302cf4f788c01f36ca2e9f5df226ff."
        )
        self.assertTrue(hv.still_running(stderr))
        self.assertFalse(hv.still_running("action.run failed: unknown command"))

if __name__ == "__main__":
    unittest.main()
