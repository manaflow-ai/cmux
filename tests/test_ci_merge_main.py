#!/usr/bin/env python3
"""scripts/merge-main.sh: merge the newest green main commit, then label guard failures.

The selection cases give last_green_base.py a main history in a temp git
repository and a verdict source (a dict, or a stub `gh` on PATH answering the
workflow-runs request), and check which commit it picks and what it says about
the newer ones. The merge cases run merge_main.py against a temp remote: it
must merge the green commit rather than the red tip, and a conflict must leave
the branch untouched with the paths named. The classification cases give the
temp repository its own small ci-guards.yml, break one guard on main and
another on the branch, and run the real scripts/ci/run_ci_guards.py through
merge_main.py: the first must come back inherited, the second introduced, and
a local pass stamp for the main commit must settle it without a rerun.
"""

from __future__ import annotations

import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import last_green_base  # noqa: E402
import merge_main  # noqa: E402
import merge_main_resolver  # noqa: E402
import run_ci_guards  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

GIT_ENV = {
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_AUTHOR_NAME": "Merge Main Test",
    "GIT_AUTHOR_EMAIL": "merge-main@example.invalid",
    "GIT_COMMITTER_NAME": "Merge Main Test",
    "GIT_COMMITTER_EMAIL": "merge-main@example.invalid",
}
RUN_CI_GUARDS = [sys.executable, str(ROOT / "scripts/ci/run_ci_guards.py")]

GUARDS_WORKFLOW = textwrap.dedent("""\
    name: CI guards
    on: workflow_call
    jobs:
      workflow-guard-tests:
        strategy:
          matrix:
            group: ${{ fromJSON(inputs.groups) }}
        runs-on: ubuntu-24.04
        steps:
          - name: Checkout
            uses: actions/checkout@0000000000000000000000000000000000000000
          - name: Guard alpha
            if: ${{ matrix.group == 'ci' }}
            run: python3 guards/check.py alpha
          - name: Guard beta
            if: ${{ matrix.group == 'ci' }}
            run: python3 guards/check.py beta
      workflow-guard-history:
        runs-on: ubuntu-24.04
        steps:
          - name: History noop
            run: "true"
      workflow-guard-cli-scripts:
        runs-on: ubuntu-24.04
        steps:
          - name: CLI noop
            run: "true"
      workflow-guard-source-lints:
        runs-on: ubuntu-24.04
        steps:
          - name: Lint noop
            run: "true"
    """)
CHECK_SCRIPT = textwrap.dedent("""\
    import sys
    from pathlib import Path
    name = sys.argv[1]
    value = Path("guards", name).read_text().strip()
    print(f"{name} is {value}")
    sys.exit(0 if value == "ok" else 1)
    """)


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True,
                          env={**os.environ, **GIT_ENV}).stdout.strip()


def commit(repo: Path, message: str, files: dict[str, str]) -> str:
    for path, text in files.items():
        target = repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", message)
    return git(repo, "rev-parse", "HEAD")


class TempRepoCase(unittest.TestCase):
    def setUp(self) -> None:
        self.env = mock.patch.dict(os.environ, GIT_ENV)
        self.env.start()
        self.addCleanup(self.env.stop)
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.scratch = Path(scratch.name)
        # The remote holds main; the clone is the agent's checkout on a branch.
        self.remote = self.scratch / "remote"
        self.remote.mkdir()
        git(self.remote, "init", "-q", "-b", "main")
        self.base = commit(self.remote, "base", {"README": "base\n", ".github/workflows/ci-guards.yml": GUARDS_WORKFLOW,
                                                 "guards/check.py": CHECK_SCRIPT, "guards/alpha": "ok\n",
                                                 "guards/beta": "ok\n"})
        self.repo = self.scratch / "repo"
        git(self.scratch, "clone", "-q", str(self.remote), str(self.repo))
        git(self.repo, "checkout", "-q", "-b", "feature")

    def main_commit(self, message: str, files: dict[str, str]) -> str:
        return commit(self.remote, message, files)

    def run_merge(self, verdicts: dict[str, str], **options) -> tuple[int, str]:
        opts = merge_main.Options(repo=self.repo, remote="origin", **options)
        out = io.StringIO()
        lines: list[str] = []
        with redirect_stdout(out):
            code = merge_main.merge_main(opts, source=lambda shas: {s: verdicts.get(s, "missing") for s in shas},
                                         guard_command=[*RUN_CI_GUARDS, "--root", str(self.repo)],
                                         output=lines.append, stamps=self.scratch / "stamps")
        return code, "\n".join(lines)


