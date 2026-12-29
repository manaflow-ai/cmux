"""Regression tests for parallel ios_ffi_cache.listing() and pruned run_swift_test_bundle xcframework discovery."""
import hashlib
import importlib.util
import io
import os
import plistlib
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import threading
import unittest
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts/ci"


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


class FastIosFfiAndBundleXcfScanTests(unittest.TestCase):
    def test_ios_ffi_listing_parallel_matches_serial_and_rejects_symlinks(self):
        ffi = _load("ios_ffi_cache_w9", "ios_ffi_cache.py")
        with tempfile.TemporaryDirectory(prefix="ios-ffi-listing-") as tmp:
            root = Path(tmp)
            a = root / "ios-arm64/liba.a"
            b = root / "ios-arm64-simulator/libb.a"
            c = root / "Info.plist"
            a.parent.mkdir(parents=True)
            b.parent.mkdir(parents=True)
            payload_a = b"A" * (2 << 20)
            payload_b = b"B" * (3 << 20)
            payload_c = b"<plist/>"
            a.write_bytes(payload_a)
            b.write_bytes(payload_b)
            c.write_bytes(payload_c)

            got = ffi.listing(root)
            want = {
                "ios-arm64/liba.a": [hashlib.sha256(payload_a).hexdigest(), len(payload_a)],
                "ios-arm64-simulator/libb.a": [hashlib.sha256(payload_b).hexdigest(), len(payload_b)],
                "Info.plist": [hashlib.sha256(payload_c).hexdigest(), len(payload_c)],
            }
            self.assertEqual(got, want)

            (root / "bad-link").symlink_to(c)
            with self.assertRaises(ValueError):
                ffi.listing(root)

    def test_xcframework_scan_prunes_xcframework_interiors_and_finds_macos_slices(self):
        rstb = _load("run_swift_test_bundle_w9", "run_swift_test_bundle.py")
        with tempfile.TemporaryDirectory(prefix="xcf-scan-") as tmp:
            scratch = Path(tmp) / ".build"
            bundle = scratch / "out/Products/Debug/MyTests.xctest"
            bundle.mkdir(parents=True)
            xcf = scratch / "artifacts/pkg/Foo.xcframework"
            slice_dir = xcf / "macos-arm64_x86_64"
            fw_dir = slice_dir / "Foo.framework"
            fw_dir.mkdir(parents=True)
            # Put a bogus nested *.xcframework inside the xcframework to prove pruning stops at top xcframework.
            nested = slice_dir / "Headers/Nested.xcframework"
            nested.mkdir(parents=True)
            (nested / "Info.plist").write_bytes(plistlib.dumps({
                "AvailableLibraries": [{
                    "SupportedPlatform": "macos",
                    "LibraryIdentifier": "macos-arm64",
                    "LibraryPath": "Nested.framework",
                }]
            }))
            (nested / "macos-arm64/Nested.framework").mkdir(parents=True)
            (xcf / "Info.plist").write_bytes(plistlib.dumps({
                "AvailableLibraries": [{
                    "SupportedPlatform": "macos",
                    "LibraryIdentifier": "macos-arm64_x86_64",
                    "LibraryPath": "Foo.framework",
                }]
            }))

            scandir_calls = []
            orig_scandir = os.scandir

            def counting_scandir(path):
                scandir_calls.append(str(path))
                return orig_scandir(path)

            rstb.os.scandir = counting_scandir
            try:
                dirs = rstb._xcframework_macos_framework_dirs([bundle])
            finally:
                rstb.os.scandir = orig_scandir

            self.assertEqual(dirs, [str(slice_dir)])
            self.assertFalse(any("Foo.xcframework" in p for p in scandir_calls), scandir_calls)

    def test_toolchain_probes_run_in_parallel_and_preserve_order(self):
        ffi = _load("ios_ffi_cache_w90_tc", "ios_ffi_cache.py")
        barrier = threading.Barrier(5, timeout=5)
        answers = {
            ("rustc", "-vV"): "rustc 1.94.0",
            ("cargo", "-V"): "cargo 1.94.0",
            ("xcodebuild", "-version"): "Xcode 27.2\nBuild version 27B52",
            ("xcrun", "--sdk", "iphoneos", "--show-sdk-build-version"): "24A100",
            ("xcrun", "--sdk", "iphonesimulator", "--show-sdk-build-version"): "24A100",
        }

        def fake_cmd(argv, cwd):
            barrier.wait()
            return answers[tuple(argv)]

        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("CMUX_IOS_FFI_TOOLCHAIN", None)
            with mock.patch.object(ffi, "cmd", side_effect=fake_cmd):
                got = ffi.toolchain(Path("/tmp/repo"))
        self.assertEqual(
            got,
            "\n".join([
                "rustc 1.94.0",
                "cargo 1.94.0",
                "Xcode 27.2\nBuild version 27B52",
                "iphoneos 24A100",
                "iphonesimulator 24A100",
                "arch " + os.uname().machine,
            ]),
        )

    def test_compute_key_overlaps_inputs_and_toolchain_and_keeps_nokey_precedence(self):
        ffi = _load("ios_ffi_cache_w90_ck", "ios_ffi_cache.py")
        barrier = threading.Barrier(2, timeout=5)

        def fake_inputs(_root):
            barrier.wait()
            return {"cmux-next-ios/rust": "a" * 40}

        def fake_toolchain(_root):
            barrier.wait()
            return "rustc 1.94.0"

        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("CMUX_IOS_FFI_TOOLCHAIN", None)
            with mock.patch.object(ffi, "inputs", side_effect=fake_inputs), \
                    mock.patch.object(ffi, "toolchain", side_effect=fake_toolchain), \
                    mock.patch.object(ffi, "build_env", return_value={"IPHONEOS_DEPLOYMENT_TARGET": "x"}):
                key, data, _ = ffi.compute_key(Path("/tmp/repo"))
            self.assertEqual(len(key), 64)
            self.assertEqual(data["trees"], {"cmux-next-ios/rust": "a" * 40})
            self.assertEqual(data["toolchain"], "rustc 1.94.0")

            with mock.patch.object(ffi, "inputs", side_effect=ffi.NoKey("dirty")), \
                    mock.patch.object(ffi, "toolchain", side_effect=ffi.ToolFailed("broken")):
                with self.assertRaises(ffi.NoKey):
                    ffi.compute_key(Path("/tmp/repo"))

    def test_fleet_fetch_downloads_in_parallel_and_hashes_in_flight_without_listing(self):
        ffi = _load("ios_ffi_cache_w90_ff", "ios_ffi_cache.py")
        with tempfile.TemporaryDirectory(prefix="ios-ffi-fleet-") as tmp:
            cache = Path(tmp) / "cache"
            buf = io.BytesIO()
            plist_bytes = b"<plist>ok</plist>"
            lib_bytes = b"static-lib-bytes"
            with tarfile.open(fileobj=buf, mode="w") as tar:
                for rel, payload in (
                    ("CmuxMobileLinkFFI.xcframework/Info.plist", plist_bytes),
                    ("CmuxMobileLinkFFI.xcframework/ios-arm64/libffi.a", lib_bytes),
                ):
                    info = tarfile.TarInfo(rel)
                    info.size = len(payload)
                    info.mode = 0o644
                    tar.addfile(info, io.BytesIO(payload))
            tar_bytes = buf.getvalue()
            swift_bytes = b"// swift bindings\n"
            files_map = {
                ffi.XCF_TAR: ("sha256:" + hashlib.sha256(tar_bytes).hexdigest(), len(tar_bytes)),
                ffi.SWIFT_FILE: ("sha256:" + hashlib.sha256(swift_bytes).hexdigest(), len(swift_bytes)),
            }
            payloads = {ffi.XCF_TAR: tar_bytes, ffi.SWIFT_FILE: swift_bytes}
            key = "a" * 64
            entry = {"manifest": {"trees": {}}, "files": files_map, "worker": "test-mac"}
            barrier = threading.Barrier(2, timeout=5)

            def fake_download(name, digest, size, target):
                barrier.wait()
                target.write_bytes(payloads[name])

            with mock.patch.object(ffi, "remote_off", return_value=False), \
                    mock.patch.object(ffi, "fleet_entry", return_value=entry), \
                    mock.patch.object(ffi, "download", side_effect=fake_download), \
                    mock.patch.object(ffi, "listing", side_effect=AssertionError("listing must not re-read payload")):
                desc = ffi.fleet_fetch(cache, key)

            self.assertIn("fleet store built on test-mac", desc)
            ok, why = ffi.verify(cache / key, key)
            self.assertTrue(ok, why)

    def test_seed_fetch_streams_zstd_without_temp_tar_or_listing_and_refuses_escape(self):
        ffi = _load("ios_ffi_cache_w90_sf", "ios_ffi_cache.py")
        zstd_exe = ffi._zstd_exe()
        if not zstd_exe:
            self.skipTest("zstd not installed")
        with tempfile.TemporaryDirectory(prefix="ios-ffi-seed-") as tmp:
            root = Path(tmp) / "repo"
            cache = Path(tmp) / "cache"
            (root / ffi.SWIFT).parent.mkdir(parents=True)
            (root / ffi.SWIFT).write_bytes(b"// checked-in swift\n")

            def make_zst(members):
                tar_path = Path(tmp) / "in.tar"
                zst_path = Path(tmp) / "in.tar.zst"
                with tarfile.open(tar_path, "w") as tar:
                    for name, payload in members:
                        info = tarfile.TarInfo(name)
                        info.size = len(payload)
                        info.mode = 0o644
                        tar.addfile(info, io.BytesIO(payload))
                subprocess.run([zstd_exe, "-q", "-f", str(tar_path), "-o", str(zst_path)], check=True)
                return zst_path.read_bytes()

            good_zst = make_zst([
                ("./Info.plist", b"<plist/>"),
                ("./ios-arm64/libffi.a", b"seed-bytes"),
            ])
            key = "b" * 64
            with mock.patch.object(ffi, "remote_off", return_value=False), \
                    mock.patch.object(ffi, "seed_key", return_value=("0" * 32, "")), \
                    mock.patch.object(ffi, "_open", side_effect=lambda *a, **kw: io.BytesIO(good_zst)), \
                    mock.patch.object(ffi, "zstd_to_tar", side_effect=AssertionError("must stream without temp .tar")), \
                    mock.patch.object(ffi, "listing", side_effect=AssertionError("must hash in-flight without listing")):
                desc = ffi.seed_fetch(root, cache, key)
            self.assertIn("R2 seed", desc)
            ok, why = ffi.verify(cache / key, key)
            self.assertTrue(ok, why)

            bad_zst = make_zst([("../../escape", b"nope")])
            bad_key = "c" * 64
            with mock.patch.object(ffi, "remote_off", return_value=False), \
                    mock.patch.object(ffi, "seed_key", return_value=("1" * 32, "")), \
                    mock.patch.object(ffi, "_open", side_effect=lambda *a, **kw: io.BytesIO(bad_zst)):
                desc = ffi.seed_fetch(root, cache, bad_key)
            self.assertEqual(desc, "")
            self.assertFalse((cache / bad_key).exists())
            self.assertEqual(list(cache.glob(".tmp.*")), [])


if __name__ == "__main__":
    unittest.main()
