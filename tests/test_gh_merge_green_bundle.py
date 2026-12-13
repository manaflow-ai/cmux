#!/usr/bin/env python3
"""gh-merge-green installs on a Mac that runs no test suites from a hash-checked release bundle, with no git.

`git worktree add` is refused on a person's Mac, so the git-built pinned install never updated there; its updater
logged an error every ten minutes (12-12). These tests run the installer with a `git` that fails on every call and
a `gh` that serves a release from a directory, and check that it installs, refuses a tampered archive or a member
outside the pinned paths, and restores an in-place edit, without one git call.
"""
from __future__ import annotations

import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SOURCE / "scripts" / "ci"))

PINNED = ("scripts/gh-merge-green", "scripts/ci", "scripts/gh-merge-green-pinned", "scripts/install-gh-merge-green.sh")
SHA = "1" * 40

FAKE_GIT = """#!/bin/sh
echo "$*" >> "$(dirname "$0")/git-calls"
exit 97
"""

# `gh release download TAG -R REPO -p A -p B -D DIR`: copies A and B from the release directory next to it.
FAKE_GH = """#!/bin/sh
here=$(dirname "$0")
echo "$*" >> "$here/gh-calls"
[ "$1 $2" = "release download" ] || exit 1
dest=""; pats=""
while [ $# -gt 0 ]; do
  case "$1" in -D) dest="$2"; shift 2 ;; -p) pats="$pats $2"; shift 2 ;; *) shift ;; esac
done
for p in $pats; do cp "$here/release/$p" "$dest/$p" || exit 1; done
"""


class BundleInstallTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="gmg-bundle-"))
        self.addCleanup(self._cleanup)
        self.root = self.tmp / "src"
        for rel in PINNED:
            src, dst = SOURCE / rel, self.root / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            if src.is_dir():
                shutil.copytree(src, dst, ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
            else:
                shutil.copy2(src, dst)
        self.fake = self.tmp / "fakebin"
        self.fake.mkdir()
        for name, body in (("git", FAKE_GIT), ("gh", FAKE_GH)):
            (self.fake / name).write_text(body)
            (self.fake / name).chmod(0o755)
        self.home = self.tmp / "home"
        self.bin = self.tmp / "bin"
        self.publish(SHA)

    def _cleanup(self):
        for path in self.tmp.rglob("*"):
            try:
                path.chmod(0o755 if path.is_dir() else 0o644)
            except OSError:
                pass
        shutil.rmtree(self.tmp, ignore_errors=True)

    def publish(self, sha):
        out = self.fake / "release"
        shutil.rmtree(out, ignore_errors=True)
        r = subprocess.run([sys.executable, "-I", str(self.root / "scripts/ci/gh_merge_green_bundle.py"), "build",
                            "--root", str(self.root), "--sha", sha, "--out", str(out)],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)

    def run_installer(self, *args, installer=None):
        env = {**os.environ, "PATH": f"{self.fake}:{os.environ['PATH']}", "GH_MERGE_GREEN_HOME": str(self.home),
               "GH_MERGE_GREEN_TESTS": "ci", "GH_MERGE_GREEN_GH": str(self.fake / "gh")}
        env.pop("GH_MERGE_GREEN_INSTALL_FROM", None)
        script = installer or self.root / "scripts/install-gh-merge-green.sh"
        return subprocess.run(["bash", str(script), *args], capture_output=True, text=True, env=env, timeout=120)

    def git_calls(self):
        calls = self.fake / "git-calls"
        return calls.read_text() if calls.exists() else ""

    def current(self):
        return (self.home / "current").resolve()

    def test_a_submitter_only_mac_installs_the_release_bundle_without_git(self):
        r = self.run_installer("install", "--bin", str(self.bin))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.git_calls(), "", "the bundle install ran git")
        snap = self.current()
        self.assertTrue((snap / ".gh-merge-green-release.json").is_file())
        self.assertEqual((snap / "scripts/gh-merge-green").read_bytes(), (self.root / "scripts/gh-merge-green").read_bytes())
        self.assertTrue(os.access(snap / "scripts/gh-merge-green", os.X_OK))
        self.assertEqual(os.readlink(self.bin / "gh-merge-green"), str(self.home / "current/scripts/gh-merge-green-pinned"))
        self.assertEqual((self.home / "checked").read_text().strip(), SHA)
        # The same release again changes nothing; still no git.
        r = self.run_installer("update", installer=snap / "scripts/install-gh-merge-green.sh")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("already current", r.stderr)
        self.assertEqual(self.current(), snap)
        self.assertEqual(self.git_calls(), "")

    def test_a_newer_release_replaces_the_install(self):
        self.assertEqual(self.run_installer("install", "--bin", str(self.bin)).returncode, 0)
        first = self.current()
        self.publish("2" * 40)
        r = self.run_installer("update", installer=first / "scripts/install-gh-merge-green.sh")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotEqual(self.current(), first)
        self.assertEqual((self.home / "checked").read_text().strip(), "2" * 40)
        self.assertEqual(self.git_calls(), "")

    def test_a_tampered_archive_is_refused_and_the_install_kept(self):
        self.assertEqual(self.run_installer("install", "--bin", str(self.bin)).returncode, 0)
        first = self.current()
        self.publish("3" * 40)
        archive = self.fake / "release/gh-merge-green.tar.gz"
        data = bytearray(archive.read_bytes())
        data[len(data) // 2] ^= 0xFF
        archive.write_bytes(bytes(data))
        r = self.run_installer("install", "--force")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("hash check", r.stderr)
        self.assertEqual(self.current(), first)
        self.assertEqual(self.git_calls(), "")

    def test_an_in_place_edit_is_restored_by_installing_again(self):
        self.assertEqual(self.run_installer("install", "--bin", str(self.bin)).returncode, 0)
        snap = self.current()
        target = snap / "scripts/gh-merge-green"
        target.chmod(0o755)
        target.write_text(target.read_text() + "\n# edited in place\n")
        verify = [sys.executable, "-I", str(snap / "scripts/ci/gh_merge_green_bundle.py"), "verify", str(snap)]
        self.assertEqual(subprocess.run(verify, capture_output=True).returncode, 1)
        r = self.run_installer("repair", str(snap), installer=snap / "scripts/install-gh-merge-green.sh")
        self.assertEqual(r.returncode, 0, r.stderr)
        fresh = self.current()
        self.assertNotEqual(fresh, snap)
        verify[-1] = str(fresh)
        self.assertEqual(subprocess.run(verify, capture_output=True).returncode, 0)
        self.assertEqual(self.git_calls(), "")


class UnpackRefusesTest(unittest.TestCase):
    def setUp(self):
        import gh_merge_green_bundle as bundle
        self.bundle = bundle
        self.tmp = Path(tempfile.mkdtemp(prefix="gmg-unpack-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def write_release(self, members):
        raw = io.BytesIO()
        files = {}
        with tarfile.open(fileobj=raw, mode="w") as tar:
            for name, body, kind in members:
                info = tarfile.TarInfo(name)
                if kind == "link":
                    info.type, info.linkname = tarfile.SYMTYPE, "/etc/passwd"
                    tar.addfile(info)
                    continue
                info.size = len(body)
                tar.addfile(info, io.BytesIO(body))
                files[name] = self.bundle.sha256(body)
        import gzip
        archive = gzip.compress(raw.getvalue(), mtime=0)
        (self.tmp / "a.tar.gz").write_bytes(archive)
        release = {"schema": self.bundle.SCHEMA, "sha": SHA, "files": files,
                   "archive": {"name": "a.tar.gz", "size": len(archive), "sha256": self.bundle.sha256(archive)}}
        (self.tmp / "release.json").write_text(json.dumps(release))

    def unpack(self):
        return self.bundle.unpack(self.tmp / "release.json", self.tmp / "a.tar.gz", self.tmp / "out")

    def required(self):
        return [(p, b"x", "file") for p in self.bundle.REQUIRED]

    def test_a_member_outside_the_pinned_paths_is_refused(self):
        self.write_release(self.required() + [("scripts/ci/../../evil", b"x", "file")])
        with self.assertRaises(self.bundle.BundleError):
            self.unpack()
        self.assertFalse((self.tmp / "out").exists())

    def test_a_link_member_is_refused(self):
        self.write_release(self.required() + [("scripts/ci/link", b"", "link")])
        with self.assertRaises(self.bundle.BundleError):
            self.unpack()

    def test_a_good_bundle_unpacks(self):
        self.write_release(self.required() + [("scripts/ci/x.py", b"print(1)\n", "file")])
        self.assertEqual(self.unpack()["sha"], SHA)
        self.assertEqual(self.bundle.verify(self.tmp / "out"), [])


if __name__ == "__main__":
    unittest.main()
