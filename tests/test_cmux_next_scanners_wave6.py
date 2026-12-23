#!/usr/bin/env python3
"""Regression tests for Wave 6 static-check scanners (fork-pool parity and symlink-dir safety)."""
from __future__ import annotations

import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


menu_metrics = _load("wave6_check_menu_metrics", "scripts/cmux-next/check-menu-metrics.py")
concentric = _load("wave6_check_concentric_containers", "scripts/cmux-next/check-concentric-containers.py")
menu_actions = _load("wave6_check_menu_actions", "scripts/cmux-next/check-menu-actions.py")


class Wave6ScannersTest(unittest.TestCase):
    def test_menu_metrics_fork_pool_and_symlink_dir(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            mod_dir = root / "Packages/macOS/CmuxNext/Sources/CmuxNextDemo"
            mod_dir.mkdir(parents=True)
            ext_dir = root / "ext_dir"
            ext_dir.mkdir()
            os.symlink(ext_dir, mod_dir / "DirLink.swift")

            (mod_dir / "BadMenu.swift").write_text(
                "enum DemoMenu {\n    static let leadingInset: CGFloat = 5\n}\n",
                encoding="utf-8",
            )
            for idx in range(260):
                (mod_dir / f"Clean{idx:03d}.swift").write_text(
                    f"struct Clean{idx:03d} {{ let v = {idx} }}\n", encoding="utf-8"
                )

            items = menu_metrics._collect_swift(str(root / menu_metrics.SOURCES))
            par = menu_metrics._scan_all(items)
            ser = menu_metrics._scan_batch(items)
            self.assertEqual(par, ser)
            self.assertEqual(par[0], ["CmuxNextDemo/BadMenu.swift"])
            self.assertEqual(len(par[1]), 1)

    def test_concentric_containers_fork_pool_and_symlink_dir(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            swift_dir = root / "Packages/macOS/CmuxNext/Sources/CmuxNextDemo"
            swift_dir.mkdir(parents=True)
            css_dir = root / "webviews/src/demo"
            css_dir.mkdir(parents=True)
            ext_dir = root / "ext_dir"
            ext_dir.mkdir()
            os.symlink(ext_dir, swift_dir / "DirLink.swift")
            os.symlink(ext_dir, css_dir / "DirLink.css")

            (swift_dir / "BadDialog.swift").write_text(
                "let b = NSButton()\nlet p = Glass.makeOverlayPanel(cornerRadius: 12)\n",
                encoding="utf-8",
            )
            (css_dir / "bad.css").write_text(
                ".share-dialog { border-radius: 14px; }\n",
                encoding="utf-8",
            )
            for idx in range(260):
                (swift_dir / f"Clean{idx:03d}.swift").write_text(
                    f"struct Clean{idx:03d} {{ let v = {idx} }}\n", encoding="utf-8"
                )
                (css_dir / f"clean{idx:03d}.css").write_text(
                    f".c{idx} {{ color: red; }}\n", encoding="utf-8"
                )

            par = concentric.findings(str(root))
            orig_cpus = concentric._usable_cpus
            try:
                concentric._usable_cpus = lambda: 1
                ser = concentric.findings(str(root))
            finally:
                concentric._usable_cpus = orig_cpus

            self.assertEqual(par, ser)
            self.assertEqual(len(par), 2, par)

    def test_menu_actions_fork_pool_exempt_pruning_and_symlink_dir(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            mod_dir = root / "Packages/macOS/CmuxNext/Sources/CmuxNextDemo"
            mod_dir.mkdir(parents=True)
            exempt_dir = root / "Packages/macOS/CmuxNext/Sources/CmuxNextActions"
            exempt_dir.mkdir(parents=True)
            ext_dir = root / "ext_dir"
            ext_dir.mkdir()
            os.symlink(ext_dir, mod_dir / "DirLink.swift")

            (exempt_dir / "Exempt.swift").write_text(
                'let item = NSMenuItem(title: "Ok", action: #selector(foo), keyEquivalent: "")\n',
                encoding="utf-8",
            )
            (mod_dir / "InlineMenu.swift").write_text(
                'let item = NSMenuItem(title: "Bad", action: #selector(bar), keyEquivalent: "")\n',
                encoding="utf-8",
            )
            for idx in range(260):
                (mod_dir / f"Clean{idx:03d}.swift").write_text(
                    f"struct Clean{idx:03d} {{ let v = {idx} }}\n", encoding="utf-8"
                )

            par = menu_actions.counts(str(root))
            orig_cpus = menu_actions._usable_cpus
            try:
                menu_actions._usable_cpus = lambda: 1
                ser = menu_actions.counts(str(root))
            finally:
                menu_actions._usable_cpus = orig_cpus

            self.assertEqual(par, ser)
            self.assertEqual(
                par,
                {"Packages/macOS/CmuxNext/Sources/CmuxNextDemo/InlineMenu.swift": 1},
            )


if __name__ == "__main__":
    unittest.main()
