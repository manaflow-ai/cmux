#!/usr/bin/env python3
"""`cmux ios verify` merges a moved base through GitHub's update-branch (`--needs-newer-base cmux/ios-fast`, pinned to
the head) instead of pushing its own base-only merge. The wt-push hook held that push (exit 1), and the way around it,
--no-merge-base, refuses once the base changed ios_verify.py (exit 4), so on cmux#66243 (2026-11-29) neither form ran.
On the push form, the first test sees a `git push`, and the others never see the update-branch call."""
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
REPO = "o/r"


def run(*cmd, cwd):
    return subprocess.run(cmd, cwd=cwd, env=ENV, check=True, capture_output=True, text=True).stdout.strip()


class BaseUpdate(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-verify-base-update-"))
        self.origin, self.work = self.tmp / "origin.git", self.tmp / "work"
        git_fixture_env.init_repo(self.origin, "--bare", "-b", "feat-cmux-next", cwd=self.tmp, env=ENV)
        run("git", "clone", "-q", str(self.origin), str(self.work), cwd=self.tmp)
        w = self.work
        (w / "a.txt").write_text("base\n")
        run("git", "add", ".", cwd=w)
        run("git", "commit", "-qm", "base", cwd=w)
        run("git", "push", "-q", "origin", "HEAD:feat-cmux-next", cwd=w)
        run("git", "checkout", "-qb", "lane/x", cwd=w)
        (w / "b.txt").write_text("head\n")
        run("git", "add", ".", cwd=w)
        run("git", "commit", "-qm", "head", cwd=w)
        self.head = run("git", "rev-parse", "HEAD", cwd=w)
        run("git", "push", "-q", "origin", "HEAD:lane/x", "HEAD:refs/pull/7/head", cwd=w)
        run("git", "checkout", "-q", "feat-cmux-next", cwd=w)
        (w / "c.txt").write_text("the base moved\n")
        run("git", "add", ".", cwd=w)
        run("git", "commit", "-qm", "base moves", cwd=w)
        run("git", "push", "-q", "origin", "HEAD:feat-cmux-next", cwd=w)
        # The lane's checkout, at the PR's head.
        self.lane = self.tmp / "lane"
        run("git", "clone", "-q", "-b", "lane/x", str(self.origin), str(self.lane), cwd=self.tmp)
        self.view = {"number": 7, "headRefOid": self.head, "headRefName": "lane/x", "baseRefName": "feat-cmux-next",
                     "url": f"https://github.com/{REPO}/pull/7"}
        self.gh_calls, self.git_calls = [], []
        real_sh = ios_verify.sh

        def sh(*cmd, **kw):
            if cmd[0] == "git":
                self.git_calls.append(cmd[3:])
            return real_sh(*cmd, **kw)

        patches = [mock.patch.object(ios_verify, "REPO_ROOT", self.lane), mock.patch.dict(os.environ, ENV),
                   mock.patch.object(ios_verify, "sh", sh),
                   mock.patch.object(ios_verify, "pr_view", lambda pr, repo: {**self.view, "headRefOid": self.pull()}),
                   mock.patch.object(ios_verify.time, "sleep", lambda s: None)]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def pull(self) -> str:
        return run("git", "rev-parse", "refs/pull/7/head", cwd=self.origin)

    def pushes(self):
        return [c for c in self.git_calls if c and c[0] == "push"]

    def github_merges_the_base(self) -> str:
        """What GitHub's update-branch does: a merge of the base into the head, on the branch and refs/pull."""
        w = self.work
        run("git", "fetch", "-q", "origin", cwd=w)
        run("git", "checkout", "-q", "-B", "lane/x", "origin/lane/x", cwd=w)
        run("git", "merge", "-q", "--no-edit", "origin/feat-cmux-next", cwd=w)
        run("git", "push", "-q", "origin", "HEAD:lane/x", "+HEAD:refs/pull/7/head", cwd=w)
        return run("git", "rev-parse", "HEAD", cwd=w)

    def gh(self, answers):
        def fake(*args):
            self.gh_calls.append(list(args))
            code, out = answers.pop(0)
            if code == 0:
                self.github_merged = self.github_merges_the_base()
            return code, out
        return mock.patch.object(ios_verify, "run_gh", fake)

    def test_the_base_merge_is_githubs_update_branch_not_a_push(self):
        with self.gh([(0, "")]):
            head, merged = ios_verify.merge_base_first(self.view, [])
        self.assertTrue(merged)
        self.assertEqual(self.pushes(), [], "ios verify pushed its own base merge, which wt-push holds")
        self.assertEqual(self.gh_calls, [["pr", "update-branch", "7", "-R", REPO, "--needs-newer-base",
                                          ios_verify.BASE_UPDATE_NEED, "--match-head-commit", self.head]])
        self.assertEqual(head, self.github_merged, "it verifies the head GitHub made")
        self.assertEqual(run("git", "rev-parse", "HEAD", cwd=self.lane), head, "the checkout is at that head")
        self.assertEqual((self.lane / "c.txt").read_text(), "the base moved\n")

    def test_a_gh_without_lane_ghs_flags_gets_the_rest_update_branch(self):
        with self.gh([(1, "unknown flag: --needs-newer-base"), (0, "")]):
            head, merged = ios_verify.merge_base_first(self.view, [])
        self.assertEqual(self.gh_calls[1], ["api", "-X", "PUT", f"repos/{REPO}/pulls/7/update-branch",
                                            "-f", f"expected_head_sha={self.head}"])
        self.assertEqual((head, merged), (self.github_merged, True))

    def test_a_refused_base_merge_stops_with_the_way_out_and_leaves_the_head(self):
        with self.gh([(1, "refused: the PR is a draft")]):
            with self.assertRaisesRegex(SystemExit, "--no-merge-base --stale-tooling-ok"):
                ios_verify.merge_base_first(self.view, [])
        self.assertEqual(self.pull(), self.head)
        self.assertEqual(self.pushes(), [])
        self.assertEqual(run("git", "rev-parse", "HEAD", cwd=self.lane), self.head, "the local merge is dropped")

    def test_a_head_with_the_base_already_in_asks_nothing(self):
        self.github_merges_the_base()
        view = {**self.view, "headRefOid": self.pull()}
        run("git", "pull", "-q", "--ff-only", cwd=self.lane)
        with self.gh([]):
            head, merged = ios_verify.merge_base_first(view, [])
        self.assertEqual((head, merged), (view["headRefOid"], False))
        self.assertEqual(self.gh_calls, [])


if __name__ == "__main__":
    unittest.main()
