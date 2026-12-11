"""Import contract for the warm-build-duress report."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from benchlib.bench import BenchError, Context  # noqa: E402
from benches.warm_build_duress import BENCH  # noqa: E402


def context() -> Context:
    return Context(bench=BENCH, build={"channel": "sha", "version": None, "sha": "a" * 40}, host_role="fleet")


REPORT = {
    "schema": "warm-build-duress/v1", "host": "warm-host", "profile": "warm-debug",
    "build": {"attempted": True, "ok": True, "s": 12.5, "failure": None},
    "modes": [
        {"mode": "live", "profile": "warm-debug", "helper_failures": 1, "offline_turn_errors": 0, "stranded": 0,
         "helper_start_ms": {"p50": 2.0, "p95": 4.0, "n": 8}, "turn_ms": {"p50": 3.0, "p95": 5.0, "n": 8},
         "failure_behavior": "helper failures are recorded; later turns continue"},
        {"mode": "offline", "profile": "warm-debug", "helper_failures": 0, "offline_turn_errors": 8, "stranded": 0,
         "helper_start_ms": {"p50": 2.1, "p95": 4.1, "n": 8}, "turn_ms": {"p50": 2.2, "p95": 4.2, "n": 8},
         "failure_behavior": "offline turns fail fast and release their session; no turns stranded"},
    ],
}


class WarmBuildDuressImportTest(unittest.TestCase):
    def test_rows_keep_mode_and_percentiles(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "report.json"
            path.write_text(json.dumps(REPORT), encoding="utf-8")
            ctx = context()
            BENCH.ingest(ctx, path)
        starts = {(row["metric"], row["labels"]["mode"]): row for row in ctx.rows if row["metric"] == "helper_start_ms"}
        self.assertEqual(starts[("helper_start_ms", "offline")]["p95"], 4.1)
        self.assertEqual(starts[("helper_start_ms", "live")]["value"], 2.0)
        stranded = {(row["labels"]["mode"]): row["value"] for row in ctx.rows if row["metric"] == "stranded"}
        self.assertEqual(stranded, {"live": 0.0, "offline": 0.0})
        self.assertTrue(any("fail fast" in note for note in ctx.notes))

    def test_invalid_report_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "report.json"
            path.write_text(json.dumps({"schema": "wrong", "modes": []}), encoding="utf-8")
            with self.assertRaises(BenchError):
                BENCH.ingest(context(), path)


if __name__ == "__main__":
    unittest.main()
