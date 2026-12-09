#!/usr/bin/env python3
"""Regression: the Pi extension reports its cwd as a real path, not a display label.

`report_pwd <cwd> --path=<cwd>` makes the positional argument a display-only
sidebar label, which skips `~` abbreviation and "Truncate Path From Start".
The bridge must report the cwd positionally with no `--path=`. Issue #78362.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SOURCE = REPO_ROOT / "CLI" / "CMUXCLI+PiExtensionSourceMetadata.swift"


class PiReportPwdNoDisplayLabelTests(unittest.TestCase):
    def setUp(self) -> None:
        self.source = SOURCE.read_text(encoding="utf-8")

    def report_pwd_calls(self) -> list[str]:
        return re.findall(r'\["report_pwd"[^\]]*\]', self.source)

    def test_report_pwd_is_sent_for_the_cwd(self) -> None:
        calls = self.report_pwd_calls()
        self.assertEqual(len(calls), 1, f"expected one report_pwd call, found {calls!r}")

    def test_report_pwd_does_not_pass_path_as_display_label(self) -> None:
        for call in self.report_pwd_calls():
            self.assertNotIn(
                "--path=",
                call,
                f"report_pwd must not pass --path= (makes cwd a display label): {call}",
            )


if __name__ == "__main__":
    unittest.main()
