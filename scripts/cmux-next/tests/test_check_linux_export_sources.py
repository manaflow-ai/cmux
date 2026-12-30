#!/usr/bin/env python3
"""check-linux-export-sources.py compiles the file declaring an extension member a listed file reads.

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


def run(files, listed, *flags):
    with tempfile.TemporaryDirectory() as tmp:
        pkg = pathlib.Path(tmp)
        src = pkg / "Sources/CmuxNextActions"
        src.mkdir(parents=True)
        (pkg / "LinuxActionExports").mkdir()
        (pkg / "LinuxActionExports/sources.txt").write_text("# test\n" + "".join(f"{f}\n" for f in listed))
        for name, text in files.items():
            (src / name).write_text(textwrap.dedent(text))
        return subprocess.run([sys.executable, "-I", str(CHECK), *flags, str(pkg)], capture_output=True, text=True)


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
    def test_unlisted_extension_member_is_compiled_anyway(self):
        # sources.txt is the seed; the file declaring a member a compiled file reads joins the build (--sources), so a
        # split like #76650's no longer breaks the Linux exporter (base autofix run 48461431854).
        files = {"ActionID.swift": MODEL, "ActionID+PaletteOnly.swift": EXTENSION, "ContextMenuCatalog.swift": CATALOG}
        listed = ["ActionID.swift", "ContextMenuCatalog.swift"]
        r = run(files, listed)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("ActionID+PaletteOnly.swift is not listed; the Linux exporter compiles it anyway", r.stdout)
        r = run(files, listed, "--sources")
        self.assertEqual(r.stdout.split(), listed + ["ActionID+PaletteOnly.swift"])
        # A member the listed files declare themselves (title) adds nothing.
        r = run({"ActionID.swift": MODEL, "ContextMenuCatalog.swift": CATALOG.replace("!$0.isPaletteOnly && ", "")},
                listed, "--sources")
        self.assertEqual(r.stdout.split(), listed)

    def test_a_listed_file_that_does_not_exist_fails(self):
        r = run({"ActionID.swift": MODEL}, ["ActionID.swift", "Gone.swift"])
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("Gone.swift is listed but does not exist", r.stdout)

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

    def test_what_a_compiled_file_uses_of_another_module_is_compiled_too(self):
        # #88822 read JSONCoders, which CmuxNextCompat declares: "no such module 'CmuxNextCompat'" on Linux from
        # 2026-12-25 09:24Z on, so every export went to a Mac.
        with tempfile.TemporaryDirectory() as folder:
            pkg = pathlib.Path(folder)
            for path, text in {
                "LinuxActionExports/sources.txt": "A.swift\n",
                "Sources/CmuxNextActions/A.swift": "import CmuxNextCompat\nstruct A { let c = Coders() }\n",
                "Sources/CmuxNextCompat/Coders.swift": "public struct Coders { let k = Key() }\n",
                "Sources/CmuxNextCompat/Key.swift": "struct Key {}\n",
                "Sources/CmuxNextCompat/Window.swift": "import AppKit\npublic struct Window {}\n",
                "Sources/CmuxNextOther/Other.swift": "public struct Other {}\n",
            }.items():
                (pkg / path).parent.mkdir(parents=True, exist_ok=True)
                (pkg / path).write_text(text)
            out = subprocess.run([sys.executable, "-I", str(CHECK), "--modules", str(pkg)], capture_output=True, text=True)
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertEqual(out.stdout.split(), ["CmuxNextCompat/Coders.swift", "CmuxNextCompat/Key.swift"])

    def test_the_real_package_compiles_the_coders_its_action_model_uses(self):
        out = subprocess.run([sys.executable, "-I", str(CHECK), "--modules", str(ROOT / "Packages/macOS/CmuxNext")],
                             capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("CmuxNextCompat/JSONCoders.swift", out.stdout.split())

    def test_real_package_passes(self):
        r = subprocess.run([sys.executable, "-I", str(CHECK), str(ROOT / "Packages/macOS/CmuxNext")],
                           capture_output=True, text=True, cwd=ROOT)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        r = subprocess.run([sys.executable, "-I", str(CHECK), "--sources", str(ROOT / "Packages/macOS/CmuxNext")],
                           capture_output=True, text=True, cwd=ROOT)
        self.assertIn("ActionID+PaletteOnly.swift", r.stdout.split())


if __name__ == "__main__":
    unittest.main()
