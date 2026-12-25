#!/usr/bin/env python3
"""Unit tests for scripts/cmux-dev-manifest.py and scripts/cmux-dev-info."""
from __future__ import annotations

import importlib.util
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("cmux_dev_manifest", ROOT / "scripts/cmux-dev-manifest.py")
assert SPEC is not None and SPEC.loader is not None
M = importlib.util.module_from_spec(SPEC)
sys.modules["cmux_dev_manifest"] = M
SPEC.loader.exec_module(M)


def _git(repo: Path, *args: str) -> str:
    env = {
        **os.environ,
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
    }
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        env=env, capture_output=True, text=True, check=True, timeout=60,
    ).stdout.strip()


class DevBuildManifestTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._template_tmp = Path(tempfile.mkdtemp(prefix="cmux-dev-manifest-template-"))
        cls.addClassCleanup(shutil.rmtree, cls._template_tmp, True)
        repo = cls._template_tmp / "repo"
        repo.mkdir()
        _git(repo, "init", "-b", "feat-cmux-next")
        (repo / "README.md").write_text("base\n")
        _git(repo, "add", "README.md")
        _git(repo, "commit", "-m", "feat: base runtime (#80100)")
        (repo / "a.txt").write_text("v1\n")
        _git(repo, "add", "a.txt")
        _git(repo, "commit", "-m", "dev-builds: APFS dedup (#82654)")
        cls._template_base_sha = _git(repo, "rev-parse", "HEAD")

        _git(repo, "checkout", "-b", "feat/pr-83001-super-dev")
        (repo / "feature.txt").write_text("hello\n")
        _git(repo, "add", "feature.txt")
        _git(repo, "commit", "-m", "feat: rich manifest (#83001)")
        (repo / "feature.txt").write_text("hello world\n")
        _git(repo, "add", "feature.txt")
        _git(repo, "commit", "-m", "chore: polish formatting")
        shutil.rmtree(repo / ".git/hooks", ignore_errors=True)
        cls._template_repo = repo

    def setUp(self) -> None:
        # The test repository's identity must be independent of the CI caller.
        pr_env = patch.dict(os.environ, {
            key: "" for key in ("CMUX_BUILD_PR", "PR_NUMBER", "GITHUB_PR_NUMBER")
        })
        pr_env.start()
        self.addCleanup(pr_env.stop)
        self.tmp = Path(tempfile.mkdtemp(prefix="cmux-dev-manifest-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self.tmp / "repo"
        shutil.copytree(self._template_repo, self.repo)
        self.base_sha = self._template_base_sha

    def test_generate_manifest_extracts_prs_tree_and_keys(self) -> None:
        m = M.build_manifest(
            self.repo,
            tag="super-dev",
            configuration="Debug",
            built_at="2026-12-14T01:40:00Z",
            built_on="test-mac",
        )
        self.assertEqual(m["schema"], 1)
        self.assertEqual(m["branch"], "feat/pr-83001-super-dev")
        self.assertEqual(m["base_ref"], "feat-cmux-next")
        self.assertEqual(m["base_sha"], self.base_sha)
        self.assertEqual(m["ahead_count"], 2)
        self.assertFalse(m["dirty"])
        self.assertEqual(m["dirty_fingerprint"], "")
        self.assertEqual(len(m["tree_sha"]), 40)
        self.assertEqual(m["active_pr"], 83001)
        self.assertEqual(m["supersede_key"], "pr:83001")
        self.assertEqual(m["dedup_key"], f"v2:{m['tree_sha']}:clean:debug")

        pr_nums = [p["number"] for p in m["included_prs"]]
        self.assertIn(83001, pr_nums)
        self.assertIn(82654, pr_nums)
        self.assertIn(80100, pr_nums)
        self.assertEqual(len(m["branch_commits"]), 2)
        self.assertIn("#83001", m["summary"])
        self.assertIn("+2 ahead of feat-cmux-next", m["summary"])

    def test_dirty_fingerprint_tracks_edits_and_restores_clean_dedup_key(self) -> None:
        clean = M.build_manifest(self.repo, built_at="2026-12-14T01:40:00Z", built_on="t")
        (self.repo / "feature.txt").write_text("edited!\n")
        dirty1 = M.build_manifest(self.repo, built_at="2026-12-14T01:41:00Z", built_on="t")
        self.assertTrue(dirty1["dirty"])
        self.assertEqual(len(dirty1["dirty_fingerprint"]), 16)
        self.assertNotEqual(dirty1["dedup_key"], clean["dedup_key"])

        # Adding an untracked file changes the dirty fingerprint.
        (self.repo / "scratch.txt").write_text("new file\n")
        dirty2 = M.build_manifest(self.repo, built_at="2026-12-14T01:42:00Z", built_on="t")
        self.assertNotEqual(dirty2["dirty_fingerprint"], dirty1["dirty_fingerprint"])

        # Reverting restores the exact clean dedup_key.
        (self.repo / "scratch.txt").unlink()
        (self.repo / "feature.txt").write_text("hello world\n")
        clean2 = M.build_manifest(self.repo, built_at="2026-12-14T01:43:00Z", built_on="t")
        self.assertEqual(clean2["dedup_key"], clean["dedup_key"])

    def test_inspect_manifest_and_info_plist_fallback_and_fast_list(self) -> None:
        home = self.tmp / "home"
        apps = home / "Applications"

        # App 1: newer build with rich manifest
        app_new = apps / "cmux DEV new.app"
        m_new = M.build_manifest(self.repo, tag="new", built_at="2026-12-14T02:00:00Z", built_on="m")
        M.write_manifest(m_new, app_new / M.MANIFEST_REL_PATH)

        # App 2: older build on same supersede_key + same tree (both duplicate & superseded!)
        app_old = apps / "cmux DEV old.app"
        m_old = M.build_manifest(self.repo, tag="old", built_at="2026-12-14T01:00:00Z", built_on="m")
        M.write_manifest(m_old, app_old / M.MANIFEST_REL_PATH)

        # App 3: legacy bundle with only Info.plist (no manifest file)
        app_legacy = apps / "cmux DEV legacy.app"
        (app_legacy / "Contents").mkdir(parents=True)
        with open(app_legacy / "Contents/Info.plist", "wb") as fh:
            plistlib.dump({
                "CMUXCommit": "abcdef1234567890",
                "CMUXCommitDirty": True,
                "CMUXBranch": "lane/old-fix",
                "CMUXBuildTime": "2026-12-10T00:00:00Z",
                "CMUXIncludedPRs": "#77777, #77778",
            }, fh)

        # Inspect both manifest and Info.plist fallback
        read_new = M.read_bundle_manifest(app_new)
        assert read_new is not None
        self.assertEqual(read_new["manifest_source"], "manifest")
        self.assertIn("#83001", M.format_inspect(app_new, read_new))

        read_legacy = M.read_bundle_manifest(app_legacy)
        assert read_legacy is not None
        self.assertEqual(read_legacy["manifest_source"], "info_plist_fallback")
        self.assertEqual([p["number"] for p in read_legacy["included_prs"]], [77777, 77778])

        # List is fast and annotates running, duplicate_of, and superseded_by
        records = M.list_dev_builds(
            home,
            include_derived=False,
            include_system_dev=False,
            ps_text=f"{app_new}/Contents/MacOS/cmux DEV\n",
        )
        self.assertEqual(len(records), 3)
        by_name = {r["app_name"]: r for r in records}
        self.assertTrue(by_name["cmux DEV new.app"]["running"])
        self.assertEqual(by_name["cmux DEV old.app"]["duplicate_of"], str(app_new))
        self.assertEqual(by_name["cmux DEV old.app"]["superseded_by"], str(app_new))

        table = M.format_list(records)
        self.assertIn("RUNNING", table)
        self.assertIn("DUP-TREE", table)
        self.assertIn("#83001", table)

    def test_legacy_bundle_pr_comes_from_bundle_not_inspector_environment(self) -> None:
        app = self.tmp / "cmux DEV legacy.app"
        (app / "Contents").mkdir(parents=True)
        for branch, expected_pr, expected_key in (
            ("feat/pr-83001-super-dev", 83001, "pr:83001"),
            ("lane/old-fix", None, "branch:lane/old-fix"),
        ):
            with (app / M.INFO_PLIST_REL_PATH).open("wb") as stream:
                plistlib.dump({"CMUXBranch": branch, "CMUXIncludedPRs": "#77777"}, stream)
            for key in ("CMUX_BUILD_PR", "PR_NUMBER", "GITHUB_PR_NUMBER"):
                with self.subTest(branch=branch, key=key), patch.dict(os.environ, {key: "99999"}):
                    manifest = M.read_bundle_manifest(app)
                    assert manifest is not None
                    self.assertEqual(manifest["active_pr"], expected_pr)
                    self.assertEqual(manifest["supersede_key"], expected_key)
                    self.assertEqual([p["number"] for p in manifest["included_prs"]], [77777])

    def test_generate_manifest_keeps_explicit_and_environment_pr_precedence(self) -> None:
        with patch.dict(os.environ, {"CMUX_BUILD_PR": "99999"}):
            inferred = M.build_manifest(self.repo)
            explicit = M.build_manifest(self.repo, active_pr=83002)
        self.assertEqual(inferred["active_pr"], 99999)
        self.assertEqual(explicit["active_pr"], 83002)

    def test_empty_inventory_does_not_enumerate_processes(self) -> None:
        with patch.object(M, "_running_ps_text") as probe:
            self.assertEqual(M.list_dev_builds(self.tmp / "empty-home",
                                               include_derived=False,
                                               include_system_dev=False), [])
        probe.assert_not_called()

    def test_inventory_distinguishes_idle_from_unobserved_running_state(self) -> None:
        home = self.tmp / "home"
        app = home / "Applications/cmux DEV fixture.app"
        M.write_manifest(M.build_manifest(self.repo), app / M.MANIFEST_REL_PATH)
        with patch.object(M.subprocess, "run", side_effect=subprocess.TimeoutExpired("ps", 5)):
            records = M.list_dev_builds(home, include_derived=False, include_system_dev=False)
        self.assertEqual(len(records), 1)
        self.assertIsNone(records[0]["running"])
        self.assertIn("UNKNOWN", M.format_list(records))
        self.assertIsNone(json.loads(json.dumps(records))[0]["running"])

        for process_text, expected, label in (
            ("", False, "idle"),
            (f"{app}/Contents/MacOS/cmux DEV", True, "RUNNING"),
        ):
            with self.subTest(label=label):
                records = M.list_dev_builds(home, include_derived=False,
                                            include_system_dev=False, ps_text=process_text)
                self.assertIs(records[0]["running"], expected)
                self.assertIn(label, M.format_list(records))

    def test_cmux_dev_info_cli_wrapper(self) -> None:
        app = self.tmp / "cmux DEV cli.app"
        m = M.build_manifest(self.repo, tag="cli", built_at="2026-12-14T01:40:00Z", built_on="m")
        M.write_manifest(m, app / M.MANIFEST_REL_PATH)

        out = subprocess.run(
            ["bash", str(ROOT / "scripts/cmux-dev-info"), str(app)],
            capture_output=True, text=True, check=True, timeout=60,
        ).stdout
        self.assertIn("feat/pr-83001-super-dev", out)
        self.assertIn("#83001", out)

        out_json = subprocess.run(
            ["bash", str(ROOT / "scripts/cmux-dev-info"), "inspect", str(app), "--json"],
            capture_output=True, text=True, check=True, timeout=60,
        ).stdout
        parsed = json.loads(out_json)
        self.assertEqual(parsed["active_pr"], 83001)


if __name__ == "__main__":
    unittest.main()
