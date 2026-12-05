"""Chief start imports keep routes/harnesses apart and never fill missing TTFT with turn time."""
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "bench"))
from benchlib.bench import BenchError, Context
from benches.chief_startup import BENCH


class ChiefStartupImport(unittest.TestCase):
    def ingest(self, rows):
        ctx = Context(bench=BENCH, build={"channel": "local"}, host_role="anywhere")
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "run.jsonl"
            path.write_text("\n".join(json.dumps(r) for r in rows))
            BENCH.ingest(ctx, path)
        return ctx.rows

    def test_separate_paths_harnesses_and_missing_samples(self):
        rows = [dict(path="chief", run=0, harness="antigravity", new_ms=10, ttft_ms=20,
                     first_text_ms=None, turn_ms=100),
                dict(path="composer", run=0, harness="antigravity", new_ms=5, ttft_ms=15,
                     first_text_ms=50, turn_ms=200),
                dict(path="chief", run=0, harness="claude", error="timeout")]
        got = self.ingest(rows)
        select = lambda path, h: {r["metric"]: r for r in got
                                  if r["labels"]["path"] == path and r["labels"]["harness"] == h}
        chief = select("chief", "antigravity")
        self.assertEqual(chief["ttft_ms"]["value"], 20)
        self.assertEqual(chief["missing_text"]["value"], 1)
        self.assertNotIn("first_text_ms", chief)
        self.assertEqual(select("composer", "antigravity")["first_text_ms"]["value"], 50)
        self.assertEqual(select("chief", "claude")["failed_runs"]["value"], 1)
        self.assertNotIn("ttft_ms", select("chief", "claude"))

    def test_summary_only_is_not_raw_evidence(self):
        with self.assertRaises(BenchError):
            self.ingest([{"summary": {"path": "chief", "runs": 3}}])


if __name__ == "__main__":
    unittest.main()
