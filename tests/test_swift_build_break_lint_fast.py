#!/usr/bin/env python3
"""Parity and fork-pool tests for cmux/scripts/ci/swift_build_break_lint.py."""
from __future__ import annotations

import importlib.util
import os
import shutil
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/ci/swift_build_break_lint.py"
SPEC = importlib.util.spec_from_file_location("swift_build_break_lint_fast", SCRIPT)
assert SPEC and SPEC.loader
lint = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = lint
SPEC.loader.exec_module(lint)

PACKAGE = """// swift-tools-version: 6.0
import PackageDescription
let settings: [SwiftSetting] = [.enableUpcomingFeature("InternalImportsByDefault")]
let package = Package(name: "Fixture", targets: [])
"""

ACTIONS = """
public struct ActionWork: Sendable {}
public struct ActionWorkFailure: Error {}
"""


class SwiftBuildBreakLintFastTest(unittest.TestCase):
    def _make_tree(self, files: dict[str, str]) -> Path:
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        pkg = root / "Packages" / "Pkg"
        pkg.mkdir(parents=True)
        (pkg / "Package.swift").write_text(PACKAGE, encoding="utf-8")
        for rel, text in files.items():
            p = pkg / "Sources" / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(textwrap.dedent(text), encoding="utf-8")
        return root / "Packages"

    def test_fork_pool_matches_serial_and_skips_dir_symlinks(self) -> None:
        files: dict[str, str] = {
            "Actions/ActionWork.swift": ACTIONS,
            "Design/LiveResizeHoldingView.swift": """
                public import AppKit
                open class LiveResizeHoldingView: NSView {}
            """,
            "App/WorkspaceContentView.swift": """
                import AppKit
                import Design
                final class WorkspaceContentView: LiveResizeHoldingView {
                    nonisolated deinit {}
                }
            """,
            "Terminal/AsyncFade.swift": """
                import AppKit
                final class AsyncFade {
                    func go() async {
                        NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.2 }
                    }
                }
            """,
        }
        # >= 260 files to exercise both Pass-1 (>=256) and Pass-2 (>=128) fork pools.
        for idx in range(260):
            if idx % 50 == 0:
                files[f"Bulk/Bad{idx:03d}.swift"] = f"""
                    import Actions
                    public struct Bad{idx:03d} {{
                        public var work: ActionWork
                    }}
                """
            else:
                files[f"Bulk/Ok{idx:03d}.swift"] = f"""
                    public import Actions
                    public struct Ok{idx:03d} {{
                        public var work: ActionWork
                    }}
                """
        packages = self._make_tree(files)
        ext_dir = packages.parent / "ext_dir"
        ext_dir.mkdir()
        (ext_dir / "Inside.swift").write_text("public struct Inside {}\n", encoding="utf-8")
        os.symlink(ext_dir, packages / "Pkg" / "Sources" / "Bulk" / "DirLink.swift")

        par = lint.run(root=str(packages), index_root=str(packages), changed=None)
        orig_cpus = lint._usable_cpus
        try:
            lint._usable_cpus = lambda: 1
            ser = lint.run(root=str(packages), index_root=str(packages), changed=None)
        finally:
            lint._usable_cpus = orig_cpus

        self.assertEqual(par, ser)
        rules = [f.rule for f in par]
        self.assertEqual(rules.count("public-uses-internal-import"), 6)
        self.assertEqual(rules.count("async-overload-in-async"), 1)
        self.assertEqual(rules.count("deinit-isolation"), 1)

    def test_changed_mode_fork_pool_matches_serial(self) -> None:
        files: dict[str, str] = {"Actions/ActionWork.swift": ACTIONS}
        for idx in range(260):
            files[f"Bulk/File{idx:03d}.swift"] = f"""
                import Actions
                public struct File{idx:03d} {{
                    public var work: ActionWork
                }}
            """
        packages = self._make_tree(files)
        changed = [str(packages / "Pkg" / "Sources" / "Bulk" / "File010.swift")]

        par = lint.run(root=str(packages), index_root=str(packages), changed=changed)
        orig_cpus = lint._usable_cpus
        try:
            lint._usable_cpus = lambda: 1
            ser = lint.run(root=str(packages), index_root=str(packages), changed=changed)
        finally:
            lint._usable_cpus = orig_cpus

        self.assertEqual(par, ser)
        self.assertEqual([f.rule for f in par], ["public-uses-internal-import"])


if __name__ == "__main__":
    unittest.main()
