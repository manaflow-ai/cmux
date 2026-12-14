#!/usr/bin/env python3
"""loop push sends the slot a bundle of only the new commits, and the slot fetches from it (no origin round trip).

    python3 -m unittest scripts/cmux-next/tests/test_loop_push_bundle.py
"""
import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop_bundle", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

ENV = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
           GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)


def git(repo, *a):
    return subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True, text=True,
                          env=ENV).stdout.strip()


def commit(repo, name, text):
    (Path(repo) / name).write_text(text)
    git(repo, "add", name)
    git(repo, "commit", "-q", "-m", name)
    return git(repo, "rev-parse", "HEAD")


class PushBundle(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = Path(self.tmp.name)
        self.origin = t / "origin"
        self.origin.mkdir()
        git(self.origin, "init", "-q", "-b", "main")
        git(self.origin, "config", "uploadpack.allowFilter", "true")
        for i in range(5):
            self.base = commit(self.origin, f"f{i}.txt", f"base {i}\n" * 50)
        # The pusher: a blob:none clone, as every wt checkout is. The slot: a full clone at the same base.
        subprocess.run(["git", "clone", "-q", "--filter=blob:none", f"file://{self.origin}", str(t / "pusher")],
                       check=True, env=ENV)
        subprocess.run(["git", "clone", "-q", str(self.origin), str(t / "slot")], check=True, env=ENV)
        self.pusher, self.slot = t / "pusher", t / "slot"
        git(self.slot, "checkout", "-q", "--detach", self.base)

    def tearDown(self):
        self.tmp.cleanup()

    def test_a_ui_edit_travels_as_a_small_bundle_and_the_slot_fetches_it(self):
        sha = commit(self.pusher, "f4.txt", "base 4\n" * 50 + "edit\n")
        data, why = loop.make_bundle(self.pusher, sha, [self.base, "0" * 40], ENV)
        self.assertEqual(why, "")
        self.assertTrue(data.startswith(b"# v2 git bundle\n-" + self.base.encode()), data[:120])
        self.assertLess(len(data), 2000, "only the new commit, its tree and the one changed blob")
        got, why = loop.fetch_bundle({"checkout": self.slot}, data, sha)
        self.assertEqual((got, why), (sha, ""))
        self.assertEqual(git(self.slot, "show", f"{sha}:f4.txt").splitlines()[-1], "edit")

    def test_a_slot_base_this_clone_never_saw_gives_no_bundle(self):
        sha = commit(self.pusher, "new.txt", "x\n")
        data, why = loop.make_bundle(self.pusher, sha, ["1" * 40], ENV)
        self.assertIsNone(data)
        self.assertIn("base is unknown", why)

    def test_a_bundle_whose_base_the_slot_lacks_is_refused_for_the_origin_fallback(self):
        mid = commit(self.pusher, "a.txt", "a\n")
        sha = commit(self.pusher, "b.txt", "b\n")
        data, _ = loop.make_bundle(self.pusher, sha, [mid], ENV)  # the slot never had MID
        got, why = loop.fetch_bundle({"checkout": self.slot}, data, sha)
        self.assertIsNone(got)
        self.assertTrue(why)


if __name__ == "__main__":
    unittest.main()
