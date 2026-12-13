#!/usr/bin/env python3
"""`cmux ios verify` runs from any checkout of the repo, not only one already at the PR's head: it refused with "this
checkout is at X, the PR head is Y" from any other worktree (merge-flow lane, 2026-11-29, on cmux#65985's land), and a
--no-merge-base run there read a head it never fetched. head_tree fetches refs/pull/N/head into a detached worktree."""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
       "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}


def run(*cmd, cwd):
    return subprocess.run(cmd, cwd=cwd, env=ENV, check=True, capture_output=True, text=True).stdout.strip()


class AnyCheckout(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-verify-any-"))
        origin, work = self.tmp / "origin.git", self.tmp / "work"
        git_fixture_env.init_repo(origin, "--bare", "-b", "feat-cmux-next", cwd=self.tmp, env=ENV)
        run("git", "clone", "-q", str(origin), str(work), cwd=self.tmp)
        (work / "a.txt").write_text("base\n")
        (work / "scripts" / "ci").mkdir(parents=True)
        (work / "scripts" / "ci" / "ios_verify.py").write_text("# the head's loop\n")
        run("git", "add", ".", cwd=work)
        run("git", "commit", "-qm", "base", cwd=work)
        run("git", "push", "-q", "origin", "HEAD:feat-cmux-next", cwd=work)
        self.base = run("git", "rev-parse", "HEAD", cwd=work)
        (work / "a.txt").write_text("head\n")
        run("git", "commit", "-qam", "head", cwd=work)
        self.head = run("git", "rev-parse", "HEAD", cwd=work)
        run("git", "push", "-q", "origin", "HEAD:refs/pull/7/head", cwd=work)
        # The lane's checkout: a fresh clone on the base branch, which never fetched the PR's head.
        self.lane = self.tmp / "lane"
        run("git", "clone", "-q", str(origin), str(self.lane), cwd=self.tmp)
        self.view = {"number": 7, "headRefOid": self.head, "headRefName": "lane/x", "baseRefName": "feat-cmux-next"}
        patches = [mock.patch.object(ios_verify, "REPO_ROOT", self.lane), mock.patch.dict(os.environ, ENV)]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def test_a_checkout_at_another_commit_gets_a_worktree_at_the_head(self):
        tree = ios_verify.head_tree(self.view)
        self.assertNotEqual(tree, self.lane)
        self.assertEqual(run("git", "rev-parse", "HEAD", cwd=tree), self.head)
        self.assertEqual((tree / "a.txt").read_text(), "head\n")
        self.assertEqual(run("git", "rev-parse", "HEAD", cwd=self.lane), self.base, "the lane's own tree is untouched")

    def test_the_worktree_is_reused_and_moved_to_a_new_head(self):
        first = ios_verify.head_tree(self.view)
        (first / "stray.txt").write_text("left over\n")
        work = self.tmp / "work"
        (work / "a.txt").write_text("head 2\n")
        run("git", "commit", "-qam", "head 2", cwd=work)
        run("git", "push", "-q", "-f", "origin", "HEAD:refs/pull/7/head", cwd=work)
        view = {**self.view, "headRefOid": run("git", "rev-parse", "HEAD", cwd=work)}
        second = ios_verify.head_tree(view)
        self.assertEqual(first, second)
        self.assertEqual((second / "a.txt").read_text(), "head 2\n")
        self.assertFalse((second / "stray.txt").exists())

    def test_a_checkout_already_at_the_head_is_used_as_it_is(self):
        run("git", "fetch", "-q", "origin", "refs/pull/7/head", cwd=self.lane)
        run("git", "checkout", "-q", "--detach", self.head, cwd=self.lane)
        self.assertEqual(ios_verify.head_tree(self.view), self.lane)

    def test_merge_base_run_reexecutes_from_the_head_worktree_with_the_pr_pinned(self):
        with mock.patch.object(ios_verify.os, "execve", side_effect=SystemExit("exec")) as ex, \
                mock.patch.object(ios_verify.os, "chdir"):
            with self.assertRaises(SystemExit):
                ios_verify.merge_base_first(self.view, ["--workers", "w1"])
        argv, env = ex.call_args.args[1], ex.call_args.args[2]
        self.assertTrue(argv[2].endswith("cmux-ios-verify/pr-7/scripts/ci/ios_verify.py"), argv[2])
        self.assertEqual(argv[3:], ["--pr", "7", "--workers", "w1"])
        self.assertEqual(env[ios_verify.HEAD_TREE], "1")

    def test_a_reexecuted_run_still_off_the_head_stops_instead_of_looping(self):
        with mock.patch.dict(os.environ, {ios_verify.HEAD_TREE: "1"}):
            with self.assertRaisesRegex(SystemExit, "not at"):
                ios_verify.merge_base_first(self.view, [])


if __name__ == "__main__":
    unittest.main()
