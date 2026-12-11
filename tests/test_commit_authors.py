"""scripts/check-commit-authors.py: a pull request's commits are authored by someone who can sign the CLA."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
import importlib.util
_spec = importlib.util.spec_from_file_location("check_commit_authors", ROOT / "scripts/check-commit-authors.py")
ca = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ca)


def api_commit(sha, email, parents=1, name="x"):
    return {"sha": sha, "commit": {"author": {"name": name, "email": email}}, "parents": [{"sha": "p"}] * parents}


class Refusal(unittest.TestCase):
    def test_people_pass(self):
        for email in ("cheerleaderleo@outlook.com", "67667005+azooz2003-bit@users.noreply.github.com"):
            self.assertIsNone(ca.refusal(email), email)

    def test_app_bots_are_refused_but_the_allowed_ones(self):
        self.assertIn("quota-goblin-9000[bot]", ca.refusal("359434647+quota-goblin-9000[bot]@users.noreply.github.com"))
        self.assertIsNone(ca.refusal("49699333+dependabot[bot]@users.noreply.github.com"))
        self.assertIsNone(ca.refusal("41898282+github-actions[bot]@users.noreply.github.com"))

    def test_claude_and_fixture_addresses_are_refused(self):
        self.assertIsNotNone(ca.refusal("noreply@anthropic.com"))
        self.assertIsNotNone(ca.refusal("t@t"))
        self.assertIsNotNone(ca.refusal(""))


class Api(unittest.TestCase):
    def run_api(self, *pages):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            f.write("".join(json.dumps(p) + "\n" for p in pages))
        try:
            return subprocess.run([sys.executable, "-I", str(ROOT / "scripts/check-commit-authors.py"), "--api", f.name],
                                  capture_output=True, text=True)
        finally:
            os.unlink(f.name)

    def test_a_bot_commit_on_any_page_fails(self):
        bot = "359434647+quota-goblin-9000[bot]@users.noreply.github.com"
        res = self.run_api([api_commit("a" * 40, "cheerleaderleo@outlook.com")], [api_commit("b" * 40, bot)])
        self.assertEqual(res.returncode, 1, res.stdout)
        self.assertIn("bbbbbbbbbbbb", res.stdout)
        self.assertIn("2 commits, 1 refused", res.stdout)

    def test_the_landers_base_merge_passes(self):
        bot = "358218193+cmux-agents-lander[bot]@users.noreply.github.com"
        res = self.run_api([api_commit("a" * 40, "cheerleaderleo@outlook.com"), api_commit("c" * 40, bot, parents=2)])
        self.assertEqual(res.returncode, 0, res.stdout)


class Git(unittest.TestCase):
    def test_range_reads_authors(self):
        with tempfile.TemporaryDirectory() as d:
            env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                       GIT_COMMITTER_NAME="c", GIT_COMMITTER_EMAIL="c@example.com")
            git = lambda *a, **kw: subprocess.run(["git", "-C", d, *a], check=True, capture_output=True, text=True,
                                                  env={**env, **kw})
            git("init", "-q")
            git("commit", "-q", "--allow-empty", "-m", "base", GIT_AUTHOR_NAME="Leo Li",
                GIT_AUTHOR_EMAIL="cheerleaderleo@outlook.com")
            git("commit", "-q", "--allow-empty", "-m", "bot", GIT_AUTHOR_NAME="bot",
                GIT_AUTHOR_EMAIL="1+quota-goblin-9000[bot]@users.noreply.github.com")
            res = subprocess.run([sys.executable, "-I", str(ROOT / "scripts/check-commit-authors.py"), "--commits", "HEAD~1..HEAD"],
                                 cwd=d, capture_output=True, text=True, env=env)
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("1 commits, 1 refused", res.stdout)


    def test_shallow_merge_head_is_a_merge(self):
        # The depth-2 checkout's HEAD^2 is a lander merge whose parents the shallow graft hides.
        with tempfile.TemporaryDirectory() as d:
            src, clone = os.path.join(d, "src"), os.path.join(d, "clone")
            env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                       GIT_COMMITTER_NAME="c", GIT_COMMITTER_EMAIL="c@example.com",
                       GIT_AUTHOR_NAME="Leo Li", GIT_AUTHOR_EMAIL="cheerleaderleo@outlook.com")
            git = lambda *a, **kw: subprocess.run(["git", *a], check=True, capture_output=True, text=True,
                                                  env={**env, **kw})
            git("init", "-q", "-b", "base", src)
            git("-C", src, "commit", "-q", "--allow-empty", "-m", "base")
            git("-C", src, "checkout", "-q", "-b", "lane")
            git("-C", src, "commit", "-q", "--allow-empty", "-m", "lane")
            git("-C", src, "checkout", "-q", "base")
            git("-C", src, "commit", "-q", "--allow-empty", "-m", "base 2")
            git("-C", src, "checkout", "-q", "lane")
            git("-C", src, "merge", "-q", "--no-ff", "-m", "Merge branch 'base' into lane", "base",
                GIT_AUTHOR_NAME="cmux-agents-lander[bot]",
                GIT_AUTHOR_EMAIL="358218193+cmux-agents-lander[bot]@users.noreply.github.com")
            git("clone", "-q", "--depth", "1", "--branch", "lane", "file://" + src, clone)
            res = subprocess.run([sys.executable, "-I", str(ROOT / "scripts/check-commit-authors.py"), "--commits", "HEAD"],
                                 cwd=clone, capture_output=True, text=True, env=env)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("1 commits, 0 refused", res.stdout)

    def test_a_merge_at_the_shallow_boundary_still_passes(self):
        # The depth-2 checkout's HEAD^2 is the PR head; when it is the lander's merge of the base, its parents are
        # past the shallow boundary and %P reads none (cmux#79529, run 48643143791).
        with tempfile.TemporaryDirectory() as d:
            src, clone = os.path.join(d, "src"), os.path.join(d, "clone")
            env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                       GIT_COMMITTER_NAME="c", GIT_COMMITTER_EMAIL="c@example.com")
            leo = {"GIT_AUTHOR_NAME": "Leo Li", "GIT_AUTHOR_EMAIL": "cheerleaderleo@outlook.com"}
            bot = {"GIT_AUTHOR_NAME": "bot", "GIT_AUTHOR_EMAIL": "1+cmux-agents-lander[bot]@users.noreply.github.com"}

            def git(cwd, *a, **kw):
                return subprocess.run(["git", "-C", cwd, *a], check=True, capture_output=True, text=True,
                                      env={**env, **kw}).stdout.strip()

            os.makedirs(src)
            git(src, "init", "-q", "-b", "main")
            git(src, "commit", "-q", "--allow-empty", "-m", "base", **leo)
            git(src, "checkout", "-q", "-b", "lane")
            git(src, "commit", "-q", "--allow-empty", "-m", "change", **leo)
            git(src, "checkout", "-q", "main")
            git(src, "commit", "-q", "--allow-empty", "-m", "base moves", **leo)
            git(src, "checkout", "-q", "lane")
            git(src, "merge", "-q", "--no-edit", "main", **bot)
            head = git(src, "rev-parse", "HEAD")
            git(src, "checkout", "-q", "main")
            git(src, "commit", "-q", "--allow-empty", "-m", "base moves again", **leo)
            git(src, "merge", "-q", "--no-ff", "--no-edit", head, **leo)
            subprocess.run(["git", "clone", "-q", "--depth=2", "--no-local", src, clone], check=True, env=env)
            self.assertEqual(git(clone, "log", "-1", "--format=%P", "HEAD^2"), "", "HEAD^2 sits at the boundary")
            res = subprocess.run([sys.executable, "-I", str(ROOT / "scripts/check-commit-authors.py"), "--commits",
                                  "HEAD^1..HEAD^2"], cwd=clone, capture_output=True, text=True, env=env)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)


if __name__ == "__main__":
    unittest.main()