class VerdictTests(unittest.TestCase):
    def test_newest_run_per_commit_decides(self) -> None:
        runs = [
            {"head_sha": "a", "status": "completed", "conclusion": "failure", "created_at": "2026-09-25T10:00:00Z"},
            {"head_sha": "a", "status": "completed", "conclusion": "success", "created_at": "2026-09-25T11:00:00Z"},
            {"head_sha": "b", "status": "in_progress", "conclusion": None, "created_at": "2026-09-25T11:00:00Z"},
            {"head_sha": "c", "status": "completed", "conclusion": "timed_out", "created_at": "2026-09-25T11:00:00Z"},
            {"head_sha": "d", "status": "completed", "conclusion": "cancelled", "created_at": "2026-09-25T11:00:00Z"},
            # A fork's pull request from its own `main` is not a verdict on main.
            {"head_sha": "e", "event": "pull_request", "status": "completed", "conclusion": "success",
             "created_at": "2026-09-25T12:00:00Z"},
        ]
        self.assertEqual(
            last_green_base.verdicts_from_runs(runs, ["a", "b", "c", "d", "e"]),
            {"a": "success", "b": "pending", "c": "failure", "d": "missing", "e": "missing"},
        )

    def test_choose_skips_newer_commits_until_green(self) -> None:
        selection = last_green_base.choose(
            ["tip", "mid", "old", "older"], {"tip": "pending", "mid": "failure", "old": "success"}, "tip")
        self.assertEqual(selection.chosen, "old")
        self.assertEqual(selection.skipped, [("tip", "pending"), ("mid", "failure")])
        lines = last_green_base.describe(selection)
        self.assertIn("skipping 2 newer commit(s) (1 failure, 1 pending)", lines[0])

    def test_no_green_commit_chooses_nothing(self) -> None:
        selection = last_green_base.choose(["tip", "mid"], {"tip": "failure"}, "tip")
        self.assertIsNone(selection.chosen)
        self.assertEqual(selection.skipped, [("tip", "failure"), ("mid", "missing")])


