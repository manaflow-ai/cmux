"""Receipt contract for the cache-disabled native app compilation benchmark."""
from __future__ import annotations

import csv
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from benchlib.bench import BenchError, Context  # noqa: E402
from benches.native_app_build import BENCH, PHASES  # noqa: E402


class NativeAppBuildReceiptTest(unittest.TestCase):
    def ingest(self, changes=None, omit=None):
        fields = ["configuration", "phase", "result", "wall_s", "cpu_s",
                  "max_rss_bytes", "producer", "cache_policy"]
        rows = [dict(zip(fields, ["nightly", phase, "0", "10", "20", "1024",
                                  "xcodebuild", "disabled"])) for phase in PHASES]
        rows[-1].update(changes or {})
        ctx = Context(bench=BENCH, build={"channel": "sha", "version": None, "sha": "a" * 40},
                      host_role="fleet")
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "measurements.tsv"
            with path.open("w", newline="", encoding="utf-8") as output:
                writer = csv.DictWriter(output, fieldnames=[key for key in fields if key != omit],
                                        delimiter="\t", extrasaction="ignore")
                writer.writeheader()
                writer.writerows(rows)
            try:
                BENCH.ingest(ctx, path)
            except BenchError:
                self.assertEqual(ctx.rows, [])
                raise
        return ctx

    def test_four_verified_phases_emit_sixteen_rows(self):
        ctx = self.ingest()
        self.assertEqual(len(ctx.rows), 16)
        cores = [row["value"] for row in ctx.rows if row["metric"] == "average_cores"]
        self.assertEqual(cores, [2.0] * 4)

    def test_unverified_or_old_receipts_are_refused(self):
        for changes, omit in [({"producer": "unverified"}, None),
                              ({"cache_policy": "enabled"}, None),
                              ({"result": "1"}, None), (None, "producer")]:
            with self.subTest(changes=changes, omit=omit), self.assertRaises(BenchError):
                self.ingest(changes, omit)

    def test_nonfinite_resources_are_refused_before_any_rows(self):
        for changes in [{"wall_s": "nan"}, {"cpu_s": "inf"},
                        {"wall_s": "1e-300", "cpu_s": "1e300"}]:
            with self.subTest(changes=changes), self.assertRaises(BenchError):
                self.ingest(changes)


if __name__ == "__main__":
    unittest.main()
