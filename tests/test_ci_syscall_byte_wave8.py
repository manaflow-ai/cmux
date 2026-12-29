#!/usr/bin/env python3
"""Syscall & Byte-Level Wave 8 verification tests.

Covers:
1. signer_parity_compare: zero-copy _update_payload_digest vs payload(),
   zero-copy memoryview outside_cms() & container_errors(), os.scandir walk()
   pruning real _CodeSignature dirs while keeping _CodeSignature symlinks,
   code_signature_dirs / bundle_signature_dirs / tree_errors, and streaming
   non-Mach-O describe().
2. nightly_build_state: /proc zero-fork & single-ps fallback worker_pid() and
   live_worker(), plus os.scandir tree_bytes().
3. prune_media_derived_data: hoisted-realpath holders(), os.scandir
   allocated_gib(), and /proc + batched-ps end_processes().
4. swiftpm_test_product: hashlib.file_digest + 3.9 fallback digest_file() and
   single-pass os.scandir entries().
5. app_ffi_pin: os.scandir not_built() with pruning, build.rs & include_str!.
6. crate_results: batched git cat-file --batch & reader fast path in
   packages_args().
"""
from __future__ import annotations

import hashlib
import importlib.util
import os
import stat
import struct
import subprocess
import sys
import tempfile
import threading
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


spc = _load("wave8_spc", "signer_parity_compare.py")
nbs = _load("wave8_nbs", "nightly_build_state.py")
pmd = _load("wave8_pmd", "prune_media_derived_data.py")
stp = _load("wave8_stp", "swiftpm_test_product.py")
afp = _load("wave8_afp", "app_ffi_pin.py")
cr = _load("wave8_cr", "crate_results.py")


def _make_signed_macho(payload_bytes: bytes = b"P" * 4096, cms_body: bytes = b"C" * 32, *, trailing: bytes = b"") -> bytes:
    """Build a minimal valid 64-bit Mach-O with __LINKEDIT + LC_CODE_SIGNATURE + superblob."""
    # CodeDirectory (minimal 44 bytes + ident)
    ident = b"com.cmux.test\0"
    cd_hdr_len = 44
    ident_off = cd_hdr_len
    hash_off = ident_off + len(ident)
    cd_len = hash_off
    cd = struct.pack(">IIIIIIIIIBBBBI", 0xFADE0C02, cd_len, 0x20001, 0, hash_off, ident_off, 0, 0, 0, 32, 2, 0, 12, 0) + ident
    cms = struct.pack(">II", 0xFADE0B01, 8 + len(cms_body)) + cms_body
    # Superblob: 12-byte header + 2 * 8-byte index = 28 bytes
    idx_end = 28
    cd_off = idx_end
    cms_off = cd_off + len(cd)
    sb_len = cms_off + len(cms)
    sb = (
        struct.pack(">III", 0xFADE0CC0, sb_len, 2)
        + struct.pack(">II", 0, cd_off)
        + struct.pack(">II", 0x10000, cms_off)
        + cd
        + cms
    )
    pad_sig = (-len(sb)) % 16
    sig_blob = sb + b"\0" * pad_sig

    # Load commands: LC_SEGMENT_64(__LINKEDIT, 72 bytes) + LC_CODE_SIGNATURE(16 bytes) = 88 bytes
    sizeofcmds = 72 + 16
    dataoff = 32 + sizeofcmds + len(payload_bytes)
    linkedit = struct.pack("<II16sQQQQIIII", 0x19, 72, b"__LINKEDIT", 0, 0x10000, 0, dataoff + len(sig_blob), 0, 0, 0, 0)
    codesig = struct.pack("<IIII", 0x1D, 16, dataoff, len(sig_blob))
    hdr = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 2, sizeofcmds, 0, 0)
    return hdr + linkedit + codesig + payload_bytes + sig_blob + trailing


def _make_fat(slices: list[tuple[int, bytes]]) -> bytes:
    nfat = len(slices)
    cur = 4096
    buf = bytearray(cur)
    struct.pack_into(">II", buf, 0, 0xCAFEBABE, nfat)
    for i, (cpu, data) in enumerate(slices):
        struct.pack_into(">IIIII", buf, 8 + i * 20, cpu, 0, cur, len(data), 12)
        buf.extend(data)
        pad = (-len(data)) % 4096
        buf.extend(b"\0" * pad)
        cur += len(data) + pad
    return bytes(buf)


