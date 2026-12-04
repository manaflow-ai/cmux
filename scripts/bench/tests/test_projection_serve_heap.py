"""projection-serve-heap: a harness log (its own line format) -> a peak and a held row per arm."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib.bench import BenchError, Context  # noqa: E402
from benches.projection_serve_heap import BENCH  # noqa: E402

LOG = """\
2026-12-03T10:00:00Z PROJHEAP {"arm": "before", "sha": "%s", "files": 500000, "entries": 505302, "peak_mb": 1050, \
"held_mb": 318, "full_ms": 8370}
2026-12-03T10:05:00Z PROJHEAP {"arm": "after", "sha": "%s", "files": 500000, "entries": 505302, "peak_mb": 420, \
"held_mb": 120, "full_ms": 7100}
PROJHEAP-HOST Darwin arm64 Mac16,10
""" % ("a" * 40, "b" * 40)


class ProjectionServeHeapTest(unittest.TestCase):
    def test_a_peak_and_a_held_row_per_arm(self):
        ctx = Context(bench=BENCH, build={"channel": "sha", "version": None, "sha": "b" * 40}, host_role="fleet",
                      timestamp="2026-12-03T00:00:00Z")
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "run.log"
            log.write_text(LOG, encoding="utf-8")
            BENCH.ingest(ctx, log)
        rows = {(r["metric"], r["labels"]["arm"]): r for r in ctx.rows}
        self.assertEqual(set(rows), {(m, a) for m in ("peak", "held") for a in ("before", "after")})
        self.assertEqual(rows[("held", "before")]["value"], 318.0)
        self.assertEqual(rows[("peak", "after")]["value"], 420.0)
        self.assertTrue(all(r["better"] == "lower" and r["unit"] == "MB" for r in rows.values()))
        self.assertEqual(ctx.host["name"], "Mac16,10")

    def test_not_a_log(self):
        ctx = Context(bench=BENCH, build={"channel": "local"}, host_role="fleet")
        with self.assertRaises(BenchError):
            BENCH.ingest(ctx, Path(__file__))


if __name__ == "__main__":
    unittest.main()
