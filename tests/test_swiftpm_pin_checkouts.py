#!/usr/bin/env python3
"""Verify the Release prefetcher's checkout reuse with real local git objects."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import swiftpm_prefetch_binary_artifacts as prefetch


class PinCheckoutsTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.checkouts = self.root / "checkouts"
        self.remote = self.root / "dependency.git"
        self.checkout = self.checkouts / "dependency"
        self.remote.mkdir()
        self.checkouts.mkdir()
        self.trace = self.root / "git-trace.json"
        self.out = self.root / "manifests"
        self.out.mkdir()
        env = patch.dict(os.environ, {
            "CMUX_SWIFTPM_PIN_CHECKOUTS": str(self.checkouts),
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "fixture",
            "GIT_AUTHOR_EMAIL": "fixture@example.invalid",
            "GIT_COMMITTER_NAME": "fixture",
            "GIT_COMMITTER_EMAIL": "fixture@example.invalid",
        })
        env.start()
        self.addCleanup(env.stop)
        self.git(self.remote, "init", "-q")
        self.git(self.remote, "config", "uploadpack.allowFilter", "true")
        (self.remote / "Package.swift").write_bytes(b"pinned manifest\n")
        (self.remote / "Package@swift-6.2.swift").write_bytes(b"pinned variant\n")
        self.git(self.remote, "add", ".")
        self.git(self.remote, "commit", "-qm", "pinned")
        self.rev = self.git(self.remote, "rev-parse", "HEAD")

    @staticmethod
    def git(path, *args):
        return subprocess.check_output(["git", "-C", str(path), *args], text=True).strip()

    def copy_fixture_checkout(self):
        shutil.copytree(self.remote, self.checkout)

    def extract(self, revision):
        with patch.dict(os.environ, {"GIT_TRACE2_EVENT": str(self.trace)}):
            prefetch.pin_manifests(self.remote.as_uri(), revision, self.out)
        events = (json.loads(line) for line in self.trace.read_text().splitlines())
        return sum(event.get("event") == "cmd_name" and event.get("name") == "fetch" for event in events)

    def test_exact_pin_reuses_git_blobs_even_with_different_head_and_dirty_tree(self):
        self.copy_fixture_checkout()
        package = self.checkout / "Package.swift"
        package.write_bytes(b"new commit\n")
        self.git(self.checkout, "commit", "-qam", "ahead of pin")
        package.write_bytes(b"dirty checkout\n")
        self.assertEqual(self.extract(self.rev), 0)
        self.assertEqual((self.out / "Package.swift").read_bytes(), b"pinned manifest\n")
        self.assertEqual((self.out / "Package@swift-6.2.swift").read_bytes(), b"pinned variant\n")

    def test_new_pin_not_in_checkout_fetches_the_actual_revision(self):
        self.copy_fixture_checkout()
        (self.remote / "Package.swift").write_bytes(b"new remote pin\n")
        self.git(self.remote, "commit", "-qam", "new pin")
        self.assertGreaterEqual(self.extract(self.git(self.remote, "rev-parse", "HEAD")), 1)
        self.assertEqual((self.out / "Package.swift").read_bytes(), b"new remote pin\n")

    def test_no_checkout_preserves_seed_fetch(self):
        self.assertGreaterEqual(self.extract(self.rev), 1)
        self.assertEqual((self.out / "Package.swift").read_bytes(), b"pinned manifest\n")


if __name__ == "__main__":
    unittest.main()
