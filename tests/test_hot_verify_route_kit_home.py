#!/usr/bin/env python3
"""A kit look's route steps run under the copy's own HOME (scripts/cmux-next/hot-verify.py arrive).

cmux#74932 and about 15 other PRs (2026-12-12): the agent-chat route's first step, `cmux workspace new --focus`,
answered "no cmux session is running at /var/folders/.../T/cmux-...". A kit look launches the copy on capture/home
(prepare_kit_home), and the daemon's socket directory is scoped by HOME (cmux-daemon-launch-core runtime_scope), but
arrive() ran the copy's CLI under the look's own HOME, so it dialed another scope's socket. The look shot Chief Home
and ui_shot_check failed it. arrive() now takes the copy's launch environment.

    python3 tests/test_hot_verify_route_kit_home.py
"""
from __future__ import annotations

import importlib.util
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

STEPS = [{"cmux": ["workspace", "new", "--focus", "--name", "Agent chat"], "wait": 1.5}]
SIDE = SimpleNamespace(app=lambda: Path("/nonexistent/Copy.app"), env=lambda: {"CMUX_SOCKET_PATH": "/tmp/side.sock"})


class RouteKitHome(unittest.TestCase):
    def run_route(self, **kwargs) -> dict:
        ok = subprocess.CompletedProcess([], 0, stdout="OK\n", stderr="")
        info = {"passes": [], "arrived": False, "note": None}
        with mock.patch.object(hv.subprocess, "run", return_value=ok) as ran, mock.patch.object(hv.time, "sleep"):
            self.assertTrue(hv.arrive("before", STEPS, "/tmp/none.sock", SIDE, info, **kwargs), info)
        return ran.call_args.kwargs["env"]

    def test_a_kit_look_runs_the_route_under_the_copy_home(self) -> None:
        launch = {"HOME": "/side/capture/home", "CMUX_SOCKET_PATH": "/tmp/side.sock", "PATH": "/usr/bin"}
        env = self.run_route(env=launch)
        self.assertEqual(env["HOME"], "/side/capture/home", "the route's CLI dialed another HOME's daemon scope")
        self.assertEqual(env, launch)

    def test_a_look_without_a_kit_keeps_the_side_environment(self) -> None:
        with mock.patch.dict(hv.os.environ, {"HOME": "/step/home"}):
            env = self.run_route()
        self.assertEqual(env["HOME"], "/step/home")
        self.assertEqual(env["CMUX_SOCKET_PATH"], "/tmp/side.sock")

    def test_the_look_passes_the_launch_environment_to_both_passes(self) -> None:
        source = (ROOT / "scripts/cmux-next/hot-verify.py").read_text()
        for stage in ("before", "after"):
            self.assertIn(f'arrive("{stage}", route_steps, sock, side, receipt["route"], env=step_env)', source)


if __name__ == "__main__":
    unittest.main()
