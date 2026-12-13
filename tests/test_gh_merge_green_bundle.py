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
from unittest import mock

SOURCE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SOURCE / "scripts" / "ci"))

PINNED = ("scripts/gh-merge-green", "scripts/ci", "scripts/gh-merge-green-pinned", "scripts/install-gh-merge-green.sh")
SHA = "1" * 40

FAKE_GIT = """#!/bin/sh
echo "$*" >> "$(dirname "$0")/git-calls"
exit 97
"""

# `gh release download TAG -R REPO -p A -p B -D DIR`: copies A and B from the release directory next to it.
# `gh api PATH`: GitHub's git data for the commit a release names, from git-tree.json next to it (what main holds,
# written by an honest publish only) and compare-status (main against that commit, default "ahead").
FAKE_GH = """#!/usr/bin/env python3
import json, os, shutil, sys
here = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
with open(os.path.join(here, "gh-calls"), "a") as f:
    f.write(" ".join(args) + "\\n")
if args[:2] == ["release", "download"]:
    dest, pats, i = "", [], 2
    while i < len(args):
        if args[i] == "-D": dest = args[i + 1]; i += 2
        elif args[i] == "-p": pats.append(args[i + 1]); i += 2
        else: i += 1
    for p in pats:
        shutil.copy(os.path.join(here, "release", p), os.path.join(dest, p))
    sys.exit(0)
if args[:1] != ["api"]:
    sys.exit(1)
path = args[1].split("?")[0]
parts = path.split("/")
def read(name, default=None):
    try:
        return open(os.path.join(here, name)).read().strip()
    except OSError:
        return default
if "/compare/" in path:
    print(json.dumps({"status": read("compare-status", "ahead")}))
elif "/git/commits/" in path:
    print(json.dumps({"sha": parts[-1], "tree": {"sha": "root-tree"}}))
elif path.endswith("/git/trees/root-tree"):
    print(json.dumps({"truncated": False, "tree": [{"path": "scripts", "type": "tree", "mode": "040000", "sha": "scripts-tree"}]}))
elif path.endswith("/git/trees/scripts-tree"):
    tree = json.loads(read("git-tree.json", "[]"))
    print(json.dumps({"truncated": False, "tree": tree}))
else:
    sys.exit(1)
"""


def git_tree(root):
    """GitHub's recursive tree of scripts/ for the files a bundle pins: what main really holds."""
    import hashlib
    entries = []
    for rel in PINNED:
        base = root / rel
        paths = [base] if base.is_file() else sorted(p for p in base.rglob("*") if p.is_file())
        for path in paths:
            if "__pycache__" in path.parts or path.name.endswith(".pyc"):
                continue
            data = path.read_bytes()
            entries.append({"path": path.relative_to(root / "scripts").as_posix(), "type": "blob",
                            "mode": "100755" if os.access(path, os.X_OK) else "100644",
                            "sha": hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()})
    return entries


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

    def publish(self, sha, honest=True):
        """Publish a release for sha. honest: main holds what it ships (git-tree.json follows it); a dishonest
        publish rewrites both release files, the way anyone who can write to the release could."""
        if honest:
            (self.fake / "git-tree.json").write_text(json.dumps(git_tree(self.root)))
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
        self.assertIn("failed its check", r.stderr)
        self.assertIn("SHA-256", r.stderr)
        self.assertEqual(self.current(), first)
        self.assertEqual(self.git_calls(), "")

    def test_a_failed_github_read_is_shown_to_the_person(self):
        self.assertEqual(self.run_installer("install", "--bin", str(self.bin)).returncode, 0)
        self.publish("7" * 40)
        (self.fake / "git-tree.json").write_text("not json")
        r = self.run_installer("install", "--force")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("failed its check (", r.stderr)
        self.assertIn("gh api", r.stderr)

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


    def test_a_release_rewritten_whole_is_refused(self):
        # F1 (cmux#81933): release.json and the archive share one trust root, so a writer of the release who
        # replaces both passes every hash check. The commit's own files on GitHub are the second root.
        self.assertEqual(self.run_installer("install", "--bin", str(self.bin)).returncode, 0)
        first = self.current()
        target = self.root / "scripts/gh-merge-green"
        target.write_text(target.read_text() + "\nprint('tampered')\n")
        self.publish("4" * 40, honest=False)
        r = self.run_installer("install", "--force")
        self.assertNotEqual(r.returncode, 0, "a release rewritten whole was installed")
        self.assertIn("scripts/gh-merge-green", r.stderr)
        self.assertEqual(self.current(), first)
        self.assertNotIn("tampered", (self.current() / "scripts/gh-merge-green").read_text())
        self.assertEqual(self.git_calls(), "")

    def test_a_release_naming_a_commit_off_main_is_refused(self):
        self.assertEqual(self.run_installer("install", "--bin", str(self.bin)).returncode, 0)
        first = self.current()
        self.publish("5" * 40)
        (self.fake / "compare-status").write_text("diverged\n")
        r = self.run_installer("install", "--force")
        self.assertNotEqual(r.returncode, 0, "a commit that is not on main was installed")
        self.assertIn("not on main", r.stderr)
        self.assertEqual(self.current(), first)

    def test_a_repair_that_cannot_install_fails_instead_of_running_the_edit(self):
        # F2: with another install holding the lock, repair installed nothing and returned 0, and the pinned
        # wrapper then ran current, still the edited snapshot.
        self.assertEqual(self.run_installer("install", "--bin", str(self.bin)).returncode, 0)
        snap = self.current()
        target = snap / "scripts/gh-merge-green"
        target.chmod(0o755)
        target.write_text(target.read_text() + "\n# edited in place\n")
        (self.home / "lock").mkdir()
        (self.home / "lock/pid").write_text(f"{os.getpid()}\n")
        r = self.run_installer("repair", str(snap), installer=snap / "scripts/install-gh-merge-green.sh")
        self.assertNotEqual(r.returncode, 0, "repair said it restored a snapshot it did not")
        self.assertEqual(self.current(), snap)

    def test_pruning_a_snapshot_without_a_manifest_runs_no_git(self):
        # F3: a leftover unpack (*.part) or an old git snapshot has no manifest; pruning it called git.
        self.assertEqual(self.run_installer("install", "--bin", str(self.bin)).returncode, 0)
        old = []
        for i, name in enumerate(("a" * 40 + "-1", "b" * 40 + "-2", "c" * 40 + "-3.part")):
            path = self.home / "snapshots" / name
            (path / "scripts").mkdir(parents=True)
            os.utime(path, (1_000_000 + i, 1_000_000 + i))
            old.append(path)
        self.publish("6" * 40)
        r = self.run_installer("install", "--force")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.git_calls(), "", "pruning ran git on a bundle Mac")
        self.assertFalse(old[0].exists(), "the oldest manifest-less snapshot was not pruned")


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


