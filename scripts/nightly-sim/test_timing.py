#!/usr/bin/env python3
"""Focused tests for the nightly timing model's recorded-duration gate."""

import contextlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace


ROOT = Path(__file__).resolve().parents[2]
MODULE_PATH = ROOT / "scripts/ci/nightly_timing.py"
SPEC = importlib.util.spec_from_file_location("nightly_timing_under_test", MODULE_PATH)
nightly_timing = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(nightly_timing)


class TimingModelTests(unittest.TestCase):
    def test_p90_gate_uses_max_relative_or_absolute_bound(self):
        base = {"wall_p90_s": 1_000.0, "reach_ok": 1.0}
        self.assertEqual(nightly_timing.regressions(base, {"wall_p90_s": 1_120.0, "reach_ok": 1.0}), [])
        self.assertTrue(nightly_timing.regressions(base, {"wall_p90_s": 1_121.0, "reach_ok": 1.0}))

        high = {"wall_p90_s": 2_000.0, "reach_ok": 1.0}
        self.assertEqual(nightly_timing.regressions(high, {"wall_p90_s": 2_200.0, "reach_ok": 1.0}), [])
        self.assertTrue(nightly_timing.regressions(high, {"wall_p90_s": 2_201.0, "reach_ok": 1.0}))

    def test_missing_timing_data_does_not_create_a_regression(self):
        self.assertEqual(nightly_timing.regressions({"wall_p90_s": None, "reach_ok": 1.0},
                                                     {"wall_p90_s": None, "reach_ok": 1.0}), [])

    def test_history_keeps_real_job_durations(self):
        with tempfile.TemporaryDirectory() as tmp:
            records = Path(tmp) / "records.jsonl"
            output = Path(tmp) / "history.json"
            at = "2026-12-11T00:00:00Z"
            rows = [{"run": 42, "workflow_path": ".github/workflows/nightly.yml", "job": f"Job {i}",
                     "at": at, "seconds": 100 + i, "queue": 10, "conclusion": "success", "steps": []}
                    for i in range(8)]
            records.write_text("".join(json.dumps(row) + "\n" for row in rows))
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(nightly_timing.cmd_history(SimpleNamespace(records=records, out=output)), 0)
            history = json.loads(output.read_text())
            self.assertEqual(history["build_runs"], 1)
            self.assertEqual(history["jobs"]["Job 0"]["run"], [100])


if __name__ == "__main__":
    unittest.main()
