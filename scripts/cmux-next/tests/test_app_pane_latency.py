#!/usr/bin/env python3
"""app-pane-latency.py's pure parts: the state row it reads, how runs merge, and its rows."""
import importlib.util
import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("app_pane_latency", os.path.join(HERE, "..", "app-pane-latency.py"))
apl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(apl)


class AppPaneLatencyTests(unittest.TestCase):
    def test_state_row_matches_key_or_store_id(self):
        state = {"tabs": [{"tab": "a", "store_tab": "s1"}, {"tab": "b", "store_tab": "s2"}]}
        self.assertEqual(apl.state_row(state, "b")["store_tab"], "s2")
        self.assertEqual(apl.state_row(state, "s1")["tab"], "a")
        self.assertIsNone(apl.state_row(state, "c"))
        self.assertIsNone(apl.state_row(None, "a"))

    def test_merge_runs_takes_medians_and_skips_empty(self):
        runs = [{"glass_ms": {"count": 120, "p50": 8.0, "p95": 12.0}}, {"glass_ms": None},
                {"glass_ms": {"count": 100, "p50": 10.0, "p95": 16.0}}, {"glass_ms": {"count": 90, "p50": 9.0, "p95": 14.0}}]
        self.assertEqual(apl.merge_runs(runs, "glass_ms"), {"runs": 3, "p50": 9.0, "p95": 14.0, "count": 310})
        self.assertIsNone(apl.merge_runs([{"error": "x"}], "glass_ms"))

    def test_rows_name_each_presenter_and_surface(self):
        report = {"present": {"presenters": {"metal": {"glass_ms": {"p50": 9.0, "p95": 14.0, "count": 310}},
                                             "displayLinked": {"glass_ms": None}}},
                  "keypress": {"surfaces": {"bare": {"p50_ms": 12.5, "p95_ms": 16.0, "count": 60},
                                            "pane.metal": {"error": "no_response"}}}}
        names = [r["name"] for r in apl.rows_for(report)]
        self.assertEqual(names, ["app_pane.present.metal.glass_ms", "app_pane.keypress.bare_ms"])
        self.assertTrue(all(r["budget"] is None for r in apl.rows_for(report)))


if __name__ == "__main__":
    sys.exit(unittest.main())
