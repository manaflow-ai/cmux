#!/usr/bin/env python3
"""Unit tests for cmux-next-ios/scripts/check_ios_pure_imports.py."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import check_ios_pure_imports as ratchet  # noqa: E402


class CheckIosPureImportsTests(unittest.TestCase):
    def test_repo_tree_passes_ratchet(self) -> None:
        self.assertEqual(ratchet.check(ratchet.ROOT), [])

    def test_new_ui_import_in_pure_file_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mod = root / ratchet.SOURCES_REL / "CmuxMobileAgentChat"
            mod.mkdir(parents=True)
            (mod / "ChatPickerModel.swift").write_text("import SwiftUI\nstruct ChatPickerModel {}\n")
            (mod / "ChatPickerView.swift").write_text("import SwiftUI\nstruct ChatPickerView: View {}\n")
            problems = ratchet.check(root, legacy=frozenset())
            self.assertEqual(len(problems), 1)
            self.assertIn("ChatPickerModel.swift", problems[0])

    def test_stale_legacy_entry_fails_until_removed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mod = root / ratchet.SOURCES_REL / "CmuxMobileModel"
            mod.mkdir(parents=True)
            rel = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/CleanModel.swift"
            (root / rel).write_text("import Foundation\nstruct CleanModel {}\n")
            problems = ratchet.check(root, legacy=frozenset({rel}))
            self.assertEqual(len(problems), 1)
            self.assertIn("STALE LEGACY_UI_IMPORTS", problems[0])

    def test_pure_foundation_and_coregraphics_imports_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mod = root / ratchet.SOURCES_REL / "CmuxMobileDesign"
            mod.mkdir(parents=True)
            (mod / "ScrollMath.swift").write_text("import CoreGraphics\nimport Foundation\nenum ScrollMath {}\n")
            (mod / "ChatState.swift").write_text("import Observation\nfinal class ChatState {}\n")
            self.assertEqual(ratchet.check(root, legacy=frozenset()), [])


if __name__ == "__main__":
    unittest.main()
