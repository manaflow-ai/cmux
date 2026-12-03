#!/usr/bin/env python3
"""ios_verify: delegated swift rows do not crash the proof post with KeyError 'mode' (cmux#66329 at 3db24b5e)."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402


class DelegatedModeTest(unittest.TestCase):
    def test_delegated_rows_are_not_test_runs(self) -> None:
        rows = ios_verify.delegated({"swift": [{"package": "CmuxMobileKit", "filter": "WorkspaceProjectionTests"}]})
        sim = {"name": "sim 1/3", "mode": "test", "step": "abc"}
        self.assertEqual(ios_verify.test_runs(rows + [sim]), [sim])

    def test_a_row_without_mode_is_skipped(self) -> None:
        self.assertEqual(ios_verify.test_runs([{"name": "x", "result": "skipped"}]), [])


if __name__ == "__main__":
    unittest.main()
