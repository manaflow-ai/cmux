#!/usr/bin/env python3
"""ios_verify survives gh printing nothing (a quota answer can): no TypeError in baseline/rerun_gate (cmux#66329)."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402


def empty_gh(*args):
    if "search/issues" in " ".join(args):
        return {"items": [{"number": 1}]}
    return None


class EmptyGhTest(unittest.TestCase):
    def test_baseline_with_no_comments_is_no_baseline(self) -> None:
        with tempfile.TemporaryDirectory() as d, mock.patch.object(ios_verify, "gh_json", empty_gh), \
                mock.patch.object(ios_verify, "nightly_sha", lambda: None), \
                mock.patch.object(ios_verify, "in_nightly", lambda *a: False):
            self.assertEqual(ios_verify.baseline("o/r", "main", Path(d)), (None, {}))

    def test_rerun_gate_with_no_runs(self) -> None:
        with mock.patch.object(ios_verify, "gh_json", lambda *a: None):
            self.assertIn("has not run yet", ios_verify.rerun_gate("o/r", "abc"))

    def test_pr_view_empty_says_so(self) -> None:
        with mock.patch.object(ios_verify, "gh_json", lambda *a: None):
            with self.assertRaises(SystemExit) as e:
                ios_verify.pr_view("5", "o/r")
        self.assertIn("printed nothing", str(e.exception))


if __name__ == "__main__":
    unittest.main()
