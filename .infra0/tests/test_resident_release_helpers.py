#!/usr/bin/env python3
"""Unit & replay tests for content-addressed resident release helpers.

Covers:
  - resident digest hit (exact SHA-256 + universal Mach-O slices, zero compile/API calls)
  - tampered / stale resident digest (rejected and falls back cleanly)
  - missing slice (arm64-only rejected for universal both on stage and resolve)
  - atomic install (temp file + os.replace, no partial reads or temp leftovers)
  - sync_ghostty_helpers filtering for read-only toolchain images
  - create-dmg resident kit staging, verification, and tamper rejection
"""
from __future__ import annotations

import hashlib
import io
import json
import os
from pathlib import Path
import stat
import struct
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import nightly_ghostty_helper_reuse as reuse  # noqa: E402
import resident_release_helpers as resident  # noqa: E402

ARM64_CPU = 0x0100000C
X86_64_CPU = 0x01000007


def fake_fat_macho(cpus: tuple[int, ...] = (ARM64_CPU, X86_64_CPU), payload: bytes = b"unstripped-helper") -> bytes:
    header = b"\xca\xfe\xba\xbe" + struct.pack(">I", len(cpus))
    entries = b"".join(struct.pack(">IIIII", cpu, 0, 0, 0, 0) for cpu in cpus)
    return header + entries + payload


def fake_thin_macho(cpu: int = ARM64_CPU, payload: bytes = b"thin-helper") -> bytes:
    return b"\xcf\xfa\xed\xfe" + struct.pack("<I", cpu) + payload


