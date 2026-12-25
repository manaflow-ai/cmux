"""Parity and mock-safety tests for Non-Rust Syscall Wave 10."""
from __future__ import annotations

import hashlib
import importlib.util
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
for _p in (
    ROOT / "scripts",
    ROOT / "scripts" / "cmux-next",
    ROOT / "scripts" / "cmux-next" / "notices",
    ROOT / "scripts" / "perf-bench",
    ROOT / "scripts" / "bench",
):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _make_thin_macho(uuid_bytes: bytes = b"0123456789abcdef", text_size: int = 4096) -> bytes:
    sect = (
        b"__text".ljust(16, b"\0")
        + b"__TEXT".ljust(16, b"\0")
        + struct.pack("<QQIIIIIIII", 0, text_size, 0, 0, 0, 0, 0, 0, 0, 0)
    )
    seg = (
        struct.pack("<II", 0x19, 72 + 80)
        + b"__TEXT".ljust(16, b"\0")
        + struct.pack("<QQQQiiII", 0, 0, 0, text_size, 5, 5, 1, 0)
        + sect
    )
    uuid_cmd = struct.pack("<II", 0x1B, 24) + uuid_bytes
    hdr = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 2, len(seg) + len(uuid_cmd), 0, 0)
    return hdr + seg + uuid_cmd + (b"\0" * text_size)


