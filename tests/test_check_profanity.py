#!/usr/bin/env python3
"""Tests for scripts/check-profanity.py: the words it refuses, the words it lets through, and each mode
(whole tree, added lines, commit messages, free text, a pre-push hook's refs).

Profane test words are kept ROT13-encoded here, like the word list, so this file passes the check it tests.
"""
from __future__ import annotations

import codecs
import concurrent.futures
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


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def git(repo: Path, *args: str, stdin: str | None = None) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com", "GIT_CONFIG_GLOBAL": os.devnull,
           "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", "-C", str(repo), *args], input=stdin, capture_output=True, text=True,
                          check=True, env=env, timeout=60).stdout.strip()


def run(*args: str, stdin: str | None = None, cwd: Path | None = None) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], input=stdin, capture_output=True,
                          text=True, cwd=cwd, timeout=60)


def commit_files(repo: Path, files: dict[str, str], message: str) -> str:
    for name, text in files.items():
        path = repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", message)
    return git(repo, "rev-parse", "HEAD")


def _run_scenarios_parallel(runner, names: tuple[str, ...]) -> dict[str, object]:
    workers = min(_usable_cpus(), len(names), 8)
    if workers >= 2:
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            return dict(pool.map(runner, names))
    return dict(runner(name) for name in names)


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
    @classmethod
    def setUpClass(cls) -> None:
        cls._tmpl_tmp = tempfile.TemporaryDirectory(prefix="profanity-repo-tmpl-")
        cls._tmpl_repo = Path(cls._tmpl_tmp.name) / "repo"
        cls._tmpl_repo.mkdir()
        git(cls._tmpl_repo, "init", "-q", "-b", "main")
        cls._tmpl_head = commit_files(cls._tmpl_repo, {"README.md": "clean text\n"}, "start")
        shutil.rmtree(cls._tmpl_repo / ".git" / "hooks", ignore_errors=True)

    @classmethod
    def tearDownClass(cls) -> None:
        cls._tmpl_tmp.cleanup()

    @classmethod
    def _clone_base_repo(cls, tmp_dir: Path) -> Path:
        repo = tmp_dir / "repo"
        shutil.copytree(cls._tmpl_repo, repo, symlinks=True)
        return repo


class TreeModeTests(RepoTestCase):
    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()
        scenarios = (
            "clean_tree",
            "hit_masked",
            "json_parallel",
            "allowlist_binary_symlink",
        )
        cls._results = _run_scenarios_parallel(cls._run_scenario, scenarios)

    @classmethod
    def _run_scenario(cls, name: str):
        with tempfile.TemporaryDirectory(prefix=f"profanity-tree-{name}-") as tmp_name:
            tmp = Path(tmp_name)
            repo = cls._clone_base_repo(tmp)
            if name == "clean_tree":
                return name, run("--repo", str(repo), "--jobs", "1")
            if name == "hit_masked":
                commit_files(repo, {"src/a.py": f"# {STRONG_ING} slow\nok = 1\n"}, "add")
                return name, run("--repo", str(repo), "--jobs", "1")
            if name == "json_parallel":
                commit_files(repo, {f"src/f{i}.txt": f"line {MILD}\n" for i in range(5)}, "add")
                one = run("--repo", str(repo), "--jobs", "1", "--json")
                four = run("--repo", str(repo), "--jobs", "4", "--json")
                return name, (one, four)
            if name == "allowlist_binary_symlink":
                (repo / "vendor").mkdir()
                (repo / "vendor" / "lib.c").write_text(f"/* {STRONG} */\n", encoding="utf-8")
                (repo / "bin.dat").write_bytes(b"\0\0" + STRONG.encode())
                os.symlink("vendor/lib.c", repo / "link.c")
                git(repo, "add", "-A")
                git(repo, "commit", "-q", "-m", "third party")
                allow = tmp / "allow.txt"
                allow.write_text("path vendor/*\n", encoding="utf-8")
                return name, run("--repo", str(repo), "--jobs", "1", "--allowlist", str(allow))
            raise AssertionError(f"unknown scenario: {name}")

    def test_clean_tree_passes(self) -> None:
        result = self._results["clean_tree"]
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_hit_fails_and_output_is_masked(self) -> None:
        result = self._results["hit_masked"]
        self.assertEqual(result.returncode, 1)
        self.assertIn("src/a.py:1:", result.stdout)
        self.assertNotIn(STRONG, result.stdout.lower())

    def test_json_and_parallel_jobs_agree(self) -> None:
        one, four = self._results["json_parallel"]
        self.assertEqual(sorted(one.stdout.splitlines()), sorted(four.stdout.splitlines()))
        self.assertEqual(len(one.stdout.splitlines()), 5)
        self.assertEqual(json.loads(one.stdout.splitlines()[0])["severity"], "mild")

    def test_allowlisted_path_and_binary_and_symlink_are_skipped(self) -> None:
        result = self._results["allowlist_binary_symlink"]
        self.assertEqual(result.returncode, 0, result.stdout)


