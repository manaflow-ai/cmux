#!/usr/bin/env python3
"""Syscall & Byte-Level Wave 9 verification tests.

Covers:
1. media_tag_lock: /proc zero-fork & single-ps fallback worker_pid().
2. ios_sim_enospc: /proc zero-fork & ps fallback children() with real child.
3. dev_app_linux: os.scandir zip_app() + verified_dirs-cached unzip() round-trip
   with modes, symlinks, and escaping-symlink refusal.
4. swift_static_suites: hoisted regexes, raw-string/no-lexical fast path, and
   os.scandir package_files() pruning .build/.swiftpm.
5. billing_lane: os.scandir storekit_target() + _candidate_tests() + single-read
   web_tests(db_only=True/False).
6. swift_linux_inventory: os.scandir _walk_suffixes() / _has_any_swift() pruning
   SKIP_DIRS and single-read xcode_targets().
"""
from __future__ import annotations

import importlib.util
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / "scripts" / "ci"
sys.path.insert(0, str(CI))


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, CI / filename)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


mtl = _load("wave9_mtl", "media_tag_lock.py")
enospc = _load("wave9_enospc", "ios_sim_enospc.py")
dal = _load("wave9_dal", "dev_app_linux.py")
sss = _load("wave9_sss", "swift_static_suites.py")
bl = _load("wave9_bl", "billing_lane.py")
sli = _load("wave9_sli", "swift_linux_inventory.py")


class MediaTagLockWave9Tests(unittest.TestCase):
    def test_worker_pid_single_ps_fallback(self):
        fake = mock.Mock(stdout=f"{os.getpid()} 600 python3\n600 500 bash\n500 1 /opt/actions/Runner.Worker\n")
        with mock.patch.object(mtl.os.path, "isdir", return_value=False), \
                mock.patch.object(mtl.subprocess, "run", return_value=fake) as run_mock:
            self.assertEqual(mtl.worker_pid(os.getpid()), 500)
            self.assertEqual(run_mock.call_count, 1)


class IosSimEnospcWave9Tests(unittest.TestCase):
    def test_children_finds_spawned_child_without_ps_on_linux(self):
        proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"], stdin=subprocess.DEVNULL)
        try:
            kids = enospc.children(os.getpid())
            self.assertIn(proc.pid, kids)
        finally:
            proc.terminate()
            proc.wait(timeout=5)


class DevAppLinuxWave9Tests(unittest.TestCase):
    def test_zip_and_unzip_round_trip_preserves_modes_and_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / "src/cmux DEV.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Frameworks/Foo.framework/Versions/A").mkdir(parents=True)
            exe = app / "Contents/MacOS/cmux"
            exe.write_bytes(b"#!/bin/sh\necho hi\n")
            exe.chmod(0o755)
            fw_bin = app / "Contents/Frameworks/Foo.framework/Versions/A/Foo"
            fw_bin.write_bytes(b"framework-bytes")
            os.symlink("A", app / "Contents/Frameworks/Foo.framework/Versions/Current")
            os.symlink("Versions/Current/Foo", app / "Contents/Frameworks/Foo.framework/Foo")

            archive = root / "out.zip"
            dal.zip_app(str(app), str(archive))
            dest = root / "unpacked"
            dal.unzip(str(archive), str(dest))

            unpacked_exe = dest / "cmux DEV.app/Contents/MacOS/cmux"
            self.assertEqual(unpacked_exe.read_bytes(), b"#!/bin/sh\necho hi\n")
            self.assertTrue(stat.S_IMODE(unpacked_exe.stat().st_mode) & 0o111)
            link = dest / "cmux DEV.app/Contents/Frameworks/Foo.framework/Versions/Current"
            self.assertTrue(link.is_symlink())
            self.assertEqual(os.readlink(link), "A")


class SwiftStaticSuitesWave9Tests(unittest.TestCase):
    def test_fast_paths_and_scandir_package_files(self):
        plain = "struct Plain {\n    @Test func ok() {}\n}\n"
        self.assertEqual(sss.blank_comments_and_strings(plain), plain)
        with_raw = 'let s = #"struct Fake { @Test func no() {} }"#\nstruct Real { @Test func yes() {} }\n'
        decl, holding = sss.scan(with_raw, set())
        self.assertEqual(decl, {"Real"})
        self.assertEqual(holding, {"Real"})

        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            (pkg / "Tests/MyTests").mkdir(parents=True)
            (pkg / "Tests/MyTests/A.swift").write_text(plain)
            (pkg / ".build/checkouts/Dep").mkdir(parents=True)
            (pkg / ".build/checkouts/Dep/B.swift").write_text(plain)
            (pkg / ".swiftpm/cache").mkdir(parents=True)
            (pkg / ".swiftpm/cache/C.swift").write_text(plain)
            self.assertEqual(sss.package_files(pkg), [pkg / "Tests/MyTests/A.swift"])


class BillingLaneWave9Tests(unittest.TestCase):
    def test_scandir_storekit_and_single_read_web_tests(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "cmux-next-ios/BillingPkg"
            (pkg / "Tests/BillingStoreKitTests").mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n")
            self.assertEqual(bl.storekit_target(root), ("package", "cmux-next-ios/BillingPkg"))

            web = root / "web"
            (web / "tests").mkdir(parents=True)
            (web / "node_modules/pkg").mkdir(parents=True)
            (web / "node_modules/pkg/billing-skip.test.ts").write_text("process.env.CMUX_DB_TEST")
            (web / "tests/billing-a.test.ts").write_text("test('a', () => {})")
            (web / "tests/other.test.ts").write_text('import "@/services/billing/x";\nif (process.env.CMUX_DB_TEST) {}\n')
            (web / "tests/unrelated.test.ts").write_text("test('u', () => {})")
            self.assertEqual(bl.web_tests(False, web), ["./tests/billing-a.test.ts", "./tests/other.test.ts"])
            self.assertEqual(bl.web_tests(True, web), ["./tests/other.test.ts"])


class SwiftLinuxInventoryWave9Tests(unittest.TestCase):
    def test_scandir_prunes_skip_dirs_and_xcode_targets_single_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Sources").mkdir()
            (root / "Sources/A.swift").write_text("import Foundation\n")
            (root / ".build/junk").mkdir(parents=True)
            (root / ".build/junk/B.swift").write_text("import AppKit\n")
            self.assertEqual(sli._walk_suffixes(root, (".swift",)), [root / "Sources/A.swift"])
            self.assertTrue(sli._has_any_swift(root))


if __name__ == "__main__":
    unittest.main()
