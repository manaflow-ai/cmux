#!/usr/bin/env python3
"""Edge-case & symlink-safety tests for Wave 7 CI-gate scanners:
- scripts/cmux-next/motion_inventory.py + check-motion-tokens.py
- scripts/cmux-next/check-text-focus-rings.py
- scripts/cmux-next/check-toast-targets.py
"""
from __future__ import annotations

import ast
import importlib.util
import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts/cmux-next"

SCALE = {
    "steps": [
        {"name": "quick", "ms": 80, "for": ""},
        {"name": "micro", "ms": 120, "for": ""},
        {"name": "standard", "ms": 180, "for": ""},
        {"name": "large", "ms": 200, "for": ""},
    ],
    "spinner": {"ms": 2000, "for": ""},
    "send": {"ms": 180, "ease": [0, 0, 1, 1], "for": ""},
    "settle": {"ms": 180, "bezier": [0, 0, 1, 1], "for": ""},
}


class Wave7SyntaxTests(unittest.TestCase):
    def test_python39_ast_parse(self) -> None:
        for rel in (
            "scripts/cmux-next/motion_inventory.py",
            "scripts/cmux-next/check-motion-tokens.py",
            "scripts/cmux-next/check-text-focus-rings.py",
            "scripts/cmux-next/check-toast-targets.py",
        ):
            ast.parse((ROOT / rel).read_text(encoding="utf-8"), feature_version=(3, 9))


