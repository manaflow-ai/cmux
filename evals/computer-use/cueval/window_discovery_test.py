# SPDX-License-Identifier: MIT
"""Bounded fixture readiness polling, without a desktop or real sleeps."""
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

if __package__:
    from . import platform_env as penv
else:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from cueval import platform_env as penv


class Clock:
    def __init__(self):
        self.now = 0.0
        self.sleeps = []

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.now += seconds


class WindowDiscoveryTests(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.handle = {"app_id": "fixture", "windows_before": {"old"}}
        for name, value in (("monotonic", self.clock.monotonic), ("sleep", self.clock.sleep)):
            patcher = patch.object(penv.time, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def test_slow_probe_uses_remaining_budget(self):
        def probe(tool, args, timeout=20):
            self.clock.now += timeout
            return None

        with patch.object(penv, "cu_call", side_effect=probe) as call:
            self.assertEqual(penv.mac_new_windows(self.handle, timeout=0.75), [])
        call.assert_called_once_with("list_windows", {"app_id": "fixture"}, timeout=0.75)
        self.assertEqual(self.clock.now, 0.75)
        self.assertEqual(self.clock.sleeps, [])

    def test_poll_sleep_is_capped_and_no_probe_starts_at_deadline(self):
        with patch.object(penv, "cu_call", return_value={}) as call:
            self.assertEqual(penv.mac_new_windows(self.handle, timeout=0.125), [])
        call.assert_called_once_with("list_windows", {"app_id": "fixture"}, timeout=0.125)
        self.assertEqual(self.clock.sleeps, [0.125])
        self.assertEqual(self.clock.now, 0.125)

    def test_expired_budget_skips_probe(self):
        with patch.object(penv, "cu_call", return_value={}) as call:
            self.assertEqual(penv.mac_new_windows(self.handle, timeout=0), [])
        call.assert_not_called()
        self.assertEqual(self.clock.sleeps, [])

    def test_success_still_filters_existing_and_unrelated_windows(self):
        new = {"app_id": "fixture", "window_id": "new"}
        windows = [{"app_id": "fixture", "window_id": "old"},
                   {"app_id": "other", "window_id": "other"}, new]
        with patch.object(penv, "cu_call", return_value={"windows": windows}):
            self.assertEqual(penv.mac_new_windows(self.handle), [new])
        self.assertEqual(self.clock.sleeps, [])

    def test_long_budget_preserves_per_probe_cap(self):
        def probe(tool, args, timeout=20):
            self.clock.now += timeout
            return None

        with patch.object(penv, "cu_call", side_effect=probe) as call:
            self.assertEqual(penv.mac_new_windows(self.handle, timeout=22), [])
        self.assertEqual([c.kwargs["timeout"] for c in call.call_args_list], [20.0, 1.75])
        self.assertEqual(self.clock.sleeps, [0.25])
        self.assertEqual(self.clock.now, 22)


if __name__ == "__main__":
    unittest.main()
