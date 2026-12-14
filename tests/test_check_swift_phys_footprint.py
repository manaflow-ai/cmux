#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/check-swift-phys-footprint.py."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
import importlib.util
_SPEC = importlib.util.spec_from_file_location(
    "check_swift_phys_footprint", ROOT / "scripts" / "cmux-next" / "check-swift-phys-footprint.py"
)
check = importlib.util.module_from_spec(_SPEC)
assert _SPEC and _SPEC.loader
_SPEC.loader.exec_module(check)


class SwiftPhysFootprintTests(unittest.TestCase):
    def test_flags_ri_resident_size_without_phys_footprint(self) -> None:
        src = (
            "import Darwin\n"
            "func sample(_ info: rusage_info_v4) -> UInt64 {\n"
            "    return info.ri_resident_size\n"
            "}\n"
        )
        hits = check.scan_source("Sources/Mem/Sampler.swift", src)
        self.assertEqual(len(hits), 1, hits)
        self.assertIn("ri_phys_footprint", hits[0][1])

    def test_allows_ri_resident_size_paired_with_phys_footprint(self) -> None:
        src = (
            "import Darwin\n"
            "func sample(_ info: rusage_info_v4) -> UInt64 {\n"
            "    return max(info.ri_resident_size, info.ri_phys_footprint)\n"
            "}\n"
        )
        self.assertEqual(check.scan_source("Sources/Mem/Sampler.swift", src), [])

    def test_ignores_comments_and_documented_exemption(self) -> None:
        src = (
            "// ri_resident_size is only mentioned in comments here\n"
            "func sample(_ info: rusage_info_v4) -> UInt64 {\n"
            "    // ri-resident-ok: diagnostic RSS-only gauge\n"
            "    return info.ri_resident_size\n"
            "}\n"
        )
        self.assertEqual(check.scan_source("Sources/Mem/Sampler.swift", src), [])

    def test_repo_tree_passes_cleanly(self) -> None:
        target = ROOT / "Packages" / "macOS" / "CmuxNext"
        if target.is_dir():
            self.assertEqual(check.check(target), [])

    def test_cli_detects_violation_in_temp_dir(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "Bad.swift"
            p.write_text("func f(_ x: rusage_info_v4) -> UInt64 { x.ri_resident_size }\n", encoding="utf-8")
            self.assertEqual(len(check.check(Path(td))), 1)


if __name__ == "__main__":
    unittest.main()
