"""Parity and mock-safety tests for Non-Rust Syscall Wave 6."""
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
for _p in (SCRIPTS_DIR, ROOT / "scripts", ROOT / "scripts" / "measure"):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class TestCmuxNonRustSyscallWave6(unittest.TestCase):
    def test_bench_memory_proc_and_store_files_and_mock_safety(self) -> None:
        mod = _load("test_w6_bench_memory", "scripts/cmux-next/bench_memory.py")
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            proc = base / "proc"
            pdir = proc / "4040"
            pdir.mkdir(parents=True)
            (pdir / "stat").write_bytes(b"4040 (acpmux) S 100 4040 4040 0\n")
            (pdir / "cmdline").write_bytes(b"/app/acpmux\x00daemon\x00run\x00")
            (pdir / "environ").write_bytes(b"HOME=/Users/x\x00ACPMUX_HOME=/tmp/ah\x00ACPMUX_SOCKET=/tmp/s.sock\x00")

            self.assertEqual(mod._linux_process_table(proc=str(proc)), [(4040, 100, "/app/acpmux daemon run")])
            env_s = mod._linux_proc_env_string(4040, proc=str(proc))
            self.assertEqual(mod.acpmux_env_words(env_s), {"ACPMUX_HOME": "/tmp/ah", "ACPMUX_SOCKET": "/tmp/s.sock"})

            fake_ps = subprocess.CompletedProcess(["ps"], 0, stdout="505 1 /bin/demo\n", stderr="")
            with mock.patch.object(mod.subprocess, "run", return_value=fake_ps) as mocked:
                self.assertEqual(mod.process_table(), [(505, 1, "/bin/demo")])
                mocked.assert_called_once()

            # store_files respects limit and matches lstat
            store = base / "store"
            (store / "sub").mkdir(parents=True)
            (store / "sub" / "a.db").write_bytes(b"12345")
            with mock.patch.object(mod, "store_roots", return_value=[str(store)]):
                got = mod.store_files("bundle")
                self.assertEqual(len(got), 1)
                self.assertEqual(got[str(store / "sub" / "a.db")][0], 5)

    def test_codex_pool_linux_rss_cpu_and_mock_safety(self) -> None:
        mod = _load("test_w6_codex_pool", "scripts/measure/codex-pool.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            pdir = proc / "777"
            pdir.mkdir()
            (pdir / "statm").write_text("1000 250 100 10 0 200 0\n", encoding="utf-8")
            # fields after ') ': state(0) ppid(1) ... utime(11) stime(12)
            fields = ["S", "1", "777", "777", "0", "0", "0", "0", "0", "0", "0", "150", "50"]
            (pdir / "stat").write_bytes(f"777 (codex) {' '.join(fields)}\n".encode("utf-8"))

            self.assertEqual(mod._linux_rss_kib([777], proc=str(proc)), 250 * mod._PAGE_KIB)
            self.assertAlmostEqual(mod._linux_cpu_s([777], proc=str(proc)), 200.0 / mod._CLK_TCK)

            fake_ps = subprocess.CompletedProcess(["ps"], 0, stdout="1234\n", stderr="")
            with mock.patch.object(mod.subprocess, "run", return_value=fake_ps) as mocked:
                self.assertEqual(mod.rss_kib([777]), 1234)
                mocked.assert_called_once()

    def test_check_scripts_scandir_parity(self) -> None:
        v2 = _load("test_w6_v2", "scripts/cmux-next/check-v2-app-callers.py")
        sio = _load("test_w6_sio", "scripts/cmux-next/check-sans-io.py")
        sts = _load("test_w6_sts", "scripts/cmux-next/check-swift-type-scale.py")
        fh = _load("test_w6_fh", "scripts/cmux-next/check-fixture-host-names.py")

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # v2
            src = root / v2.SOURCE_ROOT
            (src / "Sub").mkdir(parents=True)
            (src / "Sub" / "Call.swift").write_text("", encoding="utf-8")
            self.assertEqual(v2._source_rel_paths(root), [f"{v2.SOURCE_ROOT}/Sub/Call.swift"])

            # sans-io skips tests/benches/examples and preserves sorted DFS order
            crates = root / "crates"
            (crates / "a" / "src").mkdir(parents=True)
            (crates / "a" / "tests").mkdir(parents=True)
            (crates / "a" / "src" / "lib.rs").write_text("", encoding="utf-8")
            (crates / "a" / "tests" / "skip.rs").write_text("", encoding="utf-8")
            self.assertEqual(list(sio.rust_files(str(crates))), [str(crates / "a" / "src" / "lib.rs")])

            # swift-type-scale
            sts_base = root / sts.SOURCES
            (sts_base / "UI").mkdir(parents=True)
            (sts_base / "UI" / "Font.swift").write_text("", encoding="utf-8")
            self.assertIn(f"{sts.SOURCES}/UI/Font.swift", [r for r, _ in sts.sources(str(root))])

            # fixture-host-names skips node_modules
            (root / "Packages" / "Tests" / "node_modules").mkdir(parents=True)
            (root / "Packages" / "Tests" / "node_modules" / "skip.swift").write_text("", encoding="utf-8")
            (root / "Packages" / "Tests" / "FixtureTests.swift").write_text("", encoding="utf-8")
            got_fh = fh.fixture_files(str(root))
            self.assertFalse(any("node_modules" in r for r in got_fh))


if __name__ == "__main__":
    unittest.main()
