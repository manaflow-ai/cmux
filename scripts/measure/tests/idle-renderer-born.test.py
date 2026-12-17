#!/usr/bin/env python3
"""Contracts for idle-renderer-born's isolated launch, sampling and log query."""

import importlib.util
import json
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock


HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("idle_renderer_born", HERE.parent / "idle-renderer-born.py")
idle = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(idle)


class LaunchIsolation(unittest.TestCase):
    def test_update_policy_uses_current_keys_and_disables_install_on_quit(self):
        self.assertEqual(idle.update_policy(), {"updates": {"automatic": "off", "installOnQuit": False}})
        self.assertNotIn("checkAutomatically", idle.update_policy()["updates"])
        self.assertNotIn("downloadAutomatically", idle.update_policy()["updates"])

    def test_environment_forces_update_disable(self):
        env = idle.launch_environment("/run/home", "/run/tmp", "/run/cmux.json", user="bench")
        self.assertEqual(env["CMUX_NEXT_CONFIG_FILE"], "/run/cmux.json")
        self.assertEqual(env["CMUX_DISABLE_AUTO_UPDATE"], "1")
        self.assertEqual(env["USER"], "bench")


class LogQuery(unittest.TestCase):
    def test_start_keeps_utc_offset_for_log_show(self):
        when = datetime(2026, 12, 14, 18, 30, 45, 123456, tzinfo=timezone.utc)
        self.assertEqual(idle.log_start_arg(when), "2026-12-14 18:30:45+0000")
        pacific = timezone(timedelta(hours=-8))
        self.assertEqual(idle.log_start_arg(when.astimezone(pacific)), "2026-12-14 18:30:45+0000")

    def test_log_predicate_is_limited_to_the_app_process_tree(self):
        predicate = idle.log_process_predicate([901, 7, 901, 18])
        self.assertEqual(predicate, "processID == 7 OR processID == 18 OR processID == 901")
        self.assertNotIn("subsystem", predicate)
        self.assertEqual(idle.log_process_predicate([]), "processID == -1")


class SampleValidity(unittest.TestCase):
    def measure(self, lifetime, soak=4, reuse_after_log=False, reuse_during_run=False):
        # The clock advances only at the probe's sleeps. No real app or processes are touched.
        now = 0.0
        app = {123: (1, 1024, "/Bench.app/Contents/MacOS/Bench")}

        def advance(seconds):
            nonlocal now
            now += seconds

        def snapshot(pid):
            if pid == 1:
                return app if launch.called else {}
            if (reuse_during_run and now >= lifetime) or (
                    reuse_after_log and any(c.args[0][0] == "log" for c in launch.call_args_list)):
                return {123: (1, 1024, "/Different.app/Contents/MacOS/Different")}
            return app if now < lifetime else {}

        with tempfile.TemporaryDirectory() as out, \
                mock.patch.object(idle, "time") as clock, \
                mock.patch.object(idle, "tree", side_effect=snapshot), \
                mock.patch.object(idle, "footprints", return_value={}), \
                mock.patch.object(idle.subprocess, "run") as launch, \
                mock.patch.object(sys, "argv", ["probe", "--app", "/Bench.app", "--soak", str(soak), "--out", out]):
            clock.monotonic.side_effect = lambda: now
            clock.sleep.side_effect = advance
            result = idle.main()
            data = json.loads((Path(out) / "result.json").read_text())
            signalled = any(call.args[0][0] == "kill" for call in launch.call_args_list)
            return result, data, signalled

    def test_invalid_durations_rejected_before_launch(self):
        for flag, value in [("--soak", "nan"), ("--soak", "inf"), ("--poll", "nan"), ("--poll", "0")]:
            with self.subTest(flag=flag, value=value), mock.patch.object(idle, "tree") as tree, \
                    mock.patch.object(sys, "argv", ["probe", "--app", "/Bench.app", flag, value]), \
                    mock.patch.object(sys, "stderr"), self.assertRaises(SystemExit) as exc:
                idle.main()
            self.assertEqual(exc.exception.code, 2)
            tree.assert_not_called()

    def test_reused_pid_during_sampling_is_an_exit(self):
        result, data, signalled = self.measure(lifetime=1, reuse_during_run=True)
        self.assertEqual(result, 1)
        self.assertEqual(data["events"][-1]["event"], "app-gone")
        self.assertFalse(signalled)

    def test_lost_app_fails_with_partial_report(self):
        result, data, signalled = self.measure(lifetime=1)
        self.assertEqual(len(data["samples"]), 1)
        self.assertEqual(data["events"][-1]["event"], "app-gone")
        self.assertEqual(result, 1)
        self.assertFalse(signalled)

    def test_exit_during_final_poll_fails(self):
        result, data, signalled = self.measure(lifetime=3)
        self.assertEqual(len(data["samples"]), 2)
        self.assertEqual(result, 1)
        self.assertEqual(data["events"][-1]["event"], "app-gone")
        self.assertFalse(signalled)

    def test_empty_run_fails(self):
        result, data, signalled = self.measure(lifetime=10, soak=0)
        self.assertEqual(data["samples"], [])
        self.assertEqual(result, 1)
        self.assertTrue(signalled)

    def test_live_app_without_new_renderers_succeeds(self):
        result, data, signalled = self.measure(lifetime=10)
        self.assertEqual(len(data["samples"]), 2)
        self.assertEqual(data["events"], [])
        self.assertEqual(result, 0)
        self.assertTrue(signalled)

    def test_reused_pid_after_measurement_is_not_signalled(self):
        result, _, signalled = self.measure(lifetime=10, reuse_after_log=True)
        self.assertEqual(result, 0)
        self.assertFalse(signalled)


if __name__ == "__main__":
    unittest.main()