class SelectionTests(TempRepoCase):
    def test_candidates_are_first_parent_commits_the_branch_lacks(self) -> None:
        first = self.main_commit("one", {"README": "one\n"})
        git(self.repo, "fetch", "-q", "origin")
        git(self.repo, "merge", "-q", "--no-edit", "origin/main")
        second = self.main_commit("two", {"README": "two\n"})
        third = self.main_commit("three", {"README": "three\n"})
        git(self.repo, "fetch", "-q", "origin")
        seen: list[list[str]] = []

        def source(shas: list[str]) -> dict[str, str]:
            seen.append(shas)
            return {third: "failure", second: "success"}

        selection = last_green_base.select(self.repo, "origin/main", source)
        self.assertEqual(seen, [[third, second]], "commits already merged are not candidates")
        self.assertNotIn(first, seen[0])
        self.assertEqual(selection.chosen, second)
        self.assertEqual(selection.skipped, [(third, "failure")])

    def test_up_to_date_branch_needs_no_verdicts(self) -> None:
        git(self.repo, "fetch", "-q", "origin")
        selection = last_green_base.select(self.repo, "origin/main", lambda shas: self.fail("no GitHub read"))
        self.assertTrue(selection.up_to_date)

    def test_github_source_reads_one_workflow_runs_page(self) -> None:
        tip = self.main_commit("tip", {"README": "tip\n"})
        git(self.repo, "fetch", "-q", "origin")
        bin_dir = self.scratch / "bin"
        bin_dir.mkdir()
        calls = self.scratch / "gh-calls"
        runs = {"workflow_runs": [
            {"head_sha": tip, "status": "completed", "conclusion": "failure", "created_at": "2026-09-25T12:00:00Z"},
            {"head_sha": self.base, "status": "completed", "conclusion": "success", "created_at": "2026-09-25T11:00:00Z"},
        ]}
        gh = bin_dir / "gh"
        gh.write_text(f"#!/bin/sh\necho \"$*\" >> {calls}\ncat <<'JSON'\n{json.dumps(runs)}\nJSON\n")
        gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
        with mock.patch.dict(os.environ, {"PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}):
            code = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/last_green_base.py"), "--repo", str(self.repo),
                 "--ref", "origin/main", "--head", self.base + "~0", "--json"],
                capture_output=True, text=True,
            )
        # The branch holds base already, so tip is the only candidate and it is red.
        self.assertEqual(code.returncode, 1, code.stderr)
        self.assertEqual(json.loads(code.stdout)["skipped"], [{"sha": tip, "verdict": "failure"}])
        logged = calls.read_text().splitlines()
        self.assertEqual(len(logged), 1, "one request for every candidate")
        self.assertIn("actions/workflows/ci-fast-guards.yml/runs?branch=main&event=push", logged[0])


