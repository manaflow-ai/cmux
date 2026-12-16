#!/usr/bin/env python3
"""scripts/ci/download-run-artifact.py reads another run's artifacts, a glob of them, or one by id.

The signing Mac's download-artifact steps read one stream: 7m06s for the prepared app, 8m20s for
publish-nightly's variants (a pattern with merge-multiple) and 5m57s for the deltas job's DMG from the
run that published (run-id), while the job held the whole Mac (runs 43300596948, 43318988406). Those
steps can use the ranged download only if it takes the same run-id, pattern and artifact-ids inputs.
"""
import importlib.util
import io
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("artifact_download_modes", ROOT / "scripts/ci/download-run-artifact.py")
download = importlib.util.module_from_spec(spec)
spec.loader.exec_module(download)


def artifact(id_: int, name: str, created: str, *, run: int = 77, expired: bool = False) -> dict:
    return {"id": id_, "name": name, "created_at": created, "expired": expired, "size_in_bytes": 1,
            "archive_download_url": f"https://api.github.invalid/zip/{id_}", "workflow_run": {"id": run}}


class ModeTests(unittest.TestCase):
    def test_only_rc_publisher_and_delta_prebuild_downloads_default_to_one_attempt(self) -> None:
        rc = {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_JOB": "publish-nightly", "NIGHTLY_TRACK": "rc"}
        deltas = {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_JOB": "build-nightly-deltas"}
        for env, pattern, expected in (
            (rc, "cmux-rc-variant-*", 1),
            (rc, None, 3),
            (deltas, None, 1),
            (deltas, "cmux-nightly-variant-*", 1),
            ({**deltas, "GITHUB_REPOSITORY": "example/cmux"}, None, 3),
            ({**rc, "NIGHTLY_TRACK": "nightly-next"}, "cmux-nightly-variant-*", 3),
            ({**rc, "GITHUB_JOB": "verify-final-dmg-nightly"}, "cmux-rc-variant-*", 3),
            ({**rc, "GITHUB_REPOSITORY": "example/cmux"}, "cmux-rc-variant-*", 3),
            ({}, "cmux-rc-variant-*", 3),
        ):
            with self.subTest(env=env, pattern=pattern), mock.patch.dict(os.environ, env, clear=True):
                self.assertEqual(download.default_range_attempts(pattern), expected)

    def test_rc_publisher_stall_runs_one_round_and_leaves_original_fallback_destination(self) -> None:
        env = {"GH_TOKEN": "fixture", "GITHUB_REPOSITORY": "manaflow-ai/cmux",
               "GITHUB_JOB": "publish-nightly", "NIGHTLY_TRACK": "rc"}
        with tempfile.TemporaryDirectory() as root:
            out = Path(root) / "nightly-out"
            out.mkdir()
            previous = out / "already-verified.dmg"
            previous.write_bytes(b"previous")
            args = ["x", "--pattern", "cmux-rc-variant-*", "--out", str(out),
                    "--run-id", "77", "--connections", "1"]
            with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(sys, "argv", args), \
                    mock.patch.object(download, "find_artifacts", return_value=[artifact(1, "cmux-rc-variant-arm64", "1")]), \
                    mock.patch.object(download, "blob_url", return_value="https://example.invalid/archive") as url, \
                    mock.patch.object(download, "fetch_range", side_effect=OSError("stalled")) as fetch, \
                    mock.patch.object(download, "verify") as verify:
                with self.assertRaisesRegex(SystemExit, "incomplete after 1 attempt"):
                    download.main()
            self.assertEqual(url.call_count, 1)
            self.assertEqual(fetch.call_count, 1)
            verify.assert_not_called()
            self.assertEqual(list(out.iterdir()), [previous])
            self.assertEqual(previous.read_bytes(), b"previous")

    def test_same_second_duplicates_select_the_same_artifact_in_both_modes(self) -> None:
        name = "cmux-rc-prepared-app-universal-e2af5b0"
        stamp = "2026-12-11T11:21:12Z"
        listed = [artifact(99, name, stamp), artifact(100, name, stamp),
                  artifact(101, name, stamp, expired=True), artifact(102, name, "2026-12-11T11:20:12Z")]
        for order in (listed, list(reversed(listed))):
            for mode in ("name", "pattern"):
                with self.subTest(mode=mode, order=[a["id"] for a in order]), \
                        mock.patch.object(download, "api_json", return_value={"total_count": len(order), "artifacts": order}) as api:
                    if mode == "name":
                        found = [download.find_artifact("o/r", "77", name, "t")]
                    else:
                        found = download.find_artifacts("o/r", "77", "cmux-rc-prepared-app-*", "t")
                    self.assertEqual([a["id"] for a in found], [100])
                    api.assert_called_once()

    def test_exact_name_refuses_an_incomplete_listing(self) -> None:
        name = "cmux-rc-prepared-app-universal-e2af5b0"
        listed = [artifact(i, name, "2026-12-11T11:21:12Z") for i in range(100)]
        with mock.patch.object(download, "api_json", return_value={"total_count": 101, "artifacts": listed}) as api:
            with self.assertRaisesRegex(SystemExit, "101 artifacts"):
                download.find_artifact("o/r", "77", name, "t")
            api.assert_called_once()

    def test_a_pattern_takes_the_newest_unexpired_artifact_of_each_matching_name(self) -> None:
        listed = [
            artifact(200, "cmux-nightly-variant-arm64", "2026-11-12T01:00:00Z"),
            artifact(201, "cmux-nightly-variant-arm64", "2026-11-12T02:00:00Z"),
            artifact(202, "cmux-nightly-variant-x86_64", "2026-11-12T03:00:00Z", expired=True),
            artifact(300, "cmux-nightly-variant-universal", "2026-11-12T01:00:00Z"),
            artifact(301, "cmux-nightly-tested-arm64", "2026-11-12T01:00:00Z"),
        ]
        paths = []

        def api_json(path: str, token: str) -> dict:
            paths.append(path)
            return {"total_count": len(listed), "artifacts": listed}

        with mock.patch.object(download, "api_json", api_json):
            found = download.find_artifacts("o/r", "77", "cmux-nightly-variant-*", "t")
        self.assertEqual([(a["name"], a["id"]) for a in found],
                         [("cmux-nightly-variant-arm64", 201), ("cmux-nightly-variant-universal", 300)])
        self.assertEqual(paths, ["/repos/o/r/actions/runs/77/artifacts?per_page=100"])

    def test_a_run_with_more_artifacts_than_one_listing_fails_so_download_artifact_takes_over(self) -> None:
        listed = [artifact(i, f"cmux-nightly-variant-{i}", "1") for i in range(100)]
        with mock.patch.object(download, "api_json", lambda path, token: {"total_count": 101, "artifacts": listed}):
            with self.assertRaisesRegex(SystemExit, "101 artifacts"):
                download.find_artifacts("o/r", "77", "cmux-nightly-variant-*", "t")

    def test_a_pattern_that_matches_nothing_fails_so_download_artifact_takes_over(self) -> None:
        with mock.patch.object(download, "api_json", lambda path, token: {"artifacts": []}):
            with self.assertRaises(SystemExit):
                download.find_artifacts("o/r", "77", "cmux-nightly-variant-*", "t")

    def test_an_artifact_id_must_belong_to_the_named_run(self) -> None:
        with mock.patch.object(download, "api_json", lambda path, token: artifact(5, "dsyms", "x", run=78)):
            with self.assertRaisesRegex(SystemExit, "belongs to run 78, not 77"):
                download.find_artifact_by_id("o/r", "77", "5", "t")
        with mock.patch.object(download, "api_json", lambda path, token: artifact(5, "dsyms", "x", run=77)):
            self.assertEqual(download.find_artifact_by_id("o/r", "77", "5", "t")["id"], 5)

    def test_run_id_reads_that_run_and_a_pattern_merges_every_match_into_one_out(self) -> None:
        listings, archives = [], {}
        for name, member in (("cmux-nightly-variant-arm64", "a.dmg"), ("cmux-nightly-variant-universal", "u.dmg")):
            buffer = io.BytesIO()
            with zipfile.ZipFile(buffer, "w") as bundle:
                bundle.writestr(member, name)
            archives[name] = buffer.getvalue()

        def api_json(path: str, token: str) -> dict:
            listings.append(path)
            return {"artifacts": [artifact(1, "cmux-nightly-variant-arm64", "1"),
                                  artifact(2, "cmux-nightly-variant-universal", "1")]}

        def fake_download(found: dict, token: str, dest: str, connections: int, *, range_attempts: int = 3) -> None:
            self.assertEqual(range_attempts, 1)
            Path(dest).write_bytes(archives[found["name"]])

        with tempfile.TemporaryDirectory() as out, \
                mock.patch.dict(os.environ, {"GH_TOKEN": "t", "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "1"}), \
                mock.patch.object(download, "api_json", api_json), \
                mock.patch.object(download, "download", fake_download), \
                mock.patch.object(download, "verify", lambda path, found: None), \
                mock.patch.object(sys, "argv", ["x", "--pattern", "cmux-nightly-variant-*", "--out", out,
                                                "--run-id", "43300596948", "--range-attempts", "1"]):
            download.main()
            self.assertEqual(sorted(p.name for p in Path(out).iterdir()), ["a.dmg", "u.dmg"])
        self.assertTrue(all("/runs/43300596948/" in path for path in listings), listings)

    def test_an_artifact_id_lands_in_a_folder_named_after_the_artifact_as_download_artifact_puts_it(self) -> None:
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w") as bundle:
            bundle.writestr("cmux.app.dSYM/Contents/Info.plist", "x")
        with tempfile.TemporaryDirectory() as out, \
                mock.patch.dict(os.environ, {"GH_TOKEN": "t", "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "1"}), \
                mock.patch.object(download, "api_json", lambda path, token: artifact(5, "nightly-next-dsyms-abc", "1")), \
                mock.patch.object(download, "download",
                                  lambda found, token, dest, connections, **kw: Path(dest).write_bytes(buffer.getvalue())), \
                mock.patch.object(download, "verify", lambda path, found: None), \
                mock.patch.object(sys, "argv", ["x", "--artifact-id", "5", "--run-id", "77", "--out", out]):
            download.main()
            self.assertTrue((Path(out) / "nightly-next-dsyms-abc/cmux.app.dSYM/Contents/Info.plist").is_file())


class OrphanSafetyTests(unittest.TestCase):
    def test_orphaned_main_stops_before_next_artifact_and_leaves_fallback_files_untouched(self) -> None:
        # Run 48783133945 attempt 4 (job 150116800614): Download nightly variant artifacts (parallel)
        # timed out at 10m, yet download-run-artifact.py kept calling GitHub API and downloading
        # alongside actions/download-artifact.
        archives = {}
        for name, member in (("cmux-nightly-variant-arm64", "a.dmg"), ("cmux-nightly-variant-x86_64", "x.dmg")):
            buffer = io.BytesIO()
            with zipfile.ZipFile(buffer, "w") as bundle:
                bundle.writestr(member, f"primary-{name}")
            archives[name] = buffer.getvalue()

        ppid = [4242]
        downloaded: list[str] = []

        def fake_download(found: dict, token: str, dest: str, connections: int, *, range_attempts: int = 3) -> None:
            downloaded.append(found["name"])
            self.assertEqual(range_attempts, 3)
            Path(dest).write_bytes(archives[found["name"]])
            # Simulate parent step timing out right after the first artifact finishes.
            ppid[0] = 1

        with tempfile.TemporaryDirectory() as out, \
                mock.patch.dict(os.environ, {"GH_TOKEN": "t", "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "1"}), \
                mock.patch.object(download.os, "getppid", side_effect=lambda: ppid[0]), \
                mock.patch.object(download, "api_json",
                                  lambda path, token: {"artifacts": [
                                      artifact(1, "cmux-nightly-variant-arm64", "1"),
                                      artifact(2, "cmux-nightly-variant-x86_64", "1"),
                                  ]}), \
                mock.patch.object(download, "download", fake_download), \
                mock.patch.object(download, "verify", lambda path, found: None), \
                mock.patch.object(sys, "argv", ["x", "--pattern", "cmux-nightly-variant-*", "--out", out]):
            with self.assertRaisesRegex(SystemExit, "parent process exited"):
                download.main()
            self.assertEqual(downloaded, ["cmux-nightly-variant-arm64"])
            self.assertEqual(list(Path(out).iterdir()), [])

    def test_orphaned_fetch_range_and_with_retries_abort_without_io(self) -> None:
        prev = download.PARENT_PID
        download.PARENT_PID = 4242
        try:
            with mock.patch.object(download.os, "getppid", return_value=1), \
                    mock.patch.object(download.deadline_http, "stream") as stream:
                with self.assertRaisesRegex(SystemExit, "parent process exited"):
                    download.fetch_range("https://example.invalid/blob", -1, 0, 15, 16)
                stream.assert_not_called()

            called = []
            with mock.patch.object(download.os, "getppid", return_value=1):
                with self.assertRaisesRegex(SystemExit, "parent process exited"):
                    download.with_retries(lambda: called.append(1), "GET /test")
                self.assertEqual(called, [])
        finally:
            download.PARENT_PID = prev

    def test_existing_fallback_file_is_never_overwritten_even_when_parent_is_alive(self) -> None:
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w") as bundle:
            bundle.writestr("cmux-rc-macos-x86_64.dmg", b"stale-primary")

        with tempfile.TemporaryDirectory() as out:
            fallback = Path(out) / "cmux-rc-macos-x86_64.dmg"
            fallback.write_bytes(b"fallback-dmg")
            with mock.patch.dict(os.environ, {"GH_TOKEN": "t", "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "1"}), \
                    mock.patch.object(download, "api_json",
                                      lambda path, token: {"artifacts": [artifact(2, "cmux-nightly-variant-x86_64", "1")]}), \
                    mock.patch.object(download, "download",
                                      lambda found, token, dest, connections, **kw: Path(dest).write_bytes(buffer.getvalue())), \
                    mock.patch.object(download, "verify", lambda path, found: None), \
                    mock.patch.object(sys, "argv", ["x", "--name", "cmux-nightly-variant-x86_64", "--out", out]):
                with self.assertRaisesRegex(SystemExit, "already exists"):
                    download.main()
            self.assertEqual(fallback.read_bytes(), b"fallback-dmg")

    def test_exdev_fallback_uses_exclusive_create_and_never_overwrites_existing_file(self) -> None:
        import errno as _errno

        with tempfile.TemporaryDirectory() as tmp:
            staging = Path(tmp) / "staging"
            out = Path(tmp) / "out"
            staging.mkdir()
            (staging / "fresh.dmg").write_bytes(b"fresh-payload")
            (staging / "existing.dmg").write_bytes(b"stale-payload")
            out.mkdir()
            (out / "existing.dmg").write_bytes(b"fallback-payload")

            def cross_device(_src, _dst):
                raise OSError(_errno.EXDEV, "Invalid cross-device link")

            with mock.patch.object(download.os, "link", side_effect=cross_device):
                download._publish_file_exclusive(staging / "fresh.dmg", out / "fresh.dmg")
                self.assertEqual((out / "fresh.dmg").read_bytes(), b"fresh-payload")
                with self.assertRaisesRegex(SystemExit, "already exists"):
                    download._publish_file_exclusive(staging / "existing.dmg", out / "existing.dmg")
            self.assertEqual((out / "existing.dmg").read_bytes(), b"fallback-payload")


if __name__ == "__main__":
    unittest.main()