class DiffAndCommitModeTests(RepoTestCase):
    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()
        scenarios = (
            "diff_added_only",
            "allowlist_self",
            "diff_config_nonascii",
            "long_line",
            "malformed_allowlist",
            "title_looks_option",
            "allowlist_at_head",
            "commit_messages",
            "first_parent_range",
            "one_call_all",
            "text_mode",
        )
        cls._results = _run_scenarios_parallel(cls._run_scenario, scenarios)

    @classmethod
    def _run_scenario(cls, name: str):
        if name == "long_line":
            return name, run("--text", "-", stdin="x " * 5000 + SHT + "\n")
        if name == "title_looks_option":
            return name, run("--title=--no-verify must not skip hooks")
        if name == "text_mode":
            clean = run("--text", "-", "--label", "PR title", stdin="Add the classic sidebar")
            bad = run("--text", "-", "--label", "PR title", stdin=f"{MILD.upper()} is this")
            return name, (clean, bad)
        with tempfile.TemporaryDirectory(prefix=f"profanity-diff-{name}-") as tmp_name:
            tmp = Path(tmp_name)
            repo = cls._clone_base_repo(tmp)
            if name == "diff_added_only":
                base = commit_files(repo, {"old.txt": f"{MILD} from before\n"}, "old debt")
                commit_files(repo, {"new.txt": "fine\n", "old.txt": f"{MILD} from before\nmore fine text\n"}, "clean change")
                ok_res = run("--repo", str(repo), "--diff", base)
                commit_files(repo, {"new.txt": f"fine\n{SHT} added\n"}, "bad change")
                bad_res = run("--repo", str(repo), "--diff", base)
                return name, (ok_res, bad_res)
            if name == "allowlist_self":
                base = cls._tmpl_head
                commit_files(repo, {"scripts/profanity/allowlist.txt": f"match *.po {SHT}\n"}, "allow a word in translations")
                diff_res = run("--repo", str(repo), "--diff", base)
                tree_res = run("--repo", str(repo), "--jobs", "1")
                return name, (diff_res, tree_res)
            if name == "diff_config_nonascii":
                base = cls._tmpl_head
                git(repo, "config", "diff.noprefix", "true")
                git(repo, "config", "core.quotePath", "true")
                commit_files(repo, {"a.txt": f"++ counter\n{SHT} here\n", "r\u00e9sum\u00e9 file.md": f"{MILD} there\n"}, "add")
                return name, run("--repo", str(repo), "--diff", base)
            if name == "malformed_allowlist":
                bad = tmp / "allow.txt"
                bad.write_text("skip *\n", encoding="utf-8")
                return name, run("--repo", str(repo), "--allowlist", str(bad), "--jobs", "1")
            if name == "allowlist_at_head":
                base = cls._tmpl_head
                allow_name = r13("Fyhg ZrffntrfYno")  # a Swedish name the word list would refuse
                commit_files(repo, {"scripts/profanity/allowlist.txt": f"match notes.txt {allow_name}\n",
                                    "notes.txt": f"{allow_name} is a Swedish name\n"}, "allow a name")
                return name, run("--repo", str(repo), "--diff", base, "--head", "HEAD")
            if name == "commit_messages":
                base = cls._tmpl_head
                commit_files(repo, {"a.txt": "a\n"}, f"Fix the build\n\nCo-authored-by: Ann {r13('Nff')} <a@example.com>")
                ok_res = run("--repo", str(repo), "--commits", f"{base}..HEAD")
                commit_files(repo, {"b.txt": "b\n"}, f"Fix the {STRONG_ING} build")
                bad_res = run("--repo", str(repo), "--commits", f"{base}..HEAD")
                return name, (ok_res, bad_res)
            if name == "first_parent_range":
                base = cls._tmpl_head
                git(repo, "checkout", "-q", "-b", "topic")
                commit_files(repo, {"topic.txt": "clean\n"}, "topic change")
                git(repo, "checkout", "-q", "main")
                commit_files(repo, {"upstream.txt": "clean\n"}, f"upstream {STRONG}")
                git(repo, "checkout", "-q", "topic")
                git(repo, "merge", "-q", "--no-ff", "--no-edit", "main")
                all_parents = run("--repo", str(repo), "--commits", f"{base}..HEAD")
                first_parent = run("--repo", str(repo), "--commits", f"{base}..HEAD", "--first-parent")
                return name, (all_parents, first_parent)
            if name == "one_call_all":
                base = cls._tmpl_head
                commit_files(repo, {"a.txt": "fine\n"}, "clean")
                args = ("--repo", str(repo), "--diff", base, "--commits", f"{base}..HEAD")
                ok_res = run(*args, "--title", "Fix the sidebar")
                bad_res = run(*args, "--title", f"Fix the {SHT} sidebar")
                return name, (ok_res, bad_res)
            raise AssertionError(f"unknown scenario: {name}")

    def test_diff_reports_only_added_lines(self) -> None:
        ok_res, result = self._results["diff_added_only"]
        self.assertEqual(ok_res.returncode, 0)
        self.assertEqual(result.returncode, 1)
        self.assertIn("new.txt:2:", result.stdout)
        self.assertNotIn("old.txt", result.stdout)

    def test_the_allowlist_file_itself_is_not_judged(self) -> None:
        diff_res, tree_res = self._results["allowlist_self"]
        self.assertEqual(diff_res.returncode, 0)
        self.assertEqual(tree_res.returncode, 0)

    def test_diff_ignores_the_person_diff_config_and_reads_every_added_line(self) -> None:
        # Review of #74444: diff.noprefix dropped every file, a `++ ` line read as a header ended a file early,
        # and a quoted non-ASCII path was skipped.
        result = self._results["diff_config_nonascii"]
        self.assertEqual(result.returncode, 1)
        self.assertIn("a.txt:2:", result.stdout)
        self.assertIn("r\u00e9sum\u00e9 file.md:1:", result.stdout)

    def test_a_word_past_the_first_piece_of_a_long_line_counts(self) -> None:
        result = self._results["long_line"]
        self.assertEqual(result.returncode, 1)

    def test_a_malformed_allowlist_is_an_error_not_a_finding(self) -> None:
        result = self._results["malformed_allowlist"]
        self.assertEqual(result.returncode, 2)
        self.assertIn("unknown entry", result.stderr)

    def test_a_title_that_looks_like_an_option(self) -> None:
        self.assertEqual(self._results["title_looks_option"].returncode, 0)

    def test_diff_reads_the_allowlist_at_head(self) -> None:
        result = self._results["allowlist_at_head"]
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_commit_messages(self) -> None:
        ok_res, result = self._results["commit_messages"]
        self.assertEqual(ok_res.returncode, 0)
        self.assertEqual(result.returncode, 1)
        self.assertIn("commit ", result.stdout)

    def test_first_parent_range_ignores_commits_merged_from_base(self) -> None:
        all_parents, first_parent = self._results["first_parent_range"]
        self.assertEqual(all_parents.returncode, 1)
        self.assertEqual(first_parent.returncode, 0, first_parent.stderr)

    def test_one_call_judges_lines_commits_and_title(self) -> None:
        ok_res, result = self._results["one_call_all"]
        self.assertEqual(ok_res.returncode, 0)
        self.assertEqual(result.returncode, 1)
        self.assertIn("PR title:1:", result.stdout)

    def test_text_mode_for_pr_titles(self) -> None:
        ok_res, result = self._results["text_mode"]
        self.assertEqual(ok_res.returncode, 0)
        self.assertEqual(result.returncode, 1)
        self.assertIn("PR title:1:", result.stdout)


