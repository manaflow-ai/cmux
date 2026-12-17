#!/usr/bin/env python3
"""side_window.choose: a title is a hint, a hidden or oddly titled window still gets its shot.

    python3 -m unittest scripts/cmux-next/tests/test_side_window.py
"""
import importlib.util
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "side_window.py"
spec = importlib.util.spec_from_file_location("side_window_under_test", SCRIPT)
sw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sw)

MAIN = {"id": 7, "kind": "main", "title": "my workspace", "visible": True, "key": True}
SHEET = {"id": 8, "kind": "sheet", "title": "Settings", "visible": True}
PARKED = {"id": 9, "kind": "main", "title": "parked", "visible": False}


class Choose(unittest.TestCase):
    def test_a_title_that_matches_still_picks_it(self):
        self.assertEqual(sw.choose([MAIN, SHEET], "settings", None, None), [SHEET])

    def test_a_title_that_is_the_app_name_falls_back_to_the_visible_windows(self):
        # before: [] -> "no visible window matches" although a window was on screen
        self.assertEqual(sw.choose([MAIN], "cmux warm a", None, None), [MAIN])

    def test_a_parked_hidden_window_still_gets_its_shot(self):
        self.assertEqual(sw.choose([PARKED], "cmux warm a", None, None), [PARKED])

    def test_an_id_that_is_absent_matches_nothing(self):
        self.assertEqual(sw.choose([MAIN], None, None, 99), [])


if __name__ == "__main__":
    unittest.main()
