#!/usr/bin/env python3
"""Offline tests for the SwiftPM timings emitted to a build's log."""

import contextlib
import hashlib
import io
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import spm_artifact_preflight as preflight
import swiftpm_prefetch_binary_artifacts as prefetch


class SwiftPMDependencyTimingTests(unittest.TestCase):
    def test_seed_reports_manifest_lock_store_and_install_without_changing_cache(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            (root / "Package.swift").touch()
            url = "https://artifacts.invalid/archive.zip"
            data = b"fixture archive"
            checksum = hashlib.sha256(data).hexdigest()
            log = io.StringIO()
            with contextlib.redirect_stdout(log), patch.object(prefetch, "time") as clock:
                # Manifest, lock acquisition, store preparation and cache install have known timestamps.
                clock.monotonic.side_effect = [1, 4, 10, 11, 14, 20, 27, 30, 40]

                def download(_url, partial):
                    partial.write_bytes(data)

                missed = prefetch.seed([root], root / "store", root / "cache", download=download,
                                       collect=lambda *_: {url: checksum})
            self.assertEqual(missed, 0)
            self.assertEqual((root / "cache" / prefetch.swiftpm_cache_key(url)).read_bytes(), data)
            self.assertEqual([line for line in log.getvalue().splitlines() if ": timing " in line], [
                "swiftpm prefetch: timing phase=manifest_lookup elapsed_seconds=3.000",
                "swiftpm prefetch: timing phase=seed_lock elapsed_seconds=4.000",
                "swiftpm prefetch: timing phase=archive_store elapsed_seconds=7.000",
                "swiftpm prefetch: timing phase=cache_install elapsed_seconds=10.000",
            ])

    def test_download_reports_failed_attempt_without_url_destination_or_error(self):
        log = io.StringIO()
        with contextlib.redirect_stdout(log), patch.object(prefetch, "time") as clock:
            clock.monotonic.side_effect = [1, 9]

            def fetch(*_):
                raise OSError("fixture_error_secret")

            with self.assertRaisesRegex(OSError, "fixture_error_secret"):
                prefetch.curl_download("https://artifacts.invalid/fixture_url_secret",
                                       Path("/fixture_path_secret"), environ={}, fetch=fetch)
        self.assertEqual(log.getvalue(), "swiftpm prefetch: timing phase=archive_download elapsed_seconds=8.000\n")

    def test_preflight_reports_resolve_including_extraction_for_both_statuses(self):
        for status in (0, 23):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as scratch:
                log = io.StringIO()
                clock = iter([2, 9])
                with contextlib.redirect_stdout(log), patch.object(preflight, "problems", side_effect=[
                    ["missing binary artifact"], [] if status == 0 else ["missing binary artifact"],
                ]), patch.object(preflight, "time", SimpleNamespace(monotonic=lambda: next(clock))), \
                        patch.object(preflight.subprocess, "run", return_value=subprocess.CompletedProcess(
                            ["xcodebuild", "-resolvePackageDependencies"], status,
                        )) as resolve:
                    result = preflight.main([scratch, "--", "xcodebuild", "-resolvePackageDependencies"])
                self.assertEqual(result, int(status != 0))
                resolve.assert_called_once_with(["xcodebuild", "-resolvePackageDependencies"])
                self.assertIn(f"Swift package artifacts: resolve including extraction elapsed_seconds=7.000 "
                              f"status={status}", log.getvalue())


if __name__ == "__main__":
    unittest.main()