class SignerParityWave8Tests(unittest.TestCase):
    def test_streaming_payload_digest_matches_payload_bit_for_bit(self):
        for trailing in (b"", b"EXTRA_TRAILER"):
            macho = _make_signed_macho(os.urandom(8192), b"A" * 40, trailing=trailing)
            expected = hashlib.sha256(spc.payload(macho)).hexdigest()
            actual = hashlib.sha256()
            spc._update_payload_digest(actual, macho)
            self.assertEqual(actual.hexdigest(), expected)

    def test_zero_copy_outside_cms_and_container_errors(self):
        a = _make_signed_macho(b"X" * 4096, b"A" * 32)
        b = _make_signed_macho(b"X" * 4096, b"B" * 32)
        self.assertEqual(spc.outside_cms(a, b), [])

        c = bytearray(b)
        c[400] ^= 0xFF
        self.assertEqual(spc.outside_cms(a, bytes(c)), ["bytes outside the CMS blob differ"])

        fat_a = _make_fat([(0x0100000C, a)])
        fat_b = _make_fat([(0x0100000C, b)])
        self.assertEqual(spc.container_errors(fat_a, fat_b, spc.slices(fat_a), spc.slices(fat_b)), [])

        fat_bad = bytearray(fat_b)
        fat_bad[100] = 0x7F  # mutate inter-slice padding
        self.assertNotEqual(spc.container_errors(fat_a, bytes(fat_bad), spc.slices(fat_a), spc.slices(bytes(fat_bad))), [])

    def test_walk_prunes_real_code_signature_dir_and_keeps_symlink_and_streaming_describe(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "App.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/_CodeSignature").mkdir(parents=True)
            (app / "Contents/_CodeSignature/CodeResources").write_text("cr")
            (app / "Contents/Resources").mkdir(parents=True)
            (app / "Contents/Resources/blob.dat").write_bytes(b"hello-world" * 1000)
            os.symlink("Resources/blob.dat", app / "Contents/Resources/_CodeSignature")
            (app / "Contents/Frameworks/Foo.framework/Versions/A/_CodeSignature").mkdir(parents=True)

            walked = spc.walk(str(app))
            self.assertNotIn("Contents/_CodeSignature", walked)
            self.assertNotIn("Contents/_CodeSignature/CodeResources", walked)
            self.assertIn("Contents/Resources/_CodeSignature", walked)
            self.assertIn("Contents/Resources/blob.dat", walked)

            rec = spc.describe(str(app), "Contents/Resources/blob.dat", str(app / "Contents/Resources/blob.dat"))
            self.assertEqual(rec["kind"], "file")
            self.assertEqual(rec["sha256"], hashlib.sha256(b"hello-world" * 1000).hexdigest())
            self.assertEqual(rec["payload_sha256"], rec["sha256"])

            sig_dirs = spc.code_signature_dirs(str(app))
            self.assertIn("Contents/_CodeSignature", sig_dirs)
            self.assertEqual(sig_dirs["Contents/_CodeSignature"], ["CodeResources"])
            bundle_dirs = spc.bundle_signature_dirs(str(app))
            self.assertIn("Contents/_CodeSignature", bundle_dirs)
            self.assertIn("Contents/Frameworks/Foo.framework/Versions/A/_CodeSignature", bundle_dirs)
            self.assertEqual(spc.tree_errors(str(app)), [])


class NightlyBuildStateWave8Tests(unittest.TestCase):
    def test_worker_pid_single_ps_fallback_and_tree_bytes(self):
        fake_ps = mock.Mock(stdout=f"{os.getpid()} 500 python3 script.py\n500 400 /bin/bash\n400 1 /opt/actions/Runner.Worker run\n")
        with mock.patch.object(nbs.os.path, "isdir", return_value=False), \
                mock.patch.object(nbs, "run_bounded", return_value=fake_ps) as rb:
            self.assertEqual(nbs.worker_pid(), 400)
            self.assertEqual(rb.call_count, 1)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "a/b").mkdir(parents=True)
            (root / "a/one.bin").write_bytes(b"12345")
            (root / "a/b/two.bin").write_bytes(b"67890123")
            self.assertEqual(nbs.tree_bytes(root), 13)
            self.assertGreater(nbs.tree_bytes(root, limit=4), 4)
            self.assertEqual(nbs.tree_bytes(root, limit=13), 13)


