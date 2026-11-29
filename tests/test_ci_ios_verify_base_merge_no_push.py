#!/usr/bin/env python3
"""Detector: `cmux ios verify`'s base merge is GitHub's update-branch, never a push from the checkout.

It merged the base and pushed it, and the wt-push hold (leo-workspace tools/wt_push.py base_sync_only) refuses a push
that adds only a clean base merge, so the default path exited 1; --no-merge-base on a head older than the simulator
tooling exits 4. Both ways out were refused (cmux#66243, 2026-11-29). The hold's own next step for a check that needs
the newer base is update-branch naming the check, so the loop takes exactly that step: this runs merge_base_first
against a real origin, plays GitHub's update-branch, and checks that nothing is pushed, the update is pinned to the
head and names cmux/ios-fast, a stock gh falls back to GitHub's pinned REST call, and a conflict asks GitHub nothing."""
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_verify  # noqa: E402

ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
       "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
REPO = "o/r"
REAL_RUN = subprocess.run  # the test's own git, unpatched: only ios_verify's calls are watched


def run(*cmd, cwd):
    return REAL_RUN(cmd, cwd=cwd, env=ENV, check=True, capture_output=True, text=True).stdout.strip()


class BaseMergeNeverPushes(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-verify-nopush-"))
        self.origin, self.gh = self.tmp / "origin.git", self.tmp / "github"
        run("git", "init", "-q", "--bare", "-b", "feat-cmux-next", str(self.origin), cwd=self.tmp)
        run("git", "clone", "-q", str(self.origin), str(self.gh), cwd=self.tmp)
        for name in ("a.txt", "b.txt"):
            (self.gh / name).write_text("base\n")
        run("git", "add", ".", cwd=self.gh)
        run("git", "commit", "-qm", "base", cwd=self.gh)
        run("git", "push", "-q", "origin", "HEAD:feat-cmux-next", cwd=self.gh)
        run("git", "checkout", "-qb", "lane/x", cwd=self.gh)
        (self.gh / "a.txt").write_text("head\n")
        run("git", "commit", "-qam", "head", cwd=self.gh)
        self.head = run("git", "rev-parse", "HEAD", cwd=self.gh)
        run("git", "push", "-q", "origin", "HEAD:lane/x", "HEAD:refs/pull/7/head", cwd=self.gh)
        # The base moves on past the head.
        run("git", "checkout", "-q", "feat-cmux-next", cwd=self.gh)
        (self.gh / "b.txt").write_text("base 2\n")
        run("git", "commit", "-qam", "base 2", cwd=self.gh)
        run("git", "push", "-q", "origin", "HEAD:feat-cmux-next", cwd=self.gh)
        self.lane = self.tmp / "lane"
        run("git", "clone", "-q", "-b", "lane/x", str(self.origin), str(self.lane), cwd=self.tmp)
        self.view = {"number": 7, "headRefOid": self.head, "headRefName": "lane/x", "baseRefName": "feat-cmux-next",
                     "url": f"https://github.com/{REPO}/pull/7"}
        self.calls, self.pr_head = [], self.head
        real_run = REAL_RUN

        def fake_run(cmd, *a, **k):
            cmd = list(cmd)
            if cmd[:1] == ["gh"]:
                return self.github(cmd)
            if cmd[:1] == ["git"] and "push" in cmd:
                self.calls.append(cmd)
            return real_run(cmd, *a, **{**k, "env": ENV})

        for p in (mock.patch.object(ios_verify, "REPO_ROOT", self.lane), mock.patch.dict(os.environ, ENV),
                  mock.patch.object(ios_verify.subprocess, "run", side_effect=fake_run),
                  mock.patch.object(ios_verify.time, "sleep")):
            p.start()
            self.addCleanup(p.stop)
        self.stock_gh = False

    def github(self, cmd):
        """GitHub and gh, played: update-branch merges the base into lane/x on the server, as GitHub does."""
        self.calls.append(cmd)
        done = lambda out="", rc=0, err="": subprocess.CompletedProcess(cmd, rc, out, err)  # noqa: E731
        if cmd[1:3] == ["pr", "view"]:
            return done('{"headRefOid": "%s"}' % self.pr_head)
        if cmd[1:3] == ["pr", "update-branch"] and self.stock_gh:
            return done(rc=1, err="unknown flag: --match-head-commit")
        if cmd[1:3] == ["pr", "update-branch"] or cmd[1:4] == ["api", "-X", "PUT"]:
            run("git", "checkout", "-q", "lane/x", cwd=self.gh)
            run("git", "merge", "-q", "--no-edit", "feat-cmux-next", cwd=self.gh)
            self.pr_head = run("git", "rev-parse", "HEAD", cwd=self.gh)
            run("git", "push", "-q", "origin", "HEAD:lane/x", "+HEAD:refs/pull/7/head", cwd=self.gh)
            return done("✓ PR branch updated")
        return done(rc=1, err=f"unplayed: {cmd}")

    def updates(self):
        return [c for c in self.calls if c[:1] == ["gh"] and ("update-branch" in c or any("update-branch" in x for x in c))]

    def test_the_base_merge_is_update_branch_and_nothing_is_pushed(self):
        head, merged = ios_verify.merge_base_first(self.view, [], REPO)
        self.assertTrue(merged)
        self.assertEqual(head, self.pr_head)
        self.assertNotEqual(head, self.head)
        self.assertEqual([c for c in self.calls if c[:1] == ["git"]], [], "ios verify pushed")
        self.assertEqual(run("git", "rev-parse", "HEAD", cwd=self.lane), head, "the checkout is fast-forwarded")
        (cmd,) = self.updates()
        self.assertEqual(cmd, ["gh", "pr", "update-branch", "7", "-R", REPO, "--match-head-commit", self.head,
                               "--needs-newer-base", "cmux/ios-fast"])

    def test_a_stock_gh_takes_githubs_rest_call_pinned_to_the_head(self):
        self.stock_gh = True
        head, merged = ios_verify.merge_base_first(self.view, [], REPO)
        self.assertTrue(merged)
        self.assertEqual(self.updates()[-1], ["gh", "api", "-X", "PUT", f"repos/{REPO}/pulls/7/update-branch",
                                              "-f", f"expected_head_sha={self.head}"])
        self.assertEqual([c for c in self.calls if c[:1] == ["git"]], [])

    def test_a_conflict_names_the_files_and_asks_github_nothing(self):
        run("git", "checkout", "-q", "feat-cmux-next", cwd=self.gh)
        (self.gh / "a.txt").write_text("base 3\n")
        run("git", "commit", "-qam", "base 3", cwd=self.gh)
        run("git", "push", "-q", "origin", "HEAD:feat-cmux-next", cwd=self.gh)
        with self.assertRaisesRegex(SystemExit, r"conflicts in:\na\.txt"):
            ios_verify.merge_base_first(self.view, [], REPO)
        self.assertEqual(self.updates(), [])
        self.assertEqual(run("git", "status", "--porcelain", cwd=self.lane), "", "the checkout is left clean")

    def test_a_refused_update_stops_before_anything_runs(self):
        def refused(cmd):
            self.calls.append(cmd)
            return subprocess.CompletedProcess(cmd, 1, "", "refused [no-base-sync-reviewed]")
        with mock.patch.object(self, "github", side_effect=refused):
            with self.assertRaisesRegex(SystemExit, "was refused: refused"):
                ios_verify.merge_base_first(self.view, [], REPO)
        self.assertEqual(len(self.updates()), 1, "a refusal other than an unknown flag is not retried")

    def test_the_loop_has_no_push(self):
        """The whole class: no path in the loop pushes a commit it made (git push, or a push through sh)."""
        src = (ROOT / "scripts" / "ci" / "ios_verify.py").read_text()
        self.assertIsNone(re.search(r"""["']push["']""", src), "ios_verify.py pushes; use update-branch")


if __name__ == "__main__":
    unittest.main()