class Wave7ToastTargetsEdgeCases(unittest.TestCase):
    def test_symlink_to_dir_matching_swift_ext_is_skipped_and_crlf_hit_caught(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            sources = root / "Packages/macOS/CmuxNext/Sources/App"
            sources.mkdir(parents=True)
            real_dir = root / "external_dir"
            real_dir.mkdir()
            (real_dir / "Inside.swift").write_text(
                "handle.onAction = { settingsWindow.show(section: nil) }\n", encoding="utf-8"
            )
            (sources / "Fake.swift").symlink_to(real_dir)
            (sources / "BinaryLike.swift").write_bytes(b"// \xff\xfe comment\nlet x = 1\n")
            (sources / "Bad.swift").write_bytes(
                b"handle.onAction = {\r\n    settingsWindow.show(section: nil)\r\n}\r\n"
            )
            res = subprocess.run(
                [sys.executable, "-I", str(SCRIPTS / "check-toast-targets.py"), "--root", str(root)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("Bad.swift:2:", res.stdout)
            self.assertNotIn("Inside.swift", res.stdout)
            self.assertNotIn("Fake.swift", res.stdout)


class Wave7TextFocusRingsEdgeCases(unittest.TestCase):
    def test_comment_split_focus_and_outline_and_symlinked_dir_with_source_ext(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            web = root / "webviews/src/comp"
            swift = root / "Packages/macOS/CmuxNext/Sources/App"
            web.mkdir(parents=True)
            swift.mkdir(parents=True)
            ext = root / "ext_dir"
            ext.mkdir()
            (ext / "Hidden.swift").write_text('TextField("A", text: $a)\n', encoding="utf-8")
            (web / "Linked.css").symlink_to(ext)
            (swift / "Linked.swift").symlink_to(ext)
            (web / "split.css").write_text(
                "input:fo/*x*/cus-visible { out/*y*/line: 2px solid red; }\n", encoding="utf-8"
            )
            (web / "clean.css").write_text(
                "input:focus { /* outline: 2px solid red; */ color: red; }\n", encoding="utf-8"
            )
            (swift / "Field.swift").write_text(
                'struct V { var body: some View { TextField("Name", text: $n) } }\n', encoding="utf-8"
            )
            res = subprocess.run(
                [sys.executable, "-I", str(SCRIPTS / "check-text-focus-rings.py"), "--root", str(root)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("split.css:1:", res.stdout)
            self.assertIn("Field.swift:1:", res.stdout)
            self.assertNotIn("clean.css", res.stdout)
            self.assertNotIn("Hidden.swift", res.stdout)

    def test_clean_tree_prints_ok_message_and_exits_zero(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            web = root / "webviews/src"
            swift = root / "Packages/macOS/CmuxNext/Sources/App"
            web.mkdir(parents=True)
            swift.mkdir(parents=True)
            (web / "ok.css").write_text(".btn { color: red; }\n", encoding="utf-8")
            (swift / "Ok.swift").write_text("struct Ok {}\n", encoding="utf-8")
            res = subprocess.run(
                [sys.executable, "-I", str(SCRIPTS / "check-text-focus-rings.py"), "--root", str(root)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual(res.stdout, "check-text-focus-rings: no focus ring on a text field\n")
            self.assertEqual(res.stderr, "")

    def test_css_string_comment_tokens_do_not_hide_focus_rule_between_them(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            web = root / "webviews/src"
            swift = root / "Packages/macOS/CmuxNext/Sources/App"
            web.mkdir(parents=True)
            swift.mkdir(parents=True)
            (web / "tricky.css").write_text(
                '.a { content: "/*"; }\ninput:focus { outline: 2px solid red; }\n.b { content: "*/"; }\n',
                encoding="utf-8",
            )
            (swift / "Ok.swift").write_text("struct Ok {}\n", encoding="utf-8")
            res = subprocess.run(
                [sys.executable, "-I", str(SCRIPTS / "check-text-focus-rings.py"), "--root", str(root)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("tricky.css:2:", res.stdout)

    def test_iter_css_rules_matches_original_regex_on_nested_and_edge_cases(self) -> None:
        spec = importlib.util.spec_from_file_location(
            "check_text_focus_rings_mod", SCRIPTS / "check-text-focus-rings.py"
        )
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        samples = [
            "",
            "input:focus { outline: 2px solid red; }",
            "@media (prefers-color-scheme: dark) { @supports (display: grid) { input:focus { outline: 1px solid blue; } } }",
            "{ empty-selector: 1; } a { b } { c } a{b}{c} a{{b}} unclosed { x { y",
            "@keyframes k { 0% { opacity: 0; } 100% { opacity: 1; } }\n.field:focus-visible { outline: 2px solid red; }",
        ]
        orig_re = re.compile(r"([^{}]+)\{([^{}]*)\}")
        for text in samples:
            expected = [(m.group(1), m.group(2), m.start(2)) for m in orig_re.finditer(text)]
            actual = list(mod._iter_css_rules(text))
            self.assertEqual(actual, expected, f"mismatch on sample: {text!r}")


class Wave7MotionInventoryEdgeCases(unittest.TestCase):
    def test_symlinked_dirs_non_utf8_and_comment_split_css_var(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "schemas/motion-scale").mkdir(parents=True)
            (root / "schemas/motion-scale/motion-scale.json").write_text(json.dumps(SCALE), encoding="utf-8")
            web = root / "webviews/src"
            swift = root / "Packages/macOS/CmuxNext/Sources/App"
            web.mkdir(parents=True)
            swift.mkdir(parents=True)
            ext = root / "ext_dir"
            ext.mkdir()
            (ext / "Leak.css").write_text(".x { transition: opacity 150ms; }\n", encoding="utf-8")
            (web / "SymDir.css").symlink_to(ext)
            (swift / "SymDir.swift").symlink_to(ext)
            (web / "bad.ts").write_bytes(b"const x = 'transition: 150ms'; \xff\xfe\n")
            (web / "commented.css").write_text(
                ":root { --local-dur/*c*/: 150ms; }\n.a { transition: opacity var(--local-dur); }\n",
                encoding="utf-8",
            )
            (web / "tmpl_var.ts").write_text(
                "const css = `--tmpl-dur: 150ms`;\n",
                encoding="utf-8",
            )
            (web / "slash_var.ts").write_text(
                "el.style.setProperty('--slash-dur' // note\n, '150ms');\n",
                encoding="utf-8",
            )
            (swift / "Col.swift").write_text(
                "let c = NSColor(red: 1, green: 0, blue: 0, alpha: 1)\n", encoding="utf-8"
            )
            baseline = root / "baseline.tsv"
            baseline.write_text("", encoding="utf-8")
            res = subprocess.run(
                [
                    sys.executable,
                    "-I",
                    str(SCRIPTS / "check-motion-tokens.py"),
                    "--root",
                    str(root),
                    "--baseline",
                    str(baseline),
                ],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("webviews/src/commented.css", res.stdout)
            self.assertIn("webviews/src/tmpl_var.ts", res.stdout)
            self.assertIn("webviews/src/slash_var.ts", res.stdout)
            self.assertIn("Packages/macOS/CmuxNext/Sources/App/Col.swift", res.stdout)
            self.assertNotIn("Leak.css", res.stdout)
            self.assertNotIn("SymDir", res.stdout)

    def test_managed_pool_closes_on_normal_exit_and_terminates_on_interrupt(self) -> None:
        if str(SCRIPTS) not in sys.path:
            sys.path.insert(0, str(SCRIPTS))
        import motion_inventory as mi

        fake_ok = mock.MagicMock()
        with mock.patch.object(mi, "open_pool", return_value=fake_ok):
            with mi.managed_pool() as p:
                self.assertIs(p, fake_ok)
        fake_ok.close.assert_called_once()
        fake_ok.terminate.assert_not_called()
        fake_ok.join.assert_called_once()

        fake_err = mock.MagicMock()
        with mock.patch.object(mi, "open_pool", return_value=fake_err):
            with self.assertRaises(KeyboardInterrupt):
                with mi.managed_pool() as p:
                    self.assertIs(p, fake_err)
                    raise KeyboardInterrupt("stop")
        fake_err.terminate.assert_called_once()
        fake_err.close.assert_not_called()
        fake_err.join.assert_called_once()


if __name__ == "__main__":
    unittest.main()
