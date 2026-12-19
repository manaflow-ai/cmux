"""native-120: a native-120-bench.py report -> rows per phase and class; a phase that failed is a note, not a row."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib.bench import BenchError, Context  # noqa: E402
from benchlib.registry import load_all  # noqa: E402
from benches.native_120 import BENCH  # noqa: E402

FIXTURE = BENCH_DIR / "tests" / "fixtures" / "native-120" / "report.json"


def context():
    return Context(bench=BENCH, build={"channel": "sha", "version": None, "sha": "e" * 40}, host_role="fleet",
                   timestamp="2026-12-15T00:00:00Z", args={})


class Native120Test(unittest.TestCase):
    def test_registered(self):
        self.assertIs(load_all()["native-120"], BENCH)

    def test_rows(self):
        ctx = context()
        BENCH.ingest(ctx, FIXTURE)
        rows = {(r["metric"], tuple(sorted(r["labels"].items()))): r for r in ctx.rows}
        sidebar = (("phase", "scroll-sidebar"),)
        self.assertEqual(rows[("frames_over_8_33ms", sidebar)]["value"], 1)
        self.assertEqual(rows[("dropped_120", sidebar)]["value"], 1)
        self.assertEqual(rows[("update_tracking_areas", sidebar)]["value"], 120)
        self.assertEqual(rows[("tracking_area_removes", sidebar)]["value"], 40)
        churn = rows[("class_tracking_churn", (("class", "CmuxNextDesign.PopupRowView"), ("phase", "scroll-sidebar")))]
        self.assertEqual(churn["value"], 140)
        self.assertEqual(rows[("frame_ms", sidebar)]["n"], 4)
        self.assertFalse(any(r["labels"].get("phase") == "scroll-palette" for r in ctx.rows))
        self.assertTrue(any("scroll-palette" in n and "did not open" in n for n in ctx.notes))

    def test_not_a_report(self):
        ctx = context()
        with self.assertRaises(BenchError):
            BENCH.ingest(ctx, BENCH_DIR / "tests" / "test_native_120.py")


if __name__ == "__main__":
    unittest.main()
