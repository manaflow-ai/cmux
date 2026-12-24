#!/usr/bin/env python3
"""Regression tests for Wave 11 scanner optimizations:
- scripts/cmux-next/check-scrollbars.sh
- scripts/cmux-next/check-removed-ui.py
- scripts/cmux-next/check-app-id-special-cases.py
- scripts/cmux-next/check-linux-export-sources.py
"""
from __future__ import annotations

import ast
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
import warnings
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPTS_DIR = REPO_ROOT / "scripts" / "cmux-next"
SCROLLBARS = SCRIPTS_DIR / "check-scrollbars.sh"
REMOVED_UI = SCRIPTS_DIR / "check-removed-ui.py"
APP_ID = SCRIPTS_DIR / "check-app-id-special-cases.py"
LINUX_EXPORT = SCRIPTS_DIR / "check-linux-export-sources.py"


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


class Wave11SyntaxAndPoolTests(unittest.TestCase):
    def test_python39_syntax_and_bash_check(self) -> None:
        for path in (SCROLLBARS, REMOVED_UI, APP_ID, LINUX_EXPORT):
            if path.suffix == ".sh":
                res = subprocess.run(["/bin/bash", "-n", str(path)], capture_output=True, text=True, timeout=30)
                self.assertEqual(res.returncode, 0, res.stderr)
                text = path.read_text(encoding="utf-8")
                marker = "<<'PY'\n"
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
        for mod_name, path in (
            ("_wave11_removed_ui", REMOVED_UI),
            ("_wave11_app_id", APP_ID),
        ):
            mod = _load_module(mod_name, path)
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