class PushRepoTestCase(RepoTestCase):
    """A clone with an `origin` that has main, on a new branch `topic`."""

    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()
        cls._push_tmpl_tmp = tempfile.TemporaryDirectory(prefix="profanity-push-tmpl-")
        base = Path(cls._push_tmpl_tmp.name)
        cls._push_tmpl_repo = base / "repo"
        cls._push_tmpl_remote = base / "remote.git"
        shutil.copytree(cls._tmpl_repo, cls._push_tmpl_repo, symlinks=True)
        subprocess.run(["git", "init", "-q", "--bare", str(cls._push_tmpl_remote)],
                       check=True, capture_output=True, timeout=60)
        git(cls._push_tmpl_repo, "remote", "add", "origin", str(cls._push_tmpl_remote))
        git(cls._push_tmpl_repo, "push", "-q", "origin", "main")
        git(cls._push_tmpl_repo, "checkout", "-q", "-b", "topic")
        shutil.rmtree(cls._push_tmpl_remote / "hooks", ignore_errors=True)

    @classmethod
    def tearDownClass(cls) -> None:
        cls._push_tmpl_tmp.cleanup()
        super().tearDownClass()

    @classmethod
    def _clone_push_repo(cls, tmp_dir: Path) -> tuple[Path, Path]:
        repo = tmp_dir / "repo"
        remote = tmp_dir / "remote.git"
        shutil.copytree(cls._push_tmpl_repo, repo, symlinks=True)
        shutil.copytree(cls._push_tmpl_remote, remote, symlinks=True)
        cfg = repo / ".git" / "config"
        cfg.write_text(cfg.read_text(encoding="utf-8").replace(str(cls._push_tmpl_remote), str(remote)), encoding="utf-8")
        return repo, remote


