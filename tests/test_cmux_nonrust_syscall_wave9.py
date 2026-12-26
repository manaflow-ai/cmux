"""Parity and mock-safety tests for Non-Rust Syscall Wave 9."""
from __future__ import annotations

import hashlib
import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
for _p in (ROOT / "scripts", ROOT / "scripts" / "cmux-next", ROOT / "scripts" / "perf", ROOT / "scripts" / "perf-bench", ROOT / "scripts" / "measure"):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class TestCmuxNonRustSyscallWave9(unittest.TestCase):
    def test_bench_startup_linux_proc_helpers_and_mock_safety(self) -> None:
        mod = _load("test_w9_bs", "scripts/cmux-next/bench-startup.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            (proc / "uptime").write_text("500.00 200.00\n", encoding="utf-8")
            pdir = proc / "400"
            pdir.mkdir()
            ticks = int(450 * mod._CLK_TCK)
            fields = ["S", "1"] + ["0"] * 17 + [str(ticks)]
            (pdir / "stat").write_bytes(f"400 (cmux) {' '.join(fields)}\n".encode("utf-8"))
            (pdir / "cmdline").write_bytes(b"/Apps/cmux DEV x.app/Contents/MacOS/cmux\x00--flag\x00")

            self.assertEqual(mod._linux_process_start_wall(400, 1000.0, proc=str(proc)), 950.0)
            rows = mod._linux_user_commands(uid=os.getuid(), proc=str(proc))
            self.assertEqual(rows, [(400, "/Apps/cmux DEV x.app/Contents/MacOS/cmux --flag")])

            fake_ps = subprocess.CompletedProcess(["ps"], 0, stdout="00:30\n", stderr="")
            with mock.patch.object(mod.subprocess, "run", return_value=fake_ps) as mocked:
                val = mod.process_start_wall(400)
                self.assertIsNotNone(val)
                mocked.assert_called_once()

    def test_session_real_linux_proc_helpers_and_mock_safety(self) -> None:
        mod = _load("test_w9_sr", "scripts/perf-bench/session_real.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            pdir = proc / "707"
            pdir.mkdir()
            fields = ["S", "1"] + ["0"] * 9 + ["100", "50"] + ["0"] * 8 + ["200"]
            (pdir / "stat").write_bytes(f"707 (cmux-tui) {' '.join(fields)}\n".encode("utf-8"))
            (pdir / "cmdline").write_bytes(b"/bin/cmux-tui\x00--socket\x00/tmp/s.sock\x00")
            self.assertEqual(mod._linux_pid_args(707, proc=str(proc)), "/bin/cmux-tui --socket /tmp/s.sock")
            table = mod._linux_process_table(uid=os.getuid(), proc=str(proc))
            self.assertIn(707, table)
            self.assertEqual(table[707][0], 1)
            self.assertEqual(table[707][1], 200 * mod._PAGE_KIB)

    def test_browser_engine_bench_proc_and_tree_bytes(self) -> None:
        mod = _load("test_w9_beb", "scripts/perf/browser_engine_bench.py")
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            proc = base / "proc"
            pdir = proc / "808"
            pdir.mkdir(parents=True)
            (pdir / "stat").write_bytes(b"808 (Helper) S 10 808 808 0\n")
            self.assertEqual(mod._linux_list_processes(proc=str(proc)), [(808, 10, "Helper")])

            tree = base / "app"
            (tree / "sub").mkdir(parents=True)
            (tree / "sub" / "a.bin").write_bytes(b"123456")
            os.symlink(str(tree / "sub" / "a.bin"), tree / "sub" / "link.bin")
            self.assertEqual(mod.tree_bytes(tree), 6)

    def test_hot_apply_nightly_sha256_and_dev_build_reuse(self) -> None:
        han = _load("test_w9_han", "scripts/measure/hot-apply-nightly.py")
        dbr = _load("test_w9_dbr", "scripts/dev-build-reuse.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            f = root / "sample.bin"
            f.write_bytes(b"wave9-digest-check")
            self.assertEqual(han.sha256(f), hashlib.sha256(b"wave9-digest-check").hexdigest())
            self.assertGreater(dbr._dir_allocated_bytes(root), 0)

    def test_scandir_helpers_parity(self) -> None:
        lc = _load("test_w9_lc", "scripts/localization_catalog.py")
        vbs = _load("test_w9_vbs", "scripts/validate-cmux-browser-skill.py")
        btm = _load("test_w9_btm", "scripts/blacksmith-testbox-source-mtimes.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "Resources").mkdir()
            (root / "Resources" / "Localizable.xcstrings").write_text("{}", encoding="utf-8")
            (root / "Packages" / "macOS" / "Pkg" / "Sources").mkdir(parents=True)
            (root / "Packages" / "macOS" / "Pkg" / "Sources" / "Sub.xcstrings").write_text("{}", encoding="utf-8")
            self.assertEqual(
                lc.discover(root),
                sorted([root / "Resources" / "Localizable.xcstrings", root / "Packages" / "macOS" / "Pkg" / "Sources" / "Sub.xcstrings"]),
            )

            sk = root / "skills" / "cmux-browser"
            sk.mkdir(parents=True)
            (sk / "SKILL.md").write_text("---\n---\n", encoding="utf-8")
            (sk / "run.sh").write_text("#!/bin/sh\n", encoding="utf-8")
            self.assertEqual(vbs._skill_files(root), [sk / "SKILL.md", sk / "run.sh"])

            entries = list(btm.source_entries(str(root)))
            self.assertIn(("F", str(sk / "SKILL.md")), entries)


if __name__ == "__main__":
    unittest.main()
