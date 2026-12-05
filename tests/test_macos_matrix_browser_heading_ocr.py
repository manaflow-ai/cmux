#!/usr/bin/env python3
"""The macOS matrix browser check finds the page heading in OCR text that misreads its first letters.

scripts/fuzz/macos-matrix/basics.py looks for PAGE_HEADING_SEEN in the OCR lines of the screen (a
case-insensitive regex search per line, onboarding/eyes.py). On a macOS 14 VM leg the OCR read the
heading "cmux-matrix-page" as "стиx-matrix-page" (Cyrillic letters) on both attempts, and the old
pattern "ux-matrix-page" missed it, failing the leg though the page showed. The pattern must still
not match the browser tab's own label "matrix-page", or the check would pass with no page drawn.

The constant is read from the source (ast), since importing basics.py pulls the VM and VNC helpers.
"""
from __future__ import annotations

import ast
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BASICS = ROOT / "scripts/fuzz/macos-matrix/basics.py"


def heading_pattern() -> str:
    tree = ast.parse(BASICS.read_text(encoding="utf-8"))
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(
            isinstance(t, ast.Name) and t.id == "PAGE_HEADING_SEEN" for t in node.targets
        ):
            return ast.literal_eval(node.value)
    raise AssertionError("basics.py defines no PAGE_HEADING_SEEN")


def seen(line: str) -> bool:
    # The way eyes.Eyes.find matches one OCR line.
    return re.compile(heading_pattern(), re.I).search(line) is not None


class PageHeadingSeen(unittest.TestCase):
    def test_the_heading_matches_however_ocr_reads_its_first_letters(self) -> None:
        for line in (
            "cmux-matrix-page",
            "CMUX-MATRIX-PAGE",
            "стux-matrix-page",  # стux
            "стиx-matrix-page",  # стиx, seen on a macOS 14 leg
            "стих-matrix-page",  # стих: the x read as Cyrillic too
        ):
            with self.subTest(line=line):
                self.assertTrue(seen(line), line)

    def test_the_tab_label_alone_is_not_the_page(self) -> None:
        for line in ("matrix-page", "+ matrix-page", "›_ matrix-term", "cmux-matrix-42"):
            with self.subTest(line=line):
                self.assertFalse(seen(line), line)

    def test_the_browser_step_uses_the_constant(self) -> None:
        source = BASICS.read_text(encoding="utf-8")
        self.assertIn("self.sees(PAGE_HEADING_SEEN", source)


if __name__ == "__main__":
    unittest.main()