class TestCmuxNonRustSyscallWave10(unittest.TestCase):
    def test_fast_tier_linux_proc_descendants_and_mock_safety(self) -> None:
        ft = _load("test_w10_ft", "scripts/cmux-next/fast-tier.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            (proc / "100").mkdir()
            (proc / "100" / "stat").write_bytes(b"100 (parent) S 1 100 100 0\n")
            (proc / "200").mkdir()
            (proc / "200" / "stat").write_bytes(b"200 (child) S 100 200 200 0\n")
            rows = ft._linux_pid_ppid_pgid(proc=str(proc))
            self.assertEqual(sorted(rows), [(100, 1, 100), (200, 100, 200)])

            fake = subprocess.CompletedProcess(["ps"], 0, stdout="100 1 100\n200 100 200\n", stderr="")
            with mock.patch.object(ft.subprocess, "run", return_value=fake) as mocked:
                self.assertEqual(ft.descendants(100), [(200, 200)])
                mocked.assert_called_once()

    def test_procs_and_footprint_linux_proc_helpers_and_mock_safety(self) -> None:
        pr = _load("test_w10_pr", "scripts/perf-bench/procs.py")
        fp = _load("test_w10_fp", "scripts/bench/benches/footprint.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            pdir = proc / "555"
            pdir.mkdir()
            fields = ["S", "42"] + ["0"] * 19 + ["512"]
            (pdir / "stat").write_bytes(f"555 (cmux) {' '.join(fields)}\n".encode("utf-8"))
            (pdir / "cmdline").write_bytes(b"/Apps/cmux.app/Contents/MacOS/cmux\x00--flag\x00")

            self.assertEqual(pr._linux_process_table(proc=str(proc)), [(555, 42, "/Apps/cmux.app/Contents/MacOS/cmux --flag")])
            rss = pr._linux_resident_mb(proc=str(proc))
            self.assertEqual(rss[555], round((512 * pr._PAGE_KIB) / 1024, 1))

            rows = fp._linux_ps_table(proc=str(proc))
            self.assertEqual(rows, [{"pid": 555, "ppid": 42, "rss_kb": 512 * fp._PAGE_KIB, "command": "/Apps/cmux.app/Contents/MacOS/cmux --flag"}])

            fake = subprocess.CompletedProcess(["ps"], 0, stdout="555 42 /bin/x\n", stderr="")
            with mock.patch.object(pr.subprocess, "run", return_value=fake) as mocked:
                self.assertEqual(pr.process_table(), [(555, 42, "/bin/x")])
                mocked.assert_called_once()

    def test_bundle_size_and_notices_seek_macho_and_scandir_parity(self) -> None:
        bs = _load("test_w10_bs", "scripts/cmux-next/bundle-size.py")
        bspr = _load("test_w10_bspr", "scripts/cmux-next/bundle-size-pr.py")
        cbn = _load("test_w10_cbn", "scripts/cmux-next/notices/check_bundle_notices.py")
        gtn = _load("test_w10_gtn", "scripts/cmux-next/notices/ghostty_themes_notice.py")

        thin = _make_thin_macho(b"ABCDEFGHIJKLMNOP", 8192)
        fat_entry = struct.pack(">IIIII", 0x0100000C, 0, 4096, len(thin), 12)
        fat_head = struct.pack(">II", 0xCAFEBABE, 1) + fat_entry
        fat_blob = fat_head + b"\0" * (4096 - len(fat_head)) + thin

        with tempfile.TemporaryDirectory() as td:
            app = Path(td) / "App.app"
            (app / "Contents" / "MacOS").mkdir(parents=True)
            thin_p = app / "Contents" / "MacOS" / "thin"
            fat_p = app / "Contents" / "MacOS" / "fat"
            thin_p.write_bytes(thin)
            fat_p.write_bytes(fat_blob)
            os.symlink(str(thin_p), app / "Contents" / "MacOS" / "link")

            self.assertEqual(bs.macho_parts_file(str(thin_p)), bs.macho_parts(thin))
            self.assertEqual(bs.macho_parts_file(str(fat_p)), bs.macho_parts(fat_blob))
            self.assertEqual(bs.sha256_of(str(thin_p)), hashlib.sha256(thin).hexdigest())
            self.assertEqual(cbn.macho_uuids(thin_p), frozenset([b"ABCDEFGHIJKLMNOP"]))
            self.assertEqual(cbn.macho_uuids(fat_p), frozenset([b"ABCDEFGHIJKLMNOP"]))
            self.assertEqual(cbn.macho_files(app), ["Contents/MacOS/fat", "Contents/MacOS/thin"])
            self.assertEqual(
                list(bs.walk_files(app)),
                [("Contents/MacOS/fat", len(fat_blob)), ("Contents/MacOS/thin", len(thin))],
            )
            self.assertEqual(bspr.dir_bytes(app, "Contents"), len(fat_blob) + len(thin))

            tdir = Path(td) / "themes"
            tdir.mkdir()
            (tdir / "dark").write_bytes(b"bg=#000\n")
            count, dig = gtn.tree_digest(tdir)
            self.assertEqual(count, 1)
            expected = hashlib.sha256(b"dark\0" + hashlib.sha256(b"bg=#000\n").hexdigest().encode() + b"\n").hexdigest()
            self.assertEqual(dig, expected)

    def test_scandir_swift_and_rust_helpers(self) -> None:
        al = _load("test_w10_al", "scripts/cmux-next/arch-layers.py")
        fcr = _load("test_w10_fcr", "scripts/cmux-next/ffi_caller_ratchet.py")
        rtm = _load("test_w10_rtm", "scripts/cmux-next/rust_test_modules.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "Sources" / "Sub").mkdir(parents=True)
            (root / "Sources" / "Sub" / "A.swift").write_text("let a = 1\nlet b = 2\n", encoding="utf-8")
            (root / "crates" / "target").mkdir(parents=True)
            (root / "crates" / "target" / "skip.rs").write_text("fn x() {}", encoding="utf-8")
            (root / "crates" / "lib.rs").write_text("#[cfg(test)] mod t;\n", encoding="utf-8")
            self.assertEqual(al.swift_lines(root / "Sources"), 2)
            self.assertEqual(fcr.Tree(root, None).files("Sources"), ["Sources/Sub/A.swift"])
            mods = rtm.scan(str(root / "crates"))
            self.assertTrue(mods.contains(str(root / "crates" / "t.rs")))


if __name__ == "__main__":
    unittest.main()
