"""Regression tests for parallel ios_ffi_cache.listing() and pruned run_swift_test_bundle xcframework discovery."""
import hashlib
import importlib.util
import os
import plistlib
from pathlib import Path
import tempfile
import unittest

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


if __name__ == "__main__":
    unittest.main()
