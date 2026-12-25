"""Parity and mock-safety tests for Non-Rust Syscall Wave 11 (Finale)."""
from __future__ import annotations

import contextlib
import hashlib
import importlib.util
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
for _p in (ROOT / "scripts", ROOT / "scripts" / "cmux-next", ROOT / "scripts" / "cmux-next" / "notices"):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class TestCmuxNonRustSyscallWave11(unittest.TestCase):
    def test_linux_proc_helpers_and_mock_safety(self) -> None:
        pb = _load("test_w11_pb", "scripts/cmux-next/perf-budgets.py")
        tr = _load("test_w11_tr", "scripts/cmux-next/trace.py")
        tt = _load("test_w11_tt", "scripts/cmux-next/tag_teardown.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            p1 = proc / "301"
            p1.mkdir()
            # fields after (comm): state, ppid, pgid, ... utime(11), stime(12), ..., starttime(19)
            fields = ["S", "1", "301"] + ["0"] * 8 + ["12", "3"] + ["0"] * 6 + ["9999"]
            (p1 / "stat").write_bytes(f"301 (yes) {' '.join(fields)}\n".encode("utf-8"))
            (p1 / "cmdline").write_bytes(b"/usr/bin/yes\x00")

            p2 = proc / "302"
            p2.mkdir()
            fields_z = ["Z", "301", "301"] + ["0"] * 17
            (p2 / "stat").write_bytes(f"302 (defunct) {' '.join(fields_z)}\n".encode("utf-8"))

            self.assertTrue(pb._linux_pids_have_cpu([301], proc=str(proc)))
            self.assertFalse(pb._linux_pids_have_cpu([302], proc=str(proc)))

            rows = tr._linux_pid_ppid_command(proc=str(proc))
            self.assertIn((301, 1, "/usr/bin/yes"), rows)
            self.assertEqual(tr._linux_pgid_live_members(301, proc=str(proc)), [301])

            table = tt._linux_proc_table(proc=str(proc))
            self.assertEqual(table[301], (1, "9999", "/usr/bin/yes"))

            fake_ps = subprocess.CompletedProcess(["ps"], 0, stdout="301 1 Mon Jan 1 00:00:00 2026 /usr/bin/yes\n", stderr="")
            with mock.patch.object(tt.subprocess, "run", return_value=fake_ps) as mocked:
                got = tt.TagTeardown._table()
                self.assertEqual(got[301][0], 1)
                mocked.assert_called_once()

    def test_web_bundle_and_scandir_helpers(self) -> None:
        wbr = _load("test_w11_wbr", "scripts/cmux-next/web-bundle-report.py")
        pwc = _load("test_w11_pwc", "scripts/cmux-next/pack-webviews-chunks.py")
        gsa = _load("test_w11_gsa", "scripts/cmux-next/notices/ghostty_source_archive.py")
        ic = _load("test_w11_ic", "scripts/cmux-next/idle_cpu.py")
        oc = _load("test_w11_oc", "scripts/cmux-next/optchat-chief-input-key.py")

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            tree = root / "bundle"
            (tree / "sub").mkdir(parents=True)
            (tree / ".git").mkdir()
            (tree / ".git" / "config").write_text("x", encoding="utf-8")
            (tree / "sub" / "app.js").write_bytes(b"console.log(1);\n")
            (tree / "sub" / "skip.txt").write_bytes(b"hello")

            self.assertEqual(wbr._scandir_dir_bytes(tree / "sub"), 21)
            cands: list[Path] = []
            pwc._collect_dir(tree / "sub", cands)
            self.assertEqual(cands, [tree / "sub" / "app.js"])

            self.assertEqual(gsa._package_files(tree), ["sub/app.js", "sub/skip.txt"])

            self.assertEqual(
                oc._sha256_path(tree / "sub" / "app.js"),
                hashlib.sha256(b"console.log(1);\n").hexdigest(),
            )

            home = root / "home"
            ch = home / "Library/Application Support/com.cmux.x/Chromium/Cache"
            ch.mkdir(parents=True)
            (ch / "a.bin").write_bytes(b"12345")
            self.assertEqual(ic.chromium_dirs(home), [{"name": "Cache", "bytes": 5}])


if __name__ == "__main__":
    unittest.main()
