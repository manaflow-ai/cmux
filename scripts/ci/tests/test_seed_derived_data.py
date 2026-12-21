#!/usr/bin/env python3
"""Unit tests for scripts/ci/seed_derived_data.py lineage, wave short-circuit, local cache, and HEAD retry."""
from __future__ import annotations

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import urllib.error

SCRIPTS_CI = Path(__file__).resolve().parents[1]
if str(SCRIPTS_CI) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_CI))

import seed_derived_data as sdd  # noqa: E402


class SeedDerivedDataTest(unittest.TestCase):
    def test_lineage_prefers_local_git_dir_even_when_github_repository_is_set(self) -> None:
        calls: list[list[str]] = []

        def fake_run(cmd, **kwargs):
            calls.append(list(cmd))
            if cmd[0] == "git":
                return subprocess.CompletedProcess(cmd, 0, stdout="aaa\nbbb\nccc\n", stderr="")
            raise AssertionError(f"unexpected gh api call when local git succeeded: {cmd}")

        env = {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "CMUX_SEED_GIT_DIR": "/tmp/fake-git"}
        with mock.patch.dict(os.environ, env, clear=False), mock.patch.object(sdd, "run_bounded", side_effect=fake_run):
            got = sdd.lineage("aaa")
        self.assertEqual(got, ["aaa", "bbb", "ccc"])
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][0], "git")

    def test_lineage_falls_back_to_gh_api_when_local_git_is_shallow(self) -> None:
        calls: list[list[str]] = []

        def fake_run(cmd, **kwargs):
            calls.append(list(cmd))
            if cmd[0] == "git":
                return subprocess.CompletedProcess(cmd, 0, stdout="aaa\n", stderr="")
            if cmd[0] == "gh":
                return subprocess.CompletedProcess(cmd, 0, stdout="aaa\nbbb\nccc\n", stderr="")
            raise AssertionError(f"unexpected cmd: {cmd}")

        env = {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "CMUX_SEED_GIT_DIR": "/tmp/shallow-git"}
        with mock.patch.dict(os.environ, env, clear=False), mock.patch.object(sdd, "run_bounded", side_effect=fake_run):
            got = sdd.lineage("aaa")
        self.assertEqual(got, ["aaa", "bbb", "ccc"])
        self.assertEqual([c[0] for c in calls], ["git", "gh"])

    def test_nearest_short_circuits_waves_without_probing_tail_revisions(self) -> None:
        probed: list[str] = []
        revs = [f"rev{i:02d}" for i in range(40)]

        def fake_exists(key: str) -> bool:
            probed.append(key)
            return key.endswith("rev03")

        with mock.patch.object(sdd, "NEAREST_WAVE", 8):
            hit = sdd.nearest("prefix-", revs, exists=fake_exists)
        self.assertEqual(hit, ("prefix-rev03", 3))
        # Only wave 1 (first 8 keys) was probed; revisions 8..39 were never touched!
        self.assertEqual(len(probed), 8)

    def test_nearest_checks_local_apfs_cache_before_remote_r2(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cache = Path(td)
            # 1) Distance-0 local cache hit -> 0 remote HEAD calls!
            d0 = cache / "p-rev0"
            d0.mkdir()
            (d0 / sdd.MANIFEST).write_text("{}", encoding="utf-8")
            with mock.patch.dict(os.environ, {"CMUX_SEED_LOCAL_CACHE": str(cache)}, clear=False), mock.patch.object(
                sdd, "seed_exists", side_effect=AssertionError("must not hit R2 on distance-0 local cache hit")
            ):
                self.assertEqual(sdd.nearest("p-", ["rev0", "rev1", "rev2"]), ("p-rev0", 0))

            # 2) Distance-2 local cache hit -> probes ONLY rev0 & rev1 remotely, never rev2..rev9!
            d2 = cache / "p-rev2"
            d2.mkdir()
            (d2 / sdd.MANIFEST).write_text("{}", encoding="utf-8")
            (d0 / sdd.MANIFEST).unlink()
            probed: list[str] = []

            def miss(key: str) -> bool:
                probed.append(key)
                return False

            with mock.patch.dict(os.environ, {"CMUX_SEED_LOCAL_CACHE": str(cache)}, clear=False), mock.patch.object(
                sdd, "seed_exists", side_effect=miss
            ):
                self.assertEqual(sdd.nearest("p-", [f"rev{i}" for i in range(10)]), ("p-rev2", 2))
            self.assertEqual(sorted(probed), ["p-rev0", "p-rev1"])

    def test_seed_exists_retries_transient_503_and_does_not_retry_404(self) -> None:
        class _Resp:
            status = 200
            def __enter__(self): return self
            def __exit__(self, *a): return False

        calls = 0

        def flaky_urlopen(req, timeout=None):
            nonlocal calls
            calls += 1
            if calls == 1:
                raise urllib.error.HTTPError(req.full_url, 503, "Service Unavailable", {}, None)
            return _Resp()

        env = {"CI_CACHE_R2_PUBLIC_URL": "https://r2.example.invalid", "RUNNER_OS": "macOS", "RUNNER_ARCH": "ARM64"}
        with mock.patch.dict(os.environ, env, clear=False), mock.patch.object(
            sdd, "_sleep", lambda _: None
        ), mock.patch.object(sdd.urllib.request, "urlopen", side_effect=flaky_urlopen):
            self.assertTrue(sdd.seed_exists("key-503"))
        self.assertEqual(calls, 2)

        calls_404 = 0

        def not_found_urlopen(req, timeout=None):
            nonlocal calls_404
            calls_404 += 1
            raise urllib.error.HTTPError(req.full_url, 404, "Not Found", {}, None)

        with mock.patch.dict(os.environ, env, clear=False), mock.patch.object(
            sdd, "_sleep", lambda _: None
        ), mock.patch.object(sdd.urllib.request, "urlopen", side_effect=not_found_urlopen):
            self.assertFalse(sdd.seed_exists("key-404"))
        # 1 attempt per extension (tar.zst, tar.gz), never retried on 404!
        self.assertEqual(calls_404, 2)


if __name__ == "__main__":
    unittest.main()
