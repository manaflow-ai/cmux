#!/usr/bin/env python3
"""Tests for cmux-next-ios/scripts/ios_source_scanners.py and .github/workflows/ios-source-scanners-linux.yml."""
from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "cmux-next-ios" / "scripts"))

import ios_source_scanners as scanners  # noqa: E402


class IOSSourceScannersTests(unittest.TestCase):
    def test_real_ios_tree_passes_fast(self) -> None:
        rc = scanners.main(["--ios-root", str(ROOT / "cmux-next-ios")])
        self.assertEqual(rc, 0)

    def test_catches_raw_timeout_copy_and_removed_chief_states(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ios = Path(tmp) / "cmux-next-ios"
            src = ios / "CmuxMobileKit" / "Sources" / "CmuxMobileShell"
            app = ios / "App"
            tests_dir = ios / "CmuxMobileKit" / "Tests" / "CmuxMobileModelTests"
            src.mkdir(parents=True)
            app.mkdir(parents=True)
            tests_dir.mkdir(parents=True)
            for name in ("NoRawTimeoutCopyTests.swift", "RemovedChiefStatesTests.swift"):
                shutil.copy2(ROOT / "cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileModelTests" / name, tests_dir / name)
            (src / "RootView.swift").write_text("struct RootView {}\n", encoding="utf-8")
            (src / "ShellModel.swift").write_text(
                "func messageChief(about subject: ChiefMessageAbout) {}\nfunc messageChief(text: String) {}\n",
                encoding="utf-8",
            )
            for i in range(105):
                (src / f"Clean{i}.swift").write_text(f'let v{i} = "ok"\n', encoding="utf-8")

            self.assertEqual(scanners.main(["--ios-root", str(ios)]), 0)

            (src / "BadTimeout.swift").write_text(
                'let msg = "Studio Mac didn\'t answer, so your message wasn\'t sent."\n',
                encoding="utf-8",
            )
            (app / "BadChief.swift").write_text(
                'let t = "Chief Is Off"\nlet x = offCard\n',
                encoding="utf-8",
            )
            hits_timeout = scanners.run_no_raw_timeout_copy(ios, tests_dir / "NoRawTimeoutCopyTests.swift")
            self.assertEqual(len(hits_timeout), 1)
            self.assertIn("BadTimeout.swift:1:", hits_timeout[0])

            hits_chief = scanners.run_removed_chief_states(ios, tests_dir / "RemovedChiefStatesTests.swift")
            self.assertEqual(len(hits_chief), 2)
            self.assertTrue(any('BadChief.swift:1: "Chief Is Off"' in h for h in hits_chief), hits_chief)
            self.assertTrue(any("BadChief.swift:2: offCard" in h for h in hits_chief), hits_chief)

    def test_unknown_scanner_requests_swift_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ios = Path(tmp) / "cmux-next-ios"
            tests_dir = ios / "CmuxMobileKit" / "Tests" / "CmuxMobileModelTests"
            tests_dir.mkdir(parents=True)
            (tests_dir / "NoRawTimeoutCopyTests.swift").write_text("", encoding="utf-8")
            (tests_dir / "FutureScannerTests.swift").write_text("", encoding="utf-8")
            proc = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "cmux-next-ios/scripts/ios_source_scanners.py"),
                    "--ios-root",
                    str(ios),
                    "--scanners",
                    "NoRawTimeoutCopyTests.swift",
                    "FutureScannerTests.swift",
                    "--swift-needed",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(proc.stdout.strip().splitlines(), ["FutureScannerTests.swift"])

    def test_ios_source_scanners_workflow_has_no_inline_swift_download(self) -> None:
        text = (ROOT / ".github/workflows/ios-source-scanners-linux.yml").read_text(encoding="utf-8")
        self.assertNotIn("download.swift.org", text)
        self.assertIn("cmux-next-ios/scripts/ios_source_scanners.py", text)
        self.assertIn("scripts/ci/ensure-swift.sh", text)


if __name__ == "__main__":
    unittest.main()