class ResidentReleaseHelpersTest(unittest.TestCase):
    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.tmp = Path(self._td.name)
        self.store = self.tmp / "store"
        self.digest = hashlib.sha256(b"ghostty-cli-helper-reuse-v1\nfixture").hexdigest()

    def _write_bin(self, name: str, data: bytes) -> Path:
        p = self.tmp / name
        p.write_bytes(data)
        p.chmod(0o755)
        return p

    def test_resident_digest_hit_zero_api_and_zero_compile(self) -> None:
        raw = fake_fat_macho()
        src = self._write_bin("ghostty.universal", raw)
        manifest = resident.stage_ghostty_helper(
            self.store, self.digest, src, expected_archs={"arm64", "x86_64"}, helper_format="unstripped"
        )
        self.assertEqual(manifest["schema"], "ghostty-cli-helper-reuse-v1")
        self.assertEqual(manifest["input_digest"], self.digest)
        self.assertEqual(manifest["binary_sha256"], hashlib.sha256(raw).hexdigest())
        self.assertEqual(manifest["archs"], ["arm64", "x86_64"])
        self.assertEqual(manifest["format"], "unstripped")

        out_dir = self.tmp / "out"
        gh_out = self.tmp / "github_output"
        gh_out.write_text("", encoding="utf-8")
        build_sha = "a" * 40
        env = {
            **os.environ,
            "GITHUB_OUTPUT": str(gh_out),
            "CMUX_RESIDENT_RELEASE_HELPERS_DIR": str(self.store),
            "CMUX_TOOLCHAIN_IMAGE_ROOT": str(self.tmp / "no-img"),
            "CMUX_TOOLCHAIN_STORE": str(self.tmp / "no-store"),
        }
        with (
            mock.patch.dict(os.environ, env, clear=True),
            mock.patch.object(reuse, "local_input_key", return_value=self.digest),
            mock.patch.object(reuse, "find", side_effect=AssertionError("must not call GitHub API on resident hit")),
            mock.patch.object(reuse, "lookup_tokens", side_effect=AssertionError("must not need GH_TOKEN on resident hit")),
            mock.patch.object(sys, "argv", ["reuse", "--build-sha", build_sha, "--archs", "arm64 x86_64", "--out", str(out_dir)]),
            mock.patch("sys.stdout", new_callable=io.StringIO),
        ):
            self.assertIsNone(reuse.main())

        installed = out_dir / "ghostty"
        self.assertEqual(installed.read_bytes(), raw)
        self.assertTrue(installed.stat().st_mode & stat.S_IXUSR)
        outputs = dict(line.split("=", 1) for line in gh_out.read_text(encoding="utf-8").splitlines())
        self.assertEqual(outputs["hit"], "true")
        self.assertEqual(outputs["key"], self.digest)
        self.assertEqual(outputs["source"], "resident")
        self.assertEqual(outputs["source_build_sha"], build_sha)

    def test_tampered_and_stale_resident_digest_rejected_and_falls_back(self) -> None:
        raw = fake_fat_macho()
        src = self._write_bin("ghostty.universal", raw)
        resident.stage_ghostty_helper(self.store, self.digest, src)
        slot = self.store / "ghostty-cli-helper-reuse-v1" / self.digest

        # Tamper binary bytes without updating manifest -> rejected as sha256_mismatch.
        (slot / "ghostty").write_bytes(raw[:-1] + b"X")
        res = resident.resolve_ghostty_helper(
            self.digest, self.tmp / "out1" / "ghostty", expected_archs={"arm64", "x86_64"}, roots=[self.store]
        )
        self.assertFalse(res.hit)
        self.assertEqual(res.reason, "sha256_mismatch")
        self.assertFalse((self.tmp / "out1" / "ghostty").exists())

        # Verify helper-resolver falls back to artifact reuse (or miss -> rebuild) when resident is tampered.
        gh_out = self.tmp / "gh_fallback"
        gh_out.write_text("", encoding="utf-8")
        build_sha = "b" * 40
        env = {
            **os.environ,
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
            "GITHUB_OUTPUT": str(gh_out),
            "GH_TOKEN": "tok",
            "CMUX_RESIDENT_RELEASE_HELPERS_DIR": str(self.store),
            "CMUX_TOOLCHAIN_IMAGE_ROOT": str(self.tmp / "no-img"),
            "CMUX_TOOLCHAIN_STORE": str(self.tmp / "no-store"),
        }
        with (
            mock.patch.dict(os.environ, env, clear=True),
            mock.patch.object(reuse, "local_input_key", return_value=self.digest),
            mock.patch.object(reuse, "find", return_value=(self.digest, None, "")) as mocked_find,
            mock.patch.object(sys, "argv", ["reuse", "--build-sha", build_sha, "--archs", "arm64 x86_64", "--out", str(self.tmp / "out2")]),
            mock.patch("sys.stdout", new_callable=io.StringIO),
        ):
            reuse.main()
        mocked_find.assert_called_once()
        self.assertIn("hit=false\n", gh_out.read_text(encoding="utf-8"))

        # Stale/mismatched input_digest inside manifest -> rejected.
        resident.stage_ghostty_helper(self.store, self.digest, src)
        mpath = slot / "manifest.json"
        m = json.loads(mpath.read_text(encoding="utf-8"))
        m["input_digest"] = "0" * 64
        mpath.write_text(json.dumps(m), encoding="utf-8")
        res_stale = resident.resolve_ghostty_helper(
            self.digest, self.tmp / "out3" / "ghostty", expected_archs={"arm64", "x86_64"}, roots=[self.store]
        )
        self.assertFalse(res_stale.hit)
        self.assertEqual(res_stale.reason, "input_digest_mismatch")

        # Symlink binary trap -> rejected.
        resident.stage_ghostty_helper(self.store, self.digest, src)
        (slot / "ghostty").unlink()
        (slot / "ghostty").symlink_to(src)
        res_sym = resident.resolve_ghostty_helper(
            self.digest, self.tmp / "out4" / "ghostty", expected_archs={"arm64", "x86_64"}, roots=[self.store]
        )
        self.assertFalse(res_sym.hit)
        self.assertEqual(res_sym.reason, "symlink_rejected")

    def test_missing_slice_arm64_only_rejected_for_universal(self) -> None:
        thin = fake_thin_macho(ARM64_CPU)
        thin_src = self._write_bin("ghostty.arm64", thin)
        with self.assertRaisesRegex(ValueError, "arch mismatch"):
            resident.stage_ghostty_helper(
                self.store, self.digest, thin_src, expected_archs={"arm64", "x86_64"}
            )

        # Even if someone hand-forges a manifest claiming both slices over an arm64-only binary,
        # resolve_ghostty_helper inspects Mach-O headers directly and rejects it.
        slot = self.store / "ghostty-cli-helper-reuse-v1" / self.digest
        slot.mkdir(parents=True)
        (slot / "ghostty").write_bytes(thin)
        (slot / "manifest.json").write_text(
            json.dumps(
                {
                    "schema": "ghostty-cli-helper-reuse-v1",
                    "input_digest": self.digest,
                    "binary_sha256": hashlib.sha256(thin).hexdigest(),
                    "binary_size": len(thin),
                    "archs": ["arm64", "x86_64"],
                    "format": "unstripped",
                }
            ),
            encoding="utf-8",
        )
        res = resident.resolve_ghostty_helper(
            self.digest, self.tmp / "out_uni" / "ghostty", expected_archs={"arm64", "x86_64"}, roots=[self.store]
        )
        self.assertFalse(res.hit)
        self.assertEqual(res.reason, "missing_slice")
        self.assertFalse((self.tmp / "out_uni" / "ghostty").exists())

    def test_atomic_install_no_partial_reads_and_cleans_up_on_failure(self) -> None:
        raw_v1 = fake_fat_macho(payload=b"v1-bytes")
        raw_v2 = fake_fat_macho(payload=b"v2-replacement-bytes")
        src_v1 = self._write_bin("v1", raw_v1)
        src_v2 = self._write_bin("v2", raw_v2)

        out = self.tmp / "dest" / "ghostty"
        resident.stage_ghostty_helper(self.store, self.digest, src_v1)
        res1 = resident.resolve_ghostty_helper(self.digest, out, roots=[self.store])
        self.assertTrue(res1.hit)
        ino1 = out.stat().st_ino
        self.assertEqual(out.read_bytes(), raw_v1)

        # Atomic replacement swaps inode cleanly with zero temp files left behind.
        resident.stage_ghostty_helper(self.store, self.digest, src_v2)
        res2 = resident.resolve_ghostty_helper(self.digest, out, roots=[self.store])
        self.assertTrue(res2.hit)
        self.assertNotEqual(out.stat().st_ino, ino1)
        self.assertEqual(out.read_bytes(), raw_v2)
        self.assertEqual([p.name for p in out.parent.iterdir()], ["ghostty"])

        # Failure during os.replace leaves previous intact destination untouched and cleans temp file.
        with mock.patch.object(resident.os, "replace", side_effect=OSError("simulated replace failure")):
            with self.assertRaises(OSError):
                resident.atomic_write_file(out, raw_v1, 0o755)
        self.assertEqual(out.read_bytes(), raw_v2)
        self.assertEqual([p.name for p in out.parent.iterdir()], ["ghostty"])

    def test_sync_ghostty_helpers_filters_bad_slots(self) -> None:
        good_digest = hashlib.sha256(b"good").hexdigest()
        bad_sha_digest = hashlib.sha256(b"bad-sha").hexdigest()
        thin_digest = hashlib.sha256(b"thin").hexdigest()

        good_bin = self._write_bin("good", fake_fat_macho(payload=b"good-universal"))
        resident.stage_ghostty_helper(self.store, good_digest, good_bin)
        resident.stage_ghostty_helper(self.store, bad_sha_digest, good_bin)
        (self.store / "ghostty-cli-helper-reuse-v1" / bad_sha_digest / "ghostty").write_bytes(b"corrupt")
        thin_bin = self._write_bin("thin", fake_thin_macho(ARM64_CPU))
        resident.stage_ghostty_helper(self.store, thin_digest, thin_bin, expected_archs={"arm64"})

        dest_store = self.tmp / "image-release-helpers"
        report = resident.sync_ghostty_helpers(self.store, dest_store)
        self.assertEqual(report["synced"], [good_digest])
        self.assertEqual(report["rejected"][bad_sha_digest], "sha256_mismatch")
        self.assertEqual(report["rejected"][thin_digest], "missing_slice")
        self.assertTrue((dest_store / "ghostty-cli-helper-reuse-v1" / good_digest / "ghostty").is_file())
        self.assertFalse((dest_store / "ghostty-cli-helper-reuse-v1" / bad_sha_digest).exists())
        self.assertFalse((dest_store / "ghostty-cli-helper-reuse-v1" / thin_digest).exists())

    def test_create_dmg_resident_kit_hit_and_tamper_rejection(self) -> None:
        src_lib = self.tmp / "npm-src" / "lib"
        cli = src_lib / "node_modules" / "create-dmg" / "cli.js"
        cli.parent.mkdir(parents=True)
        cli.write_text("console.log(create-dmg 8.0.0);\n", encoding="utf-8")

        manifest = resident.stage_create_dmg(self.store, "8.0.0", "127", src_lib)
        self.assertEqual(manifest["version"], "8.0.0")
        self.assertEqual(manifest["node_abi"], "127")

        dest_lib = self.tmp / "install-ok" / "lib"
        res = resident.resolve_create_dmg("8.0.0", "127", dest_lib, roots=[self.store])
        self.assertTrue(res.hit)
        self.assertEqual((dest_lib / "node_modules" / "create-dmg" / "cli.js").read_text(encoding="utf-8"),
                         "console.log(create-dmg 8.0.0);\n")

        # Tamper cli.js inside resident store -> rejected as sha256_mismatch.
        (self.store / "create-dmg" / "8.0.0-abi-127" / "lib" / "node_modules" / "create-dmg" / "cli.js").write_text(
            "tampered\n", encoding="utf-8"
        )
        dest_bad = self.tmp / "install-bad" / "lib"
        res_bad = resident.resolve_create_dmg("8.0.0", "127", dest_bad, roots=[self.store])
        self.assertFalse(res_bad.hit)
        self.assertEqual(res_bad.reason, "sha256_mismatch")
        self.assertFalse(dest_bad.exists())


    def test_preflight_release_tools_checks_full_pinned_pack_and_reports_missing(self) -> None:
        raw = fake_fat_macho()
        src = self._write_bin("ghostty.uni", raw)
        resident.stage_ghostty_helper(self.store, self.digest, src)
        seed_lib = self.tmp / "dmg-lib"
        (seed_lib / "node_modules/create-dmg").mkdir(parents=True)
        (seed_lib / "node_modules/create-dmg/cli.js").write_text("console.log('ok')\n", encoding="utf-8")
        resident.stage_create_dmg(self.store, "8.0.0", "127", seed_lib)

        def good_probe(cmd, _env):
            if cmd == ["xcrun", "--find", "notarytool"]:
                return True, "/Applications/Xcode_27.2.app/Contents/Developer/usr/bin/notarytool"
            if cmd == ["xcrun", "--find", "stapler"]:
                return True, "/Applications/Xcode_27.2.app/Contents/Developer/usr/bin/stapler"
            if cmd[:4] == ["rustup", "target", "list", "--installed"]:
                return True, "aarch64-apple-darwin\nx86_64-apple-darwin"
            if cmd == ["go", "version"]:
                return True, "go version go1.26.2 darwin/arm64"
            if cmd[:2] == ["node", "-p"]:
                return True, "v22.23.4|127"
            if cmd[1:] == ["version"]:
                return True, "0.16.0"
            return False, "unexpected"

        ok_report = resident.preflight_release_tools(
            rust_toolchain="1.95.0",
            go_version="go1.26.2",
            node_version="22.23.4",
            zig_version="0.16.0",
            create_dmg_version="8.0.0",
            ghostty_input_digest=self.digest,
            roots=[self.store],
            probe=good_probe,
        )
        self.assertTrue(ok_report["ready"], ok_report)
        self.assertEqual(ok_report["missing"], [])

        def broken_probe(cmd, _env):
            if cmd == ["xcrun", "--find", "stapler"]:
                return False, "xcrun: error: unable to find utility stapler"
            if cmd == ["go", "version"]:
                return True, "go version go1.25.0 darwin/arm64"
            return good_probe(cmd, _env)

        bad_report = resident.preflight_release_tools(
            rust_toolchain="1.95.0",
            go_version="go1.26.2",
            node_version="22.23.4",
            zig_version="0.16.0",
            create_dmg_version="8.0.0",
            ghostty_input_digest="f" * 64,
            roots=[self.store],
            probe=broken_probe,
        )
        self.assertFalse(bad_report["ready"])
        self.assertEqual(sorted(bad_report["missing"]), ["ghostty_helper", "go", "stapler"])


if __name__ == "__main__":
    unittest.main()
