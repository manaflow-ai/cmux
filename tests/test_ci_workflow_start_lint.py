#!/usr/bin/env python3
"""scripts/ci/workflow_start_lint.py: only a finding the change adds fails, matched without positions.

The end-to-end case (cmux#55346's duplicate `continue-on-error`) runs when an actionlint binary is on PATH or in
$ACTIONLINT; the job in cmux-next-guards.yml installs one and passes it.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import workflow_start_lint as lint  # noqa: E402


def finding(path: str, line: int, kind: str, message: str) -> dict:
    return {"filepath": path, "line": line, "column": 9, "kind": kind, "message": message}


DUP = 'key "continue-on-error" is duplicated in element of "steps" section. previously defined at line:{},col:9'

# cmux#55346 at fed30dba, the step it doubled (cmux-next-size-budget.yml)
BROKEN = """\
name: size
on:
  workflow_call:
jobs:
  budget:
    runs-on: ubuntu-24.04
    steps:
      - name: Cache Bun package cache
        continue-on-error: true
        timeout-minutes: 3
        continue-on-error: true
        run: echo hi
"""
FIXED = BROKEN.replace("        continue-on-error: true\n        run:", "        run:")


class NewFindings(unittest.TestCase):
    def test_a_finding_already_on_the_base_never_fails(self) -> None:
        base = [finding("a.yml", 10, "expression", "property x is not defined")]
        head = [finding("a.yml", 14, "expression", "property x is not defined")]
        self.assertEqual(lint.new_findings(head, base), [])

    def test_a_moved_duplicate_key_matches_its_base_twin(self) -> None:
        base = [finding("a.yml", 275, "syntax-check", DUP.format(272))]
        head = [finding("a.yml", 301, "syntax-check", DUP.format(298))]
        self.assertEqual(lint.new_findings(head, base), [])

    def test_a_second_copy_of_a_base_finding_is_new(self) -> None:
        base = [finding("a.yml", 1, "expression", "m")]
        head = [finding("a.yml", 1, "expression", "m"), finding("a.yml", 9, "expression", "m")]
        self.assertEqual([f["line"] for f in lint.new_findings(head, base)], [9])

    def test_the_55346_duplicate_key_is_new_against_a_clean_base(self) -> None:
        head = [finding("cmux-next-size-budget.yml", 275, "syntax-check", DUP.format(272))]
        self.assertEqual(lint.new_findings(head, []), head)

    def test_the_annotation_names_the_file_and_line(self) -> None:
        text = lint.annotate(finding(".github/workflows/x.yml", 7, "syntax-check", "bad\nkey"))
        self.assertTrue(text.startswith("::error file=.github/workflows/x.yml,line=7,col=9,"))
        self.assertIn("bad%0Akey", text)


class Scope(unittest.TestCase):
    """The workflows a change reaches: cmux#78407's router run timed out linting all 348 (2026-12-09)."""

    def tree(self, files: dict[str, str]) -> Path:
        root = Path(tempfile.mkdtemp(prefix="workflow-start-lint-scope-"))
        self.addCleanup(shutil.rmtree, root, True)
        for rel, text in files.items():
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(text)
        return root

    def test_a_changed_workflow_and_its_callers_only(self) -> None:
        head = self.tree({
            ".github/workflows/pr-router.yml": "jobs:\n  a:\n    uses: ./.github/workflows/cmux-next.yml\n",
            ".github/workflows/cmux-next.yml": "on: workflow_call\n",
            ".github/workflows/ci.yml": "on: push\n",
            ".github/workflows/nightly.yml": "on: schedule\n",
        })
        changed = [".github/live-runner-labels.txt", ".github/workflows/ci.yml", ".github/workflows/cmux-next.yml"]
        self.assertEqual(lint.scope(changed, [head]), [
            ".github/workflows/ci.yml", ".github/workflows/cmux-next.yml", ".github/workflows/pr-router.yml"])

    def test_a_caller_only_in_the_base_is_linted_too(self) -> None:
        head = self.tree({".github/workflows/callee.yml": "on: workflow_call\n"})
        base = self.tree({".github/workflows/old.yml": "jobs:\n  a:\n    uses: ./.github/workflows/callee.yml\n"})
        self.assertEqual(lint.scope([".github/workflows/callee.yml"], [head, base]),
                         [".github/workflows/callee.yml", ".github/workflows/old.yml"])

    def test_changed_caller_paths_make_head_only_scope_equivalent(self):
        callee = ".github/workflows/callee.yml"
        unchanged = ".github/workflows/unchanged.yml"
        modified = ".github/workflows/modified.yml"
        deleted = ".github/workflows/deleted caller.yml"
        call = "jobs:\n  a:\n    uses: ./.github/workflows/callee.yml\n"
        head = self.tree({callee: "on: workflow_call\n", unchanged: call, modified: "on: push\n"})
        base = self.tree({callee: "on: workflow_call\n", unchanged: call, modified: call, deleted: call})
        changed = [callee, modified, deleted]
        self.assertEqual(lint.scope(changed, [head]), lint.scope(changed, [head, base]))
        self.assertEqual(lint.scope(changed, [head]), sorted([callee, unchanged, modified, deleted]))

    def test_the_lint_config_or_a_local_action_reaches_every_workflow(self) -> None:
        self.assertIsNone(lint.scope([".github/actionlint.yaml"], []))
        self.assertIsNone(lint.scope([".github/actions/r2-cache/action.yml", ".github/workflows/a.yml"], []))

    def test_no_workflow_changed_lints_nothing(self) -> None:
        self.assertEqual(lint.scope([".github/live-runner-labels.txt", ".github/workflows/sub/x.yml"], []), [])


