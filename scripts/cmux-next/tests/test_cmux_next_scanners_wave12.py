#!/usr/bin/env python3
"""Regression tests for Wave 12 scanner optimizations:
- scripts/cmux-next/check-device-glyph-surfaces.py
- scripts/cmux-next/check-exemption-ratchet.py
- scripts/cmux-next/check-no-swift-closed-history.sh
- scripts/cmux-next/check-theme-scope.sh
"""
from __future__ import annotations

import ast
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
import warnings
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPTS_DIR = REPO_ROOT / "scripts" / "cmux-next"
DEVICE_GLYPH = SCRIPTS_DIR / "check-device-glyph-surfaces.py"
EXEMPTION_RATCHET = SCRIPTS_DIR / "check-exemption-ratchet.py"
CLOSED_HISTORY = SCRIPTS_DIR / "check-no-swift-closed-history.sh"
THEME_SCOPE = SCRIPTS_DIR / "check-theme-scope.sh"


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class _FakePool:
    def __init__(self) -> None:
        self.events: list[str] = []

    def close(self) -> None:
        self.events.append("close")

    def terminate(self) -> None:
        self.events.append("terminate")

    def join(self) -> None:
        self.events.append("join")


class _FakeCtx:
    def __init__(self, pool: _FakePool) -> None:
        self._pool = pool

    def Pool(self, processes: int):
        return self._pool


class Wave12SyntaxAndPoolTests(unittest.TestCase):
    def test_python39_syntax_and_bash_check(self) -> None:
        for path in (DEVICE_GLYPH, EXEMPTION_RATCHET, CLOSED_HISTORY, THEME_SCOPE):
            if path.suffix == ".sh":
                res = subprocess.run(["/bin/bash", "-n", str(path)], capture_output=True, text=True, timeout=30)
                self.assertEqual(res.returncode, 0, res.stderr)
                text = path.read_text(encoding="utf-8")
                marker = "<<'PY'\n"
                if marker not in text:
                    continue
                start = text.index(marker) + len(marker)
                end = text.rindex("\nPY")
                py_src = text[start:end + 1]
            else:
                py_src = path.read_text(encoding="utf-8")
            ast.parse(py_src, filename=str(path), feature_version=(3, 9))
            with warnings.catch_warnings():
                warnings.simplefilter("error", SyntaxWarning)
                compile(py_src, str(path), "exec")

    def test_managed_fork_pool_lifecycle(self) -> None:
        mod = _load_module("_wave12_glyph_pool", DEVICE_GLYPH)
        fake_ok = _FakePool()
        with mock.patch.object(mod.multiprocessing, "get_context", return_value=_FakeCtx(fake_ok)):
            with mod._managed_fork_pool(2) as p:
                self.assertIs(p, fake_ok)
        self.assertEqual(fake_ok.events, ["close", "join"])

        fake_err = _FakePool()
        with mock.patch.object(mod.multiprocessing, "get_context", return_value=_FakeCtx(fake_err)):
            with self.assertRaises(KeyboardInterrupt):
                with mod._managed_fork_pool(2):
                    raise KeyboardInterrupt()
        self.assertEqual(fake_err.events, ["terminate", "join"])