class MergeTests(TempRepoCase):
    def test_merges_the_last_green_commit_not_the_red_tip(self) -> None:
        commit(self.repo, "branch work", {"feature.txt": "feature\n"})
        green = self.main_commit("green", {"green.txt": "green\n"})
        red = self.main_commit("red", {"red.txt": "red\n"})
        code, output = self.run_merge({red: "failure", green: "success"}, guards=False)
        self.assertEqual(code, 0, output)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD^2"), green)
        self.assertTrue((self.repo / "green.txt").exists())
        self.assertFalse((self.repo / "red.txt").exists())
        self.assertIn(f"skipping 1 newer commit(s) (1 failure)", output)
        self.assertIn(red[:11], output)
        self.assertIn("Merge main", git(self.repo, "log", "-1", "--format=%s"))

    def test_the_repos_own_hooks_run_on_the_merge_commit(self) -> None:
        # 2026-11-15: the resolver ran git with `-c core.hooksPath=/dev/null` and `commit --no-verify`; the lane git
        # guard refuses both as a hook bypass, so `merge-main.sh --remote origin` failed there.
        self.assertFalse([arg for arg in merge_main_resolver.GIT if "hookspath" in arg.lower()])
        hooks = self.scratch / "hooks"
        hooks.mkdir()
        ran = self.scratch / "pre-commit-ran"
        hook = hooks / "pre-commit"
        hook.write_text(f"#!/bin/sh\ntouch '{ran}'\n")
        hook.chmod(hook.stat().st_mode | stat.S_IXUSR)
        git(self.repo, "config", "core.hooksPath", str(hooks))
        commit(self.repo, "branch work", {"feature.txt": "feature\n"})
        ran.unlink()
        green = self.main_commit("green", {"green.txt": "green\n"})
        code, output = self.run_merge({green: "success"}, guards=False)
        self.assertEqual(code, 0, output)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD^2"), green)
        self.assertTrue(ran.exists(), "the pre-commit hook did not run on the merge commit")

    def test_a_feat_cmux_next_pr_merges_feat_cmux_next_not_main(self) -> None:
        # 2026-10-29: merge-main.sh could merge only main, so a pull request into feat-cmux-next (#27454) was
        # brought current with a raw `git merge origin/feat-cmux-next`. feat-cmux-next pushes run no CI fast
        # guards and its base reds never hold a merge, so --base feat-cmux-next merges that branch's tip
        # without reading any verdict.
        git(self.remote, "checkout", "-q", "-b", "feat-cmux-next")
        feat = commit(self.remote, "feat work", {"feat.txt": "feat\n"})
        git(self.remote, "checkout", "-q", "main")
        on_main = self.main_commit("main only", {"main.txt": "main\n"})
        commit(self.repo, "branch work", {"feature.txt": "feature\n"})

        def no_verdicts(shas: list[str]) -> dict[str, str]:
            raise AssertionError(f"a feat-cmux-next merge read guard verdicts for {shas}")
        opts = merge_main.Options(repo=self.repo, remote="origin", guards=False, base="feat-cmux-next")
        lines: list[str] = []
        code = merge_main.merge_main(opts, source=no_verdicts, output=lines.append, stamps=self.scratch / "stamps")
        output = "\n".join(lines)
        self.assertEqual(code, 0, output)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD^2"), feat)
        self.assertTrue((self.repo / "feat.txt").exists())
        self.assertFalse((self.repo / "main.txt").exists(), "main must not come with a feat-cmux-next merge")
        self.assertNotEqual(git(self.repo, "rev-parse", "HEAD^2"), on_main)
        self.assertIn("Merge feat-cmux-next", git(self.repo, "log", "-1", "--format=%s"))
        # Run again: already current, nothing merged.
        head = git(self.repo, "rev-parse", "HEAD")
        lines.clear()
        self.assertEqual(merge_main.merge_main(opts, source=no_verdicts, output=lines.append), 0)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)
        self.assertIn("already contains feat-cmux-next's tip", "\n".join(lines))

    def test_a_feat_cmux_next_merge_never_reports_mains_guards_passed(self) -> None:
        # Review of #27543: the tip of a base with no CI fast guards verdict must read as "missing", or the guard
        # report says "main's CI fast guards passed on that commit" about a feat-cmux-next commit.
        git(self.remote, "checkout", "-q", "-b", "feat-cmux-next")
        feat = commit(self.remote, "feat work", {"feat.txt": "feat\n"})
        git(self.remote, "checkout", "-q", "main")
        seen = []
        with mock.patch.object(merge_main.merge_main_resolver, "merge_and_resolve",
                               lambda *a, **k: mock.Mock(status="merged", head_after=feat, resolved=[], blocking=[])), \
                mock.patch.object(merge_main, "run_guards", lambda *a, **k: mock.Mock(failures=[], introduced=False,
                                                                                         complete=True)), \
                mock.patch.object(merge_main, "classify", lambda *a, **k: None), \
                mock.patch.object(merge_main, "guard_report", lambda run, base, verdict: seen.append(verdict) or []):
            opts = merge_main.Options(repo=self.repo, remote="origin", base="feat-cmux-next")
            self.assertEqual(merge_main.merge_main(opts, source=lambda shas: {}, guard_command=["true"],
                                                   output=lambda line: None), 0)
        self.assertEqual(seen, ["missing"])

    def test_the_default_base_stays_main(self) -> None:
        self.assertEqual(merge_main.Options(repo=self.repo).base, "main")
        seen = []
        with mock.patch.object(merge_main, "merge_main", lambda options: seen.append(options) or 0):
            self.assertEqual(merge_main.main(["--repo", str(self.repo)]), 0)
            self.assertEqual(merge_main.main(["--repo", str(self.repo), "--base", "feat-cmux-next"]), 0)
        self.assertEqual([o.base for o in seen], ["main", "feat-cmux-next"])

    def test_tip_flag_merges_the_red_tip(self) -> None:
        self.main_commit("green", {"green.txt": "green\n"})
        red = self.main_commit("red", {"red.txt": "red\n"})
        code, output = self.run_merge({red: "failure"}, guards=False, tip=True)
        self.assertEqual(code, 0, output)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD^2"), red)

    def test_no_green_commit_merges_nothing(self) -> None:
        red = self.main_commit("red", {"red.txt": "red\n"})
        head = git(self.repo, "rev-parse", "HEAD")
        code, output = self.run_merge({red: "pending"}, guards=False)
        self.assertEqual(code, 1)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)
        self.assertIn("--tip", output)

    def test_dry_run_changes_nothing(self) -> None:
        green = self.main_commit("green", {"green.txt": "green\n"})
        head = git(self.repo, "rev-parse", "HEAD")
        code, output = self.run_merge({green: "success"}, dry_run=True)
        self.assertEqual(code, 0)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)
        self.assertIn(f"would merge {green[:11]}", output)

    def test_conflict_aborts_and_names_the_paths(self) -> None:
        commit(self.repo, "branch readme", {"README": "branch\n"})
        green = self.main_commit("main readme", {"README": "main\n"})
        head = git(self.repo, "rev-parse", "HEAD")
        code, output = self.run_merge({green: "success"})
        self.assertEqual(code, 1)
        self.assertIn("README: both sides changed it", output)
        self.assertIn(f"git merge {green}", output)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)
        self.assertEqual(git(self.repo, "status", "--porcelain"), "")

    def test_an_interrupt_mid_merge_leaves_no_half_merge(self) -> None:
        commit(self.repo, "branch readme", {"README": "branch\n"})
        green = self.main_commit("main readme", {"README": "main\n"})
        head = git(self.repo, "rev-parse", "HEAD")
        with mock.patch.object(merge_main.merge_main_resolver.Repo, "unmerged", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.run_merge({green: "success"})
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)
        self.assertEqual(git(self.repo, "status", "--porcelain"), "")
        self.assertFalse((self.repo / ".git/MERGE_HEAD").exists())