class Wave11CheckScrollbarsTests(unittest.TestCase):
    def test_split_block_comment_and_symlinks_and_fork_pool(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            web = root / "webviews" / "src"
            swift = root / "Packages" / "macOS" / "CmuxNext" / "Sources" / "Fixture"
            web.mkdir(parents=True)
            swift.mkdir(parents=True)

            # Symlinked dirs with source extensions must not crash or be opened as files.
            real_dir = root / "real_dir"
            real_dir.mkdir()
            (real_dir / "nested.css").write_text(".x { overflow: scroll; }\n", encoding="utf-8")
            os.symlink(real_dir, web / "Linked.css")
            os.symlink(real_dir, swift / "Linked.swift")

            # >260 clean files to exercise the fork-pool path.
            for i in range(270):
                (web / f"clean_{i}.ts").write_text(f"/* header {i} */\nexport const v{i} = {i};\n", encoding="utf-8")

            r_clean = subprocess.run(["/bin/bash", str(SCROLLBARS), str(root)], capture_output=True, text=True, timeout=30)
            self.assertEqual(r_clean.returncode, 0, r_clean.stdout + r_clean.stderr)
            self.assertEqual(r_clean.stdout.strip(), "check-scrollbars: ok")

            # Block comment splitting `overflow` and non-ASCII bytes around a hit.
            (web / "split.css").write_text(
                "/* café */\n.a { over/*split*/flow: scroll; }\n",
                encoding="utf-8",
            )
            r_hit = subprocess.run(["/bin/bash", str(SCROLLBARS), str(root)], capture_output=True, text=True, timeout=30)
            self.assertEqual(r_hit.returncode, 1, r_hit.stdout + r_hit.stderr)
            self.assertIn("webviews/src/split.css:2: overflow: scroll; use auto", r_hit.stdout)

            # Warn tier allows debt <= SCROLLBARS_WARN_MAX.
            env = dict(os.environ, SCROLLBARS_WARN_MAX="1")
            r_warn = subprocess.run(
                ["/bin/bash", str(SCROLLBARS), str(root)],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
            )
            self.assertEqual(r_warn.returncode, 0, r_warn.stdout + r_warn.stderr)
            self.assertIn("check-scrollbars: 1 hits are ratchet debt (ceiling 1)", r_warn.stdout)


class Wave11CheckRemovedUITests(unittest.TestCase):
    def test_extract_literal_needles(self) -> None:
        mod = _load_module("_wave11_removed_ui_needles", REMOVED_UI)
        self.assertEqual(
            mod._extract_literal_needles(r"AppHealthPopover|AppHealthPlaces|AppHealthPlace\b|AppHealthNativeCard", 0),
            (b"AppHealthPopover", b"AppHealthPlace", b"AppHealthNativeCard"),
        )
        self.assertEqual(
            mod._extract_literal_needles('<span aria-hidden="true"> ↗</span>', 0),
            ('<span aria-hidden="true"> ↗</span>'.encode("utf-8"),),
        )
        self.assertIsNone(mod._extract_literal_needles(r"(?i)SavePromptButton", 0))
        self.assertIsNone(mod._extract_literal_needles(r"foo.*bar", 0))
        self.assertIsNone(mod._extract_literal_needles(r"a|", 0))
        self.assertIsNone(mod._extract_literal_needles(r"foo\w+bar", 0))

    def test_fork_pool_ascii_utf8_crlf_and_regex_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True, timeout=30)
            subprocess.run(["git", "config", "user.email", "t@example.com"], cwd=root, check=True, timeout=30)
            subprocess.run(["git", "config", "user.name", "T"], cwd=root, check=True, timeout=30)

            src = root / "webviews" / "src"
            src.mkdir(parents=True)
            for i in range(270):
                (src / f"f{i}.ts").write_text(f"export const x{i} = {i};\n", encoding="utf-8")

            list_path = root / "removed-ui.json"
            rows = [
                {
                    "id": "utf8-arrow",
                    "what": "arrow",
                    "leo": "remove",
                    "ask": "ask-1",
                    "date": "2026-12-01",
                    "removed_by": "cmux#1",
                    "pattern": '<span aria-hidden="true"> ↗</span>',
                    "paths": ["webviews/src"],
                },
                {
                    "id": "boundary-word",
                    "what": "word",
                    "leo": "remove",
                    "ask": "ask-2",
                    "date": "2026-12-01",
                    "removed_by": "cmux#2",
                    "pattern": r"OldCard\b|OldCardFooter",
                    "paths": ["webviews/src"],
                },
                {
                    "id": "general-regex",
                    "what": "regex",
                    "leo": "remove",
                    "ask": "ask-3",
                    "date": "2026-12-01",
                    "removed_by": "cmux#3",
                    "pattern": r"banned_[0-9]+_tag",
                    "paths": ["webviews/src"],
                },
            ]
            list_path.write_text(json.dumps(rows), encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=root, check=True, timeout=30)

            r_clean = subprocess.run(
                [sys.executable, "-I", str(REMOVED_UI), "--root", str(root), "--list", str(list_path)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_clean.returncode, 0, r_clean.stdout + r_clean.stderr)
            self.assertIn("removed-ui: 3 removed elements checked, none back", r_clean.stdout)

            # Add hits with CRLF, UTF-8 arrow, word boundary, and general regex.
            (src / "hit.tsx").write_bytes(
                b'const a = 1;\r\nconst b = <span aria-hidden="true"> \xe2\x86\x97</span>;\r\n'
                b'const c = "OldCardX";\r\nconst d = OldCard;\r\nconst e = "banned_42_tag";\r\n'
            )
            subprocess.run(["git", "add", "webviews/src/hit.tsx"], cwd=root, check=True, timeout=30)

            r_hit = subprocess.run(
                [sys.executable, "-I", str(REMOVED_UI), "--root", str(root), "--list", str(list_path), "--json"],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_hit.returncode, 1, r_hit.stdout + r_hit.stderr)
            payload = json.loads(r_hit.stdout.splitlines()[-1])
            got = [(h["id"], h["file"], h["line"]) for h in payload["back"]]
            self.assertEqual(
                got,
                [
                    ("utf8-arrow", "webviews/src/hit.tsx", 2),
                    ("boundary-word", "webviews/src/hit.tsx", 4),
                    ("general-regex", "webviews/src/hit.tsx", 5),
                ],
            )


class Wave11CheckAppIdSpecialCasesTests(unittest.TestCase):
    def test_fused_rust_test_modules_symlinks_and_fork_pool(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "first-party-apps" / "home").mkdir(parents=True)
            (root / "scripts" / "cmux-next").mkdir(parents=True)
            (root / "scripts" / "cmux-next" / "app-id-special-cases-baseline.tsv").write_text("", encoding="utf-8")

            swift = root / "Packages" / "macOS" / "CmuxNext" / "Sources" / "App"
            rust_src = root / "cmux-tui" / "crates" / "demo" / "src"
            swift.mkdir(parents=True)
            rust_src.mkdir(parents=True)

            # Symlinked dirs named like source files must not crash.
            real_dir = root / "dir_target"
            real_dir.mkdir()
            os.symlink(real_dir, swift / "Linked.swift")
            os.symlink(real_dir, rust_src / "Fake.rs")

            # >260 files to exercise the fork-pool path.
            for i in range(270):
                (swift / f"File{i}.swift").write_text(f"let n{i} = {i}\n", encoding="utf-8")

            # External #[cfg(test)] mod must exclude hidden_test.rs and hidden_test/sub.rs.
            (rust_src / "lib.rs").write_text("#[cfg(test)]\nmod hidden_test;\n", encoding="utf-8")
            (rust_src / "hidden_test.rs").write_text('pub const ID: &str = "cmux/home";\n', encoding="utf-8")
            (rust_src / "hidden_test").mkdir()
            (rust_src / "hidden_test" / "sub.rs").write_text('pub const ID: &str = "cmux.home";\n', encoding="utf-8")

            r_clean = subprocess.run(
                [sys.executable, "-I", str(APP_ID), str(root)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_clean.returncode, 0, r_clean.stdout + r_clean.stderr)
            self.assertIn("check-app-id-special-cases: ok (0 baselined literal(s) in 0 file(s))", r_clean.stdout)

            # Real product hit with CRLF line endings.
            (rust_src / "prod.rs").write_bytes(b'fn f() {\r\n    let id = "cmux/home";\r\n}\r\n')
            r_hit = subprocess.run(
                [sys.executable, "-I", str(APP_ID), str(root), "--list"],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_hit.returncode, 0, r_hit.stdout + r_hit.stderr)
            self.assertIn('cmux-tui/crates/demo/src/prod.rs:2: "cmux/home"', r_hit.stdout)


class Wave11CheckLinuxExportSourcesTests(unittest.TestCase):
    def test_transitive_closure_nested_braces_and_symlink_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            src = pkg / "Sources" / "CmuxNextActions"
            src.mkdir(parents=True)
            (pkg / "LinuxActionExports").mkdir()
            (pkg / "LinuxActionExports" / "sources.txt").write_text("A.swift\n", encoding="utf-8")

            real_dir = pkg / "real_dir"
            real_dir.mkdir()
            os.symlink(real_dir, src / "Linked.swift")

            (src / "A.swift").write_text(
                textwrap.dedent("""
                    public struct RootType {
                        public var b: MidType
                    }
                """),
                encoding="utf-8",
            )
            (src / "B.swift").write_text(
                textwrap.dedent("""
                    public struct MidType {
                        func f() -> Bool { self.extraFlag }
                    }
                """),
                encoding="utf-8",
            )
            (src / "C.swift").write_text(
                textwrap.dedent("""
                    extension MidType {
                        var helper: Int {
                            let nested = { return 1 }
                            return nested()
                        }
                        var extraFlag: Bool { true }
                    }
                """),
                encoding="utf-8",
            )

            r_sources = subprocess.run(
                [sys.executable, "-I", str(LINUX_EXPORT), "--sources", str(pkg)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_sources.returncode, 0, r_sources.stdout + r_sources.stderr)
            self.assertEqual(r_sources.stdout.split(), ["A.swift", "B.swift", "C.swift"])

            r_main = subprocess.run(
                [sys.executable, "-I", str(LINUX_EXPORT), str(pkg)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_main.returncode, 0, r_main.stdout + r_main.stderr)
            self.assertIn("B.swift is not listed", r_main.stdout)
            self.assertIn("C.swift is not listed", r_main.stdout)


if __name__ == "__main__":
    unittest.main()
