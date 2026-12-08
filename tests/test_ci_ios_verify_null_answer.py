#!/usr/bin/env python3
"""ios_verify reads an empty (null) GitHub answer as no items instead of crashing after the steps passed.

cmux#65567 attempt 2: 12/12 UI tests green, then baseline() iterated a None comment list (TypeError) and no proof
was posted."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402


class NullAnswerTest(unittest.TestCase):
    def test_baseline_with_null_comments_is_no_baseline(self) -> None:
        def gh(*args):
            return {"merge_commit_sha": "abc"} if args[1].endswith("/pulls/7") else None

        with tempfile.TemporaryDirectory() as d, \
                mock.patch.object(ios_verify, "nightly_sha", lambda: None), \
                mock.patch.object(ios_verify, "search_prs", lambda repo, q: [{"number": 7}]), \
                mock.patch.object(ios_verify, "in_nightly", lambda m, n: False), \
                mock.patch.object(ios_verify, "gh_json", gh):
            self.assertEqual(ios_verify.baseline("o/r", "main", Path(d)), (None, {}))

    def test_rerun_gate_with_null_runs(self) -> None:
        with mock.patch.object(ios_verify, "gh_json", lambda *a: None):
            self.assertIn("has not run yet", ios_verify.rerun_gate("o/r", "abc"))


if __name__ == "__main__":
    unittest.main()
