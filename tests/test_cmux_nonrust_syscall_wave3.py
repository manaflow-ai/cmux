"""Parity and mock-safety tests for Non-Rust Syscall Wave 3."""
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


class TestCmuxNonRustSyscallWave3(unittest.TestCase):
    def test_hot_verify_linux_proc_helpers_and_mock_safety(self) -> None:
        mod = _load("test_w3_hot_verify", "scripts/cmux-next/hot-verify.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)
            pdir = proc / "4242"
            pdir.mkdir()
            (pdir / "comm").write_text("myprog\n", encoding="utf-8")
            (pdir / "cmdline").write_bytes(b"/bin/bash\x00scripts/web-overlay.sh\x00--port\x003000\x00")
            exe_target = proc / "fake-bin"
            exe_target.write_text("", encoding="utf-8")
            os.symlink(str(exe_target), pdir / "exe")

            self.assertEqual(mod._linux_pid_comm(4242, proc=str(proc)), str(exe_target))
            self.assertEqual(
                mod._linux_pid_command(4242, proc=str(proc)),
                "/bin/bash scripts/web-overlay.sh --port 3000",
            )
            self.assertEqual(mod._linux_pid_comm(9999999, proc=str(proc)), "")
            self.assertEqual(mod._linux_pid_command(9999999, proc=str(proc)), "")

        fake_done = subprocess.CompletedProcess(["ps"], 0, stdout="/usr/bin/target\n", stderr="")
        with mock.patch.object(mod.subprocess, "run", return_value=fake_done) as mocked:
            self.assertTrue(mod.process_runs(12345, "target"))
            mocked.assert_called_once()

    def test_restore_journey_linux_proc_helpers_and_mock_safety(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            mod = _load(
                "test_w3_restore_journey",
                "scripts/cmux-next/restore-journey.py",
                argv=["restore-journey.py", "--socket", "/tmp/w3-test.sock", "--out", td],
            )
            proc = Path(td) / "proc"
            pdir = proc / "5150"
            pdir.mkdir(parents=True)
            (pdir / "environ").write_bytes(
                b"HOME=/Users/demo\x00CMUX_TAG=alpha\x00ACPMUX_KEY=v=1\x00OTHER=ignored\x00TMPDIR=/tmp/x\x00"
            )
            (pdir / "cmdline").write_bytes(b"/app/cmux-tui\x00--headless\x00--session\x00s1\x00")
            (proc / "self").mkdir()

            self.assertEqual(
                mod._linux_proc_env(5150, proc=str(proc)),
                {"HOME": "/Users/demo", "CMUX_TAG": "alpha", "ACPMUX_KEY": "v=1", "TMPDIR": "/tmp/x"},
            )
            self.assertEqual(
                mod._linux_proc_env(5150, keys=("OTHER",), proc=str(proc)),
                {"OTHER": "ignored"},
            )
            self.assertEqual(mod._linux_proc_env(9999999, proc=str(proc)), {})
            self.assertEqual(
                mod._linux_pid_args(proc=str(proc)),
                [(5150, "/app/cmux-tui --headless --session s1")],
            )

            fake_done = subprocess.CompletedProcess(
                ["ps"], 0, stdout="cmux HOME=/fake/home CMUX_X=1\n", stderr=""
            )
            try:
                with mock.patch.object(mod.subprocess, "run", return_value=fake_done) as mocked:
                    self.assertEqual(mod.App.environment(5150), {"HOME": "/fake/home", "CMUX_X": "1"})
                    mocked.assert_called_once()
            finally:
                if hasattr(mod, "LOG"):
                    mod.LOG.close()

    def test_rust_live_scan_all_and_owner_state_dir(self) -> None:
        mod = _load("test_w3_rust_live", "scripts/cmux-next/rust-live.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "src").mkdir()
            (root / "src" / "main.rs").write_text("fn main() {}\n", encoding="utf-8")
            (root / ".git").mkdir()
            (root / ".git" / "HEAD").write_text("ref\n", encoding="utf-8")
            (root / "target").mkdir()
            (root / "target" / "out").write_text("x\n", encoding="utf-8")

            got = mod.scan_all(root)
            expected = {}
            for folder, dirs, names in os.walk(root):
                dirs[:] = [d for d in dirs if d not in mod.SKIPPED_DIRS and not d.startswith(".")]
                for name in names:
                    p = os.path.join(folder, name)
                    expected[os.path.relpath(p, root)] = os.stat(p).st_mtime_ns
            self.assertEqual(got, expected)

            proc = root / "proc"
            pdir = proc / "7001"
            pdir.mkdir(parents=True)
            (pdir / "environ").write_bytes(b"FOO=1\x00CMUX_TUI_STATE_DIR=/tmp/state-dir\x00BAR=2\x00")
            self.assertEqual(mod._linux_owner_state_dir(7001, proc=str(proc)), "/tmp/state-dir")
            self.assertIsNone(mod._linux_owner_state_dir(7002, proc=str(proc)))

            fake_done = subprocess.CompletedProcess(
                ["ps"], 0, stdout="cmux CMUX_TUI_STATE_DIR=/mock/state\n", stderr=""
            )
            with mock.patch.object(mod, "run", return_value=fake_done) as mocked:
                self.assertEqual(mod.owner_state_dir(7001), "/mock/state")
                mocked.assert_called_once()

    def test_hot_apply_linux_app_pids_and_mock_safety(self) -> None:
        mod = _load("test_w3_hot_apply", "scripts/cmux-next/hot-apply.py")
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            app = base / "My.app"
            bin_dir = app / mod.BIN
            bin_dir.mkdir(parents=True)
            exe_file = bin_dir / "cmux"
            exe_file.write_text("", encoding="utf-8")

            proc = base / "proc"
            p1 = proc / "101"
            p1.mkdir(parents=True)
            (p1 / "cmdline").write_bytes(f"{bin_dir}/cmux\x00--flag\x00".encode("utf-8"))

            p2 = proc / "102"
            p2.mkdir(parents=True)
            (p2 / "cmdline").write_bytes(b"cmux-tui\x00--headless\x00")
            os.symlink(str(exe_file), p2 / "exe")

            p3 = proc / "103"
            p3.mkdir(parents=True)
            (p3 / "cmdline").write_bytes(b"/usr/bin/other\x00")

            self.assertEqual(sorted(mod._linux_app_pids(app, None, proc=str(proc))), ["101", "102"])
            self.assertEqual(sorted(mod._linux_app_pids(app, ("cmux",), proc=str(proc))), ["101"])
            self.assertEqual(sorted(mod._linux_app_pids(app, ("cmux-tui",), proc=str(proc))), ["102"])

            fake_done = subprocess.CompletedProcess(["ps"], 0, stdout="", stderr="")
            with mock.patch.object(mod.subprocess, "run", return_value=fake_done) as mocked:
                self.assertEqual(mod.app_pids(app), [])
                self.assertEqual(mocked.call_count, 2)

    def test_crash_ratchet_scandir_and_batch_check(self) -> None:
        mod = _load("test_w3_crash_ratchet", "scripts/cmux-next/crash_ratchet.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "a" / "b").mkdir(parents=True)
            (root / "a" / "b" / "one.swift").write_text("// swift\n", encoding="utf-8")
            (root / "a" / "readme.txt").write_text("hi\n", encoding="utf-8")
            expected = sorted(os.path.join(d, n) for d, _, names in os.walk(str(root)) for n in names)
            self.assertEqual(mod._scandir_all_files(str(root)), expected)
            self.assertTrue(mod._has_source_file(str(root)))

            empty_src = root / "no_src"
            empty_src.mkdir()
            (empty_src / "notes.md").write_text("x\n", encoding="utf-8")
            self.assertFalse(mod._has_source_file(str(empty_src)))

    def test_web_lint_prepush_build_digest_matches_path_sort(self) -> None:
        mod = _load("test_w3_web_lint_prepush", "scripts/web_lint_prepush.py")
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            sub = repo / "pkg" / "src"
            (sub / "alpha-extra").mkdir(parents=True)
            (sub / "alpha").mkdir(parents=True)
            (sub / "alpha-extra" / "a.ts").write_text("1", encoding="utf-8")
            (sub / "alpha" / "b.ts").write_text("2", encoding="utf-8")
            (sub / "z.ts").write_text("3", encoding="utf-8")

            lb = mod.LocalBuild(directory="pkg", name="t", inputs=("src",))
            expected = hashlib.sha256()
            files = sorted(p for p in sub.rglob("*") if p.is_file())
            for f in files:
                expected.update(f.relative_to(repo / "pkg").as_posix().encode() + b"\0" + f.read_bytes() + b"\0")
            self.assertEqual(mod.build_digest(repo, lb), expected.hexdigest())

    def test_check_scripts_scandir_parity(self) -> None:
        dc = _load("test_w3_dc", "scripts/cmux-next/check-default-cursor.py")
        ns = _load("test_w3_ns", "scripts/cmux-next/check-no-swiftui.py")
        so = _load("test_w3_so", "scripts/cmux-next/check-single-omnibar.py")
        ps = _load("test_w3_ps", "scripts/cmux-next/check-pressed-state.py")

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            swift_base = root / ns.SCOPE
            (swift_base / "Sub").mkdir(parents=True)
            (swift_base / "A.swift").write_text("struct A {}\n", encoding="utf-8")
            (swift_base / "Sub" / "B.swift").write_text("struct B {}\n", encoding="utf-8")
            (swift_base / "Sub" / "C.txt").write_text("nope\n", encoding="utf-8")

            self.assertEqual(
                dc._walk_scope(root, ns.SCOPE, (".swift",)),
                sorted(str(p.relative_to(root)) for p in swift_base.rglob("*") if p.is_file() and p.name.endswith(".swift")),
            )
            self.assertEqual(
                ns.swift_files(root),
                sorted(str(p.relative_to(root)) for p in swift_base.rglob("*.swift")),
            )

            omni_base = root / so.SOURCES
            (omni_base / "Nested").mkdir(parents=True)
            (omni_base / "One.swift").write_text("x\n", encoding="utf-8")
            (omni_base / "Nested" / "Two.swift").write_text("y\n", encoding="utf-8")
            self.assertEqual(
                sorted(so.tracked_swift(root)),
                sorted(str(p.relative_to(root)) for p in omni_base.rglob("*.swift")),
            )

            # check-pressed-state.source_files skips node_modules and Tests suffixes
            pbase = root / ps.SCANNED_PREFIXES[0]
            (pbase / "node_modules").mkdir(parents=True)
            (pbase / "node_modules" / "skip.tsx").write_text("", encoding="utf-8")
            (pbase / "Button.swift").write_text("", encoding="utf-8")
            pbase_rel = ps.SCANNED_PREFIXES[0].rstrip("/")
            self.assertIn(f"{pbase_rel}/Button.swift", ps.source_files(root))
            self.assertFalse(any("node_modules" in s for s in ps.source_files(root)))


if __name__ == "__main__":
    unittest.main()
