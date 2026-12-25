"""Parity and mock-safety tests for Non-Rust Syscall Wave 7."""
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
SCRIPTS_DIR = ROOT / "scripts" / "cmux-next"
for _p in (SCRIPTS_DIR, ROOT / "scripts", ROOT / "scripts" / "perf-bench"):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class TestCmuxNonRustSyscallWave7(unittest.TestCase):
    def test_hybrid_ref_capture_linux_worker_started_and_mock_safety(self) -> None:
        mod = _load("test_w7_hrc", "scripts/cmux-next/hybrid_ref_capture.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            (proc / "uptime").write_text("1000.00 500.00\n", encoding="utf-8")
            # pid 200 -> ppid 100 (Runner.Worker) started at 900s (900 * CLK_TCK)
            ticks = int(900 * mod._CLK_TCK)
            fields_child = ["S", "100"] + ["0"] * 17 + [str(ticks)]
            fields_worker = ["S", "1"] + ["0"] * 17 + [str(ticks)]
            (proc / "200").mkdir()
            (proc / "200" / "stat").write_bytes(f"200 (python3) {' '.join(fields_child)}\n".encode("utf-8"))
            (proc / "200" / "cmdline").write_bytes(b"python3\x00script.py\x00")
            (proc / "100").mkdir()
            (proc / "100" / "stat").write_bytes(f"100 (Runner.Worker) {' '.join(fields_worker)}\n".encode("utf-8"))
            (proc / "100" / "cmdline").write_bytes(b"/opt/runner/Runner.Worker\x00")

            now = 5000.0
            self.assertEqual(mod._linux_worker_started(now, 200, proc=str(proc)), 4900.0)
            # Explicit ps callable bypasses /proc path
            self.assertEqual(mod.worker_started(now, 200, ps=lambda _p: "1 01:40 Runner.Worker"), 4900.0)

    def test_bench_cli_storm_linux_proc_and_mock_safety(self) -> None:
        mod = _load("test_w7_bcs", "scripts/cmux-next/bench_cli_storm.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            pdir = proc / "4242"
            pdir.mkdir()
            (pdir / "statm").write_text("1000 128 50 10 0 80 0\n", encoding="utf-8")
            (pdir / "comm").write_text("cmux\n", encoding="utf-8")
            (pdir / "cmdline").write_bytes(b"/Apps/cmux DEV foo.app/Contents/MacOS/cmux DEV\x00")
            self.assertEqual(mod._linux_rss_kb(4242, proc=str(proc)), 128 * mod._PAGE_KIB)
            self.assertEqual(mod._linux_pid_comm(4242, proc=str(proc)), "cmux")
            self.assertEqual(mod._linux_pid_for_needle("cmux DEV foo.app/Contents/MacOS/cmux DEV", proc=str(proc)), 4242)

            with mock.patch.object(mod, "run", return_value="999\n") as mocked:
                self.assertEqual(mod.rss_kb(4242), 999)
                mocked.assert_called_once()

    def test_acpmux_overhead_bench_linux_proc_and_mock_safety(self) -> None:
        mod = _load("test_w7_aob", "scripts/cmux-next/acpmux-overhead-bench.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            for pid, state, ppid, rss_pages in [(10, "S", 1, 50), (11, "Z", 10, 0)]:
                pdir = proc / str(pid)
                pdir.mkdir()
                fields = [state, str(ppid)] + ["0"] * 19 + [str(rss_pages)]
                (pdir / "stat").write_bytes(f"{pid} (p) {' '.join(fields)}\n".encode("utf-8"))
            self.assertTrue(mod._linux_alive(10, proc=str(proc)))
            self.assertFalse(mod._linux_alive(11, proc=str(proc)))
            self.assertFalse(mod._linux_alive(999, proc=str(proc)))
            table = mod._linux_proc_table(proc=str(proc))
            self.assertEqual(table[10], (1, 50 * mod._PAGE_KIB))

            fake_ps = subprocess.CompletedProcess(["ps"], 0, stdout="S+\n", stderr="")
            with mock.patch.object(mod.subprocess, "run", return_value=fake_ps) as mocked:
                self.assertTrue(mod.alive(10))
                mocked.assert_called_once()

    def test_busy_holder_linux_command_and_mock_safety(self) -> None:
        mod = _load("test_w7_bh", "scripts/perf-bench/busy_holder.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            pdir = proc / "303"
            pdir.mkdir()
            (pdir / "cmdline").write_bytes(b"python3\x00busy_holder.py\x00--tok\x00abc\x00")
            self.assertEqual(mod._linux_command_of(303, proc=str(proc)), "python3 busy_holder.py --tok abc")
            self.assertEqual(mod._linux_command_of(9999999, proc=str(proc)), "")

            fake_ps = subprocess.CompletedProcess(["ps"], 0, stdout="busy_holder tok1\n", stderr="")
            with mock.patch.object(mod.subprocess, "run", return_value=fake_ps) as mocked:
                self.assertTrue(mod.is_ours(303, "tok1"))
                mocked.assert_called_once()

    def test_check_scripts_scandir_parity(self) -> None:
        dbs = _load("test_w7_dbs", "scripts/cmux-next/check-dev-build-state.py")
        psg = _load("test_w7_psg", "scripts/cmux-next/check-perf-source-guard.py")
        trd = _load("test_w7_trd", "scripts/cmux-next/check-test-redefinitions.py")
        sin = _load("test_w7_sin", "scripts/cmux-next/check-session-info-names.py")

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # check-perf-source-guard
            src = root / psg.SOURCES
            (src / "Sub").mkdir(parents=True)
            (src / "Sub" / "A.swift").write_text("", encoding="utf-8")
            self.assertEqual(psg.swift_files(str(root)), [f"{psg.SOURCES}/Sub/A.swift"])

            # check-test-redefinitions skips __pycache__
            (root / "tests" / "__pycache__").mkdir(parents=True)
            (root / "tests" / "__pycache__" / "skip.py").write_text("", encoding="utf-8")
            (root / "tests" / "test_ok.py").write_text("", encoding="utf-8")
            self.assertEqual(trd.test_files(root), [root / "tests" / "test_ok.py"])

            # check-dev-build-state
            first_scope, first_ext = dbs.SCOPES[0]
            (root / first_scope).mkdir(parents=True, exist_ok=True)
            (root / first_scope / f"Sample{first_ext}").write_text("", encoding="utf-8")
            self.assertIn(f"{first_scope}/Sample{first_ext}", dbs.files(root))

            # check-session-info-names
            (root / sin.TREE / "sub").mkdir(parents=True, exist_ok=True)
            (root / sin.TREE / "sub" / "x.rs").write_text("", encoding="utf-8")
            self.assertIn(f"{sin.TREE}/sub/x.rs", list(sin.files(str(root))))


if __name__ == "__main__":
    unittest.main()
