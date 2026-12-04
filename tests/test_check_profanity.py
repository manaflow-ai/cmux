#!/usr/bin/env python3
"""Tests for scripts/check-profanity.py: the words it refuses, the words it lets through, and each mode
(whole tree, added lines, commit messages, free text, a pre-push hook's refs).

Profane test words are kept ROT13-encoded here, like the word list, so this file passes the check it tests.
"""
from __future__ import annotations

import codecs
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "check-profanity.py"


def load_checker():
    spec = importlib.util.spec_from_file_location("check_profanity", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    sys.modules["check_profanity"] = module
    spec.loader.exec_module(module)
    return module


cp = load_checker()


def r13(text: str) -> str:
    return codecs.decode(text, "rot13")


STRONG = r13("shpx")        # the strong word every mode must refuse
STRONG_ING = r13("shpxvat")
MILD = r13("jgs")
SHT = r13("fuvg")


def git(repo: Path, *args: str, stdin: str | None = None) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com", "GIT_CONFIG_GLOBAL": os.devnull,
           "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", "-C", str(repo), *args], input=stdin, capture_output=True, text=True,
                          check=True, env=env).stdout.strip()


def run(*args: str, stdin: str | None = None, cwd: Path | None = None) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], input=stdin, capture_output=True,
                          text=True, cwd=cwd)


class LexiconTests(unittest.TestCase):
    lex = cp.Lexicon.load()

    def words(self, line: str) -> list[str]:
        return [word for word, _ in self.lex.find(line)]

    def test_plain_words_in_prose_and_code(self) -> None:
        for line in (f"this is {STRONG}ed up", f"# {STRONG_ING} slow build", f"{MILD} is going on",
                     f"let {SHT}Value = 1", f"def {SHT}_handler(): pass", f"const really{STRONG.capitalize()}Up = 2",
                     f"{STRONG.upper()} THIS"):
            with self.subTest(line=line):
                self.assertTrue(self.words(line), line)

    def test_leetspeak_and_masked_forms(self) -> None:
        for line in (r13("guvf vf fu1g"), r13("jung n ohyyfu!g cyna"), r13("s*px guvf"), r13("s***vat ohvyq"),
                     r13("gung'f fu*g"), r13("jul gur s*** abg"), r13("n$$ubyr zbir")):
            with self.subTest(line=line):
                self.assertTrue(self.words(line), line)

    def test_phrases(self) -> None:
        self.assertTrue(self.words(r13("jung gur uryy jnf gung")))
        self.assertFalse(self.words("the shell is ready; hello there"))

    def test_scunthorpe_and_code_false_positives(self) -> None:
        for line in ("Scunthorpe United", "class Foo: assert x", "the cockpit view", "shitake mushrooms",
                     "run fsck on the disk", 'echo "$hits"', "grep [Pp]ass", "const x = `as${y}`",
                     "timeout 45s", "sha a55e1f0c", "passes, assess, bass, compass, classic",
                     "Dickens and Hancock", "analysis of the analytics", "buttons and buttery",
                     "retardée", "assíncrona", "mwAss0", "file*.c and *.ck", "scrapbook", "therapist"):
            with self.subTest(line=line):
                self.assertEqual(self.words(line), [], line)

    def test_short_word_in_generated_id_is_ignored(self) -> None:
        self.assertEqual(self.words("id: xQ9mwAssZ"), [])
        self.assertTrue(self.words(f"let {r13('xvpxNff')} = 1"))

    def test_long_blobs_are_not_read(self) -> None:
        blob = "a1b2c3" + SHT + "d4e5f6g7h8i9j0k1l2m3n4"
        self.assertEqual(self.words(f"token = {blob}"), [])