class LocalResolverTests(TempRepoCase):
    def seed(self, path: str, text: str) -> None:
        self.main_commit("shared base", {path: text})
        git(self.repo, "fetch", "-q", "origin", "main")
        git(self.repo, "merge", "--ff-only", "origin/main")

    @staticmethod
    def catalog(**strings: str) -> str:
        return json.dumps({"sourceLanguage": "en", "strings": {
            key: {"localizations": {"en": {"stringUnit": {
                "state": "translated", "value": value}}}}
            for key, value in strings.items()
        }, "version": "1.0"}, indent=2) + "\n"

    def test_catalog_additions_merge_by_key(self) -> None:
        path = "Resources/Test.xcstrings"
        self.seed(path, self.catalog(base="base"))
        commit(self.repo, "branch key", {path: self.catalog(base="base", branch="branch")})
        green = self.main_commit("main key", {path: self.catalog(base="base", main="main")})
        code, output = self.run_merge({green: "success"})
        self.assertEqual(code, 0, output)
        self.assertEqual(set(json.loads((self.repo / path).read_text())["strings"]),
                         {"base", "main", "branch"})
        self.assertIn("xcstrings key-level union", output)

    def test_catalog_same_key_conflict_aborts_cleanly(self) -> None:
        path = "Resources/Test.xcstrings"
        self.seed(path, self.catalog(base="base"))
        before = commit(self.repo, "branch key", {path: self.catalog(base="branch")})
        green = self.main_commit("main key", {path: self.catalog(base="main")})
        code, output = self.run_merge({green: "success"})
        self.assertEqual(code, 1, output)
        self.assertIn("same key changed on both sides", output)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), before)
        self.assertEqual(git(self.repo, "status", "--porcelain"), "")


    def test_former_web_bundles_stay_out_of_a_tree_that_builds_them(self) -> None:
        """cx-vn5: the cmux-next web bundles are build output. Main still commits the
        webviews app; a sync into feat-cmux-next keeps it deleted, new files included."""
        chunk = "Resources/markdown-viewer/webviews-app/chunks/vendor.mjs"
        self.seed(chunk, "base chunk\n")
        git(self.repo, "rm", "-q", chunk)
        commit(self.repo, "build output", {
            "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane/GENERATED.md": "placeholder\n"})
        green = self.main_commit("main rebuilds the app", {
            chunk: "main chunk\n", "Resources/markdown-viewer/webviews-app/chunks/new.mjs": "new\n",
            "main.txt": "main\n"})
        code, output = self.run_merge({green: "success"})
        self.assertEqual(code, 0, output)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD^2"), green)
        self.assertEqual(git(self.repo, "ls-files", "--", "Resources/markdown-viewer/webviews-app"), "")
        self.assertEqual(git(self.repo, "ls-files", "--", "main.txt"), "main.txt")
        self.assertIn("web bundle build output since cx-vn5: 2 file(s) kept out of the index", output)

    def test_a_tree_that_commits_the_bundles_still_stops_on_their_conflicts(self) -> None:
        chunk = "Resources/markdown-viewer/webviews-app/chunks/vendor.mjs"
        self.seed(chunk, "base chunk\n")
        git(self.repo, "rm", "-q", chunk)
        before = commit(self.repo, "delete the chunk", {"feature.txt": "feature\n"})
        green = self.main_commit("main chunk", {chunk: "main chunk\n"})
        code, output = self.run_merge({green: "success"})
        self.assertEqual(code, 1, output)
        self.assertIn("deleted on one side and changed on the other", output)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), before)


