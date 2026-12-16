#!/usr/bin/env python3
"""Routed SDK/frontend checks share an install without racing npm ci.

The SDK installs in cmux-tui/bindings/typescript. The frontend installs and
builds in that same directory before checking itself. npm ci removes an
existing node_modules tree, so the two checks need one ordered group.
"""
from __future__ import annotations

import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import cmux_next_fast_gates as gates  # noqa: E402

SDK = "cmux-tui-bindings-ts"
FRONTEND = "cmux-tui-frontends-web"


class SharedBindingsInstall(unittest.TestCase):
    def test_shared_pair_is_ordered_and_independent_check_can_overlap(self):
        sdk_started = threading.Event()
        independent_started = threading.Event()
        sdk_done = threading.Event()
        calls = []

        def check(root, name, *, bindings_prepared=False):
            calls.append((name, bindings_prepared))
            if name == SDK:
                sdk_started.set()
                self.assertTrue(independent_started.wait(5))
                sdk_done.set()
            elif name == FRONTEND:
                self.assertTrue(sdk_done.is_set())
                self.assertTrue(bindings_prepared)
            else:
                self.assertTrue(sdk_started.wait(5))
                independent_started.set()
            return 0, "", 0.0

        with mock.patch.object(gates, "ts_typecheck", side_effect=check):
            results = gates.ts_typecheck_many(ROOT, [FRONTEND, "mux", SDK, FRONTEND])
        self.assertEqual(set(results), {SDK, FRONTEND, "mux"})
        self.assertEqual(calls.count((SDK, False)), 1)
        self.assertEqual(calls.count((FRONTEND, True)), 1)

    def test_failed_sdk_and_frontend_only_keep_full_setup(self):
        def check(root, name, *, bindings_prepared=False):
            self.assertFalse(bindings_prepared)
            return (1, "SDK failed", 0.0) if name == SDK else (0, "", 0.0)

        with mock.patch.object(gates, "ts_typecheck", side_effect=check) as run:
            results = gates.ts_typecheck_many(ROOT, [SDK, FRONTEND])
            self.assertEqual(results[SDK][0], 1)
            self.assertEqual(results[FRONTEND][0], 0)
            self.assertEqual(run.call_count, 2)
            gates.ts_typecheck_many(ROOT, [FRONTEND])
            self.assertEqual(run.call_count, 3)

    def test_reuse_skips_only_sdk_install_and_retains_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frontend = root / gates.TS_WORKSPACES[FRONTEND][0]
            frontend.mkdir(parents=True)
            (frontend / "package.json").write_text("{}", encoding="utf-8")
            with mock.patch.object(gates, "run_ts_command", return_value=(0, "")) as run:
                gates.ts_typecheck(root, FRONTEND, bindings_prepared=True)
                reused = run.call_args.args[1]
                gates.ts_typecheck(root, FRONTEND)
                normal = run.call_args.args[1]
            self.assertIn("cd ../../bindings/typescript && npm run build", reused)
            self.assertNotIn("cd ../../bindings/typescript && npm ci", reused)
            self.assertIn("cd ../../bindings/typescript && npm ci", normal)
            self.assertIn("( npm ci --no-audit --no-fund ) && npm run typecheck", reused)
            self.assertIn("( npm ci --no-audit --no-fund ) && npm run typecheck", normal)


class TypecheckProcessLifetime(unittest.TestCase):
    def test_normal_exit_preserves_combined_output_and_exit_code(self):
        with tempfile.TemporaryDirectory() as tmp:
            code, out = gates.run_ts_command(Path(tmp), "printf out; printf err >&2; exit 7", 10)
        self.assertEqual((code, out), (7, "outerr"))

    def test_timeout_stops_the_new_process_group(self):
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(gates.subprocess, "Popen") as launch, \
                    mock.patch.object(gates, "stop_gate") as stop:
                process = launch.return_value
                process.wait.side_effect = subprocess.TimeoutExpired("fixture", 3)
                code, out = gates.run_ts_command(Path(tmp), "fixture", 3)
                self.assertTrue(launch.call_args.kwargs["start_new_session"])
                self.assertEqual(launch.call_args.kwargs["stdin"], subprocess.DEVNULL)
                process.wait.assert_called_once_with(timeout=3)
                stop.assert_called_once_with(process)
        self.assertEqual(code, 124)
        self.assertIn("stopped after 3 s", out)


if __name__ == "__main__":
    unittest.main()
