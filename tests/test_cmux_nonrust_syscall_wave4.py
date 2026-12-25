"""Parity and mock-safety tests for Non-Rust Syscall Wave 4."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS_DIR = ROOT / "scripts" / "cmux-next"
for _p in (SCRIPTS_DIR, SCRIPTS_DIR / "notices", ROOT / "scripts"):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class TestCmuxNonRustSyscallWave4(unittest.TestCase):
    def test_hot_apply_ffi_macho_archs_app_pid_and_sha256(self) -> None:
        mod = _load("test_w4_hot_apply_ffi", "scripts/cmux-next/hot_apply_ffi.py")
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            # Thin arm64 little-endian Mach-O 64-bit
            thin = base / "thin.dylib"
            thin.write_bytes(struct.pack("<III", 0xFEEDFACF, 0x0100000C, 0) + b"\x00" * 32)
            self.assertEqual(mod._macho_archs(thin), ["arm64"])
            self.assertEqual(mod.archs(thin), ["arm64"])

            # Universal fat arm64 + x86_64
            fat = base / "fat.dylib"
            fat_bytes = (
                struct.pack(">II", 0xCAFEBABE, 2)
                + struct.pack(">IIIII", 0x0100000C, 0, 4096, 16, 12)
                + struct.pack(">IIIII", 0x01000007, 3, 8192, 16, 12)
            )
            fat.write_bytes(fat_bytes)
            self.assertEqual(mod._macho_archs(fat), ["arm64", "x86_64"])
            self.assertEqual(mod.archs(fat), ["arm64", "x86_64"])

            # Non-Mach-O returns None from parser
            txt = base / "plain.txt"
            txt.write_bytes(b"not a macho binary")
            self.assertIsNone(mod._macho_archs(txt))
            self.assertEqual(mod.sha256_file(txt), hashlib.sha256(b"not a macho binary").hexdigest())

            # Mock safety: monkeypatching _run bypasses pure-Python Mach-O parser
            fake_lipo = subprocess.CompletedProcess(["lipo"], 0, stdout="arm64e\n", stderr="")
            with mock.patch.object(mod, "_run", return_value=fake_lipo) as mocked:
                self.assertEqual(mod.archs(thin), ["arm64e"])
                mocked.assert_called_once()

            # Synthetic /proc for _linux_app_pid
            proc = base / "proc"
            p1 = proc / "31337"
            p1.mkdir(parents=True)
            exe = str(base / "App.app/Contents/MacOS/cmux")
            (p1 / "cmdline").write_bytes(f"{exe}\x00--flag\x00".encode("utf-8"))
            self.assertEqual(mod._linux_app_pid(exe, exe, proc=str(proc)), 31337)
            self.assertIsNone(mod._linux_app_pid("/no/such/exe", "/no/such/exe", proc=str(proc)))

    def test_prepush_gate_linux_pid_ppid_and_mock_safety(self) -> None:
        mod = _load("test_w4_prepush_gate", "scripts/cmux-next/prepush-gate.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            for pid, comm, ppid in [(100, "parent", 1), (101, "child (with parens)", 100), (102, "grandchild", 101)]:
                pdir = proc / str(pid)
                pdir.mkdir()
                (pdir / "stat").write_bytes(f"{pid} ({comm}) S {ppid} 100 100 0\n".encode("utf-8"))
            kids = mod._linux_pid_ppid(proc=str(proc))
            self.assertEqual(kids[100], [101])
            self.assertEqual(kids[101], [102])

            fake_ps = subprocess.CompletedProcess(["ps"], 0, stdout="201 200\n202 201\n", stderr="")
            with mock.patch.object(mod.subprocess, "run", return_value=fake_ps) as mocked:
                self.assertEqual(sorted(mod._descendants(200)), [201, 202])
                mocked.assert_called_once()

    def test_web_bundle_key_output_digest_and_read_digest(self) -> None:
        mod = _load("test_w4_web_bundle_key", "scripts/cmux-next/web-bundle-key.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            f = root / "sample.bin"
            f.write_bytes(b"hello-wave4")
            self.assertEqual(mod._read_digest(str(f)), hashlib.sha256(b"hello-wave4").hexdigest())

            # Create nested dirs matching OUTPUTS[0] and compare output_digest with os.walk reference
            first_out = mod.OUTPUTS[0]
            out_base = root / first_out
            if out_base.suffix:
                out_base.parent.mkdir(parents=True, exist_ok=True)
                out_base.write_text("x", encoding="utf-8")
            else:
                (out_base / "b").mkdir(parents=True)
                (out_base / "a").mkdir(parents=True)
                (out_base / "b" / "2.js").write_text("two", encoding="utf-8")
                (out_base / "a" / "1.js").write_text("one", encoding="utf-8")
                (out_base / "a" / ".DS_Store").write_text("skip", encoding="utf-8")

            got = mod.output_digest(str(root), save=False)
            # Compute reference with os.walk
            h = hashlib.sha256()
            abs_root = os.path.abspath(str(root))
            for top in mod.OUTPUTS:
                base = os.path.join(abs_root, top)
                if os.path.isfile(base):
                    files = [base]
                elif os.path.isdir(base):
                    files = []
                    for d, dirs, names in os.walk(base):
                        dirs.sort()
                        files += [os.path.join(d, n) for n in sorted(names) if n not in mod.IGNORED_NAMES]
                else:
                    h.update(f"missing {top}\n".encode())
                    continue
                if not files:
                    h.update(f"empty {top}\n".encode())
                for path in files:
                    rel = os.path.relpath(path, abs_root)
                    h.update(f"{rel}\0{mod._read_digest(path)}\n".encode())
            self.assertEqual(got, h.hexdigest())

    def test_ios_notices_helpers(self) -> None:
        mod = _load("test_w4_ios_notices", "scripts/cmux-next/notices/ios_notices.py")
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            macho = base / "bin"
            macho.write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 64)
            asset = base / "asset.txt"
            asset.write_bytes(b"hello world")
            self.assertTrue(mod._is_macho_file(str(macho)))
            self.assertFalse(mod._is_macho_file(str(asset)))
            self.assertEqual(mod._sha256_file(asset), hashlib.sha256(b"hello world").hexdigest())

    def test_chromium_live_proc_and_scan(self) -> None:
        mod = _load("test_w4_chromium_live", "scripts/cmux-next/chromium-live.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            proc = root / "proc"
            pdir = proc / "8080"
            pdir.mkdir(parents=True)
            (pdir / "stat").write_bytes(b"8080 (python3) S 1 8080 8080 0\n")
            (pdir / "cmdline").write_bytes(b"python3\x00chromium-live.py\x00_watch\x00")
            self.assertEqual(mod._linux_pid_args(8080, proc=str(proc)), "python3 chromium-live.py _watch")
            self.assertEqual(mod._linux_ps_table(proc=str(proc)), [(8080, 1, "python3 chromium-live.py _watch")])

            fake_out = subprocess.CompletedProcess(["ps"], 0, stdout=b"python3 chromium-live.py --foreground\n", stderr=b"")
            with mock.patch.object(mod, "run", return_value=fake_out) as mocked:
                self.assertTrue(mod.is_watcher(8080))
                mocked.assert_called_once()

            src = root / "edits"
            (src / "sub").mkdir(parents=True)
            (src / "sub" / "a.cc").write_text("int x;", encoding="utf-8")
            (src / ".hidden").write_text("skip", encoding="utf-8")
            self.assertEqual(set(mod.scan(src).keys()), {"sub/a.cc"})
            self.assertEqual(mod.sha256(src / "sub" / "a.cc"), hashlib.sha256(b"int x;").hexdigest())

    def test_daemon_swap_check_scandir_and_digest(self) -> None:
        mod = _load("test_w4_daemon_swap", "scripts/cmux-next/daemon-swap-check.py")
        with tempfile.TemporaryDirectory() as td:
            state = Path(td)
            (state / "hosts").mkdir()
            (state / "hosts" / "h1.json").write_text(json.dumps({"terminal_id": "T-1", "host_pid": 4242}), encoding="utf-8")
            (state / "startup-timings.jsonl").write_text(json.dumps({"pid": 99, "total_ms": 12.5, "steps": []}) + "\n", encoding="utf-8")
            self.assertEqual(mod.host_pids(state), {"t1": 4242})
            self.assertEqual(mod.startup_laps(state, 99)["total_ms"], 12.5)
            self.assertEqual(mod.digest(state / "hosts" / "h1.json"), hashlib.sha256((state / "hosts" / "h1.json").read_bytes()).hexdigest())

    def test_check_scripts_scandir_parity(self) -> None:
        affi = _load("test_w4_affi", "scripts/cmux-next/check_app_ffi_ops.py")
        cl = _load("test_w4_layers", "scripts/cmux-next/check-layers.py")
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            (repo / "src" / "a").mkdir(parents=True)
            (repo / "src" / "target").mkdir(parents=True)
            (repo / "src" / "a" / "foo.swift").write_text("", encoding="utf-8")
            (repo / "src" / "target" / "skip.swift").write_text("", encoding="utf-8")
            tree = affi.Tree(repo, None)
            self.assertEqual(tree.list_prefix("src", ".swift"), ["src/a/foo.swift"])

            # check-layers.sources skips node_modules and generated
            scan = Path(cl.scan_dir(str(repo)))
            (scan / "node_modules").mkdir(parents=True)
            (scan / "node_modules" / "skip.css").write_text("", encoding="utf-8")
            (scan / "ok.css").write_text("", encoding="utf-8")
            got = [rel for rel, _ in cl.sources(str(repo))]
            self.assertTrue(any(r.endswith("/ok.css") or r == "ok.css" for r in got))
            self.assertFalse(any("node_modules" in r for r in got))


if __name__ == "__main__":
    unittest.main()
