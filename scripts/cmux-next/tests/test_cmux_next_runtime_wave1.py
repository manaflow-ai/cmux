#!/usr/bin/env python3
"""Parity and mock-safety tests for scripts/cmux-next/ Runtime & Perf Wave 1."""
from __future__ import annotations

import hashlib
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]


def _load(name: str, rel: str, argv: list[str] | None = None):
    path = ROOT / rel
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    if argv is not None:
        with mock.patch.object(sys, "argv", argv):
            spec.loader.exec_module(mod)
    else:
        spec.loader.exec_module(mod)
    return mod


def _write_proc_entry(proc: Path, pid: int, comm: str, ppid: int, utime: int, stime: int, rss_pages: int, cmdline: bytes) -> None:
    d = proc / str(pid)
    d.mkdir(parents=True, exist_ok=True)
    fields = [
        "S", str(ppid), "1", "1", "0", "-1", "0",
        "0", "0", "0", "0",
        str(utime), str(stime), "15", "5",
        "20", "0", "1", "0", "100", "4096", str(rss_pages),
    ]
    (d / "stat").write_bytes(f"{pid} ({comm}) {' '.join(fields)}\n".encode("ascii"))
    (d / "comm").write_bytes((comm + "\n").encode("ascii"))
    (d / "statm").write_bytes(f"1000 {rss_pages} 10 1 0 100 0\n".encode("ascii"))
    (d / "cmdline").write_bytes(cmdline)


class CmuxNextRuntimeWave1Tests(unittest.TestCase):
    def test_bench_tui_service_proc_helpers(self):
        mod = _load("test_cn1_bts", "scripts/cmux-next/bench_tui_service.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td) / "proc"
            _write_proc_entry(proc, 100, "cmux-tui", 1, 100, 50, 256, b"cmux-tui\x00")
            t1 = proc / "100" / "task" / "100"
            t2 = proc / "100" / "task" / "101"
            t1.mkdir(parents=True)
            t2.mkdir(parents=True)
            (t1 / "children").write_text("200 201\n")
            (t2 / "children").write_text("201\n")
            (t1 / "status").write_text("voluntary_ctxt_switches:\t12\nnonvoluntary_ctxt_switches:\t3\n")
            (t2 / "status").write_text("voluntary_ctxt_switches:\t5\nnonvoluntary_ctxt_switches:\t2\n")
            (t1 / "stat").write_bytes(b"100 (main) S 1 1 1 0 -1 0 9 0 0 0 10 20 0 0 20 0 2 0 1 4096 10\n")
            (t2 / "stat").write_bytes(b"101 (surface-3-host) S 1 1 1 0 -1 0 4 0 0 0 3 7 0 0 20 0 2 0 1 4096 10\n")

            orig_linux = mod.LINUX
            mod.LINUX = True
            try:
                self.assertEqual(mod.ps_rss_kb(100, str(proc)), 256 * mod.PAGE_KB)
                self.assertAlmostEqual(mod.reaped_children_cpu(100, str(proc)), 20.0 / mod.HZ)
                cpu, sw = mod.cpu_and_switches(100, str(proc))
                self.assertAlmostEqual(cpu, 150.0 / mod.HZ)
                self.assertEqual(sw, 22)
                self.assertEqual(sorted(mod.children(100, str(proc))), [200, 201])
                tt = mod.thread_times(100, str(proc))
                self.assertEqual(tt, {("100", "main"): (10, 20, 9), ("101", "surface-*-host"): (3, 7, 4)})
            finally:
                mod.LINUX = orig_linux

    def test_cloud_chat_matrix_local_manifest_parity(self):
        mod = _load("test_cn1_ccm", "scripts/cmux-next/cloud-chat-matrix.py")
        with tempfile.TemporaryDirectory() as td:
            proj = Path(td)
            (proj / "src").mkdir()
            (proj / "src" / "main.rs").write_text("fn main() {}\n")
            os.symlink(proj / "src" / "main.rs", proj / "src" / "link.rs")
            fast = mod.local_manifest(proj, "")
            orig_walk = os.walk
            with mock.patch.object(mod.os, "walk", side_effect=orig_walk):
                slow = mod.local_manifest(proj, "")
            self.assertEqual(fast, slow)

    def test_restart_to_update_proc_and_mocks(self):
        with tempfile.TemporaryDirectory() as td:
            mod = _load("test_cn1_rtu", "scripts/cmux-next/restart-to-update-migration.py",
                        argv=["restart-to-update-migration.py", "--from", "1", "--out", td])
            proc = Path(td) / "proc"
            app = Path(td) / "cmux.app"
            exe = app / "Contents/MacOS/cmux"
            exe.parent.mkdir(parents=True)
            exe.write_text("")
            _write_proc_entry(proc, 300, "cmux", 1, 0, 0, 10, os.fsencode(str(exe)) + b"\x00")
            _write_proc_entry(proc, 301, "cmux-tui", 300, 0, 0, 10, b"/bin/cmux-tui\x00daemon\x00")
            self.assertEqual(mod._proc_app_pids(str(app), str(proc)), [300])
            procs = mod._proc_processes(str(app), str(proc))
            self.assertEqual(len(procs), 2)

            fake = mock.Mock(stdout=f" 300 {exe}\n")
            with mock.patch.object(mod, "run", return_value=fake) as mrun:
                self.assertEqual(mod.app_pids(str(app)), [300])
                mrun.assert_called_once()

    def test_typing_frame_bench_proc_and_mocks(self):
        with tempfile.TemporaryDirectory() as td:
            before = set(os.listdir(tempfile.gettempdir()))
            mod = _load("test_cn1_tfb", "scripts/cmux-next/typing-frame-bench.py",
                        argv=["typing-frame-bench.py", "--app", "/nonexistent.app", "--tag", "cn1-test", "--out", td])
            for name in set(os.listdir(tempfile.gettempdir())) - before:
                if name.startswith(("typing-work-cn1-test-", "cn1-test")):
                    shutil.rmtree(os.path.join(tempfile.gettempdir(), name), ignore_errors=True)
            proc = Path(td) / "proc"
            _write_proc_entry(proc, 400, "WindowServer", 1, 120, 30, 50, b"WindowServer\x00")
            _write_proc_entry(proc, 401, "Helper", 400, 10, 5, 20, b"/App/cmux Helper\x00--type=renderer\x00")
            tdir = proc / "400" / "task" / "400"
            tdir.mkdir(parents=True)
            (tdir / "children").write_text("401\n")

            self.assertAlmostEqual(mod._proc_cpu_seconds(400, str(proc)), 150.0 / mod._CLK_TCK)
            self.assertEqual(mod._proc_pgrep_exact("WindowServer", str(proc)), 400)
            helpers = mod._proc_helpers(400, str(proc))
            self.assertEqual(len(helpers), 1)
            self.assertEqual(helpers[0]["kind"], "renderer")
            self.assertTrue(helpers[0]["helper"])

            fake_cpu = mock.Mock(stdout="00:01:05\n")
            with mock.patch.object(mod.subprocess, "run", return_value=fake_cpu) as mrun:
                self.assertEqual(mod.cpu_seconds(400), 65.0)
                mrun.assert_called_once()


if __name__ == "__main__":
    unittest.main()