class LintWork(unittest.TestCase):
    def test_unrelated_github_change_needs_neither_archive_nor_lint(self):
        from unittest.mock import patch

        with patch.object(lint, "changed_paths", return_value=[".github/README.md"]), \
             patch.object(lint, "base_tree") as archive, patch.object(lint, "findings") as findings:
            self.assertEqual(lint.main(["--actionlint", "fake"]), 0)
            archive.assert_not_called()
            findings.assert_not_called()

    def test_clean_head_needs_no_base_lint_even_in_all_mode(self):
        from unittest.mock import patch

        for args in ([], ["--all"]):
            with self.subTest(args=args), \
                 patch.object(lint, "changed_paths", return_value=[".github/workflows/a.yml"]), \
                 patch.object(lint, "head_scope_complete", return_value=True), \
                 patch.object(lint, "base_tree", return_value=True) as archive, \
                 patch.object(lint, "findings", return_value=[]) as findings:
                self.assertEqual(lint.main(["--actionlint", "fake", *args]), 0)
                archive.assert_not_called()
                findings.assert_called_once()
                self.assertEqual(findings.call_args.args[1], lint.ROOT)

    def test_incomplete_head_scope_reads_both_trees_before_lint(self):
        from unittest.mock import patch

        calls = []
        with patch.object(lint, "changed_paths", return_value=[".github/workflows/a.yml"]), \
             patch.object(lint, "head_scope_complete", return_value=False), \
             patch.object(lint, "base_tree", side_effect=lambda *a: calls.append("archive") or True), \
             patch.object(lint, "findings", side_effect=lambda *a: calls.append("lint") or []):
            self.assertEqual(lint.main(["--actionlint", "fake"]), 0)
            self.assertEqual(calls, ["archive", "lint"])

    def test_base_tree_excludes_unrelated_github_dirs_and_untouched_workflows(self):
        root = Path(tempfile.mkdtemp(prefix="workflow-start-lint-basetree-"))
        self.addCleanup(shutil.rmtree, root, True)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        subprocess.run(["git", "init", "-q"], cwd=root, check=True, env=env)
        for rel, body in {
            ".github/workflows/target.yml": "name: t\non: push\njobs: {}\n",
            ".github/workflows/other.yml": "name: o\non: push\njobs: {}\n",
            ".github/workflows/caller.yml": "name: c\non: push\njobs:\n  j:\n    uses: ./.github/workflows/other.yml\n",
            ".github/actions/act/action.yml": "name: a\n",
            ".github/actionlint.yaml": "self-hosted-runner: {}\n",
            ".github/nightly-step-coverage.d/huge.json": "{}\n",
            ".github/chrome-layer-gallery/img.png": "png\n",
        }.items():
            f = root / rel
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(body, encoding="utf-8")
        subprocess.run(["git", "add", "-A"], cwd=root, check=True, env=env)
        subprocess.run(["git", "commit", "-q", "-m", "base"], cwd=root, check=True, env=env)
        (root / ".github/workflows/target.yml").write_text("name: t2\non: push\njobs: {}\n", encoding="utf-8")
        subprocess.run(["git", "add", "-A"], cwd=root, check=True, env=env)
        subprocess.run(["git", "commit", "-q", "-m", "head"], cwd=root, check=True, env=env)

        from unittest.mock import patch
        with patch.object(lint, "ROOT", root):
            # Target calls no local reusable workflow: only target.yml + actions + actionlint.yaml are archived.
            into1 = Path(tempfile.mkdtemp(prefix="workflow-start-lint-out1-"))
            self.addCleanup(shutil.rmtree, into1, True)
            self.assertTrue(lint.base_tree("HEAD^1", into1, [".github/workflows/target.yml"]))
            self.assertTrue((into1 / ".github/workflows/target.yml").is_file())
            self.assertTrue((into1 / ".github/actions/act/action.yml").is_file())
            self.assertTrue((into1 / ".github/actionlint.yaml").is_file())
            self.assertFalse((into1 / ".github/workflows/other.yml").exists())
            self.assertFalse((into1 / ".github/nightly-step-coverage.d").exists())
            self.assertFalse((into1 / ".github/chrome-layer-gallery").exists())

            # Caller references ./.github/workflows/: all workflows archived, still excluding unrelated dirs.
            into2 = Path(tempfile.mkdtemp(prefix="workflow-start-lint-out2-"))
            self.addCleanup(shutil.rmtree, into2, True)
            self.assertTrue(lint.base_tree("HEAD^1", into2, [".github/workflows/caller.yml"]))
            self.assertTrue((into2 / ".github/workflows/caller.yml").is_file())
            self.assertTrue((into2 / ".github/workflows/other.yml").is_file())
            self.assertFalse((into2 / ".github/nightly-step-coverage.d").exists())

    def test_dirty_head_still_compares_base_multiplicity(self):
        from unittest.mock import patch

        old = finding(".github/workflows/a.yml", 1, "expression", "m")
        new = finding(".github/workflows/a.yml", 2, "expression", "m")
        for head, base, expected in (([old], [old], 0), ([old, new], [old], 1), ([new], [], 1)):
            with self.subTest(head=head, base=base), \
                 patch.object(lint, "changed_paths", return_value=[".github/workflows/a.yml"]), \
                 patch.object(lint, "head_scope_complete", return_value=True), \
                 patch.object(lint, "base_tree", return_value=True) as archive, \
                 patch.object(lint, "findings", side_effect=[head, base]) as findings:
                self.assertEqual(lint.main(["--actionlint", "fake"]), expected)
                archive.assert_called_once()
                self.assertEqual(findings.call_count, 2)
                self.assertNotEqual(findings.call_args_list[0].args[1], findings.call_args_list[1].args[1])