class ClassificationTests(TempRepoCase):
    def test_inherited_and_introduced_failures_are_told_apart(self) -> None:
        # Main breaks alpha (say CI passed it on Linux, so its verdict is green);
        # the branch breaks beta. After the merge both fail locally.
        broken_main = self.main_commit("main breaks alpha", {"guards/alpha": "bad\n"})
        commit(self.repo, "branch breaks beta", {"guards/beta": "bad\n"})
        code, output = self.run_merge({broken_main: "success"})
        self.assertEqual(code, 0, "guard failures never fail the merge")
        self.assertIn(f"inherited from main {broken_main[:11]}: workflow-guard-tests / ci: Guard alpha", output)
        self.assertIn("introduced by this branch: workflow-guard-tests / ci: Guard beta", output)
        self.assertIn("next: fix the failure(s) this branch introduced", output)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD^2"), broken_main)
        self.assertEqual(git(self.repo, "worktree", "list").count("\n"), 0, "the base worktree is removed")

    def test_strict_exits_nonzero_only_for_introduced_failures(self) -> None:
        broken_main = self.main_commit("main breaks alpha", {"guards/alpha": "bad\n"})
        code, output = self.run_merge({broken_main: "success"}, strict=True)
        self.assertEqual(code, 0, output)
        self.assertIn("nothing to fix on this branch", output)
        git(self.repo, "reset", "-q", "--hard", "HEAD^1")
        commit(self.repo, "branch breaks beta", {"guards/beta": "bad\n"})
        code, output = self.run_merge({broken_main: "success"}, strict=True)
        self.assertEqual(code, 3, output)

    def test_a_pass_stamp_on_main_settles_it_without_a_rerun(self) -> None:
        green = self.main_commit("green", {"green.txt": "green\n"})
        commit(self.repo, "branch breaks beta", {"guards/beta": "bad\n"})
        git(self.repo, "fetch", "-q", "origin")
        stamps = self.scratch / "stamps"
        stamps.mkdir()
        (stamps / green).write_text(json.dumps({"sha": green, "groups": ["ci"], "platform": sys.platform,
                                                "skipped_steps": []}))
        failure = merge_main.GuardFailure(unit="workflow-guard-tests / ci", job="workflow-guard-tests",
                                          group="ci", name="Guard beta", output_tail="")
        merge_main.classify(self.repo, [failure], green, ["false"], stamps)
        self.assertEqual(failure.origin, "introduced")
        self.assertIn("pass stamp", failure.why)
        # A stamp for a narrower set of groups does not cover another group.
        other = merge_main.GuardFailure(unit="workflow-guard-tests / preflight", job="workflow-guard-tests",
                                        group="preflight", name="Guard beta", output_tail="")
        self.assertFalse(merge_main.stamp_covers(stamps, green, "no-tree", {"preflight"}, {"Guard beta"}))
        merge_main.classify(self.repo, [other], green, [*RUN_CI_GUARDS], stamps)
        self.assertNotIn("pass stamp", other.why)

    def test_a_stamp_from_another_platform_or_that_skipped_the_step_does_not_settle_it(self) -> None:
        stamps = self.scratch / "stamps"
        stamps.mkdir()
        (stamps / self.base).write_text(json.dumps({"groups": ["ci"], "platform": "not-" + sys.platform,
                                                    "skipped_steps": []}))
        self.assertFalse(merge_main.stamp_covers(stamps, self.base, "t", {"ci"}, {"Guard beta"}))
        (stamps / self.base).write_text(json.dumps({"groups": ["ci"], "platform": sys.platform,
                                                    "skipped_steps": ["Guard beta"]}))
        self.assertFalse(merge_main.stamp_covers(stamps, self.base, "t", {"ci"}, {"Guard beta"}))
        self.assertTrue(merge_main.stamp_covers(stamps, self.base, "t", {"ci"}, {"Guard alpha"}))

    def test_a_step_main_never_reached_is_unknown_not_introduced(self) -> None:
        # main's plan holds both steps of a stateful group; setup failed there,
        # so the lint result after it (or its absence) says nothing.
        results = {
            "units": [{"label": "j / a", "stateful": True}],
            "planned": [{"unit": "j / a", "name": "Setup"}, {"unit": "j / a", "name": "Lint"},
                        {"unit": "j / a", "name": "Later"}],
            "steps": [{"unit": "j / a", "name": "Setup", "status": "fail"},
                      {"unit": "j / a", "name": "Lint", "status": "fail"}],
        }
        statuses, planned = merge_main.base_statuses(results)
        self.assertEqual(statuses[("j / a", "Lint")], "tainted")
        failures = [merge_main.GuardFailure(unit="j / a", job="j", group="a", name=name, output_tail="")
                    for name in ("Lint", "Later", "New")]
        with mock.patch.object(merge_main, "rerun_on_base", return_value=results):
            merge_main.classify(self.repo, failures, self.base, ["false"], self.scratch / "no-stamps")
        self.assertEqual([item.origin for item in failures], ["unknown", "unknown", "introduced"])
        self.assertIn("earlier step", failures[0].why)
        self.assertIn("not reached", failures[1].why)
        self.assertIn("no such step", failures[2].why)

    def test_a_git_error_while_comparing_leaves_failures_unknown(self) -> None:
        failure = merge_main.GuardFailure(unit="u", job="j", group="ci", name="Guard beta", output_tail="")
        merge_main.classify(self.repo, [failure], "0" * 40, ["false"], self.scratch / "no-stamps")
        self.assertEqual(failure.origin, "unknown")
        self.assertIn("could not rerun", failure.why)

    def test_a_guard_run_without_results_is_not_a_pass(self) -> None:
        self.main_commit("main breaks alpha", {"guards/alpha": "bad\n"})
        git(self.repo, "fetch", "-q", "origin")
        tip = git(self.repo, "rev-parse", "origin/main")
        opts = merge_main.Options(repo=self.repo, remote="origin", strict=True)
        lines: list[str] = []
        code = merge_main.merge_main(opts, source=lambda shas: {s: "success" for s in shas},
                                     guard_command=[sys.executable, "-c", "raise SystemExit(2)"],
                                     output=lines.append, stamps=self.scratch / "stamps")
        output = "\n".join(lines)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD^2"), tip)
        self.assertIn("did not run to completion (exit 2)", output)
        self.assertNotIn("passed on the merge", output)
        self.assertEqual(code, 2, "--strict does not pass a guard run that never reported")

    def test_step_selection_keeps_stateful_groups_whole(self) -> None:
        setup = run_ci_guards.Step(name="Init submodule", run="git submodule update --init x", env={},
                                   working_directory=None)
        lint = run_ci_guards.Step(name="Lint", run="python3 lint.py", env={}, working_directory=None)
        other = run_ci_guards.Step(name="Other", run="python3 other.py", env={}, working_directory=None)
        stateful = run_ci_guards.Unit(job="j", group="a", steps=[setup, lint])
        plain = run_ci_guards.Unit(job="j", group="b", steps=[lint, other])
        selected = run_ci_guards.select_steps([stateful, plain], {"Lint"})
        self.assertEqual([step.name for step in selected[0].steps], ["Init submodule", "Lint"])
        self.assertEqual([step.name for step in selected[1].steps], ["Lint"])