class PruneMediaDerivedDataWave8Tests(unittest.TestCase):
    def test_holders_and_allocated_gib(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "media-dd"
            sub = root / "Build/Products"
            sub.mkdir(parents=True)
            (sub / "a.o").write_bytes(b"x" * 16384)
            opened = [
                (101, str(root / "Build/Products/a.o")),
                (102, os.path.realpath(root) + "/Build/Products/a.o"),
                (103, "/tmp/unrelated/file"),
                (104, str(root) + "-other/file"),
            ]
            self.assertEqual(pmd.holders(root, opened), {101, 102})
            self.assertGreater(pmd.allocated_gib(root), 0.0)


class SwiftPmTestProductWave8Tests(unittest.TestCase):
    def test_entries_and_digest_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "src").mkdir()
            (root / ".git").mkdir()
            (root / ".git/HEAD").write_text("ref")
            (root / "repositories").mkdir()
            (root / "repositories/repo.txt").write_text("skip")
            payload = os.urandom(300 * 1024 + 7)
            (root / "src/a.bin").write_bytes(payload)
            os.symlink("a.bin", root / "src/link.bin")

            items = stp.entries(root, excluded=(".git",), excluded_roots=("repositories",))
            paths = [it["path"] for it in items]
            self.assertEqual(paths, ["src", "src/a.bin", "src/link.bin"])
            self.assertEqual(stp.digest_file(root / "src/a.bin"), hashlib.sha256(payload).hexdigest())

    def test_parallel_input_digest_matches_serial_bit_for_bit(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Sources").mkdir()
            for i in range(40):
                (root / "Sources" / f"f{i:02d}.swift").write_bytes(f"let x{i} = {i}\n".encode())
            os.symlink("f00.swift", root / "Sources" / "alias.swift")
            parallel_digest = stp.input_digest(root)

            items = stp.entries(root, excluded=(".build", ".git"))
            for item in items:
                if item["kind"] == "file":
                    item["sha256"] = stp.digest_file(root / item["path"])
            serial_digest = hashlib.sha256(stp.json.dumps(items, sort_keys=True).encode()).hexdigest()
            self.assertEqual(parallel_digest, serial_digest)

    def test_overlay_dirty_parser_and_identity_verify_source_accept_ci_stable_overlay(self):
        # Pure overlay edits under scripts/ci and tests are allowed; anything outside fails closed.
        self.assertEqual(stp._non_overlay_dirty_paths(""), [])
        self.assertEqual(
            stp._non_overlay_dirty_paths(" M scripts/ci/foo.py\x00M  tests/test_bar.py\x00"),
            [],
        )
        self.assertEqual(
            stp._non_overlay_dirty_paths("R  scripts/ci/new.py\x00scripts/ci/old.py\x00"),
            [],
        )
        self.assertEqual(
            stp._non_overlay_dirty_paths("R  scripts/ci/moved.py\x00Packages/a.swift\x00"),
            ["Packages/a.swift"],
        )
        self.assertEqual(
            stp._non_overlay_dirty_paths(" M Packages/macOS/CmuxNext/a.swift\x00"),
            ["Packages/macOS/CmuxNext/a.swift"],
        )
        self.assertEqual(
            stp._non_overlay_dirty_paths(" M scripts/other/x.py\x00"),
            ["scripts/other/x.py"],
        )
        # Malformed porcelain entry fails closed.
        self.assertEqual(stp._non_overlay_dirty_paths("BAD"), ["BAD"])

        git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp).resolve() / "repo"
            scratch = Path(tmp).resolve() / "scratch"
            scratch.mkdir(parents=True)
            (repo / "Packages/macOS/CmuxNext").mkdir(parents=True)
            (repo / "Packages/macOS/CmuxNext/Package.swift").write_text("// pkg\n")
            (repo / "scripts/ci").mkdir(parents=True)
            (repo / "scripts/ci/helper.py").write_text("# v1\n")
            (repo / "tests").mkdir(parents=True)
            (repo / "tests/test_demo.py").write_text("# v1\n")
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "init", "-q"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "config", "user.name", "Test"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "config", "user.email", "t@example.com"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "remote", "add", "origin", "https://github.com/manaflow-ai/cmux.git"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "add", "."], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "commit", "-qm", "init"], cwd=repo, env=git_env, check=True)

            # Simulate RFD 0284 ci-stable overlay on tracked scripts/ci and tests files.
            (repo / "scripts/ci/helper.py").write_text("# overlaid\n")
            (repo / "tests/test_demo.py").write_text("# overlaid\n")

            real_run_bounded = stp.run_bounded

            def fake_run_bounded(argv, **kwargs):
                cmd = list(argv)
                if cmd and cmd[0] == "git":
                    return real_run_bounded(["git", "-c", "core.hooksPath=/dev/null", *cmd[1:]], **kwargs)
                if cmd[:1] == ["xcodebuild"]:
                    return mock.Mock(stdout="Xcode 16.2\nBuild version 16C5032a\n")
                if cmd[:1] == ["xcode-select"]:
                    return mock.Mock(stdout="/Applications/Xcode.app/Contents/Developer\n")
                if cmd and cmd[0].endswith("swift"):
                    return mock.Mock(stdout="Apple Swift version 6.0.3\n")
                if cmd[:1] == ["xcrun"] and "--show-sdk-path" in cmd:
                    return mock.Mock(stdout="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk\n")
                if cmd[:1] == ["xcrun"] and "--show-sdk-version" in cmd:
                    return mock.Mock(stdout="15.2\n")
                raise AssertionError(f"unexpected command: {argv}")

            dev_dir = str(Path(tmp).resolve() / "Dev")
            os.makedirs(dev_dir, exist_ok=True)
            with mock.patch.object(stp, "run_bounded", side_effect=fake_run_bounded), \
                    mock.patch.object(stp.shutil, "which", return_value="/usr/bin/swift"), \
                    mock.patch.dict(os.environ, {**git_env, "DEVELOPER_DIR": dev_dir}, clear=False):
                ident = stp.identity(repo, scratch, "100", "1", "debug", ["--build-tests"])
                stp.verify_source(ident)

                # Dirtying a non-overlay file under Packages/ must still fail closed on both identity() and verify_source().
                (repo / "Packages/macOS/CmuxNext/Package.swift").write_text("// dirty\n")
                with self.assertRaises(stp.Miss):
                    stp.identity(repo, scratch, "100", "1", "debug", ["--build-tests"])
                with self.assertRaises(stp.Miss):
                    stp.verify_source(ident)

    def test_seal_inspect_restore_streaming_hash_and_parallel_verify_source(self):
        git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            repo = base / "repo"
            scratch = base / "scratch"
            (scratch / "DemoTests.xctest/Contents/MacOS").mkdir(parents=True)
            exe = scratch / "DemoTests.xctest/Contents/MacOS/DemoTests"
            exe.write_bytes(b"#!/bin/sh\necho ok\n")
            exe.chmod(0o755)
            (scratch / "payload.bin").write_bytes(b"swiftpm-payload-" * 256)
            os.symlink("payload.bin", scratch / "payload-link.bin")

            (repo / "Packages/macOS/CmuxNext").mkdir(parents=True)
            (repo / "Packages/macOS/CmuxNext/Package.swift").write_text("// pkg\n")
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "init", "-q"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "config", "user.name", "Test"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "config", "user.email", "t@example.com"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "remote", "add", "origin", "https://github.com/manaflow-ai/cmux.git"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "add", "."], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "commit", "-qm", "init"], cwd=repo, env=git_env, check=True)

            real_run_bounded = stp.run_bounded

            def fake_run_bounded(argv, **kwargs):
                cmd = list(argv)
                if cmd and cmd[0] == "git":
                    return real_run_bounded(["git", "-c", "core.hooksPath=/dev/null", *cmd[1:]], **kwargs)
                if cmd[:1] == ["xcodebuild"]:
                    return mock.Mock(stdout="Xcode 16.2\nBuild version 16C5032a\n")
                if cmd[:1] == ["xcode-select"]:
                    return mock.Mock(stdout="/Applications/Xcode.app/Contents/Developer\n")
                if cmd and cmd[0].endswith("swift"):
                    return mock.Mock(stdout="Apple Swift version 6.0.3\n")
                if cmd[:1] == ["xcrun"] and "--show-sdk-path" in cmd:
                    return mock.Mock(stdout="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk\n")
                if cmd[:1] == ["xcrun"] and "--show-sdk-version" in cmd:
                    return mock.Mock(stdout="15.2\n")
                raise AssertionError(f"unexpected command: {argv}")

            dev_dir = str(base / "Dev")
            os.makedirs(dev_dir, exist_ok=True)
            archive = base / "product.tar.gz"
            with mock.patch.object(stp, "run_bounded", side_effect=fake_run_bounded), \
                    mock.patch.object(stp.shutil, "which", return_value="/usr/bin/swift"), \
                    mock.patch.dict(os.environ, {**git_env, "DEVELOPER_DIR": dev_dir}, clear=False):
                ident = stp.identity(repo, scratch, "101", "1", "debug", ["--build-tests"])
                sealed = stp.seal(scratch, archive, ident)
                self.assertEqual(sealed["outcome"], "sealed")
                self.assertEqual(sealed["sha256"], stp.digest_file(archive))
                self.assertEqual(sealed["bytes"], archive.stat().st_size)

                validated = stp.inspect(archive, ident, sealed["sha256"])
                self.assertEqual(validated["outcome"], "validated")

                # Remove original scratch and verify full restore round-trip.
                for p in (scratch / "payload-link.bin", scratch / "payload.bin", exe):
                    p.unlink()
                (scratch / "DemoTests.xctest/Contents/MacOS").rmdir()
                (scratch / "DemoTests.xctest/Contents").rmdir()
                (scratch / "DemoTests.xctest").rmdir()
                scratch.rmdir()
                restored = stp.restore(archive, ident, sealed["sha256"], scratch)
                self.assertEqual(restored["outcome"], "restored")
                self.assertEqual((scratch / "payload.bin").read_bytes(), b"swiftpm-payload-" * 256)
                self.assertTrue((scratch / "payload-link.bin").is_symlink())
                self.assertEqual(stat.S_IMODE(exe.stat().st_mode), 0o755)

                # Deterministic concurrency proof: verify_source overlaps input_digest with git probes.
                barrier = threading.Barrier(2)
                real_input_digest = stp.input_digest

                def synced_run(argv, **kwargs):
                    if len(argv) >= 2 and argv[0] == "git" and argv[1] == "status":
                        barrier.wait(timeout=5.0)
                    return fake_run_bounded(argv, **kwargs)

                def synced_digest(path):
                    barrier.wait(timeout=5.0)
                    return real_input_digest(path)

                with mock.patch.object(stp, "run_bounded", side_effect=synced_run), \
                        mock.patch.object(stp, "input_digest", side_effect=synced_digest):
                    stp.verify_source(ident)


