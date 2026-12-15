#!/usr/bin/env python3
"""Guard: iOS Simulator builds use DEBUG_INFORMATION_FORMAT=dwarf to skip dSYM generation
while device (iphoneos) archives retain dwarf-with-dsym for crash symbolication."""
from __future__ import annotations

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
PROJECT_YML = ROOT / "cmux-next-ios/project.yml"


class SimulatorDebugInfoFormatTest(unittest.TestCase):
    def test_project_yml_uses_dwarf_for_iphonesimulator_only(self) -> None:
        text = PROJECT_YML.read_text()
        self.assertRegex(
            text,
            re.compile(r'^    "DEBUG_INFORMATION_FORMAT\[sdk=iphonesimulator\*]":\s*"?dwarf"?\s*$', re.M),
        )
        self.assertNotRegex(text, re.compile(r'^    DEBUG_INFORMATION_FORMAT:\s*"?dwarf"?\s*$', re.M))
        self.assertNotRegex(
            text,
            re.compile(r'^    "DEBUG_INFORMATION_FORMAT\[sdk=iphoneos\*]":\s*"?dwarf"?\s*$', re.M),
        )


if __name__ == "__main__":
    unittest.main()
