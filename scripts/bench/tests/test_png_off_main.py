"""png-off-main: a harness log (synthetic, the harness's own line format) -> one row per arm and pressure."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib.bench import BenchError, Context  # noqa: E402
from benches.png_off_main import BENCH  # noqa: E402

FIXTURES = Path(__file__).resolve().parent / "fixtures" / "png-off-main"


class PNGOffMainTest(unittest.TestCase):
    def test_rows_per_arm_and_pressure(self):
        ctx = Context(bench=BENCH, build={"channel": "sha", "version": None, "sha": "d" * 40}, host_role="fleet",
                      timestamp="2026-11-29T00:00:00Z")
        BENCH.ingest(ctx, FIXTURES / "sample.log")
        rows = {(r["labels"]["arm"], r["labels"]["pressure"]): r for r in ctx.rows}
        self.assertEqual(set(rows), {("before", "idle"), ("after", "idle"), ("before", "warn"), ("after", "warn")})
        self.assertAlmostEqual(rows[("before", "idle")]["value"], 40.10)
        self.assertEqual(rows[("after", "idle")]["n"], 3)
        self.assertTrue(all(r["better"] == "lower" and r["unit"] == "ms" for r in rows.values()))
        self.assertEqual(ctx.host["name"], "Mac16,10")

    def test_not_a_log(self):
        ctx = Context(bench=BENCH, build={"channel": "local"}, host_role="fleet")
        with self.assertRaises(BenchError):
            BENCH.ingest(ctx, Path(__file__))


if __name__ == "__main__":
    unittest.main()
