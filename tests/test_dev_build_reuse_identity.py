#!/usr/bin/env python3
"""The local dev-build lookup needs a complete working-tree observation."""
from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
fixture_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests/git_fixture_env.py")
assert fixture_spec is not None and fixture_spec.loader is not None
git_fixture_env = importlib.util.module_from_spec(fixture_spec)
fixture_spec.loader.exec_module(git_fixture_env)

SPEC = importlib.util.spec_from_file_location("dev_build_reuse", ROOT / "scripts/dev-build-reuse.py")
assert SPEC is not None and SPEC.loader is not None
R = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = R
SPEC.loader.exec_module(R)
MANIFEST_SPEC = importlib.util.spec_from_file_location("cmux_dev_manifest", ROOT / "scripts/cmux-dev-manifest.py")
assert MANIFEST_SPEC is not None and MANIFEST_SPEC.loader is not None
M = importlib.util.module_from_spec(MANIFEST_SPEC)
sys.modules[MANIFEST_SPEC.name] = M
MANIFEST_SPEC.loader.exec_module(M)


class ReuseIdentityTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name)

    @staticmethod
    def git_fixture():
        def git(_repo, *args, **kwargs):
            if args[-1] == "HEAD":
                return "a" * 40
            if args[-1] == "HEAD^{tree}":
                return "b" * 40
            raise AssertionError(args)
        return git

    @staticmethod
    def byte_fixture(status, diff):
        def git_bytes(_repo, *args, **kwargs):
            if args[0] == "status":
                return status
            if "--raw" in args:
                return b""
            if args[0] == "diff":
                return diff
            raise AssertionError(args)
        return git_bytes

    def assert_observation_miss(self, status, diff):
        with patch.object(R, "_git", side_effect=self.git_fixture()), \
                patch.object(R, "_git_bytes", side_effect=self.byte_fixture(status, diff)), \
                patch.object(R, "discover_dev_bundles") as discover:
            match = R.find_reusable_build(self.repo)
        self.assertFalse(match.reusable)
        self.assertEqual(match.dedup_key, "")
        self.assertIn("observation", match.reason)
        discover.assert_not_called()

    def test_status_unavailable(self):
        self.assert_observation_miss(None, b"")

    def test_dirty_diff_unavailable(self):
        self.assert_observation_miss(b" M tracked.swift\0", None)

    def test_untracked_file_disappeared(self):
        self.assert_observation_miss(b"?? disappeared.swift\0", b"")

    def test_observed_clean_and_dirty_keep_reusable_keys(self):
        for status, dirty in ((b"", False), (b" M tracked.swift\0", True)):
            with self.subTest(status=status), \
                    patch.object(R, "_git", side_effect=self.git_fixture()), \
                    patch.object(R, "_git_bytes", side_effect=self.byte_fixture(status, b"fixture diff")):
                info = R.compute_checkout_dedup_key(self.repo)
            self.assertTrue(info["dedup_key"])
            self.assertEqual(info["dirty"], dirty)
            self.assertEqual(bool(info["dirty_fingerprint"]), dirty)

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args], check=True,
                              capture_output=True, env=git_fixture_env.fixture_env()).stdout

    def init_repo(self):
        git_fixture_env.init_repo(self.repo)
        (self.repo / "tracked.bin").write_bytes(b"\0original")
        self.git("add", "tracked.bin")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-qm", "fixture")

    def assert_matching_identity(self):
        manifest = M.build_manifest(self.repo)
        lookup = R.compute_checkout_dedup_key(self.repo)
        for field in ("head_sha", "tree_sha", "dirty", "dirty_fingerprint", "dedup_key"):
            self.assertEqual(manifest[field], lookup[field], field)
        self.assertTrue(lookup["dedup_key"].startswith("v2:"))
        return lookup["dedup_key"]

    def test_quoted_untracked_names_and_binary_edits_change_identity(self):
        self.init_repo()
        clean = self.assert_matching_identity()
        for name in ('a "quote".swift', "line\nbreak.swift", "é.swift"):
            with self.subTest(name=name):
                path = self.repo / name
                path.write_bytes(b"one")
                first = self.assert_matching_identity()
                path.write_bytes(b"two")
                second = self.assert_matching_identity()
                self.assertNotEqual(first, second)
                path.unlink()
        self.assertEqual(self.assert_matching_identity(), clean)
        binary = self.repo / "tracked.bin"
        binary.write_bytes(b"\0changed1")
        first = self.assert_matching_identity()
        binary.write_bytes(b"\0changed2")
        self.assertNotEqual(first, self.assert_matching_identity())

    def test_incomplete_manifest_observation_has_no_reuse_key(self):
        self.init_repo()
        with patch.object(M, "_git_bytes", return_value=None):
            manifest = M.build_manifest(self.repo)
        self.assertEqual(manifest["dedup_key"], "")
        self.assertTrue(manifest["dirty"])

    def test_old_manifest_key_is_not_reused(self):
        self.init_repo()
        current = R.compute_checkout_dedup_key(self.repo)
        legacy = dict(current, dedup_key=f"{current['tree_sha'][:16]}:clean:debug")
        with patch.object(R, "read_manifest", return_value=legacy), \
                patch.object(R, "_bundle_has_executable", return_value=True):
            match = R.find_reusable_build(self.repo, candidates=[self.repo / "old.app"],
                                          verify_codesign=False)
        self.assertFalse(match.reusable)

    def test_oversized_untracked_input_disables_reuse(self):
        self.init_repo()
        with (self.repo / "large").open("wb") as stream:
            stream.truncate(8 * 1024 * 1024 + 1)
        self.assertEqual(M.build_manifest(self.repo)["dedup_key"], "")
        self.assertEqual(R.compute_checkout_dedup_key(self.repo)["dedup_key"], "")


if __name__ == "__main__":
    unittest.main()
