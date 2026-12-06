"""Import a sanitized real stall receipt; invalid or mismatched proof never records rows."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from benchlib.bench import BenchError, Context
from benches.git_http_stall import BENCH


class GitHttpStallTest(unittest.TestCase):
    def setUp(self):
        self.fixture = Path(__file__).parent / "fixtures/git-http-stall/abort.json"
        self.data = json.loads(self.fixture.read_text(encoding="utf-8"))

    def ingest(self, data, sha=None):
        ctx = Context(bench=BENCH, build={"channel": "sha", "sha": sha or data["source_sha"]},
                      host_role="anywhere")
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "receipt.json"
            path.write_text(json.dumps(data), encoding="utf-8")
            BENCH.ingest(ctx, path)
        return ctx.rows

    def test_import_real_abort_duration(self):
        rows = self.ingest(self.data)
        self.assertEqual(len(rows), 1)
        self.assertAlmostEqual(rows[0]["value"], self.data["seconds"] * 1000)
        self.assertEqual(rows[0]["better"], "none")
        self.assertEqual(rows[0]["labels"]["outcome"], "git_exit")

    def test_reject_invalid_or_wrong_source_receipts(self):
        for changes in ({"valid": False}, {"requests": 0}, {"seconds": 0},
                        {"seconds": float("nan")}, {"module_sha256": ""},
                        {"low_speed_abort": False}, {"returncode": 0},
                        {"expected": "deadline"}, {"outcome": "unknown"}):
            with self.subTest(changes=changes), self.assertRaises(BenchError):
                self.ingest(dict(self.data, **changes))
        with self.assertRaises(BenchError):
            self.ingest(self.data, sha="b" * 40)

    def test_outer_deadline_remains_a_censored_observation(self):
        data = dict(self.data, expected="deadline", outcome="outer_deadline",
                    low_speed_abort=False, seconds=75.101)
        data.pop("returncode")
        row = self.ingest(data)[0]
        self.assertEqual(row["better"], "none")
        self.assertEqual(row["labels"]["outcome"], "outer_deadline")


if __name__ == "__main__":
    unittest.main()