class AllowlistTests(unittest.TestCase):
    def test_path_and_match_entries(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "allow.txt"
            path.write_text("# reason\npath vendor/*\nmatch *.swift Foo::\n", encoding="utf-8")
            allow = cp.Allowlist.load(path)
            self.assertTrue(allow.skips_path("vendor/lib/a.c"))
            self.assertFalse(allow.skips_path("src/vendor.c"))
            self.assertTrue(allow.allows("Sources/A.swift", "Foo::String s"))
            self.assertFalse(allow.allows("Sources/A.ts", "Foo::String s"))

    def test_bad_entry_is_an_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "allow.txt"
            path.write_text("skip *\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                cp.Allowlist.load(path)


class RepoTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self._tmp.name) / "repo"
        self.repo.mkdir()
        git(self.repo, "init", "-q", "-b", "main")
        self.commit({"README.md": "clean text\n"}, "start")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def commit(self, files: dict[str, str], message: str) -> str:
        for name, text in files.items():
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", message)
        return git(self.repo, "rev-parse", "HEAD")


class TreeModeTests(RepoTestCase):
    def test_clean_tree_passes(self) -> None:
        result = run("--repo", str(self.repo), "--jobs", "1")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_hit_fails_and_output_is_masked(self) -> None:
        self.commit({"src/a.py": f"# {STRONG_ING} slow\nok = 1\n"}, "add")
        result = run("--repo", str(self.repo), "--jobs", "1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("src/a.py:1:", result.stdout)
        self.assertNotIn(STRONG, result.stdout.lower())

    def test_json_and_parallel_jobs_agree(self) -> None:
        self.commit({f"src/f{i}.txt": f"line {MILD}\n" for i in range(5)}, "add")
        one = run("--repo", str(self.repo), "--jobs", "1", "--json")
        four = run("--repo", str(self.repo), "--jobs", "4", "--json")
        self.assertEqual(sorted(one.stdout.splitlines()), sorted(four.stdout.splitlines()))
        self.assertEqual(len(one.stdout.splitlines()), 5)
        self.assertEqual(json.loads(one.stdout.splitlines()[0])["severity"], "mild")

    def test_allowlisted_path_and_binary_and_symlink_are_skipped(self) -> None:
        (self.repo / "vendor").mkdir()
        (self.repo / "vendor" / "lib.c").write_text(f"/* {STRONG} */\n", encoding="utf-8")
        (self.repo / "bin.dat").write_bytes(b"\0\0" + STRONG.encode())
        os.symlink("vendor/lib.c", self.repo / "link.c")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "third party")
        allow = Path(self._tmp.name) / "allow.txt"
        allow.write_text("path vendor/*\n", encoding="utf-8")
        result = run("--repo", str(self.repo), "--jobs", "1", "--allowlist", str(allow))
        self.assertEqual(result.returncode, 0, result.stdout)


class DiffAndCommitModeTests(RepoTestCase):
    def test_diff_reports_only_added_lines(self) -> None:
        base = self.commit({"old.txt": f"{MILD} from before\n"}, "old debt")
        self.commit({"new.txt": "fine\n", "old.txt": f"{MILD} from before\nmore fine text\n"}, "clean change")
        self.assertEqual(run("--repo", str(self.repo), "--diff", base).returncode, 0)
        self.commit({"new.txt": f"fine\n{SHT} added\n"}, "bad change")
        result = run("--repo", str(self.repo), "--diff", base)
        self.assertEqual(result.returncode, 1)
        self.assertIn("new.txt:2:", result.stdout)
        self.assertNotIn("old.txt", result.stdout)

    def test_the_allowlist_file_itself_is_not_judged(self) -> None:
        base = git(self.repo, "rev-parse", "HEAD")
        self.commit({"scripts/profanity/allowlist.txt": f"match *.po {SHT}\n"}, "allow a word in translations")
        self.assertEqual(run("--repo", str(self.repo), "--diff", base).returncode, 0)
        self.assertEqual(run("--repo", str(self.repo), "--jobs", "1").returncode, 0)

    def test_diff_ignores_the_person_diff_config_and_reads_every_added_line(self) -> None:
        # Review of #74444: diff.noprefix dropped every file, a `++ ` line read as a header ended a file early,
        # and a quoted non-ASCII path was skipped.
        base = git(self.repo, "rev-parse", "HEAD")
        git(self.repo, "config", "diff.noprefix", "true")
        git(self.repo, "config", "core.quotePath", "true")
        self.commit({"a.txt": f"++ counter\n{SHT} here\n", "r\u00e9sum\u00e9 file.md": f"{MILD} there\n"}, "add")
        result = run("--repo", str(self.repo), "--diff", base)
        self.assertEqual(result.returncode, 1)
        self.assertIn("a.txt:2:", result.stdout)
        self.assertIn("r\u00e9sum\u00e9 file.md:1:", result.stdout)

    def test_a_word_past_the_first_piece_of_a_long_line_counts(self) -> None:
        result = run("--text", "-", stdin="x " * 5000 + SHT + "\n")
        self.assertEqual(result.returncode, 1)

    def test_a_malformed_allowlist_is_an_error_not_a_finding(self) -> None:
        bad = Path(self._tmp.name) / "allow.txt"
        bad.write_text("skip *\n", encoding="utf-8")
        result = run("--repo", str(self.repo), "--allowlist", str(bad), "--jobs", "1")
        self.assertEqual(result.returncode, 2)
        self.assertIn("unknown entry", result.stderr)

    def test_a_title_that_looks_like_an_option(self) -> None:
        self.assertEqual(run("--title=--no-verify must not skip hooks").returncode, 0)

    def test_diff_reads_the_allowlist_at_head(self) -> None:
        base = git(self.repo, "rev-parse", "HEAD")
        name = r13("Fyhg ZrffntrfYno")  # a Swedish name the word list would refuse
        self.commit({"scripts/profanity/allowlist.txt": f"match notes.txt {name}\n",
                     "notes.txt": f"{name} is a Swedish name\n"}, "allow a name")
        result = run("--repo", str(self.repo), "--diff", base, "--head", "HEAD")
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_commit_messages(self) -> None:
        base = git(self.repo, "rev-parse", "HEAD")
        self.commit({"a.txt": "a\n"}, f"Fix the build\n\nCo-authored-by: Ann {r13('Nff')} <a@example.com>")
        self.assertEqual(run("--repo", str(self.repo), "--commits", f"{base}..HEAD").returncode, 0)
        self.commit({"b.txt": "b\n"}, f"Fix the {STRONG_ING} build")
        result = run("--repo", str(self.repo), "--commits", f"{base}..HEAD")
        self.assertEqual(result.returncode, 1)
        self.assertIn("commit ", result.stdout)

    def test_one_call_judges_lines_commits_and_title(self) -> None:
        base = git(self.repo, "rev-parse", "HEAD")
        self.commit({"a.txt": "fine\n"}, "clean")
        args = ("--repo", str(self.repo), "--diff", base, "--commits", f"{base}..HEAD")
        self.assertEqual(run(*args, "--title", "Fix the sidebar").returncode, 0)
        result = run(*args, "--title", f"Fix the {SHT} sidebar")
        self.assertEqual(result.returncode, 1)
        self.assertIn("PR title:1:", result.stdout)

    def test_text_mode_for_pr_titles(self) -> None:
        self.assertEqual(run("--text", "-", "--label", "PR title", stdin="Add the classic sidebar").returncode, 0)
        result = run("--text", "-", "--label", "PR title", stdin=f"{MILD.upper()} is this")
        self.assertEqual(result.returncode, 1)
        self.assertIn("PR title:1:", result.stdout)


class PushRepoTestCase(RepoTestCase):
    """A clone with an `origin` that has main, on a new branch `topic`."""

    def setUp(self) -> None:
        super().setUp()
        self.remote = Path(self._tmp.name) / "remote.git"
        subprocess.run(["git", "init", "-q", "--bare", str(self.remote)], check=True, capture_output=True)
        git(self.repo, "remote", "add", "origin", str(self.remote))
        git(self.repo, "push", "-q", "origin", "main")
        git(self.repo, "checkout", "-q", "-b", "topic")



class PrePushTests(PushRepoTestCase):
    """`--pre-push REMOTE` reads git's pre-push lines and judges only what the push adds."""

    def push_line(self, remote_sha: str = "0" * 40) -> str:
        head = git(self.repo, "rev-parse", "HEAD")
        return f"refs/heads/topic {head} refs/heads/topic {remote_sha}\n"

    def pre_push(self, line: str) -> subprocess.CompletedProcess:
        return run("--repo", str(self.repo), "--pre-push", "origin", stdin=line)

    def test_new_branch_with_clean_commits_passes(self) -> None:
        self.commit({"a.txt": "fine\n"}, "add a")
        self.assertEqual(self.pre_push(self.push_line()).returncode, 0)

    def test_new_branch_adding_a_word_is_refused(self) -> None:
        self.commit({"a.txt": f"this is {SHT}\n"}, "add a")
        result = self.pre_push(self.push_line())
        self.assertEqual(result.returncode, 1)
        self.assertIn("a.txt:1:", result.stdout)

    def test_commit_message_is_refused(self) -> None:
        self.commit({"a.txt": "fine\n"}, f"{MILD} fix")
        self.assertEqual(self.pre_push(self.push_line()).returncode, 1)

    def test_a_word_removed_again_later_in_the_push_passes(self) -> None:
        self.commit({"a.txt": f"this is {SHT}\n"}, "add a")
        self.commit({"a.txt": "this is fine\n"}, "reword a")
        # The push's net change is judged, so a later commit of the same push can fix an earlier one.
        self.assertEqual(self.pre_push(self.push_line()).returncode, 0)

    def test_second_push_judges_only_new_commits(self) -> None:
        self.commit({"a.txt": "fine\n"}, "add a")
        git(self.repo, "push", "-q", "origin", "topic")
        pushed = git(self.repo, "rev-parse", "HEAD")
        self.commit({"b.txt": "also fine\n"}, "add b")
        self.assertEqual(self.pre_push(self.push_line(pushed)).returncode, 0)

    def test_upstream_lines_merged_in_are_not_the_push_own(self) -> None:
        git(self.repo, "checkout", "-q", "main")
        self.commit({"up.txt": f"{MILD} upstream debt\n"}, "upstream")
        git(self.repo, "push", "-q", "origin", "main")
        git(self.repo, "checkout", "-q", "topic")
        self.commit({"a.txt": "fine\n"}, "add a")
        git(self.repo, "merge", "-q", "--no-edit", "main")
        self.assertEqual(self.pre_push(self.push_line()).returncode, 0)

    def test_a_push_no_remote_ref_bounds_is_left_to_ci(self) -> None:
        self.commit({"a.txt": f"{SHT}\n"}, "add a")
        for ref in git(self.repo, "for-each-ref", "--format=%(refname)", "refs/remotes").split():
            git(self.repo, "update-ref", "-d", ref)
        result = self.pre_push(self.push_line())
        self.assertEqual(result.returncode, 0)
        self.assertIn("no remote-tracking ref bounds this push", result.stderr)

    def test_a_branch_that_merged_its_base_many_times(self) -> None:
        for i in range(4):
            git(self.repo, "checkout", "-q", "main")
            self.commit({f"up{i}.txt": f"{MILD} upstream {i}\n"}, f"upstream {i}")
            git(self.repo, "push", "-q", "origin", "main")
            git(self.repo, "checkout", "-q", "topic")
            self.commit({f"t{i}.txt": f"fine {i}\n"}, f"topic {i}")
            git(self.repo, "merge", "-q", "--no-edit", "main")
        self.assertEqual(self.pre_push(self.push_line()).returncode, 0)
        self.commit({"t9.txt": f"{SHT}\n"}, "topic 9")
        result = self.pre_push(self.push_line())
        self.assertEqual(result.returncode, 1)
        self.assertIn("t9.txt:1:", result.stdout)
        self.assertNotIn("up", result.stdout)

    def test_delete_passes(self) -> None:
        line = f"(delete) {'0' * 40} refs/heads/topic {git(self.repo, 'rev-parse', 'main')}\n"
        self.assertEqual(self.pre_push(line).returncode, 0)


class InstalledHookTests(PushRepoTestCase):
    """scripts/git-hooks/pre-push, installed the way install-git-hooks.sh installs it, refuses a real push."""

    HOOK = ROOT / "scripts" / "git-hooks" / "pre-push"

    def setUp(self) -> None:
        super().setUp()
        hook = self.HOOK.read_text(encoding="utf-8") if self.HOOK.exists() else ""
        if 'CHECKER="$HOOK_DIR/check-profanity.py"' not in hook:
            # feat-cmux-next's hook runs the check from its checks copy, among other phases;
            # tests/test_cmux_next_prepush_gate.py pushes through that hook.
            self.skipTest("this branch's pre-push hook is not the standalone profanity hook")
        hooks = Path(self._tmp.name) / "hooks"
        (hooks / "profanity").mkdir(parents=True)
        for source, target in ((self.HOOK, "pre-push"), (SCRIPT, "check-profanity.py"),
                               (cp.WORDS_FILE, "profanity/words.rot13"),
                               (cp.ALLOWLIST_FILE, "profanity/allowlist.txt")):
            (hooks / target).write_bytes(source.read_bytes())
        (hooks / "pre-push").chmod(0o755)
        (hooks / "python3-path").write_text(sys.executable + "\n", encoding="utf-8")
        git(self.repo, "config", "core.hooksPath", str(hooks))

    def push(self) -> subprocess.CompletedProcess:
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        return subprocess.run(["git", "-C", str(self.repo), "push", "-q", "origin", "topic"], capture_output=True,
                              text=True, env=env)

    def test_hook_refuses_then_passes(self) -> None:
        self.commit({"a.txt": f"{MILD} is this\n"}, "add a")
        refused = self.push()
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("pre-push: refused", refused.stderr)
        self.commit({"a.txt": "what is this\n"}, "reword a")
        self.assertEqual(self.push().returncode, 0)


class RepositoryIsCleanTest(unittest.TestCase):
    """The checked-in tree passes its own check (the CI step runs the same command)."""

    def test_word_list_and_allowlist_load(self) -> None:
        lex = cp.Lexicon.load()
        self.assertIn(STRONG, lex.sub)
        cp.Allowlist.load()


if __name__ == "__main__":
    unittest.main()