class GitTreeReadTest(unittest.TestCase):
    """git_files reads GitHub's tree of the release's commit: what it refuses and what it ignores."""

    def setUp(self):
        import gh_merge_green_bundle as bundle
        self.bundle = bundle
        self.listing = {"truncated": False, "tree": [
            {"path": "gh-merge-green", "type": "blob", "mode": "100755", "sha": "1" * 40},
            {"path": "ci/x.py", "type": "blob", "mode": "100644", "sha": "2" * 40}]}
        self.fail_on = None

    def fake_api(self, gh, path):
        if self.fail_on and self.fail_on in path:
            raise self.bundle.BundleError(f"gh api {path} exited 1: HTTP 403: API rate limit exceeded")
        if "/compare/" in path:
            return {"status": "ahead"}
        if "/git/commits/" in path:
            return {"tree": {"sha": "root"}}
        if path.endswith("/git/trees/root"):
            return {"tree": [{"path": "scripts", "type": "tree", "sha": "scripts"}]}
        return self.listing

    def files(self):
        with mock.patch.object(self.bundle, "gh_api", self.fake_api):
            return self.bundle.git_files("gh", "manaflow-ai/cmux", SHA)

    def test_a_truncated_tree_is_refused(self):
        self.listing["truncated"] = True
        with self.assertRaisesRegex(self.bundle.BundleError, "truncated"):
            self.files()

    def test_a_link_or_submodule_is_refused(self):
        for mode, kind in (("120000", "blob"), ("160000", "commit")):
            self.listing["tree"].append({"path": "ci/odd", "type": kind, "mode": mode, "sha": "3" * 40})
            with self.assertRaisesRegex(self.bundle.BundleError, "not a regular file"):
                self.files()
            self.listing["tree"].pop()

    def test_a_github_read_that_fails_is_refused_with_its_words(self):
        self.fail_on = "/git/trees/"
        with self.assertRaisesRegex(self.bundle.BundleError, "rate limit"):
            self.files()

    def test_a_tracked_bytecode_cache_is_ignored_as_build_ignores_it(self):
        self.listing["tree"] += [{"path": "ci/__pycache__/x.cpython-312.pyc", "type": "blob", "mode": "100644",
                                  "sha": "4" * 40},
                                 {"path": "ci/y.pyc", "type": "blob", "mode": "100644", "sha": "5" * 40}]
        self.assertEqual(sorted(self.files()), ["scripts/ci/x.py", "scripts/gh-merge-green"])


class PublishOrderTest(unittest.TestCase):
    """ci-fast-guards.yml publish-bundle: never replaces a bundle with an older or diverged main commit (#81933 F4)."""

    def setUp(self):
        import gh_merge_green_bundle as bundle
        self.bundle = bundle

    def decide(self, old, new, status):
        return self.bundle.publish_decision(old, new, status)[0]

    def test_the_order(self):
        self.assertTrue(self.decide("", "b" * 40, None))
        self.assertTrue(self.decide("a" * 40, "a" * 40, None))
        self.assertTrue(self.decide("a" * 40, "b" * 40, "ahead"))
        for status in ("behind", "diverged", "identical", None, "unknown"):
            self.assertFalse(self.decide("a" * 40, "b" * 40, status), status)

    def test_the_workflow_runs_this_decision(self):
        text = (SOURCE / ".github/workflows/ci-fast-guards.yml").read_text()
        self.assertIn("gh_merge_green_bundle.py should-publish", text)
        self.assertNotIn('"$status" != ahead', text)

    def test_the_command_reads_the_compare_and_exits_3_to_leave_it(self):
        fake = Path(tempfile.mkdtemp(prefix="gmg-pub-"))
        self.addCleanup(shutil.rmtree, fake, True)
        gh = fake / "gh"
        status = fake / "status"
        gh.write_text(f"#!/bin/sh\nprintf '{{\"status\": \"%s\"}}' \"$(cat {status})\"\n")
        gh.chmod(0o755)
        tool = SOURCE / "scripts/ci/gh_merge_green_bundle.py"
        for got, want in (("ahead", 0), ("behind", 3), ("diverged", 3)):
            status.write_text(got)
            r = subprocess.run([sys.executable, "-I", str(tool), "should-publish", "--old", "a" * 40, "--new", "b" * 40,
                                "--repo", "manaflow-ai/cmux"], capture_output=True, text=True,
                               env={**os.environ, "GH_MERGE_GREEN_GH": str(gh)})
            self.assertEqual(r.returncode, want, (got, r.stdout, r.stderr))


if __name__ == "__main__":
    unittest.main()
