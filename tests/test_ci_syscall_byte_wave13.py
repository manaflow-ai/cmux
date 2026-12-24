#!/usr/bin/env python3
"""Unit tests for Wave 13 syscall & byte-level optimizations across cmux/scripts/ci/."""
from __future__ import annotations

import hashlib
import io
import os
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "cmux" / "scripts" / "ci"))

import appcast_minimum_system_version as minos_mod  # noqa: E402
import check_no_llm_in_ci as no_llm  # noqa: E402
import ci_process_tree as proc_tree  # noqa: E402
import defaults_guard  # noqa: E402
import dev_release_product_reuse as dev_reuse  # noqa: E402
import reuse_release_product as release_reuse  # noqa: E402


def _make_macho_with_minos(cputype: int, major: int, minor: int, patch: int = 0) -> bytes:
    packed = (major << 16) | (minor << 8) | patch
    lc = struct.pack("<IIIIII", 0x32, 24, 1, packed, packed, 0)
    hdr = struct.pack("<IIIIIIII", 0xFEEDFACF, cputype, 0, 2, 1, len(lc), 0, 0)
    return hdr + lc


def _make_fat_macho(slices: list[tuple[int, bytes]]) -> bytes:
    header = struct.pack(">II", 0xCAFEBABE, len(slices))
    arch_entries = bytearray()
    payload = bytearray()
    offset = 8 + 20 * len(slices)
    for cputype, blob in slices:
        arch_entries.extend(struct.pack(">IIIII", cputype, 0, offset, len(blob), 0))
        payload.extend(blob)
        offset += len(blob)
    return header + bytes(arch_entries) + bytes(payload)


class AppcastMinosMachoTests(unittest.TestCase):
    def test_executable_minos_parses_thin_and_fat_zero_fork_and_respects_mock(self):
        arm_blob = _make_macho_with_minos(0x0100000C, 14, 0, 0)
        x64_blob = _make_macho_with_minos(0x01000007, 14, 2, 1)
        fat_blob = _make_fat_macho([(0x0100000C, arm_blob), (0x01000007, x64_blob)])
        with tempfile.TemporaryDirectory() as tmp:
            thin_p = Path(tmp) / "thin"
            fat_p = Path(tmp) / "fat"
            thin_p.write_bytes(arm_blob)
            fat_p.write_bytes(fat_blob)
            self.assertEqual(minos_mod.executable_minos(thin_p), ["14.0"])
            self.assertEqual(minos_mod.executable_minos(fat_p), ["14.0", "14.2.1"])
            fake = mock.Mock(stdout="  cmd LC_BUILD_VERSION\n  minos 26.0\n")
            with mock.patch.object(minos_mod.subprocess, "run", return_value=fake) as ran:
                self.assertEqual(minos_mod.executable_minos(thin_p), ["26.0"])
                ran.assert_called_once()


class CiProcessTreeProcTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux /proc test")
    def test_process_tree_zero_fork_and_mock_safe(self):
        child = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            tree = proc_tree.process_tree(os.getpid())
            pids = {pid for pid, _name in tree}
            self.assertIn(os.getpid(), pids)
            self.assertIn(child.pid, pids)
            fake = mock.Mock(stdout="9001 1 root\n9002 9001 leaf\n")
            with mock.patch.object(proc_tree.subprocess, "run", return_value=fake) as ran:
                self.assertEqual(sorted(proc_tree.process_tree(9001)), [(9001, "root"), (9002, "leaf")])
                ran.assert_called_once()
        finally:
            child.kill()
            child.wait()


class DefaultsGuardScandirTests(unittest.TestCase):
    def test_files_and_symlink_refusal(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "Packages" / "Demo" / "Sources" / "Demo"
            src.mkdir(parents=True)
            f1 = src / "A.swift"
            f1.write_text("let x = 1\n")
            tree = defaults_guard.Tree(None, root)
            self.assertEqual(tree.files("Packages/Demo/Sources"), ["Packages/Demo/Sources/Demo/A.swift"])
            os.symlink(f1, src / "BadLink.swift")
            with self.assertRaises(SystemExit):
                tree.files("Packages/Demo/Sources")


class CheckNoLlmScandirTests(unittest.TestCase):
    def test_candidate_files_prunes_tests_and_pycache(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            gh_dir = root / (".git" + "hub")
            (gh_dir / "workflows").mkdir(parents=True)
            (gh_dir / "actions" / "a").mkdir(parents=True)
            (root / "scripts" / "ci" / "tests").mkdir(parents=True)
            (root / "scripts" / "ci" / "__pycache__").mkdir(parents=True)
            wf = gh_dir / "workflows" / "ci.yml"
            act = gh_dir / "actions" / "a" / "action.yml"
            keep = root / "scripts" / "ci" / "helper.py"
            skip_t = root / "scripts" / "ci" / "tests" / "helper_test.py"
            skip_p = root / "scripts" / "ci" / "test_helper.py"
            wf.write_text("name: ci\n")
            act.write_text("name: a\n")
            keep.write_text("print(1)\n")
            skip_t.write_text("print(2)\n")
            skip_p.write_text("print(3)\n")
            found = no_llm.candidate_files(root)
            self.assertEqual(found, sorted([wf, act, keep]))


class ReleaseProductDigestAndExtractTests(unittest.TestCase):
    def test_product_digest_and_bounded_copy_and_dev_extract(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / "cmux.app"
            (app / "Contents" / "MacOS").mkdir(parents=True)
            bin_p = app / "Contents" / "MacOS" / "cmux"
            bin_p.write_bytes(b"binary-bytes" * 100)
            os.symlink("MacOS/cmux", app / "Contents" / "link")
            d1 = release_reuse.product_digest(app)
            # Verify fallback path when Path.lstat is mocked produces identical digest.
            real_lstat = Path.lstat
            with mock.patch.object(Path, "lstat", autospec=True, side_effect=real_lstat):
                d2 = release_reuse.product_digest(app)
            self.assertEqual(d1, d2)

            src = io.BytesIO(b"abcdefghij")
            dst = io.BytesIO()
            self.assertEqual(release_reuse.bounded_copy(src, dst, 10), 10)
            self.assertEqual(dst.getvalue(), b"abcdefghij")
            with self.assertRaises(ValueError):
                release_reuse.bounded_copy(io.BytesIO(b"123456"), io.BytesIO(), 5)

            payload = os.urandom(2 * 1024 * 1024 + 77)
            bundle = root / "bundle.zip"
            with zipfile.ZipFile(bundle, "w") as zf:
                zf.writestr("app.tar.gz", payload)
            manifest = {
                "archive_name": "app.tar.gz",
                "archive_bytes": len(payload),
                "archive_sha256": hashlib.sha256(payload).hexdigest(),
            }
            out = dev_reuse.extract_verified(bundle, manifest, root / "out")
            self.assertEqual(dev_reuse.sha256_file(out), manifest["archive_sha256"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
