"""Parity and mock-safety tests for Non-Rust Syscall Wave 5."""
from __future__ import annotations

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
SCRIPTS_DIR = ROOT / "scripts" / "cmux-next"
for _p in (SCRIPTS_DIR, ROOT / "scripts"):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))


def _load(name: str, rel: str, argv: list[str] | None = None):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    old_argv = sys.argv
    try:
        if argv is not None:
            sys.argv = argv
        spec.loader.exec_module(mod)
    finally:
        sys.argv = old_argv
    return mod


class TestCmuxNonRustSyscallWave5(unittest.TestCase):
    def test_loop_linux_proc_helpers_entry_bytes_and_mock_safety(self) -> None:
        mod = _load("test_w5_loop", "scripts/cmux-next/loop.py")
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            proc = base / "proc"
            for pid, comm, ppid, cmd in [
                (100, "python3", 1, b"python3\x00loop.py\x00keep-warm\x00"),
                (101, "cargo", 100, b"cargo\x00build\x00"),
            ]:
                pdir = proc / str(pid)
                pdir.mkdir(parents=True)
                (pdir / "comm").write_text(f"{comm}\n", encoding="utf-8")
                (pdir / "stat").write_bytes(f"{pid} ({comm}) S {ppid} 100 100 0\n".encode("utf-8"))
                (pdir / "cmdline").write_bytes(cmd)

            self.assertEqual(mod._linux_pid_command(100, proc=str(proc)), "python3 loop.py keep-warm")
            self.assertEqual(mod._linux_pid_ppid(proc=str(proc))[100], [101])
            self.assertTrue(mod._linux_comm_running(proc=str(proc)))
            self.assertFalse(mod._linux_comm_running(frozenset({"nonexistent"}), proc=str(proc)))

            fake_ps = subprocess.CompletedProcess(["ps"], 0, stdout="201 200\n202 201\n", stderr="")
            with mock.patch.object(mod, "run", return_value=fake_ps) as mocked:
                self.assertEqual(mod.descendants(200), [202, 201, 200])
                mocked.assert_called_once()

            # entry_bytes parity with hardlink deduplication
            tree = base / "tree"
            (tree / "sub").mkdir(parents=True)
            f1 = tree / "sub" / "a.bin"
            f1.write_bytes(b"x" * 8192)
            os.link(f1, tree / "sub" / "a_link.bin")
            seen_new: set = set()
            got = mod.entry_bytes(tree, seen_new)
            seen_old: set = set()
            expected = 0
            for root, dirs, files in os.walk(tree):
                for name in files + dirs:
                    expected += mod.inode_blocks(os.lstat(os.path.join(root, name)), seen_old)
            self.assertEqual(got, expected)

    def test_ui_preview_worker_prune_transforms_and_entry_ids(self) -> None:
        mod = _load("test_w5_ui_preview", "scripts/cmux-next/ui-preview-worker.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # prune_transforms with cap_mb=0 removes files cleanly
            cache = root / "cache"
            cache.mkdir()
            (cache / "a.js").write_bytes(b"x" * 2048)
            removed = mod.prune_transforms(cache, cap_mb=0)
            self.assertEqual(removed, 1)

            # entry_ids finds .gallery.tsx and skips node_modules
            wv = root / "webviews" / "src"
            (wv / "comp").mkdir(parents=True)
            (wv / "node_modules" / "pkg").mkdir(parents=True)
            (wv / "comp" / "foo.gallery.tsx").write_text('export default { id: "foo-card" }\n', encoding="utf-8")
            (wv / "node_modules" / "pkg" / "bar.gallery.tsx").write_text('export default { id: "skip" }\n', encoding="utf-8")

            class _T:
                tree = root

            self.assertEqual(mod.Gallery.entry_ids(_T()), {"foo-card"})

    def test_premain_launch_macho_archs_bundles_and_checkers(self) -> None:
        mod = _load("test_w5_premain", "scripts/cmux-next/premain-launch.py")
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            app = base / "Demo.app"
            (app / "Contents" / "Frameworks" / "Foo.framework").mkdir(parents=True)
            bin_path = app / "Contents" / "cmux"
            bin_path.write_bytes(
                struct.pack(">II", 0xCAFEBABE, 2)
                + struct.pack(">IIIII", 0x0100000C, 0, 4096, 16, 12)
                + struct.pack(">IIIII", 0x01000007, 3, 8192, 16, 12)
            )
            (app / "Contents" / "readme.txt").write_text("hi", encoding="utf-8")

            self.assertEqual(mod._macho_archs(str(bin_path)), "arm64 x86_64")
            self.assertEqual(mod._scandir_nested_bundles(str(app)), [str(app / "Contents" / "Frameworks" / "Foo.framework")])
            self.assertEqual(mod.macho_files(str(app)), [str(bin_path)])

            proc = base / "proc"
            pdir = proc / "9001"
            pdir.mkdir(parents=True)
            checker = next(iter(mod.CHECKERS))
            (pdir / "comm").write_text(f"{checker}\n", encoding="utf-8")
            self.assertEqual(mod._linux_checker_pids(proc=str(proc)), {9001: checker})

    def test_update_e2e_proc_and_scandir_helpers(self) -> None:
        mod = _load("test_w5_update_e2e", "scripts/cmux-next/update-e2e.py", argv=["update-e2e.py"])
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            proc = base / "proc"
            pdir = proc / "555"
            pdir.mkdir(parents=True)
            (pdir / "cmdline").write_bytes(b"/tmp/App.app/Contents/MacOS/cmux\x00--flag\x00")
            (pdir / "environ").write_bytes(b"CMUX_A=1\x00MUX_B=2\x00")
            self.assertEqual(mod._linux_pgrep_f("/tmp/App.app/Contents/MacOS/", proc=str(proc)), [555])
            self.assertEqual(mod._linux_proc_env_list(555, proc=str(proc)), ["CMUX_A=1", "MUX_B=2"])

            cache = base / "cache"
            (cache / "nested").mkdir(parents=True)
            (cache / "nested" / "app.delta").write_text("d", encoding="utf-8")
            self.assertEqual(mod._scandir_filenames(str(cache)), ["app.delta"])

    def test_check_scripts_scandir_parity(self) -> None:
        og = _load("test_w5_og", "scripts/cmux-next/check-overlay-glass.py")
        hro = _load("test_w5_hro", "scripts/cmux-next/check-home-rules-ops.py")
        uif = _load("test_w5_uif", "scripts/cmux-next/check-ui-font.py")
        br = _load("test_w5_br", "scripts/cmux-next/check-button-radius.py")

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "Sources" / "Sub").mkdir(parents=True)
            (root / "Sources" / "Sub" / "View.swift").write_text("struct V {}\n", encoding="utf-8")
            (root / "Sources" / "node_modules").mkdir(parents=True)
            (root / "Sources" / "node_modules" / "skip.swift").write_text("x\n", encoding="utf-8")

            skip_dir = next(iter(og.SKIP_DIRS))
            (root / "Sources" / skip_dir).mkdir(parents=True, exist_ok=True)
            (root / "Sources" / skip_dir / "skip.swift").write_text("x\n", encoding="utf-8")

            og_got = og._scandir_swift_sources(str(root / "Sources"), "Sources/")
            self.assertIn("Sources/Sub/View.swift", [r for _, _, r in og_got])
            self.assertFalse(any(skip_dir in r for _, _, r in og_got))

            # check-ui-font skips node_modules and dist (prefix must be in INPUTS)
            uif_prefix = uif.INPUTS[0].rstrip("/")
            (root / uif_prefix / "Sub").mkdir(parents=True, exist_ok=True)
            (root / uif_prefix / "Sub" / "A.swift").write_text("x\n", encoding="utf-8")
            (root / uif_prefix / "node_modules").mkdir(parents=True, exist_ok=True)
            (root / uif_prefix / "node_modules" / "skip.js").write_text("x\n", encoding="utf-8")
            uif_tree = uif.Tree(root, None)
            self.assertEqual(uif_tree.files(uif_prefix), [f"{uif_prefix}/Sub/A.swift"])

            # check-button-radius.walk skips node_modules and .test.
            (root / "Sources" / "Sub" / "Btn.test.swift").write_text("", encoding="utf-8")
            br_got = [r for r, _ in br.walk(str(root), "Sources", (".swift",))]
            self.assertIn("Sources/Sub/View.swift", br_got)
            self.assertFalse(any("Btn.test.swift" in r or "node_modules" in r for r in br_got))

            # check-home-rules-ops._scandir_swift_files
            swift_root = root / hro.SWIFT
            swift_root.mkdir(parents=True)
            (swift_root / "Rule.swift").write_text("ok", encoding="utf-8")
            self.assertEqual([rel for _, rel in hro._scandir_swift_files(str(root))], [f"{hro.SWIFT}/Rule.swift"])


if __name__ == "__main__":
    unittest.main()
