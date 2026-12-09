"""overload-duress registration and report ingest."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib.bench import BenchError, Context  # noqa: E402
from benches.overload_duress import BENCH  # noqa: E402


def ctx() -> Context:
    return Context(bench=BENCH, build={"channel": "other", "version": None, "sha": None},
                   host_role="anywhere", host={"name": "t", "role": "anywhere", "os": "Linux", "chip": "x86_64"})


class OverloadDuressTest(unittest.TestCase):
    def test_rows_per_case(self):
        report = {"host": "h", "version": "acpmux 1", "delays_ms": "1000", "cases": [
            {"case": "pool", "n": 3, "resumed_pct": 100.0, "stranded": 0, "resume_max_s": 1.0},
            {"case": "daemon", "n": 3, "resumed_pct": 66.7, "stranded": 1, "resume_max_s": None}]}
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "r.json"
            p.write_text(json.dumps(report))
            c = ctx()
            BENCH.ingest(c, p)
        got = {(r["metric"], r["labels"]["case"]): r["value"] for r in c.rows}
        self.assertEqual(got[("resumed_pct", "pool")], 100.0)
        self.assertEqual(got[("stranded", "daemon")], 1)
        self.assertNotIn(("resume_max", "daemon"), got)

    def test_empty_report_refused(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "r.json"
            p.write_text(json.dumps({"cases": []}))
            with self.assertRaises(BenchError):
                BENCH.ingest(ctx(), p)


if __name__ == "__main__":
    unittest.main()
