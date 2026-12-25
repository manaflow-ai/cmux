"""Unit tests for manaflow-ai/cmux Non-Rust Hot-Path Wave 2."""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts" / "cmux-next"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class Wave2ParityTests(unittest.TestCase):
    def test_rust_panic_ratchet_allow_scan(self) -> None:
        mod = _load("rust_panic_ratchet_t", "scripts/cmux-next/rust_panic_ratchet.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "cmux-tui" / "crates" / "demo" / "src"
            src.mkdir(parents=True)
            (src / "clean.rs").write_text("pub fn ok() -> i32 { 1 }\n", encoding="utf-8")
            (src / "bad.rs").write_text("#[allow(clippy::unwrap_used)]\nfn f() {}\n", encoding="utf-8")
            (src / "exp.rs").write_text("#[expect(clippy::unwrap_used)]\nfn g() {}\n", encoding="utf-8")
            tests_dir = root / "cmux-tui" / "crates" / "demo" / "tests"
            tests_dir.mkdir()
            (tests_dir / "t.rs").write_text("#[allow(clippy::unwrap_used)]\nfn t() {}\n", encoding="utf-8")
            bad = mod._allow_scan(str(root), str(root / "cmux-tui" / "crates"))
            self.assertEqual(len(bad), 2)
            self.assertTrue(any("bad.rs:1" in line for line in bad))
            self.assertTrue(any("exp.rs:1" in line and "use allow, not expect" in line for line in bad))

    def test_tui_binary_cas_and_dev_cas_seed_and_discover_files(self) -> None:
        tbc = _load("tui_binary_cas_t", "scripts/cmux-next/tui_binary_cas.py")
        dcs = _load("dev_cas_seed_t", "scripts/cmux-next/dev_cas_seed.py")
        tai = _load("check_tai_t", "scripts/cmux-next/check-test-arguments-isolation.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "target").mkdir()
            (root / "target" / "skip.o").write_bytes(b"skip")
            (root / "src").mkdir()
            (root / "src" / "a.rs").write_bytes(b"fn a() {}\n")
            os.symlink("a.rs", str(root / "src" / "link.rs"))
            h1 = tbc._hash_tree_fs(root)
            self.assertEqual(len(h1), 64)
            self.assertEqual(dcs.tree_bytes(root / "src"), len(b"fn a() {}\n") + len("a.rs"))

            pkgs = root / "Packages"
            (pkgs / "PkgA" / "Sources" / "Mod").mkdir(parents=True)
            (pkgs / "PkgA" / "Tests" / "ModTests").mkdir(parents=True)
            (pkgs / "PkgA" / "Package.swift").write_text("// pkg\n", encoding="utf-8")
            (pkgs / "PkgA" / "Sources" / "Mod" / "A.swift").write_text("// src\n", encoding="utf-8")
            (pkgs / "PkgA" / "Tests" / "ModTests" / "T.swift").write_text("// test\n", encoding="utf-8")
            manifests, tests = tai._walk_packages(root)
            self.assertEqual(manifests, [pkgs / "PkgA" / "Package.swift"])
            self.assertEqual(tests, [pkgs / "PkgA" / "Tests" / "ModTests" / "T.swift"])


if __name__ == "__main__":
    unittest.main()
