#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/check-themed-controls.py (git grep fast path, fallback, allowlist, comments)."""
from __future__ import annotations

import ast
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/cmux-next/check-themed-controls.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("wave10_tc_mod", SCRIPT)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _git(cwd: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True, timeout=30)


class CheckThemedControlsTests(unittest.TestCase):
    def test_python39_ast_parse(self) -> None:
        ast.parse(SCRIPT.read_text(encoding="utf-8"), str(SCRIPT), feature_version=(3, 9))

    def test_git_grep_fast_path_matches_tracked_fallback_on_clean_and_failing_repos(self) -> None:
        mod = _load_mod()
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _git(repo, "init", "-q")
            _git(repo, "config", "user.email", "t@example.com")
            _git(repo, "config", "user.name", "Test")
            src = repo / "Packages/macOS/CmuxNext/Sources/App"
            design = repo / "Packages/macOS/CmuxNext/Sources/CmuxNextDesign"
            tests = repo / "Packages/macOS/CmuxNext/Tests/AppTests"
            src.mkdir(parents=True)
            design.mkdir(parents=True)
            tests.mkdir(parents=True)
            (repo / "scripts/cmux-next").mkdir(parents=True)
            (repo / "scripts/cmux-next/themed-controls-allowlist.txt").write_text("", encoding="utf-8")

            # Clean file (comments & themed-control-allow) + THEMED_HOME + /Tests/
            (src / "Clean.swift").write_text(
                "// NSPopUpButton()\n"
                "/* Picker() .borderedProminent */\n"
                "let p = NSPopUpButton() // themed-control-allow: ok\n",
                encoding="utf-8",
            )
            (design / "ThemedPopUpButton.swift").write_text("let p = NSPopUpButton()\n", encoding="utf-8")
            (tests / "SomeTests.swift").write_text("let p = NSPopUpButton()\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "clean")

            res_clean = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), str(repo)],
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(res_clean.returncode, 0, res_clean.stdout + res_clean.stderr)
            self.assertIn("check-themed-controls: ok", res_clean.stdout)

            # Now add real system & prominent hits (including CRLF)
            (src / "Bad.swift").write_bytes(
                b"let a = NSSlider()\r\nlet b = Color.controlAccentColor\r\n"
            )
            _git(repo, "add", ".")

            fast_hits = mod.hits(repo)
            with mock.patch.object(mod, "_git_grep_candidates", return_value=None):
                fallback_hits = mod.hits(repo)
            self.assertEqual(fast_hits, fallback_hits)
            self.assertEqual(
                fast_hits,
                {
                    ("Packages/macOS/CmuxNext/Sources/App/Bad.swift", "system"): [1],
                    ("Packages/macOS/CmuxNext/Sources/App/Bad.swift", "prominent"): [2],
                },
            )

            res_fail = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), str(repo)],
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(res_fail.returncode, 1)
            self.assertIn("Bad.swift:1:", res_fail.stderr)
            self.assertIn("Bad.swift:2:", res_fail.stderr)


if __name__ == "__main__":
    unittest.main()