class PrePushTests(PushRepoTestCase):
    """`--pre-push REMOTE` reads git's pre-push lines and judges only what the push adds."""

    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()
        scenarios = (
            "new_branch_clean",
            "new_branch_bad",
            "commit_msg_bad",
            "removed_later",
            "second_push",
            "upstream_merged",
            "no_remote_ref",
            "merged_many_times",
            "delete_passes",
        )
        cls._results = _run_scenarios_parallel(cls._run_scenario, scenarios)

    @staticmethod
    def _push_line(repo: Path, remote_sha: str = "0" * 40) -> str:
        head = git(repo, "rev-parse", "HEAD")
        return f"refs/heads/topic {head} refs/heads/topic {remote_sha}\n"

    @staticmethod
    def _pre_push(repo: Path, line: str) -> subprocess.CompletedProcess:
        return run("--repo", str(repo), "--pre-push", "origin", stdin=line)

    @classmethod
    def _run_scenario(cls, name: str):
        with tempfile.TemporaryDirectory(prefix=f"profanity-prepush-{name}-") as tmp_name:
            repo, _ = cls._clone_push_repo(Path(tmp_name))
            if name == "new_branch_clean":
                commit_files(repo, {"a.txt": "fine\n"}, "add a")
                return name, cls._pre_push(repo, cls._push_line(repo))
            if name == "new_branch_bad":
                commit_files(repo, {"a.txt": f"this is {SHT}\n"}, "add a")
                return name, cls._pre_push(repo, cls._push_line(repo))
            if name == "commit_msg_bad":
                commit_files(repo, {"a.txt": "fine\n"}, f"{MILD} fix")
                return name, cls._pre_push(repo, cls._push_line(repo))
            if name == "removed_later":
                commit_files(repo, {"a.txt": f"this is {SHT}\n"}, "add a")
                commit_files(repo, {"a.txt": "this is fine\n"}, "reword a")
                return name, cls._pre_push(repo, cls._push_line(repo))
            if name == "second_push":
                commit_files(repo, {"a.txt": "fine\n"}, "add a")
                git(repo, "push", "-q", "origin", "topic")
                pushed = git(repo, "rev-parse", "HEAD")
                commit_files(repo, {"b.txt": "also fine\n"}, "add b")
                return name, cls._pre_push(repo, cls._push_line(repo, pushed))
            if name == "upstream_merged":
                git(repo, "checkout", "-q", "main")
                commit_files(repo, {"up.txt": f"{MILD} upstream debt\n"}, "upstream")
                git(repo, "push", "-q", "origin", "main")
                git(repo, "checkout", "-q", "topic")
                commit_files(repo, {"a.txt": "fine\n"}, "add a")
                git(repo, "merge", "-q", "--no-edit", "main")
                return name, cls._pre_push(repo, cls._push_line(repo))
            if name == "no_remote_ref":
                commit_files(repo, {"a.txt": f"{SHT}\n"}, "add a")
                for ref in git(repo, "for-each-ref", "--format=%(refname)", "refs/remotes").split():
                    git(repo, "update-ref", "-d", ref)
                return name, cls._pre_push(repo, cls._push_line(repo))
            if name == "merged_many_times":
                for i in range(4):
                    git(repo, "checkout", "-q", "main")
                    commit_files(repo, {f"up{i}.txt": f"{MILD} upstream {i}\n"}, f"upstream {i}")
                    git(repo, "push", "-q", "origin", "main")
                    git(repo, "checkout", "-q", "topic")
                    commit_files(repo, {f"t{i}.txt": f"fine {i}\n"}, f"topic {i}")
                    git(repo, "merge", "-q", "--no-edit", "main")
                ok_res = cls._pre_push(repo, cls._push_line(repo))
                commit_files(repo, {"t9.txt": f"{SHT}\n"}, "topic 9")
                bad_res = cls._pre_push(repo, cls._push_line(repo))
                return name, (ok_res, bad_res)
            if name == "delete_passes":
                line = f"(delete) {'0' * 40} refs/heads/topic {git(repo, 'rev-parse', 'main')}\n"
                return name, cls._pre_push(repo, line)
            raise AssertionError(f"unknown scenario: {name}")

    def test_new_branch_with_clean_commits_passes(self) -> None:
        self.assertEqual(self._results["new_branch_clean"].returncode, 0)

    def test_new_branch_adding_a_word_is_refused(self) -> None:
        result = self._results["new_branch_bad"]
        self.assertEqual(result.returncode, 1)
        self.assertIn("a.txt:1:", result.stdout)

    def test_commit_message_is_refused(self) -> None:
        self.assertEqual(self._results["commit_msg_bad"].returncode, 1)

    def test_a_word_removed_again_later_in_the_push_passes(self) -> None:
        # The push's net change is judged, so a later commit of the same push can fix an earlier one.
        self.assertEqual(self._results["removed_later"].returncode, 0)

    def test_second_push_judges_only_new_commits(self) -> None:
        self.assertEqual(self._results["second_push"].returncode, 0)

    def test_upstream_lines_merged_in_are_not_the_push_own(self) -> None:
        self.assertEqual(self._results["upstream_merged"].returncode, 0)

    def test_a_push_no_remote_ref_bounds_is_left_to_ci(self) -> None:
        result = self._results["no_remote_ref"]
        self.assertEqual(result.returncode, 0)
        self.assertIn("no remote-tracking ref bounds this push", result.stderr)

    def test_a_branch_that_merged_its_base_many_times(self) -> None:
        ok_res, result = self._results["merged_many_times"]
        self.assertEqual(ok_res.returncode, 0)
        self.assertEqual(result.returncode, 1)
        self.assertIn("t9.txt:1:", result.stdout)
        self.assertNotIn("up", result.stdout)

    def test_delete_passes(self) -> None:
        self.assertEqual(self._results["delete_passes"].returncode, 0)


# The installed hook's push path: tests/test_cmux_next_prepush_gate.py
# (test_the_hook_refuses_a_profane_line_in_its_own_phase) pushes through this branch's pre-push hook, whose profanity
# phase runs this checker from the checks copy.


class RepositoryIsCleanTest(unittest.TestCase):
    """The checked-in tree passes its own check (the CI step runs the same command)."""

    def test_word_list_and_allowlist_load(self) -> None:
        lex = cp.Lexicon.load()
        self.assertIn(STRONG, lex.sub)
        cp.Allowlist.load()


if __name__ == "__main__":
    unittest.main()
