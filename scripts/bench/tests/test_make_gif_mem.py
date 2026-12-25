"""make-gif-mem: a harness log (synthetic, the harness's own line format) -> footprint, rss, time, size, frames."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib.bench import BenchError, Context  # noqa: E402
from benches.make_gif_mem import BENCH  # noqa: E402

LOG = """make-gif-mem: clip 60s, 1234567 bytes
make-gif-peak-footprint-bytes 4294967296
make-gif-max-rss-bytes 2147483648
make-gif-seconds 41
make-gif-gif-bytes 10485760
make-gif-mem: frames=3000 delay=0.02 loop=0 size=720x450 last_frame_decodes=true gif_seconds=60.00 clip_seconds=60.00 last_frame_mean_abs_diff=2.55
make-gif-mem[partial]: frames=40 delay=2 loop=0 size=720x450 last_frame_decodes=true gif_seconds=4.00 clip_seconds=4.00 last_frame_mean_abs_diff=9.99
"""


class MakeGifMemTest(unittest.TestCase):
    def ctx(self):
        return Context(bench=BENCH, build={"channel": "sha", "version": None, "sha": "d" * 40}, host_role="fleet",
                       timestamp="2026-12-16T00:00:00Z")

    def test_rows(self):
        ctx = self.ctx()
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "log"
            p.write_text(LOG)
            BENCH.ingest(ctx, p)
        rows = {r["metric"] if "metric" in r else r["name"]: r for r in ctx.rows}
        self.assertAlmostEqual(rows["peak_footprint"]["value"], 4096.0)
        self.assertAlmostEqual(rows["max_rss"]["value"], 2048.0)
        self.assertEqual(rows["seconds"]["value"], 41)
        self.assertAlmostEqual(rows["gif_size"]["value"], 10.0)
        self.assertEqual(rows["frames"]["value"], 3000)
        self.assertEqual(rows["frames"]["better"], "none")
        self.assertAlmostEqual(rows["last_frame_diff"]["value"], 1.0)  # the main clip's line, not a [CASE] line
        self.assertEqual(rows["last_frame_diff"]["unit"], "%")

    def test_no_read_back_is_an_error(self):
        ctx = self.ctx()
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "log"
            p.write_text("make-gif-peak-footprint-bytes 1\n")
            with self.assertRaises(BenchError):
                BENCH.ingest(ctx, p)


if __name__ == "__main__":
    unittest.main()
