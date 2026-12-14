"""A PR whose refs/pull/N/head GitHub never wrote is still fetched, by its head commit.

cmux#78672 at c64a9ee2 (2026-12-09, run 48388177307): github.com had refs/pull/78672/merge but no
refs/pull/78672/head, and every fetch of that ref failed "couldn't find remote ref" on all three tries and on a
rerun. 5 of 9097 open cmux PRs had no head ref that day. fast gates (its dispatch path) and the live-base merge of
compile_preflight fetched that ref too; both now fetch the head by its commit when the ref is not there.
Run: python3 cmux/tests/test_ci_pr_head_ref_missing.py -v
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import cmux_next_fast_gates as gates  # noqa: E402
import compile_preflight as preflight  # noqa: E402

ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid", "GIT_COMMITTER_NAME": "t",
       "GIT_COMMITTER_EMAIL": "t@t.invalid", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True,
                          env=ENV).stdout.strip()


def commit(repo: Path, name: str) -> str:
    (repo / name).write_text(name + "\n")
    git(repo, "add", name)
    git(repo, "commit", "-q", "-m", name)
    return git(repo, "rev-parse", "HEAD")


class PrHeadRefMissing(unittest.TestCase):
    def setUp(self):
        self._env = dict(os.environ)
        os.environ.update({k: v for k, v in ENV.items() if k.startswith("GIT_")})
        self.tmp = Path(tempfile.mkdtemp(prefix="pr-head-ref-missing-"))
        self.work = self.tmp / "work"
        self.work.mkdir()
        git(self.work, "init", "-q", "-b", gates.BRANCH)
        self.base = commit(self.work, "base")
        git(self.work, "checkout", "-q", "-b", "lane/x")
        self.head = commit(self.work, "head")
        git(self.work, "checkout", "-q", gates.BRANCH)
        self.tip = commit(self.work, "tip")
        self.remote = self.tmp / "remote.git"
        subprocess.run(["git", "clone", "-q", "--bare", str(self.work), str(self.remote)], check=True, env=ENV)
        git(self.remote, "config", "uploadpack.allowAnySHA1InWant", "true")
        self.url = self.remote.as_uri()

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self._env)
        subprocess.run(["rm", "-rf", str(self.tmp)], check=False)

    def fresh(self) -> Path:
        repo = self.tmp / "fresh"
        git(self.tmp, "init", "-q", str(repo))
        return repo

    def test_fast_gates_fetches_the_head_by_commit_when_the_ref_is_missing(self):
        repo = self.fresh()
        self.assertNotIn("refs/pull/", git(self.remote, "for-each-ref"))
        gates.fetch_for_merge(repo, self.url, "78672", self.base, self.head)
        self.assertEqual(gates.rev(repo, gates.HEAD_REF), self.head)

    def test_fast_gates_keeps_the_ref_when_it_is_there_so_a_moved_head_is_caught(self):
        git(self.remote, "update-ref", "refs/pull/7/head", self.tip)
        repo = self.fresh()
        gates.fetch_for_merge(repo, self.url, "7", self.base, self.head)
        self.assertEqual(gates.rev(repo, gates.HEAD_REF), self.tip)

    def test_live_base_merge_fetches_the_head_by_commit(self):
        clone = self.tmp / "clone"
        subprocess.run(["git", "clone", "-q", self.url, str(clone)], check=True, env=ENV)
        git(clone, "checkout", "-q", "--detach", self.base)
        git(clone, "fetch", "-q", "origin", self.head)
        git(clone, "merge", "-q", "--no-ff", "--no-edit", self.head)  # the pull_request merge commit, on an old base
        self.assertNotIn("refs/pull/", git(self.remote, "for-each-ref"))
        self.assertEqual(preflight.cmd_merge_live_base(clone, gates.BRANCH, "78672"), 0)
        self.assertEqual(git(clone, "rev-parse", "HEAD^1"), self.tip)
        self.assertEqual(git(clone, "rev-parse", "HEAD^2"), self.head)


if __name__ == "__main__":
    unittest.main()
