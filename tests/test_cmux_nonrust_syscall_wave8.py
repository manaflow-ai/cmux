"""Parity and mock-safety tests for Non-Rust Syscall Wave 8."""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
for _p in (ROOT / "scripts", ROOT / "scripts" / "journeys" / "tui-kit"):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class TestCmuxNonRustSyscallWave8(unittest.TestCase):
    def test_github_git_gate_linux_process_args_and_mock_safety(self) -> None:
        mod = _load("test_w8_ggg", "scripts/github_git_gate.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            pdir = proc / "321"
            pdir.mkdir()
            (pdir / "stat").write_bytes(b"321 (git) S 100 321 321 0\n")
            (pdir / "cmdline").write_bytes(b"git\x00push\x00origin\x00")
            self.assertEqual(mod._linux_process_args(321, proc=str(proc)), (100, "git push origin"))
            self.assertEqual(mod._linux_process_args(9999999, proc=str(proc)), (0, ""))

            fake_ps = subprocess.CompletedProcess(["ps"], 0, stdout="44 git fetch\n", stderr="")
            with mock.patch.object(mod.subprocess, "run", return_value=fake_ps) as mocked:
                self.assertEqual(mod.process_args(321), (44, "git fetch"))
                mocked.assert_called_once()

    def test_heavy_profile_linux_proc_and_mock_safety(self) -> None:
        mod = _load("test_w8_hp", "scripts/journeys/tui-kit/heavy_profile.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            pdir = proc / "808"
            pdir.mkdir()
            (pdir / "comm").write_text("tuikit\n", encoding="utf-8")
            (pdir / "cmdline").write_bytes(b"python3\x00tuikit.py\x00serve\x00--dir\x00/tmp/x\x00")
            self.assertEqual(mod._linux_pid_comm(808, proc=str(proc)), "tuikit")
            self.assertEqual(mod._linux_pid_args(808, proc=str(proc)), "python3 tuikit.py serve --dir /tmp/x")
            self.assertEqual(mod._linux_all_args(proc=str(proc)), ["python3 tuikit.py serve --dir /tmp/x"])

            fake_ps = subprocess.CompletedProcess(["ps"], 0, stdout="/Apps/cmux.app/Contents/MacOS/cmux\n", stderr="")
            with mock.patch.object(mod.subprocess, "run", return_value=fake_ps) as mocked:
                self.assertEqual(mod.App.bundle_of(808), "/Apps/cmux.app")
                mocked.assert_called_once()

    def test_dev_build_dedup_proc_and_scandir_and_mock_safety(self) -> None:
        mod = _load("test_w8_dbd", "scripts/dev-build-dedup.py")
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            proc = base / "proc"
            pdir = proc / "515"
            pdir.mkdir(parents=True)
            (pdir / "comm").write_text("cmux\n", encoding="utf-8")
            (pdir / "cmdline").write_bytes(b"/Apps/cmux.app/Contents/MacOS/cmux\x00--flag\x00")
            rows = mod._linux_snapshot_processes(proc=str(proc))
            self.assertEqual(rows, [(515, "cmux", "/Apps/cmux.app/Contents/MacOS/cmux --flag")])

            bundle = base / "b"
            (bundle / ".git").mkdir(parents=True)
            (bundle / ".git" / "big").write_bytes(b"z" * 4096)
            (bundle / "sub").mkdir()
            (bundle / "sub" / "ok.bin").write_bytes(b"a" * 4096)
            got = mod._collect_files(bundle, 1024, False)
            self.assertEqual([e.path for e in got], [bundle / "sub" / "ok.bin"])
            self.assertGreater(mod.dir_allocated_bytes(bundle), 0)

    def test_local_build_cache_preflight_tree_size_and_writable(self) -> None:
        mod = _load("test_w8_lbcp", "scripts/local-build-cache-preflight.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "tree"
            (root / "sub").mkdir(parents=True)
            f = root / "sub" / "a.bin"
            f.write_bytes(b"hello")
            os.symlink(str(f), root / "sub" / "link.bin")
            self.assertEqual(mod._scandir_tree_size(root), 5)
            mod.writable_tree(root, False)
            mod.writable_tree(root, True)
            self.assertTrue(os.access(f, os.W_OK))

    def test_top_level_scandir_helpers(self) -> None:
        ld = _load("test_w8_ld", "scripts/localization_defaults.py")
        sam = _load("test_w8_sam", "scripts/signed-app-manifest.py")
        val = _load("test_w8_val", "scripts/verify_app_libintl.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "Sources").mkdir()
            (root / ".build").mkdir()
            (root / "Sources" / "A.swift").write_text("", encoding="utf-8")
            (root / ".build" / "Skip.swift").write_text("", encoding="utf-8")
            self.assertEqual(ld.swift_files(root), [root / "Sources" / "A.swift"])

            app = root / "App.app"
            (app / "Contents").mkdir(parents=True)
            (app / "Contents" / "bin").write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 64)
            (app / "Contents" / "txt").write_text("hi", encoding="utf-8")
            self.assertEqual(sam.macho_files(app), ["Contents/bin"])
            self.assertEqual(val.scan(app), {})


if __name__ == "__main__":
    unittest.main()
