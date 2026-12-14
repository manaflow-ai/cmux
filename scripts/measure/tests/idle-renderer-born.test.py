#!/usr/bin/env python3
"""Pure contracts for idle-renderer-born's isolated launch and log query."""

import importlib.util
from datetime import datetime, timedelta, timezone
from pathlib import Path
import unittest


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
        self.assertEqual(idle.log_start_arg(when), "2026-12-14 18:30:45 +0000")
        pacific = timezone(timedelta(hours=-8))
        self.assertEqual(idle.log_start_arg(when.astimezone(pacific)), "2026-12-14 18:30:45 +0000")

    def test_log_predicate_is_limited_to_the_app_process_tree(self):
        predicate = idle.log_process_predicate([901, 7, 901, 18])
        self.assertEqual(predicate, "processID == 7 OR processID == 18 OR processID == 901")
        self.assertNotIn("subsystem", predicate)
        self.assertEqual(idle.log_process_predicate([]), "processID == 0")


if __name__ == "__main__":
    unittest.main()
