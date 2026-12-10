#!/usr/bin/env python3
"""check-linux-export-sources.py flags an extension member a listed file reads from an unlisted file.

ContextMenuCatalog.swift read ActionID.isPaletteOnly, declared in ActionID+PaletteOnly.swift, which
LinuxActionExports/sources.txt did not list. Every type was declared in a listed file, so the guard
passed, the Linux exporter failed ("value of type 'ActionID' has no member 'isPaletteOnly'") and base
autofix's action exports went to a Mac, which timed out (run 48461431854).
"""
import pathlib
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[3]
CHECK = ROOT / "scripts/cmux-next/check-linux-export-sources.py"


def run(files, listed):
    with tempfile.TemporaryDirectory() as tmp:
        pkg = pathlib.Path(tmp)
        src = pkg / "Sources/CmuxNextActions"
        src.mkdir(parents=True)
        (pkg / "LinuxActionExports").mkdir()
        (pkg / "LinuxActionExports/sources.txt").write_text("# test\n" + "".join(f"{f}\n" for f in listed))
        for name, text in files.items():
            (src / name).write_text(textwrap.dedent(text))
        return subprocess.run([sys.executable, "-I", str(CHECK), str(pkg)], capture_output=True, text=True)


MODEL = """
    public struct ActionID: Hashable {
        public var rawValue: String
        public var title: String { rawValue }
    }
"""
EXTENSION = """
    nonisolated extension ActionID {
        public static let paletteOnly: Set<String> = ["macScreen.open"]

        public var isPaletteOnly: Bool {
            let title = rawValue
            return Self.paletteOnly.contains(title)
        }
    }
"""
CATALOG = """
    struct ContextMenuCatalog {
        func rows(_ ids: [ActionID]) -> [ActionID] { ids.filter { !$0.isPaletteOnly && !$0.title.isEmpty } }
    }
"""


class CheckLinuxExportSources(unittest.TestCase):
    def test_unlisted_extension_member_is_flagged(self):
        r = run({"ActionID.swift": MODEL, "ActionID+PaletteOnly.swift": EXTENSION, "ContextMenuCatalog.swift": CATALOG},
                ["ActionID.swift", "ContextMenuCatalog.swift"])
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("ContextMenuCatalog.swift use ActionID.isPaletteOnly, declared in ActionID+PaletteOnly.swift",
                      r.stdout)
        # A member the listed files declare themselves (title) is never flagged.
        self.assertNotIn("ActionID.title", r.stdout)
        self.assertNotIn("ActionID.rawValue", r.stdout)

    def test_listed_extension_passes(self):
        r = run({"ActionID.swift": MODEL, "ActionID+PaletteOnly.swift": EXTENSION, "ContextMenuCatalog.swift": CATALOG},
                ["ActionID.swift", "ActionID+PaletteOnly.swift", "ContextMenuCatalog.swift"])
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_use_kept_out_of_linux_passes(self):
        catalog = """
            struct ContextMenuCatalog {
                #if canImport(AppKit)
                func rows(_ ids: [ActionID]) -> [ActionID] { ids.filter { !$0.isPaletteOnly } }
                #endif
            }
        """
        r = run({"ActionID.swift": MODEL, "ActionID+PaletteOnly.swift": EXTENSION, "ContextMenuCatalog.swift": catalog},
                ["ActionID.swift", "ContextMenuCatalog.swift"])
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_mac_only_extension_is_not_counted(self):
        extension = "#if canImport(AppKit)\n" + textwrap.dedent(EXTENSION) + "#endif\n"
        r = run({"ActionID.swift": MODEL, "ActionID+PaletteOnly.swift": extension, "ContextMenuCatalog.swift": CATALOG},
                ["ActionID.swift", "ContextMenuCatalog.swift"])
        # The extension is Mac-only, so this guard cannot claim it; the Swift build is the judge there.
        self.assertNotIn("ActionID.isPaletteOnly", r.stdout)

    def test_real_package_passes(self):
        r = subprocess.run([sys.executable, "-I", str(CHECK), str(ROOT / "Packages/macOS/CmuxNext")],
                           capture_output=True, text=True, cwd=ROOT)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