class RemoteTests(unittest.TestCase):
    def test_detects_the_cmux_remote_by_url(self) -> None:
        with tempfile.TemporaryDirectory() as scratch, mock.patch.dict(os.environ, GIT_ENV):
            repo = Path(scratch)
            git(repo, "init", "-q")
            git(repo, "remote", "add", "origin", "git@github.com:someone/cmux.git")
            git(repo, "remote", "add", "upstream", "https://github.com/manaflow-ai/cmux.git")
            git(repo, "remote", "add", "mf", "git@github.com:manaflow-ai/cmux.git")
            self.assertEqual(merge_main.cmux_remote(repo), "mf")
            git(repo, "remote", "set-url", "origin", "https://github.com/manaflow-ai/cmux")
            self.assertEqual(merge_main.cmux_remote(repo), "origin")

    def test_detects_a_partial_clone_remote(self) -> None:
        # 2026-11-15 a fleet host: a blobless clone's `git remote -v` prints "origin URL (fetch) [blob:none]", four
        # words, and the old parser skipped that line: "no git remote points at github.com/manaflow-ai/cmux".
        with tempfile.TemporaryDirectory() as scratch, mock.patch.dict(os.environ, GIT_ENV):
            repo = Path(scratch)
            git(repo, "init", "-q")
            git(repo, "remote", "add", "origin", "https://github.com/manaflow-ai/cmux.git")
            git(repo, "config", "remote.origin.promisor", "true")
            git(repo, "config", "remote.origin.partialclonefilter", "blob:none")
            self.assertIn("[blob:none]", git(repo, "remote", "-v"))
            self.assertEqual(merge_main.cmux_remote(repo), "origin")


