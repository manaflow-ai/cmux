#!/usr/bin/env python3
"""Tests for scripts/check_swift_linux_gated_imports.py (python3 tests/test_swift_linux_gated_imports.py)."""
from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/check_swift_linux_gated_imports.py"
spec = importlib.util.spec_from_file_location("gated_imports", SCRIPT)
gated = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gated)

# The shape that broke the base: Testing imported in the QuartzCore gate, a suite after it.
BROKEN = """#if canImport(QuartzCore)
import QuartzCore
import Testing
@testable import CmuxAgentCursor

@Suite struct A { @Test func a() { #expect(true) } }
#endif

@Suite struct CodexGlideTests {
    @Test func b() { #expect(1 == 1) }
}
"""
FIXED = BROKEN.replace("\n@Suite struct CodexGlideTests", "\nimport Testing\n@testable import CmuxAgentCursor\n\n@Suite struct CodexGlideTests")


class Scan(unittest.TestCase):
    def test_the_base_red_shape_is_named(self):
        self.assertEqual(gated.scan(BROKEN)[0], (9, "Testing"))

    def test_its_fix_passes(self):
        self.assertEqual(gated.scan(FIXED), [])

    def test_uses_inside_the_gate_pass(self):
        self.assertEqual(gated.scan(BROKEN.split("#endif")[0] + "#endif\n"), [])

    def test_a_top_level_import_passes(self):
        self.assertEqual(gated.scan("import Testing\n#if os(macOS)\nimport Testing\n#endif\n@Test func a() {}\n"), [])

    def test_comments_are_not_uses(self):
        self.assertEqual(gated.scan("#if X\nimport Testing\n#endif\n// @Test here\n/* @Suite\n#expect */\n"), [])

    def test_xctest_is_checked_too(self):
        self.assertEqual(gated.scan("#if X\nimport XCTest\n#endif\nfinal class T: XCTestCase {}\n"), [(4, "XCTest")])


class Cli(unittest.TestCase):
    def run_on(self, swift: str) -> subprocess.CompletedProcess:
        tmp = Path(tempfile.mkdtemp())
        (tmp / "scripts/ci").mkdir(parents=True)
        (tmp / gated.LIST).write_text("# list\nPackages/Shared/P  PTests  -\n")
        test = tmp / "Packages/Shared/P/Tests/PTests/T.swift"
        test.parent.mkdir(parents=True)
        test.write_text(swift)
        return subprocess.run([sys.executable, str(SCRIPT), str(tmp)], capture_output=True, text=True)

    def test_a_broken_file_fails_and_is_named(self):
        result = self.run_on(BROKEN)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("Packages/Shared/P/Tests/PTests/T.swift:9: uses Testing", result.stdout)

    def test_a_fixed_file_passes(self):
        self.assertEqual(self.run_on(FIXED).returncode, 0)

    def test_the_checked_in_tree_passes(self):
        result = subprocess.run([sys.executable, str(SCRIPT), str(ROOT)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
