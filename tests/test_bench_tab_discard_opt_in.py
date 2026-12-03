#!/usr/bin/env python3
"""bench_tab_discard.py --expect-discard opts the app in to discards.

An unset `browser.hibernation` never discards a hidden page on its own, at any memory pressure (#25791,
`BrowserHibernationSetting.discardsAutomatically`). The bench launched the app with it unset and then
expected every plain tab discarded under critical pressure, so `--expect-discard` failed on every build
(`discarded_plain=0/1`, `PERF-TAB-DISCARD-VERDICT FAIL 1:plain_not_discarded,1:wake_url`). The run's
cmux.json now sets `"hibernation": "moderate"` for --expect-discard, leaves it unset without it, and a
`browser.hibernation` in --config still wins.

    python3 tests/test_bench_tab_discard_opt_in.py
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/cmux-next/bench_tab_discard.py"
sys.path.insert(0, str(SCRIPT.parent))
import bench_tab_discard as bench  # noqa: E402  (macos_libs stands in for libproc off a Mac)


class ExpectDiscardOptsIn(unittest.TestCase):
    def test_expect_discard_sets_hibernation(self):
        config = bench.app_config({}, expect_discard=True)
        self.assertEqual(config["browser"], {"keepNeighborTabsAwake": 0, "hibernation": "moderate"})

    def test_default_run_leaves_hibernation_unset(self):
        config = bench.app_config({}, expect_discard=False)
        self.assertEqual(config["browser"], {"keepNeighborTabsAwake": 0})

    def test_config_hibernation_wins(self):
        config = bench.app_config({"browser": {"hibernation": "aggressive", "freezeHiddenTabs": "off"}},
                                  expect_discard=True)
        self.assertEqual(config["browser"], {"keepNeighborTabsAwake": 0, "hibernation": "aggressive",
                                             "freezeHiddenTabs": "off"})

    def test_other_settings_merge_beside_the_opt_in(self):
        config = bench.app_config({"terminal": {"fontSize": 13}}, expect_discard=True)
        self.assertEqual(config["browser"]["hibernation"], "moderate")
        self.assertEqual(config["terminal"], {"fontSize": 13})


if __name__ == "__main__":
    unittest.main()
