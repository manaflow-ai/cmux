#!/usr/bin/env python3
"""spm_artifact_preflight.py drops a SwiftPM artifact record whose checksum the manifest no longer pins, and resolves.

Nightly run 48362972296 (2026-12-09, nightly-next-prebuild, glaeda-nightly-only-4): the host build root's
.spm-cache/workspace-state.json recorded CCmuxAppFFI's cmux-app-ffi-48dec1292802 zip under checksum 33125bb2...,
while Packages/macOS/CmuxNext/app-ffi-pin.json pins that url as e12b255b.... The preflight saw every xcframework
in place, and the build stopped: "artifact of binary target 'CCmuxAppFFI' has changed checksum; this is a potential
security risk so the new artifact won't be downloaded", xcodebuild status 74. The preflight now treats a recorded
checksum that differs from the pinned one (a pin file beside Package.swift, or a literal `checksum:`) as stale: it
drops workspace-state.json and artifacts/ and resolves again, which verifies the download against the pin, so
SwiftPM's checksum check stays as it is. Run: python3 tests/test_spm_artifact_preflight_checksum.py
"""
from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PREFLIGHT = ROOT / "scripts/ci/spm_artifact_preflight.py"
URL = "https://github.com/manaflow-ai/cmux/releases/download/cmux-app-ffi-48dec1292802/CCmuxAppFFI.xcframework.zip"
OLD = "33125bb2" + "0" * 56
NEW = "e12b255b" + "1" * 56

PIN_MANIFEST = """// swift-tools-version:5.9
import PackageDescription
let appFFI: Target = .binaryTarget(
    name: "CCmuxAppFFI",
    url: appFFIPin.url,
    checksum: appFFIPin.checksum
)
"""
LITERAL_MANIFEST = f"""// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "CmuxNext", targets: [
    .binaryTarget(name: "CCmuxAppFFI", url: "{URL}", checksum: "{NEW}"),
])
"""

# A stand-in for `xcodebuild -resolvePackageDependencies`: records that it ran, writes the artifact and the state
# under the pinned checksum.
FAKE_RESOLVE = """import json, pathlib, sys
sp = pathlib.Path(sys.argv[1]); url, checksum = sys.argv[2], sys.argv[3]
(sp / "resolved-runs").open("a").write("1\\n")
x = sp / "artifacts/cmuxnext/CCmuxAppFFI/CCmuxAppFFI.xcframework"
x.mkdir(parents=True, exist_ok=True)
(sp / "workspace-state.json").write_text(json.dumps({"object": {"artifacts": [
    {"packageRef": {"identity": "cmuxnext", "kind": "fileSystem"}, "targetName": "CCmuxAppFFI",
     "source": {"type": "remote", "url": url, "checksum": checksum}, "path": str(x)}], "dependencies": []}}))
"""


class ChecksumPreflightTests(unittest.TestCase):
    def setUp(self) -> None:
        scratch = tempfile.TemporaryDirectory(prefix="spm-checksum-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.package = self.root / "CmuxNext"
        self.package.mkdir()
        self.sp = self.root / ".spm-cache"
        self.resolve = self.root / "resolve.py"
        self.resolve.write_text(FAKE_RESOLVE)

    def _cached(self, checksum: str) -> None:
        x = self.sp / "artifacts/cmuxnext/CCmuxAppFFI/CCmuxAppFFI.xcframework"
        x.mkdir(parents=True)
        (self.sp / "workspace-state.json").write_text(json.dumps({"object": {"artifacts": [
            {"packageRef": {"identity": "cmuxnext", "kind": "fileSystem"}, "targetName": "CCmuxAppFFI",
             "source": {"type": "remote", "url": URL, "checksum": checksum}, "path": str(x.resolve())}],
            "dependencies": []}}))

    def _run(self) -> tuple[subprocess.CompletedProcess[str], int]:
        result = subprocess.run(
            [sys.executable, "-I", str(PREFLIGHT), str(self.sp), "--package", str(self.package), "--",
             sys.executable, "-I", str(self.resolve), str(self.sp), URL, NEW],
            text=True, capture_output=True, timeout=60)
        runs = self.sp / "resolved-runs"
        return result, len(runs.read_text().split()) if runs.exists() else 0

    def _pin_file(self) -> None:
        (self.package / "Package.swift").write_text(PIN_MANIFEST)
        (self.package / "app-ffi-pin.json").write_text(json.dumps({"url": URL, "checksum": NEW}))

    def test_a_record_under_another_checksum_than_the_pin_file_is_dropped_and_resolved(self) -> None:
        self._pin_file()
        self._cached(OLD)
        result, resolves = self._run()
        out = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, out)
        self.assertEqual(resolves, 1, out)
        self.assertIn("records checksum 33125bb20000", out)
        self.assertIn("has changed checksum", out)
        state = json.loads((self.sp / "workspace-state.json").read_text())
        self.assertEqual(state["object"]["artifacts"][0]["source"]["checksum"], NEW)

    def test_a_literal_checksum_in_the_manifest_counts_too(self) -> None:
        (self.package / "Package.swift").write_text(LITERAL_MANIFEST)
        self._cached(OLD)
        result, resolves = self._run()
        self.assertEqual((result.returncode, resolves), (0, 1), result.stdout + result.stderr)

    def test_a_record_under_the_pinned_checksum_is_kept(self) -> None:
        self._pin_file()
        self._cached(NEW)
        result, resolves = self._run()
        out = result.stdout + result.stderr
        self.assertEqual((result.returncode, resolves), (0, 0), out)
        self.assertIn("every binary artifact is in place", out)


if __name__ == "__main__":
    unittest.main()