def actionlint() -> str | None:
    return os.environ.get("ACTIONLINT") or shutil.which("actionlint")


@unittest.skipUnless(actionlint(), "no actionlint binary (set ACTIONLINT)")
class EndToEnd(unittest.TestCase):
    def repo(self, base: str, head: str) -> Path:
        root = Path(tempfile.mkdtemp(prefix="workflow-start-lint-test-"))
        self.addCleanup(shutil.rmtree, root, True)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        (root / "scripts" / "ci").mkdir(parents=True)
        # workflow_start_lint.py imports ci_process_tree from its own directory.
        for name in ("workflow_start_lint.py", "ci_process_tree.py"):
            shutil.copy(ROOT / "scripts" / "ci" / name, root / "scripts" / "ci")
        (root / ".github" / "workflows").mkdir(parents=True)
        wf = root / ".github" / "workflows" / "size.yml"
        subprocess.run(["git", "init", "-q"], cwd=root, check=True, env=env)
        for text in (base, head):
            wf.write_text(text)
            subprocess.run(["git", "add", "-A"], cwd=root, check=True, env=env)
            subprocess.run(["git", "commit", "-q", "-m", "c"], cwd=root, check=True, env=env)
        return root

    def run_lint(self, root: Path) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, "-I", "scripts/ci/workflow_start_lint.py", "--actionlint", actionlint()],
                              cwd=root, capture_output=True, text=True, timeout=120)

    def test_the_change_that_doubles_the_key_fails(self) -> None:
        proc = self.run_lint(self.repo(FIXED, BROKEN))
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn('"continue-on-error" is duplicated', proc.stdout)

    def test_a_head_that_only_carries_the_base_finding_passes(self) -> None:
        proc = self.run_lint(self.repo(BROKEN, BROKEN + "# a comment\n"))
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

    def test_the_fix_passes(self) -> None:
        proc = self.run_lint(self.repo(BROKEN, FIXED))
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

    def test_a_broken_workflow_the_change_does_not_reach_is_not_linted(self) -> None:
        root = self.repo(FIXED, FIXED + "# a\n")
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        # The base already carries a broken workflow; the change touches only size.yml.
        (root / ".github" / "workflows" / "other.yml").write_text(BROKEN)
        subprocess.run(["git", "add", "-A"], cwd=root, check=True, env=env)
        subprocess.run(["git", "commit", "-q", "-m", "base"], cwd=root, check=True, env=env)
        (root / ".github" / "workflows" / "size.yml").write_text(FIXED + "# b\n")
        subprocess.run(["git", "add", "-A"], cwd=root, check=True, env=env)
        subprocess.run(["git", "commit", "-q", "-m", "head"], cwd=root, check=True, env=env)
        proc = self.run_lint(root)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("1 workflow(s) the change reaches; 0 finding(s) at HEAD", proc.stdout)


if __name__ == "__main__":
    unittest.main()