class DefaultBaseTests(TempRepoCase):
    """run_ci_guards.default_base picks the nearest merge-base, so a feat-cmux-next head is judged
    against feat-cmux-next rather than the whole branch since main (a false "112 new spinners")."""

    def default_base(self, head: str) -> str:
        with mock.patch.object(run_ci_guards, "ROOT", self.repo), \
                mock.patch.dict(os.environ, {"CMUX_GUARDS_BASE_SHA": ""}):
            return run_ci_guards.default_base(head)

    def test_feat_head_compares_to_feat_not_main(self) -> None:
        git(self.remote, "checkout", "-q", "-b", "feat-cmux-next")
        for n in range(3):
            feat_tip = commit(self.remote, f"feat {n}", {f"feat{n}": "x\n"})
        git(self.remote, "checkout", "-q", "main")
        git(self.repo, "fetch", "-q", "origin")
        git(self.repo, "checkout", "-q", "-b", "lane", "origin/feat-cmux-next")
        head = commit(self.repo, "lane change", {"lane": "x\n"})
        self.assertEqual(self.default_base(head), feat_tip)

    def test_main_head_still_compares_to_main(self) -> None:
        git(self.remote, "checkout", "-q", "-b", "feat-cmux-next")
        commit(self.remote, "feat only", {"feat": "x\n"})
        git(self.remote, "checkout", "-q", "main")
        git(self.repo, "fetch", "-q", "origin")
        head = commit(self.repo, "feature change", {"feature": "x\n"})
        self.assertEqual(self.default_base(head), self.base)

    def test_explicit_base_wins(self) -> None:
        head = commit(self.repo, "feature change", {"feature": "x\n"})
        with mock.patch.dict(os.environ, {"CMUX_GUARDS_BASE_SHA": "abc123"}):
            self.assertEqual(run_ci_guards.default_base(head), "abc123")


if __name__ == "__main__":
    unittest.main()
