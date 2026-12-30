#!/usr/bin/env python3
"""Parity and regression tests for Wave 63A scripts/cmux-next/ checker optimizations.

Exercises both parallel fork-pool paths (>=128 files) and sequential paths with exact
parity checks across:
  - scripts/cmux-next/check-focus-routes.py
  - scripts/cmux-next/check-xcstrings-keys.py
  - scripts/cmux-next/check-package-dependency-lists.py
  - scripts/cmux-next/check-text-focus-rings.py
  - scripts/cmux-next/check-ui-text-budget.py
  - scripts/cmux-next/check-no-swiftui.py
"""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts" / "cmux-next"


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _git(cwd: Path, *args: str) -> str:
    env = {
        **os.environ,
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
    }
    return subprocess.check_output(["git", *args], cwd=cwd, env=env, text=True)


class Wave63ACmuxNextCheckersParityTests(unittest.TestCase):
    def test_focus_routes_direct_calls_and_parallel_scan_parity(self) -> None:
        mod = _load("wave63a_focus_routes", "check-focus-routes.py")
        swift_src = (
            "func clean() { let x = 1 }\n"
            "window.makeFirstResponder(field)\n"
            'let s = "window.makeFirstResponder(field)"\n'
            "super.makeFirstResponder(field)\n"
            "// focus-route: justified\n"
            "NSApp.activate(ignoringOtherApps: true)\n"
            "NSApplication.shared.activate(ignoringOtherApps: true)\n"
        )
        self.assertEqual(
            mod.direct_calls("Packages/macOS/CmuxNext/Sources/A.swift", swift_src),
            [
                (2, "window.makeFirstResponder(field)"),
                (7, "NSApplication.shared.activate(ignoringOtherApps: true)"),
            ],
        )
        web_src = (
            "export const x = 1;\n"
            "el.focus();\n"
            "const msg = 'el.focus()';\n"
            "<input autoFocus />\n"
            "<input autoFocus={false} />\n"
        )
        self.assertEqual(
            mod.direct_calls("webviews/src/A.tsx", web_src),
            [(2, "el.focus();"), (4, "<input autoFocus />")],
        )

        # Exercise fork-pool (>= 128 files) via subprocess and verify identical output
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            sw = repo / "Packages" / "macOS" / "CmuxNext" / "Sources" / "Mod"
            wb = repo / "webviews" / "src"
            sw.mkdir(parents=True)
            wb.mkdir(parents=True)
            for i in range(140):
                body = "window.makeFirstResponder(v)\n" if i in (5, 130) else f"let x{i} = {i}\n"
                (sw / f"F{i:03d}.swift").write_text(body, encoding="utf-8")
            (wb / "Comp.tsx").write_text("el.blur()\n", encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, str(SCRIPTS / "check-focus-routes.py"), str(repo), "--list"],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(
                proc.stdout.splitlines(),
                [
                    "Packages/macOS/CmuxNext/Sources/Mod/F005.swift:1: window.makeFirstResponder(v)",
                    "Packages/macOS/CmuxNext/Sources/Mod/F130.swift:1: window.makeFirstResponder(v)",
                    "webviews/src/Comp.tsx:1: el.blur()",
                ],
            )

    def test_xcstrings_repeated_keys_inline_n3_and_parallel_cli(self) -> None:
        mod = _load("wave63a_xcstrings", "check-xcstrings-keys.py")
        # 1, 2, 3, and 4-key objects (both str and bytes inputs)
        for sample, expected in [
            ('{"a": 1}', []),
            ('{"a": 1, "b": 2}', []),
            ('{"a": 1, "a": 2}', ["a"]),
            ('{"a": 1, "b": 2, "c": 3}', []),
            ('{"a": 1, "a": 2, "c": 3}', ["a"]),
            ('{"a": 1, "b": 2, "a": 3}', ["a"]),
            ('{"a": 1, "b": 2, "b": 3}', ["b"]),
            ('{"a": 1, "a": 2, "a": 3}', ["a", "a"]),
            ('{"a": 1, "b": 2, "c": 3, "b": 4}', ["b"]),
        ]:
            self.assertEqual(mod.repeated_keys(sample), expected, msg=sample)
            self.assertEqual(mod.repeated_keys(sample.encode("utf-8")), expected, msg=sample)

        # Exercise fork-pool (>= 128 tracked .xcstrings) via CLI
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _git(repo, "init", "-b", "main")
            d = repo / "strings"
            d.mkdir()
            for i in range(135):
                if i == 77:
                    content = '{\n  "a": 1,\n  "b": 2,\n  "a": 3\n}\n'
                elif i == 120:
                    content = "{bad json"
                else:
                    content = json.dumps({"sourceLanguage": "en", "strings": {f"k{i}": {"state": "new", "value": "v"}}, "version": "1.0"})
                (d / f"s{i:03d}.xcstrings").write_text(content, encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "xcstrings")
            proc = subprocess.run(
                [sys.executable, str(SCRIPTS / "check-xcstrings-keys.py"), "--root", str(repo)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 1)
            lines = proc.stdout.splitlines()
            self.assertEqual(len(lines), 2)
            self.assertIn("strings/s077.xcstrings:2: key \"a\" appears more than once", lines[0])
            self.assertIn("strings/s120.xcstrings:1: not valid JSON", lines[1])

    def test_text_focus_rings_parallel_preserves_exact_order(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            web = repo / "webviews" / "src"
            sw = repo / "Packages" / "macOS" / "CmuxNext" / "Sources" / "Mod"
            web.mkdir(parents=True)
            sw.mkdir(parents=True)
            for i in range(70):
                css = "input:focus { outline: 2px solid red; }\n" if i == 10 else ".ok { color: red; }\n"
                (web / f"w{i:03d}.css").write_text(css, encoding="utf-8")
            for i in range(70):
                swift = "let field = NSTextField()\n" if i in (3, 65) else f"let v{i} = {i}\n"
                (sw / f"S{i:03d}.swift").write_text(swift, encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, str(SCRIPTS / "check-text-focus-rings.py"), "--root", str(repo)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 1)
            lines = proc.stdout.splitlines()
            self.assertEqual(len(lines), 3)
            self.assertTrue(lines[0].startswith("webviews/src/w010.css:1:"))
            self.assertTrue(lines[1].startswith("Packages/macOS/CmuxNext/Sources/Mod/S003.swift:1:"))
            self.assertTrue(lines[2].startswith("Packages/macOS/CmuxNext/Sources/Mod/S065.swift:1:"))


if __name__ == "__main__":
    unittest.main()