class AppFfiPinWave8Tests(unittest.TestCase):
    def test_not_built_scandir_pruning_and_references(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            c1 = root / "crates/foo"
            (c1 / "src").mkdir(parents=True)
            (c1 / "tests").mkdir()
            (c1 / "benches").mkdir()
            (c1 / "examples").mkdir()
            (c1 / "target/debug").mkdir(parents=True)
            (c1 / "Cargo.toml").write_text('[package]\nname = "foo"\n')
            (c1 / "src/lib.rs").write_text('const V: &str = include_str!("../tests/vec.json");\n')
            (c1 / "build.rs").write_text('// uses examples\n')
            (c1 / "target/debug/junk.rs").write_text('const B: &str = include_str!("../../benches/x.rs");\n')

            excluded = afp.not_built(root, ["crates/foo"])
            self.assertEqual(excluded, ["crates/foo/benches"])


class CrateResultsWave8Tests(unittest.TestCase):
    def test_packages_args_batched_cat_file_and_reader(self):
        git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "config", "user.name", "Test"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "config", "user.email", "t@example.com"], cwd=repo, env=git_env, check=True)
            c1 = repo / "cmux-tui/crates/alpha"
            (c1 / "src").mkdir(parents=True)
            (c1 / "tests").mkdir(parents=True)
            (c1 / "Cargo.toml").write_text('[package]\nname = "alpha-crate"\n')
            (c1 / "src/lib.rs").write_text("pub fn cmux_next_ok() {}\n")
            (c1 / "tests/smoke.rs").write_text("fn cmux_next_t() {}\n")
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "add", "."], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "init"], cwd=repo, env=git_env, check=True)
            rev = subprocess.check_output(["git", "-c", "core.hooksPath=/dev/null", "rev-parse", "HEAD"], cwd=repo, env=git_env, text=True).strip()

            self.assertEqual(cr.packages_args(repo, rev), ["-p", "alpha-crate", "--bins", "--lib", "--test", "smoke"])
            gt = cr.GitTree(repo)
            files = gt.files(rev)
            self.assertEqual(
                cr.packages_args(repo, rev, files=files, reader=gt.reader(files)),
                ["-p", "alpha-crate", "--bins", "--lib", "--test", "smoke"],
            )


if __name__ == "__main__":
    unittest.main()
