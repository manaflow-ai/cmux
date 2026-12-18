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
import swiftpm_build_metrics as metrics
import spm_artifact_preflight as preflight
import swiftpm_prefetch_binary_artifacts as prefetch


class SwiftPMBuildTimingTests(unittest.TestCase):
    def test_index_identity_and_generated_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            lib = root / "Packages/A"
            lib.mkdir(parents=True)
            (lib / "new file").write_bytes(b"generated")
            (lib / "tracked").write_bytes(b"tracked")
            (lib / ".build").mkdir()
            (lib / ".build/ignored").touch()
            oid = "a" * 40
            index = f"100644 {oid} 0\tPackages/A/tracked\0".encode()
            with patch.object(metrics.subprocess, "check_output", side_effect=[index, b""]), \
                    patch.object(metrics, "command_output", return_value="rev"):
                actual = metrics.source_identity(root)
            self.assertEqual(actual["working_inputs_sha256"], metrics.digest([
                ["Packages/A/new file", "working-file", "working-bytes", hashlib.sha256(b"generated").hexdigest()],
                ["Packages/A/tracked", "100644", "git-object", oid],
            ]))

    def test_retry_cpu_is_separate_from_the_original_build(self):
        def sample(user, system):
            return SimpleNamespace(children_user=user, children_system=system)

        with tempfile.TemporaryDirectory() as tmp, \
                patch.object(metrics, "source_identity", return_value={}), \
                patch.object(metrics, "command_output", return_value=""), \
                patch.object(metrics, "scratch_state", return_value={}), \
                patch.object(metrics, "dependency_state", return_value={}), \
                patch.object(metrics, "write_summary") as summary, \
                patch.object(metrics, "purge_build_outputs", return_value=[]), \
                patch.object(metrics.os, "times", side_effect=[sample(8, 4), sample(10, 5), sample(12, 6), sample(15, 8)]), \
                patch.object(metrics, "run_command", side_effect=lambda cmd, log, events: next(outcomes) + (log,)):
            outcomes = iter([(1, [], False, True), (0, [], False, False)])
            self.assertEqual(metrics.run_build("swift-test", Path(tmp), ["swift", "build"]), 0)
            costs = summary.call_args.args[0]["attempt_costs"]
            self.assertEqual([(r["process_return_code"], r["child_user_seconds"], r["child_system_seconds"])
                              for r in costs], [(1, 2, 1), (0, 3, 2)])
            self.assertTrue(all(r["wall_seconds"] >= 0 for r in costs))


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
