"""scripts/check-commit-authors.py: a pull request's commits are authored by someone who can sign the CLA."""
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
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


ENV = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
           GIT_COMMITTER_NAME="c", GIT_COMMITTER_EMAIL="c@example.com")
LEO = {"GIT_AUTHOR_NAME": "Leo Li", "GIT_AUTHOR_EMAIL": "cheerleaderleo@outlook.com"}
LANDER = {"GIT_AUTHOR_NAME": "cmux-agents-lander[bot]",
          "GIT_AUTHOR_EMAIL": "358218193+cmux-agents-lander[bot]@users.noreply.github.com"}


def sh(cwd, *a, **kw):
    return subprocess.run(["git", "-C", cwd, *a], check=True, capture_output=True, text=True,
                          env={**ENV, **kw}).stdout.strip()


def write(path, text):
    with open(path, "w") as f:
        f.write(text)


class Merges(unittest.TestCase):
    """The lander's merge of the base (cmux#79806 at 831bf99) passes only when it adds nothing beyond its parents."""

    @classmethod
    def setUpClass(cls):
        cls._tmpl_tmp = tempfile.TemporaryDirectory()
        cls._tmpl_src = os.path.join(cls._tmpl_tmp.name, "src")
        os.makedirs(cls._tmpl_src)
        sh(cls._tmpl_src, "init", "-q", "-b", "main")
        sh(cls._tmpl_src, "config", "uploadpack.allowAnySHA1InWant", "true")
        write(os.path.join(cls._tmpl_src, "f"), "a\nb\nc\nd\ne\n")
        sh(cls._tmpl_src, "add", "f")
        sh(cls._tmpl_src, "commit", "-q", "-m", "base", **LEO)
        cls._tmpl_base = sh(cls._tmpl_src, "rev-parse", "HEAD")
        sh(cls._tmpl_src, "checkout", "-q", "-b", "lane")
        write(os.path.join(cls._tmpl_src, "f"), "A\nb\nc\nd\ne\n")
        sh(cls._tmpl_src, "commit", "-q", "-am", "change", **LEO)
        sh(cls._tmpl_src, "checkout", "-q", "main")
        write(os.path.join(cls._tmpl_src, "f"), "a\nb\nc\nd\nE\n")  # same file, other line: a content merge
        sh(cls._tmpl_src, "commit", "-q", "-am", "base moves", **LEO)
        sh(cls._tmpl_src, "checkout", "-q", "lane")
        sh(cls._tmpl_src, "merge", "-q", "--no-edit", "main", **LANDER)

    @classmethod
    def tearDownClass(cls):
        cls._tmpl_tmp.cleanup()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = self.tmp.name
        self.src = os.path.join(self.d, "src")
        shutil.copytree(self._tmpl_src, self.src)
        self.base = self._tmpl_base
        self.bin = os.path.join(self.d, "bin")
        os.makedirs(self.bin)
        write(os.path.join(self.bin, "gh"), '#!/bin/sh\necho "$FAKE_MERGE_BASE"\n')
        os.chmod(os.path.join(self.bin, "gh"), 0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def smuggle(self):
        """Amend the lander's merge to carry a change neither parent has."""
        write(os.path.join(self.src, "evil"), "code\n")
        sh(self.src, "add", "evil")
        sh(self.src, "commit", "-q", "--amend", "--no-edit", **LANDER)

    def check(self, cwd, *args, fetch_waits="0,0"):
        env = dict(ENV, PATH=self.bin + os.pathsep + ENV.get("PATH", ""), GITHUB_REPOSITORY="o/r",
                   FAKE_MERGE_BASE=self.base, CMUX_COMMIT_AUTHORS_FETCH_WAITS=fetch_waits)
        return subprocess.run([sys.executable, "-I", str(ROOT / "scripts/check-commit-authors.py"), *args],
                              cwd=cwd, capture_output=True, text=True, env=env, timeout=60)

    def test_a_clean_merge_passes_and_one_carrying_a_change_fails(self):
        res = self.check(self.src, "--commits", "main..lane")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.smuggle()
        res = self.check(self.src, "--commits", "main..lane")
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("differs from the clean merge", res.stdout)

    def test_a_conflict_resolution_by_the_lander_fails(self):
        sh(self.src, "reset", "-q", "--hard", "HEAD^1")
        write(os.path.join(self.src, "f"), "A\nb\nc\nd\nX\n")
        sh(self.src, "commit", "-q", "-am", "conflicting change", **LEO)
        subprocess.run(["git", "-C", self.src, "merge", "-q", "--no-edit", "main"], capture_output=True,
                       env={**ENV, **LANDER})
        write(os.path.join(self.src, "f"), "A\nb\nc\nd\nE\n")
        sh(self.src, "commit", "-q", "-am", "merge", **LANDER)
        res = self.check(self.src, "--commits", "main..lane")
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("do not merge cleanly", res.stdout)

    def test_a_person_may_resolve_a_merge(self):
        self.smuggle()
        sh(self.src, "commit", "-q", "--amend", "--no-edit", "--reset-author", **LEO)
        res = self.check(self.src, "--commits", "main..lane")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_the_api_list_fetches_what_the_shallow_checkout_lacks(self):
        head = sh(self.src, "rev-parse", "lane")
        parents = sh(self.src, "log", "-1", "--format=%P", head).split()
        page = [api_commit(sh(self.src, "rev-parse", "lane^1"), "cheerleaderleo@outlook.com"),
                {"sha": head, "commit": {"author": {"name": "bot", "email": LANDER["GIT_AUTHOR_EMAIL"]}},
                 "parents": [{"sha": p} for p in parents]}]
        clone = os.path.join(self.d, "clone")
        sh(self.src, "checkout", "-q", "main")
        subprocess.run(["git", "clone", "-q", "--depth=1", "--no-local", self.src, clone], check=True, env=ENV)
        api = os.path.join(self.d, "commits.json")
        write(api, json.dumps(page))
        res = self.check(clone, "--api", api)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_a_clean_merge_alone_in_a_depth_1_clone_passes(self):
        # The base's cmux#80011 case: the shallow graft hides the merge's parents, so they come from the commit
        # object and are fetched; the lander's clean merge passes.
        clone = os.path.join(self.d, "clone1")
        subprocess.run(["git", "clone", "-q", "--depth=1", "--no-local", "-b", "lane", self.src, clone],
                       check=True, env=ENV)
        res = self.check(clone, "--commits", "HEAD")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("1 commits, 0 refused", res.stdout)

    def shallow_without_the_merge(self):
        """A depth-1 clone of main and the lander's merge as the commits API lists it: its objects are not here."""
        head = sh(self.src, "rev-parse", "lane")
        page = [{"sha": head, "commit": {"author": {"name": "bot", "email": LANDER["GIT_AUTHOR_EMAIL"]}},
                 "parents": [{"sha": p} for p in sh(self.src, "log", "-1", "--format=%P", head).split()]}]
        sh(self.src, "checkout", "-q", "main")
        clone = os.path.join(self.d, "clone-main")
        subprocess.run(["git", "clone", "-q", "--depth=1", "--no-local", self.src, clone], check=True, env=ENV)
        api = os.path.join(self.d, "commits.json")
        write(api, json.dumps(page))
        return clone, api

    def test_a_merge_whose_commits_cannot_be_fetched_is_not_called_a_conflict(self):
        # PR #80974 and #80985 (2026-12-12, runs 48942259793 and 48946683285): four lander merges that touch no file
        # both parents changed were refused as "its parents do not merge cleanly". merge-tree's exit 1 is a conflict;
        # a failed fetch leaves objects missing, merge-tree then exits 128, and that read error was reported as a
        # conflict. The merge is still refused (it is not shown clean), naming the fetch that failed.
        clone, api = self.shallow_without_the_merge()
        sh(clone, "remote", "set-url", "origin", os.path.join(self.d, "no-such-remote"))
        res = self.check(clone, "--api", api)
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertNotIn("do not merge cleanly", res.stdout)
        self.assertIn("could not be fetched", res.stdout)
        self.assertIn("no-such-remote", res.stdout, "the refusal names git's own error")

    def test_a_fetch_that_fails_once_is_tried_again(self):
        # The linux job runs steps side by side in one checkout: a fetch that finds another git's shallow.lock fails
        # at once. The check fetches again before it gives up, so a clean merge still passes.
        clone, api = self.shallow_without_the_merge()
        lock = os.path.join(clone, ".git", "shallow.lock")
        write(lock, "")
        import threading
        timer = threading.Timer(0.2, lambda: os.path.exists(lock) and os.remove(lock))
        timer.start()
        try:
            res = self.check(clone, "--api", api, fetch_waits="0.5,1.0")
        finally:
            timer.cancel()
            timer.join()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("1 commits, 0 refused", res.stdout)

    def test_a_merge_at_the_shallow_boundary_is_checked(self):
        # The depth-2 checkout's HEAD^2 is the PR head; when it is the lander's merge of the base, its parents are
        # past the shallow boundary and %P reads none (cmux#79529, run 48643143791).
        for smuggled in (False, True):
            with self.subTest(smuggled=smuggled):
                if smuggled:
                    self.smuggle()
                sh(self.src, "checkout", "-q", "-B", "pr", "main")
                sh(self.src, "commit", "-q", "--allow-empty", "-m", "base moves again", **LEO)
                sh(self.src, "merge", "-q", "--no-ff", "--no-edit", "lane", **LEO)
                clone = os.path.join(self.d, f"clone-{smuggled}")
                subprocess.run(["git", "clone", "-q", "--depth=2", "--no-local", "-b", "pr", self.src, clone],
                               check=True, env=ENV)
                self.assertEqual(sh(clone, "log", "-1", "--format=%P", "HEAD^2"), "", "HEAD^2 sits at the boundary")
                res = self.check(clone, "--commits", "HEAD^1..HEAD^2")
                self.assertEqual(res.returncode, 1 if smuggled else 0, res.stdout + res.stderr)
                sh(self.src, "checkout", "-q", "lane")


if __name__ == "__main__":
    unittest.main()
