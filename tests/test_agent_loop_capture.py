#!/usr/bin/env python3
"""scripts/measure/agent-loop.py takes no screenshot on a screen nobody watches.

Failure class (cmux23 and cmux39, 2026-12-16): the live-apply agent loop's banner read ran `screencapture -x` from the
runner job, macOS charged it to the runner's launcher and left a Screen Recording alert on the unattended Mac, over
every later capture. The read is evidence only, so a CI or fleet run must not shoot at all.
"""
from __future__ import annotations

import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "measure" / "agent-loop.py"


def load():
    spec = importlib.util.spec_from_file_location("agent_loop_under_test", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class AgentLoopCapture(unittest.TestCase):
    def run_on_screen(self, env: dict):
        loop = load()
        calls = []

        def fake_run(argv, *args, **kwargs):
            calls.append(list(argv))
            return subprocess.CompletedProcess(argv, 0, stdout="LIVEAPPLYABC", stderr="")

        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(loop.subprocess, "run", fake_run):
            ocr = Path(tmp) / "ocr"
            ocr.write_text("")
            result = loop.on_screen(ocr, Path(tmp) / "applied.png", "abc")
        return result, calls

    def test_ci_run_never_runs_screencapture(self):
        for name in ("CI", "GITHUB_ACTIONS", "CMUX_CI_JOB_ID"):
            result, calls = self.run_on_screen({name: "1"})
            self.assertIsNone(result, name)
            self.assertFalse(any("screencapture" in c[0] for c in calls), f"{name}: {calls}")

    def test_attended_run_still_shoots(self):
        loop = load()
        with mock.patch.object(loop.smoke, "screenshot_refusal", lambda *a, **k: None):
            self.assertIsNone(loop.capture_refusal({"CMUX_CAPTURE_ATTENDED": "1", "CI": "1"}))
            self.assertIsNone(loop.capture_refusal({}))


if __name__ == "__main__":
    unittest.main()
