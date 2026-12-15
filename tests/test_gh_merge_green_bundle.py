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


# `gh` for the publish step: `mode` next to it says what GitHub answers. limited: every call refused (2026-12-15,
# the token's hour spent); missing: no release yet; download-refused: the release reads but its `release.json` does
# not; compare-refused: the asset reads but the compare does not; else the release serves `release.json` and the
# compare answers what `compare` holds (ahead, behind, diverged).
FAKE_PUBLISH_GH = """#!/bin/sh
here=$(dirname "$0")
echo "$*" >> "$here/gh-calls"
mode=$(cat "$here/mode")
if [ "$mode" = limited ]; then
  echo "gh: API rate limit exceeded: this token's hour has 0 core calls left" >&2; exit 1
fi
case "$1 $2" in
  "release view") if [ "$mode" = missing ]; then echo "release not found" >&2; exit 1; fi; exit 0 ;;
  "release download")
    if [ "$mode" = download-refused ]; then echo "HTTP 502: Bad Gateway (https://api.github.com/repos/o/r/releases)" >&2; exit 1; fi
    cat "$here/release.json"; exit 0 ;;
  "release create") exit 0 ;;
  "release upload") for a; do case "$a" in */release.json) cp "$a" "$here/uploaded.json" ;; esac; done; exit 0 ;;
  "api "*)
    if [ "$mode" = compare-refused ]; then echo "gh: API rate limit exceeded: this token's hour has 0 core calls left" >&2; exit 1; fi
    cat "$here/compare"; exit 0 ;;
esac
echo "unexpected gh call: $*" >&2
exit 1
"""


class BundlePublishTest(unittest.TestCase):
    """A publish GitHub refuses is retried, never misread, and never reds main's fast-guard verdict (2026-12-15).

    Two main pushes after #84578 had every GitHub call of the publish job refused; the job read the refused
    `release view` as "no release", failed creating one, and nothing ran it again, so installs stayed on the commit
    before the fix while main's fast-guard verdict turned red.
    """

    WORKFLOWS = SOURCE / ".github" / "workflows"

    @classmethod
    def setUpClass(cls):
        import yaml
        cls.yaml = yaml

    def load(self, name):
        path = self.WORKFLOWS / name
        self.assertTrue(path.is_file(), f"{name} is missing")
        doc = self.yaml.safe_load(path.read_text())
        return doc, doc.get("on", doc.get(True)) or {}

    def test_a_failed_publish_does_not_red_the_fast_guard_verdict(self):
        doc, _ = self.load("ci-fast-guards.yml")
        self.assertEqual(list(doc["jobs"]), ["fast-guards"],
                         "merge-main reads the CI fast guards run as main's verdict; publish elsewhere")

    def test_the_bundle_is_published_after_green_fast_guards_and_retried_hourly(self):
        guards, _ = self.load("ci-fast-guards.yml")
        doc, on = self.load("gh-merge-green-bundle.yml")
        self.assertEqual(on["workflow_run"]["workflows"], [guards["name"]])
        self.assertEqual(on["workflow_run"]["branches"], ["main"])
        self.assertTrue(on.get("schedule"), "a publish that failed is never retried without a schedule")
        cond = doc["jobs"]["publish"]["if"]
        for part in ("github.event_name != 'workflow_run'", "workflow_run.conclusion == 'success'",
                     "workflow_run.event == 'push'", "workflow_run.head_branch == 'main'"):
            self.assertIn(part, cond)

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="gmg-publish-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.fake = self.tmp / "fakebin"
        self.fake.mkdir()
        (self.fake / "gh").write_text(FAKE_PUBLISH_GH)
        (self.fake / "gh").chmod(0o755)

    def publish(self, mode, old=None, sha="4" * 40, compare="ahead", asset=None):
        doc, _ = self.load("gh-merge-green-bundle.yml")
        step = next(s for s in doc["jobs"]["publish"]["steps"] if s.get("name") == "Publish")
        (self.fake / "mode").write_text(mode)
        if asset is None:
            asset = json.dumps({"sha": old}) if old else ""
        (self.fake / "release.json").write_text(asset)
        (self.fake / "compare").write_text(compare + "\n")
        runner = self.tmp / "runner"
        runner.mkdir(exist_ok=True)
        env = {"PATH": f"{self.fake}:{os.environ['PATH']}", "HOME": str(self.tmp), "RUNNER_TEMP": str(runner),
               "GITHUB_REPOSITORY": "o/r", "TAG": step["env"]["TAG"], "SHA": sha}
        r = subprocess.run(["bash", "-c", step["run"]], cwd=SOURCE, env=env, capture_output=True, text=True,
                           timeout=120)
        calls = (self.fake / "gh-calls").read_text() if (self.fake / "gh-calls").exists() else ""
        return r, calls

    def test_a_refused_read_fails_the_run_and_creates_or_uploads_nothing(self):
        r, calls = self.publish("limited")
        self.assertNotEqual(r.returncode, 0)
        self.assertNotIn("release create", calls)
        self.assertNotIn("release upload", calls)

    def test_a_current_bundle_is_left_alone(self):
        r, calls = self.publish("present", old="4" * 40)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("release upload", calls)

    def test_a_bundle_behind_main_is_republished(self):
        r, calls = self.publish("present", old="3" * 40)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(json.loads((self.fake / "uploaded.json").read_text())["sha"], "4" * 40)
        self.assertNotIn("release create", calls)

    def test_a_bundle_on_a_newer_or_diverged_commit_is_never_overwritten(self):
        for status in ("behind", "diverged"):
            with self.subTest(status=status):
                (self.fake / "gh-calls").unlink(missing_ok=True)
                r, calls = self.publish("present", old="5" * 40, compare=status)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn("api repos/o/r/compare/" + "5" * 40 + "..." + "4" * 40, calls)
                self.assertNotIn("release upload", calls)
                self.assertNotIn("release create", calls)

    def test_a_refused_read_after_release_view_fails_the_run_and_uploads_nothing(self):
        for mode in ("download-refused", "compare-refused"):
            with self.subTest(mode=mode):
                (self.fake / "gh-calls").unlink(missing_ok=True)
                r, calls = self.publish(mode, old="3" * 40)
                self.assertNotEqual(r.returncode, 0)
                self.assertIn("release view", calls)
                self.assertIn("release download", calls)
                self.assertNotIn("release upload", calls)
                self.assertNotIn("release create", calls)

    def test_an_empty_or_corrupt_release_json_is_named_and_republished(self):
        for asset in ("", "{not json", "[]", json.dumps({"sha": "not-a-sha"})):
            with self.subTest(asset=asset):
                (self.fake / "gh-calls").unlink(missing_ok=True)
                (self.fake / "uploaded.json").unlink(missing_ok=True)
                r, calls = self.publish("present", asset=asset)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn("release.json asset is empty or corrupt", r.stdout)
                self.assertNotIn("api ", calls)
                self.assertEqual(json.loads((self.fake / "uploaded.json").read_text())["sha"], "4" * 40)

    def test_a_missing_release_is_created(self):
        r, calls = self.publish("missing")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("release create", calls)
        self.assertEqual(json.loads((self.fake / "uploaded.json").read_text())["sha"], "4" * 40)


if __name__ == "__main__":
    unittest.main()
