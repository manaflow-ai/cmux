#!/usr/bin/env python3
"""Verify the Release prefetcher's pinned checkouts and binary artifact cache."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

CI = Path(__file__).resolve().parents[1] / "scripts" / "ci"
sys.path.insert(0, str(CI))
import app_ffi_pin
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


class ReleaseArtifactCacheTest(unittest.TestCase):
    def test_release_reconciles_an_old_checksum_in_its_build_root_before_resolve(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            scripts = root / "scripts"
            scripts.mkdir()
            (scripts / "ci").symlink_to(CI, target_is_directory=True)
            package = root / "Packages/macOS/CmuxNext"
            package.mkdir(parents=True)
            source_packages = root / ".spm-cache"
            cache = source_packages / ".package-cache/artifacts"
            cache.mkdir(parents=True)
            archive = root / "current.zip"
            archive.write_bytes(b"current pinned archive")
            checksum = prefetch.sha256(archive)
            pin = app_ffi_pin.render("a" * 40, checksum)
            (package / "app-ffi-pin.json").write_text(pin)
            (package / "Package.swift").write_text("import Foundation\n" + app_ffi_pin.loader(checksum))
            url = json.loads(pin)["url"]
            archive.rename(cache / prefetch.swiftpm_cache_key(url))
            old = {"targetName": app_ffi_pin.TARGET, "source": {"url": url, "checksum": "b" * 64}}
            other = {"targetName": "OtherTarget", "source": old["source"]}
            state = source_packages / "workspace-state.json"
            state.write_text(json.dumps({"object": {"artifacts": [old, other]}}))

            # The already verified cache above stands in for the graph prefetch. Run the Release shell wiring.
            script = (CI / "nightly-steps/app-build-release.sh").read_text()
            start = script.index("seed_build_root_package_cache() {")
            end = script.index("\nspm_preflight_log=", start)
            bash = """
build_root=$1
uname() { echo Darwin; }
nightly_phase() { :; }
python3() {
    [[ "$2" == --package-path ]] || "$TEST_PYTHON" "$@"
}
"""
            env = {**os.environ, "TEST_PYTHON": sys.executable, "CMUX_SWIFTPM_ARTIFACT_STORE": str(root / "store")}
            run = subprocess.run(["bash", "-eu", "-c", bash + script[start:end], "fixture", str(root)],
                                 env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=300)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertEqual(json.loads(state.read_text())["object"]["artifacts"], [other], run.stdout + run.stderr)


if __name__ == "__main__":
    unittest.main()
