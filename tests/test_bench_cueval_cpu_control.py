#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Display-free CPU contention receipts for evals/computer-use/scripts/person-load.py."""

import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "person_load", ROOT / "evals/computer-use/scripts/person-load.py"
)
LOAD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(LOAD)


class WorkerReceiptTests(unittest.TestCase):
    def test_idle_control_has_complete_empty_receipts(self):
        row = LOAD.summarize_receipts([], [], 1000)
        self.assertTrue(row["work_receipts_ok"])
        self.assertEqual(row["worker_cpu_equivalents"], 0)

    def test_successful_workers_report_actual_cpu_time(self):
        row = LOAD.summarize_receipts([4, 100, 6, 200], [0, 0], 200)
        self.assertTrue(row["work_receipts_ok"])
        self.assertEqual(row["workers_with_work"], 2)
        self.assertEqual(row["worker_cpu_equivalents"], 1.5)

    def test_missing_and_failed_work_cannot_pass(self):
        for values, exitcodes, workers in [
            ([0, 0], [0], 0), ([4, 0], [0], 0), ([0, 100], [0], 0),
            ([4, 100], [1], 0), ([4, 100, 0, 0], [0, 0], 1),
        ]:
            with self.subTest(values=values, exitcodes=exitcodes):
                row = LOAD.summarize_receipts(values, exitcodes, 1000)
                self.assertFalse(row["work_receipts_ok"])
                self.assertEqual(row["workers_with_work"], workers)


if __name__ == "__main__":
    unittest.main()
