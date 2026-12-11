#!/usr/bin/env python3
"""Large changes retain the capped router area report and unmapped-path warnings."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
sys.path.insert(0, str(ROOT / "scripts" / "bench"))
import pr_router
from benchlib import relevance


class RouterAreaReportTest(unittest.TestCase):
    def test_row_cap_keeps_report_and_warnings(self):
        limit = pr_router.AREA_REPORT_ROWS
        warning_limit = pr_router.AREA_REPORT_WARNINGS
        for count in (limit - 1, limit, limit + 1, limit + 37):
            with self.subTest(count=count):
                files = [f"fixture-{i:03d}.txt" for i in range(count)]
                # No rules: the real planner returns one path row and warning candidate per file.
                with patch.object(pr_router, "area_index", return_value=relevance.Index([])):
                    lines, notes = pr_router.area_report(files)
                self.assertEqual(sum(line.startswith("| `") for line in lines), min(count, limit))
                tail = [line for line in lines if line.startswith("| ... ")]
                self.assertEqual(tail, [f"| ... {count - limit} more | | | |"] if count > limit else [])
                self.assertEqual(len(notes), min(count, warning_limit) + (count > warning_limit))
                if count > warning_limit:
                    self.assertIn(f"{count - warning_limit} more changed files match no area", notes[-1])


if __name__ == "__main__":
    unittest.main()
