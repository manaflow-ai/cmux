#!/usr/bin/env python3
"""Unit tests for Wave 11 syscall & byte-level optimizations across cmux/scripts/ci/ and tools/."""
from __future__ import annotations

import hashlib
import os
import plistlib
import struct
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "cmux" / "scripts" / "ci"))
sys.path.insert(0, str(ROOT / "tools"))

import acpmux_store_reclaim as asr  # noqa: E402
import nightly_prebuild as pb  # noqa: E402
import public_release_graph as prg  # noqa: E402
import relaunch_restore_check as relaunch  # noqa: E402
import resident_release_helpers as resident  # noqa: E402
import sim_proc_bound as sim_bound  # noqa: E402


def _make_macho_with_uuid(cputype: int, u: uuid.UUID) -> bytes:
    """Build a minimal valid 64-bit little-endian Mach-O header containing one LC_UUID load command."""
    lc_uuid = struct.pack("<II", 0x1B, 24) + u.bytes
    header = struct.pack("<IIIIIIII", 0xFEEDFACF, cputype, 0, 2, 1, len(lc_uuid), 0, 0)
    return header + lc_uuid


def _make_fat_macho(slices: list[tuple[int, bytes]]) -> bytes:
    """Build a minimal valid FAT Mach-O combining thin slices."""
    header = struct.pack(">II", 0xCAFEBABE, len(slices))
    arch_entries = bytearray()
    payload = bytearray()
    offset = 8 + 20 * len(slices)
    for cputype, blob in slices:
        arch_entries.extend(struct.pack(">IIIII", cputype, 0, offset, len(blob), 0))
        payload.extend(blob)
        offset += len(blob)
    return header + bytes(arch_entries) + bytes(payload)


class PublicReleaseGraphMachoAndScanTests(unittest.TestCase):
    def test_macho_uuids_fast_thin_and_fat_zero_fork(self):
        u_arm = uuid.UUID("11111111-2222-3333-4444-555555555555")
        u_x64 = uuid.UUID("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        arm_blob = _make_macho_with_uuid(0x0100000C, u_arm)
        x64_blob = _make_macho_with_uuid(0x01000007, u_x64)
        fat_blob = _make_fat_macho([(0x0100000C, arm_blob), (0x01000007, x64_blob)])
        with tempfile.TemporaryDirectory() as tmp:
            thin_p = Path(tmp) / "thin"
            fat_p = Path(tmp) / "fat"
            thin_p.write_bytes(arm_blob)
            fat_p.write_bytes(fat_blob)
            self.assertEqual(prg.uuids(thin_p, "dwarfdump"), {(str(u_arm).upper(), "arm64")})
            self.assertEqual(
                prg.uuids(fat_p, "llvm-dwarfdump"),
                {(str(u_arm).upper(), "arm64"), (str(u_x64).upper(), "x86_64")},
            )
            # Non-standard dwarfdump fixture name or mocked check_output must still invoke check_output.
            with mock.patch.object(prg.subprocess, "check_output", return_value=f"UUID: {str(u_arm).upper()} (arm64)\n") as co:
                self.assertEqual(prg.uuids(thin_p, "dwarfdump"), {(str(u_arm).upper(), "arm64")})
                co.assert_called_once()

    def test_check_product_single_pass_detects_symlink_and_verifies_valid_bundle(self):
        u_arm = uuid.UUID("11111111-2222-3333-4444-555555555555")
        arm_blob = _make_macho_with_uuid(0x0100000C, u_arm)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            main = root / "cmux.app" / prg.MAIN
            main.parent.mkdir(parents=True)
            main.write_bytes(arm_blob)
            plist = root / "cmux.app" / "Contents" / "Info.plist"
            plist.write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "com.cmuxterm.app",
                "CFBundleShortVersionString": "1.0.0",
                "CFBundleVersion": "42",
            }))
            dwarf = root / prg.DWARF
            dwarf.parent.mkdir(parents=True)
            dwarf.write_bytes(arm_blob)
            files = {
                prg.MAIN: {
                    "bytes": main.stat().st_size,
                    "sha256": hashlib.sha256(arm_blob).hexdigest(),
                    "kind": "macho",
                    "archs": ["arm64"],
                },
                "Contents/Info.plist": {
                    "bytes": plist.stat().st_size,
                    "sha256": hashlib.sha256(plist.read_bytes()).hexdigest(),
                    "kind": "resource",
                },
            }
            target = {
                "CFBundleIdentifier": "com.cmuxterm.app",
                "CFBundleShortVersionString": "1.0.0",
                "CFBundleVersion": "42",
            }
            syms = prg.check_product(root, files, target, "arm64", "lipo")
            self.assertEqual(syms, {Path(prg.DWARF)})
            os.symlink(main, root / "cmux.app" / "Contents" / "bad-link")
            with self.assertRaises(ValueError):
                prg.check_product(root, files, target, "arm64", "lipo")