class Wave12CheckDeviceGlyphSurfacesTests(unittest.TestCase):
    def test_symlinks_tests_pruning_crlf_rg_and_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "webviews" / "src" / "ui").mkdir(parents=True)
            (root / "webviews" / "src" / "ui" / "deviceGlyphKinds.json").write_text(
                json.dumps({"macbook": "macbook.gen2", "imac": "desktopcomputer"}),
                encoding="utf-8",
            )
            mod = _load_module("_wave12_glyph_surf", DEVICE_GLYPH)
            for rel, _ in mod.SURFACES:
                p = root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(
                    'let _ = ["deviceSymbol"]\nlet _ = "machine_symbol"\n'
                    'let _ = device: x.machineSymbol\nlet _ = symbol: daemon.store.identity?.machineSymbol\n'
                    'let _ = Self.machineSymbol(remote)\nlet _ = DeviceGlyphKind(name: device.kind)\n'
                    'let _ = kind: device.kind\nlet _ = DeviceGlyphKind(name: kind)\n',
                    encoding="utf-8",
                )
            src = root / "Packages" / "macOS" / "CmuxNext" / "Sources" / "Demo"
            tests_dir = root / "Packages" / "macOS" / "CmuxNext" / "Tests" / "DemoTests"
            src.mkdir(parents=True)
            tests_dir.mkdir(parents=True)
            (tests_dir / "TableTests.swift").write_text('let m = ("macbook", "macbook.gen2")\n', encoding="utf-8")
            real_dir = root / "real_dir"
            real_dir.mkdir()
            os.symlink(real_dir, src / "Linked.swift")
            for i in range(270):
                (src / f"Clean{i}.swift").write_text(f"let n{i} = {i}\n", encoding="utf-8")

            r_clean = subprocess.run(
                [sys.executable, "-I", str(DEVICE_GLYPH), "--repo", str(root)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_clean.returncode, 0, r_clean.stdout + r_clean.stderr)
            self.assertEqual(r_clean.stdout, "")

            (src / "Bad.swift").write_bytes(b'let ok = 1\r\nlet bad = ("imac", "desktopcomputer")\r\n')
            r_hit = subprocess.run(
                [sys.executable, "-I", str(DEVICE_GLYPH), "--repo", str(root)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_hit.returncode, 1, r_hit.stdout + r_hit.stderr)
            self.assertIn("Packages/macOS/CmuxNext/Sources/Demo/Bad.swift: maps imac to desktopcomputer itself", r_hit.stdout)

            walked = mod._iter_swift_files(root)
            self.assertTrue(any(rel.endswith("Bad.swift") for rel, _ in walked))
            self.assertFalse(any("Tests" in rel.split("/") or rel.endswith("Linked.swift") for rel, _ in walked))


class Wave12CheckExemptionRatchetTests(unittest.TestCase):
    def test_rg_matches_git_grep_and_ignores_untracked_and_excluded(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True, timeout=30)
            subprocess.run(["git", "config", "user.email", "t@example.com"], cwd=root, check=True, timeout=30)
            subprocess.run(["git", "config", "user.name", "T"], cwd=root, check=True, timeout=30)

            (root / "Packages" / "Src").mkdir(parents=True)
            (root / "Packages" / "Tests").mkdir(parents=True)
            (root / "webviews" / "src").mkdir(parents=True)

            (root / "Packages" / "Src" / "Live.swift").write_text(
                "let a = 1 // bridge-ok: needed\nlet b = 2 // perf-gate-ok: measured\n",
                encoding="utf-8",
            )
            # Excluded test files must not be counted.
            (root / "Packages" / "Tests" / "Ignore.swift").write_text("// bridge-ok: test\n", encoding="utf-8")
            (root / "webviews" / "src" / "a.test.ts").write_text("// scroll-writer-ok: test\n", encoding="utf-8")
            # Untracked file must not be counted even though rg sees it on disk.
            (root / "Packages" / "Src" / "Untracked.swift").write_text("// bridge-ok: untracked\n", encoding="utf-8")

            subprocess.run(
                ["git", "add", "Packages/Src/Live.swift", "Packages/Tests/Ignore.swift", "webviews/src/a.test.ts"],
                cwd=root,
                check=True,
                timeout=30,
            )

            mod = _load_module("_wave12_exemption", EXEMPTION_RATCHET)
            markers = ["bridge-ok", "perf-gate-ok", "scroll-writer-ok", "whole-list-ok"]
            rg_counts, rg_listings = mod._grep_comment_markers(str(root), markers, strict=True)
            with mock.patch.object(mod.shutil, "which", return_value=None):
                git_counts, git_listings = mod._grep_comment_markers(str(root), markers, strict=True)

            self.assertEqual(rg_counts, git_counts)
            self.assertEqual(rg_listings, git_listings)
            self.assertEqual(rg_counts["bridge-ok"], {"Packages/Src/Live.swift": 1})
            self.assertEqual(rg_counts["perf-gate-ok"], {"Packages/Src/Live.swift": 1})
            self.assertEqual(rg_counts["scroll-writer-ok"], {})


class Wave12CheckNoSwiftClosedHistoryTests(unittest.TestCase):
    def test_clean_tracked_hit_and_untracked_ignored(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True, timeout=30)
            subprocess.run(["git", "config", "user.email", "t@example.com"], cwd=root, check=True, timeout=30)
            subprocess.run(["git", "config", "user.name", "T"], cwd=root, check=True, timeout=30)

            src = root / "Packages" / "macOS" / "CmuxNext" / "Sources" / "App"
            src.mkdir(parents=True)
            (src / "Clean.swift").write_text("struct DaemonClosedHistory {}\n", encoding="utf-8")
            # Untracked file with forbidden tracker must be ignored (tracked-only check).
            (src / "Untracked.swift").write_text("final class ClosedTabTracker {}\n", encoding="utf-8")
            subprocess.run(["git", "add", "Packages/macOS/CmuxNext/Sources/App/Clean.swift"], cwd=root, check=True, timeout=30)

            r_clean = subprocess.run(["/bin/bash", str(CLOSED_HISTORY), str(root)], capture_output=True, text=True, timeout=30)
            self.assertEqual(r_clean.returncode, 0, r_clean.stdout + r_clean.stderr)
            self.assertEqual(r_clean.stdout.strip(), "check-no-swift-closed-history: ok")

            # Track the file with a violation -> must fail with exact git grep line.
            (src / "Bad.swift").write_text("final class ClosedTabTracker {}\n", encoding="utf-8")
            subprocess.run(["git", "add", "Packages/macOS/CmuxNext/Sources/App/Bad.swift"], cwd=root, check=True, timeout=30)

            r_hit = subprocess.run(["/bin/bash", str(CLOSED_HISTORY), str(root)], capture_output=True, text=True, timeout=30)
            self.assertEqual(r_hit.returncode, 1, r_hit.stdout + r_hit.stderr)
            self.assertIn("Packages/macOS/CmuxNext/Sources/App/Bad.swift:1:final class ClosedTabTracker {}", r_hit.stderr)
            self.assertNotIn("Untracked.swift", r_hit.stderr)


class Wave12CheckThemeScopeTests(unittest.TestCase):
    def test_pruning_symlinks_fork_pool_and_all_rules(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            sources = pkg / "Sources"
            app = sources / "CmuxNextFeature"
            design = sources / "CmuxNextDesign"
            demo = app / "Demo"
            app.mkdir(parents=True)
            design.mkdir(parents=True)
            demo.mkdir(parents=True)

            (design / "Tokens.swift").write_text("let c = Palette.bg\n", encoding="utf-8")
            (demo / "Demo.swift").write_text("let c = Palette.bg\n", encoding="utf-8")
            real_dir = pkg / "real_dir"
            real_dir.mkdir()
            os.symlink(real_dir, app / "Linked.swift")
            for i in range(270):
                (app / f"Clean{i}.swift").write_text(f"let n{i} = {i}\n", encoding="utf-8")

            r_clean = subprocess.run(["/bin/bash", str(THEME_SCOPE), str(pkg)], capture_output=True, text=True, timeout=30)
            self.assertEqual(r_clean.returncode, 0, r_clean.stdout + r_clean.stderr)
            self.assertEqual(r_clean.stdout, "")

            (app / "Bad.swift").write_text(
                "let a = Palette.surface\n"
                "view.performAsCurrentDrawingAppearance {}\n"
                "let t = ThemeStore.shared.tokens\n",
                encoding="utf-8",
            )
            r_hit = subprocess.run(["/bin/bash", str(THEME_SCOPE), str(pkg)], capture_output=True, text=True, timeout=30)
            self.assertEqual(r_hit.returncode, 1, r_hit.stdout + r_hit.stderr)
            self.assertIn("CmuxNextFeature/Bad.swift:1: Palette.surface outside performWithTheme (rule 1)", r_hit.stdout)
            self.assertIn("CmuxNextFeature/Bad.swift:2: performAsCurrentDrawingAppearance", r_hit.stdout)
            self.assertIn("CmuxNextFeature/Bad.swift:3: ThemeStore.shared.tokens", r_hit.stdout)


if __name__ == "__main__":
    unittest.main()
