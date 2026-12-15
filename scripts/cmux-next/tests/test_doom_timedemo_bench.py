"""doom-timedemo-bench.py's pure parts: Doom's timedemo line and the report rows.
Run: python3 -I scripts/cmux-next/tests/test_doom_timedemo_bench.py (not a CI job)."""
import importlib.util
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("doom_timedemo_bench", os.path.join(HERE, "..", "doom-timedemo-bench.py"))
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


class ParseTimed(unittest.TestCase):
    def test_doom_line(self):
        got = bench.parse_timed("I_Error: timed 7117 gametics in 89 realtics (2798.876404 fps)\n")
        self.assertEqual(got, {"gametics": 7117, "realtics": 89, "fps": 2798.9})

    def test_no_line_or_zero_realtics(self):
        self.assertIsNone(bench.parse_timed("R_Init: Init DOOM refresh daemon"))
        self.assertIsNone(bench.parse_timed("timed 10 gametics in 0 realtics"))
        self.assertIsNone(bench.parse_timed(None))


class Rows(unittest.TestCase):
    def test_one_row_per_surface_with_a_number(self):
        report = {"headless": {"runs": [{"fps": 1}, {"fps": 3}], "median_fps": 2.0},
                  "terminal": {"runs": [], "median_fps": None}}
        rows = bench.rows_for(report)
        self.assertEqual([r["name"] for r in rows], ["doom.timedemo.headless_fps"])
        self.assertEqual(rows[0]["p50"], 2.0)
        self.assertEqual(rows[0]["unit"], "frames/s")

    def test_median(self):
        self.assertEqual(bench.median_fps([{"fps": 10}, {"fps": 30}, {"fps": 20}, {"error": "x"}]), 20)
        self.assertIsNone(bench.median_fps([]))


if __name__ == "__main__":
    unittest.main()