class ResidentReleaseHelpersHashTreeTests(unittest.TestCase):
    def test_hash_tree_matches_reference_and_rejects_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            lib = Path(tmp) / "lib"
            cli = lib / "node_modules" / "create-dmg" / "cli.js"
            extra = lib / "node_modules" / "alpha" / "index.js"
            cli.parent.mkdir(parents=True)
            extra.parent.mkdir(parents=True)
            cli.write_bytes(b"console.log('cli');\n")
            extra.write_bytes(b"module.exports = 1;\n")
            cli_sha, tree_sha = resident._hash_tree(lib)
            self.assertEqual(cli_sha, hashlib.sha256(cli.read_bytes()).hexdigest())
            expected = hashlib.sha256()
            for rel, p in [
                ("node_modules/alpha/index.js", extra),
                ("node_modules/create-dmg/cli.js", cli),
            ]:
                expected.update(f"{rel}\0{hashlib.sha256(p.read_bytes()).hexdigest()}\n".encode("utf-8"))
            self.assertEqual(tree_sha, expected.hexdigest())

            os.symlink(extra, lib / "node_modules" / "link.js")
            with self.assertRaisesRegex(ValueError, "symlink_rejected"):
                resident._hash_tree(lib)


class NightlyPrebuildDigestTests(unittest.TestCase):
    def test_sha256_file_and_licenses_tree_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree = root / "ghostty-licenses"
            sub = tree / "sub"
            sub.mkdir(parents=True)
            f1 = tree / "LICENSE.txt"
            f2 = sub / "NOTICE.txt"
            f1.write_bytes(b"MIT License\n" * 100)
            f2.write_bytes(b"Apache 2.0\n" * 50)
            self.assertEqual(pb.sha256_file(f1), hashlib.sha256(f1.read_bytes()).hexdigest())
            digest = pb.licenses_digest(root)
            expected = hashlib.sha256()
            expected.update(f"ghostty-licenses/LICENSE.txt\0{f1.stat().st_size}\0{pb.sha256_file(f1)}\n".encode("utf-8"))
            expected.update(f"ghostty-licenses/sub/NOTICE.txt\0{f2.stat().st_size}\0{pb.sha256_file(f2)}\n".encode("utf-8"))
            self.assertEqual(digest, expected.hexdigest())
            # Symlink inside license tree invalidates digest.
            os.symlink(f1, tree / "bad-link")
            self.assertEqual(pb.licenses_digest(root), "")


class RelaunchAndSimProcBoundLinuxTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux /proc test")
    def test_relaunch_proc_helpers_zero_fork_and_mock_safe(self):
        with mock.patch("ci_process_tree.subprocess.Popen", side_effect=AssertionError("ps must not run")):
            home = relaunch.process_home(str(os.getpid()))
            self.assertEqual(home, os.environ.get("HOME"))
        with mock.patch.object(relaunch, "run_bounded", return_value=mock.Mock(stdout="HOME=/mock/home\n")):
            self.assertEqual(relaunch.process_home("12345"), "/mock/home")
        with tempfile.TemporaryDirectory() as tmp:
            lib = Path(tmp) / "Library"
            (lib / "a").mkdir(parents=True)
            (lib / "b").mkdir(parents=True)
            p1 = lib / "a" / "old.log"
            p2 = lib / "b" / "new.log"
            p1.write_text("old")
            p2.write_text("new")
            os.utime(p1, (1000, 1000))
            os.utime(p2, (2000, 2000))
            self.assertEqual(relaunch._recent_logs(lib, 8), [p1, p2])

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux /proc test")
    def test_sim_proc_bound_read_proc_rows_zero_fork_and_mock_safe(self):
        with mock.patch("ci_process_tree.subprocess.Popen", side_effect=AssertionError("ps must not run")):
            rows = sim_bound._read_proc_rows()
        self.assertIsNotNone(rows)
        pids = {pid for pid, _ppid, _cmd in rows}
        self.assertIn(os.getpid(), pids)
        with mock.patch.object(sim_bound, "run_bounded", return_value=mock.Mock(returncode=0, stdout="")):
            self.assertIsNone(sim_bound._read_proc_rows())


class AcpmuxStoreReclaimScandirTests(unittest.TestCase):
    def test_newest_mtime_staged_names_tree_state_and_content_stamp(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sid = "sess-1"
            sdir = root / sid / "events"
            sdir.mkdir(parents=True)
            f1 = root / sid / "manifest.json"
            f2 = sdir / "0001.ndjson"
            f1.write_text('{"id":"sess-1"}\n')
            f2.write_text('{"seq":1}\n')
            os.utime(f1, (1000, 1000))
            os.utime(f2, (2500, 2500))
            self.assertGreaterEqual(asr.newest_mtime(root / sid), 2500.0)
            self.assertEqual(asr.staged_names(root, sid), {f"{sid}/manifest.json", f"{sid}/events/0001.ndjson"})
            state = asr.tree_state(root / sid)
            self.assertEqual([row[0] for row in state], ["events", "events/0001.ndjson", "manifest.json"])
            stamp1 = asr.content_stamp(root / sid)
            self.assertIsNotNone(stamp1)
            f2.write_text('{"seq":2}\n')
            stamp2 = asr.content_stamp(root / sid)
            self.assertNotEqual(stamp1, stamp2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
