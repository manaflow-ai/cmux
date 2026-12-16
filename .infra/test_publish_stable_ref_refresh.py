#!/usr/bin/env python3
"""Exact-ref refresh reuses only a locally available commit confirmed by a fresh remote read."""
import io
import runpy
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout, redirect_stderr
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import publish_stable as m

FIXTURE = runpy.run_path(str(HERE / "tests" / "git_fixture_env.py"))


class RefRefresh(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.remote = root / "remote"
        self.local = root / "local"
        FIXTURE["init_repo"](self.remote, "-b", "stable")
        FIXTURE["init_repo"](self.local, "--bare")
        self.commit("one")
        self.url = self.remote.as_uri()
        self.src = "refs/heads/stable"
        self.dst = "refs/cache/stable"

    def run_git(self, repo, *args):
        return subprocess.run(
            ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=test@example.invalid",
             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args],
            check=True, capture_output=True, text=True, timeout=30).stdout.strip()

    def commit(self, text):
        (self.remote / "x").write_text(text)
        self.run_git(self.remote, "add", "x")
        self.run_git(self.remote, "commit", "-qm", text)
        return self.run_git(self.remote, "rev-parse", "HEAD")

    def refresh(self, **kwargs):
        return m.refresh_ref(self.local, self.url, self.src, self.dst, **kwargs)

    def test_unchanged_uses_remote_advertisement_and_no_fetch(self):
        initial = self.refresh()
        with patch.object(m, "git", wraps=m.git) as g:
            self.assertEqual(self.refresh(), initial)
        self.assertEqual([call.args[1] for call in g.call_args_list], ["rev-parse", "ls-remote"])

    def test_changed_ref_fetches_exact_commit(self):
        first = self.refresh()
        second = self.commit("two")
        with patch.object(m, "git", wraps=m.git) as g:
            self.assertEqual(self.refresh(), second)
        self.assertNotEqual(first, second)
        self.assertEqual([call.args[1] for call in g.call_args_list],
                         ["rev-parse", "ls-remote", "fetch", "rev-parse"])

    def test_rollback_fetches_approved_previous_ref(self):
        first = self.refresh()
        second = self.commit("two")
        self.assertEqual(self.refresh(), second)
        self.run_git(self.remote, "reset", "--hard", first)
        self.assertEqual(self.refresh(), first)

    def test_unreadable_probe_falls_back(self):
        first = self.refresh()
        original = m.git

        def call(repo, *args, **kwargs):
            if args[0] == "ls-remote":
                raise subprocess.TimeoutExpired(args, 15)
            return original(repo, *args, **kwargs)

        with patch.object(m, "git", side_effect=call) as g:
            self.assertEqual(self.refresh(), first)
            self.assertIn("fetch", [c.args[1] for c in g.call_args_list])

    def test_missing_remote_cannot_establish_freshness(self):
        self.refresh()
        self.run_git(self.remote, "checkout", "-qb", "other")
        self.run_git(self.remote, "branch", "-D", "stable")
        with self.assertRaises(SystemExit):
            self.refresh()

    def test_cold_shallow_fetch_then_exact_probe(self):
        with patch.object(m, "git", wraps=m.git) as g:
            head = self.refresh(shallow=True)
            fetch = [c for c in g.call_args_list if c.args[1] == "fetch"][0]
            self.assertIn("--depth", fetch.args)
        self.assertEqual(self.refresh(shallow=True), head)

    def test_wrong_ref_advertisement_forces_fetch(self):
        head = self.refresh()
        original = m.git

        def call(repo, *args, **kwargs):
            if args[0] == "ls-remote":
                return f"{head}\trefs/heads/other"
            return original(repo, *args, **kwargs)

        with patch.object(m, "git", side_effect=call) as g:
            self.assertEqual(self.refresh(), head)
            self.assertIn("fetch", [c.args[1] for c in g.call_args_list])

    def test_matching_refs_still_compare_the_exact_publication_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            (cache / "cmux-infra" / "objects").mkdir(parents=True)
            with patch.object(m, "refresh_ref", side_effect=["a" * 40, "b" * 40]) as refresh, \
                    patch.object(m, "git", return_value="c" * 40), \
                    patch.object(m, "build_tree", return_value="c" * 40) as build, \
                    patch.object(m, "refresh_public_mirror") as baseline, redirect_stdout(io.StringIO()):
                self.assertEqual(m.main(["--cache", str(cache)]), 0)
            self.assertEqual(refresh.call_count, 2)
            build.assert_called_once_with(cache / "cmux-infra", "a" * 40)
            baseline.assert_not_called()


if __name__ == "__main__":
    unittest.main()
