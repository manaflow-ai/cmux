#!/usr/bin/env python3
"""scripts/ci/stage_xctest_bundle_inject.py: an Xcode 27.2 xctestrun inserts
libXCTestBundleInject.dylib from inside the test host, which the build product lacks."""

from __future__ import annotations

import plistlib
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import stage_xctest_bundle_inject as stage  # noqa: E402

HOST_INSERT = ("__TESTHOST__/Contents/Frameworks/libXCTestBundleInject.dylib:"
               "__DEVELOPERUSRLIB__/libMainThreadChecker.dylib:/usr/lib/libRPAC.dylib")


class StageXCTestBundleInject(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        base = Path(self.directory.name)
        self.products = base / "Build" / "Products"
        self.host = self.products / "Debug" / "cmux DEV.app"
        (self.host / "Contents" / "Frameworks").mkdir(parents=True)
        self.developer = base / "Xcode.app" / "Contents" / "Developer"
        self.source = self.developer / stage.PLATFORM_COPY
        self.source.parent.mkdir(parents=True)
        self.source.write_bytes(b"xcode's own library")

    def manifest(self, inserted: str, host: str = "__TESTROOT__/Debug/cmux DEV.app") -> Path:
        # The TestConfigurations shape Xcode 27.2 writes for the cmux-unit scheme.
        path = self.products / "cmux-unit_macosx27.2-arm64.xctestrun"
        path.write_bytes(plistlib.dumps({"TestConfigurations": [{"TestTargets": [{
            "BlueprintName": "cmuxTests",
            "TestBundlePath": "__TESTHOST__/Contents/PlugIns/cmuxTests.xctest",
            "TestHostPath": host,
            "TestingEnvironmentVariables": {"DYLD_INSERT_LIBRARIES": inserted},
        }]}]}))
        return path

    def test_copies_the_library_into_a_host_that_lacks_it(self) -> None:
        written = stage.stage(self.manifest(HOST_INSERT), self.developer)
        destination = self.host / "Contents" / "Frameworks" / stage.LIBRARY
        self.assertEqual(written, [destination])
        self.assertEqual(destination.read_bytes(), b"xcode's own library")

    def test_leaves_a_host_that_already_has_it(self) -> None:
        destination = self.host / "Contents" / "Frameworks" / stage.LIBRARY
        destination.write_bytes(b"built in")
        self.assertEqual(stage.stage(self.manifest(HOST_INSERT), self.developer), [])
        self.assertEqual(destination.read_bytes(), b"built in")

    def test_changes_nothing_when_the_manifest_inserts_it_from_xcode(self) -> None:
        # Earlier Xcodes did not name a copy inside the host.
        manifest = self.manifest("__PLATFORMS__/MacOSX.platform/Developer/usr/lib/libXCTestBundleInject.dylib")
        self.assertEqual(stage.stage(manifest, self.developer), [])
        self.assertFalse((self.host / "Contents" / "Frameworks" / stage.LIBRARY).exists())

    def test_skips_a_target_hosted_by_xcode(self) -> None:
        manifest = self.manifest(HOST_INSERT, host="__PLATFORMS__/MacOSX.platform/Developer/Library/Xcode/Agents/xctest")
        self.assertEqual(stage.stage(manifest, self.developer), [])

    def test_a_missing_xcode_copy_is_an_error_not_a_silent_skip(self) -> None:
        self.source.unlink()
        with self.assertRaises(FileNotFoundError):
            stage.stage(self.manifest(HOST_INSERT), self.developer)


if __name__ == "__main__":
    unittest.main()
