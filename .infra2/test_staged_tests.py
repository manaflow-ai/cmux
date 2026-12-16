#!/usr/bin/env python3
"""Detector: a cmux pull request's guarded test edit runs once cmux-infra staged its exact bytes, and only then.

2026-12-10: since cmux#80017 the "Changed test files run" job lays ci-stable's cmux/tests over a pull request's own
tests, so cmux#79289's test edits ran the old copies and went red until cmux-infra#4979 merged them by hand and
ci-stable advanced. scripts/ci/staged_tests.py: cmux/staged/tests/X keeps a tree's own tests/X wherever the bytes
match (sha256). This fails when
- a staged copy whose bytes the tree holds is still laid over it, or one that differs is kept (`keep`);
- run_guards.py lays cmux/tests/X over a cmux tree that holds the staged bytes (ci-stable would hold after the cmux
  pull request lands), or keeps a cmux file that matches nothing staged;
- publish_stable.py stops carrying cmux/staged to cmux's ci-infra/stable;
- `stage` writes a file cmux/tests does not guard, or one with unchanged bytes; `promote` moves one cmux lacks;
- the real cmux/staged holds a file with no cmux/tests twin (nothing would ever lay it, so staging it is noise).
"""
from __future__ import annotations

import base64
import hashlib
import io
import os
import re
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent  # cmux-infra/cmux
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE / "scripts" / "ci"))
import publish_stable  # noqa: E402
import run_guards  # noqa: E402
import staged_tests  # noqa: E402


def write(root: Path, rel: str, text: str) -> None:
    p = root / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(text)


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "-c", "user.name=t",
                           "-c", "user.email=t@example.invalid", "-C", str(repo), *args],
                          capture_output=True, text=True, check=True).stdout.strip()


class StagedTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)

    def stable_tree(self) -> Path:
        """A ci-infra/stable checkout: tests/a.py and tests/b.py laid from ci-stable, a.py and b.py staged."""
        root = self.tmp / "stable"
        write(root, "tests/a.py", "old a\n")
        write(root, "tests/b.py", "old b\n")
        write(root, "staged/tests/a.py", "new a\n")
        write(root, "staged/tests/b.py", "new b\n")
        return root

    def test_keep_drops_only_the_copy_whose_staged_bytes_the_tree_holds(self) -> None:
        root = self.stable_tree()
        pr = self.tmp / "pr"
        write(pr, "tests/a.py", "new a\n")  # the pull request's edit, staged byte for byte
        write(pr, "tests/b.py", "new b, edited again\n")  # differs from its staged copy: not blessed
        with redirect_stdout(io.StringIO()) as out:
            kept = staged_tests.keep(root, staged_tests.tree_reader(pr))
        self.assertEqual(kept, ["tests/a.py"])
        self.assertFalse((root / "tests/a.py").exists(), "a matched copy is still laid over the tree's own file")
        self.assertEqual((root / "tests/b.py").read_text(), "old b\n")
        self.assertIn("tests/a.py: this tree's copy runs", out.getvalue())

    def test_keep_reads_a_commit_by_sha(self) -> None:
        root = self.stable_tree()
        git(root, "init", "-q")
        write(root, "tests/a.py", "new a\n")
        git(root, "add", "-A")
        git(root, "commit", "-q", "-m", "pr")
        sha = git(root, "rev-parse", "HEAD")
        write(root, "tests/a.py", "old a\n")  # the laid copy in the worktree; the commit holds the PR's bytes
        with redirect_stdout(io.StringIO()):
            self.assertEqual(staged_tests.keep(root, staged_tests.git_reader(root, sha)), ["tests/a.py"])

    def test_the_cli_reads_a_commit_in_another_repository(self) -> None:
        root = self.stable_tree()
        work = self.tmp / "work"
        write(work, "tests/a.py", "new a\n")
        git(work, "init", "-q")
        git(work, "add", "-A")
        git(work, "commit", "-q", "-m", "pr")
        write(work, "tests/a.py", "old a\n")  # a stale lay over the worktree: the commit still holds the PR's bytes
        with redirect_stdout(io.StringIO()):
            self.assertEqual(staged_tests.main(["keep", "--root", str(root), "--git-sha", "HEAD", "--git-dir", str(work)]), 0)
        self.assertFalse((root / "tests/a.py").exists())
        self.assertTrue((root / "tests/b.py").exists())

    def test_batch_matches_individual_pinned_reads(self) -> None:
        work = self.tmp / "work"
        paths = [f"tests/file {i}.py" for i in range(20)] + ["tests/unicode-é.py", "tests/missing.py", "tests"]
        for rel in paths[:-2]:
            write(work, rel, "binary\n")
            (work / rel).write_bytes(b"\x00line\n\xff")
        git(work, "init", "-q")
        git(work, "add", "-A")
        git(work, "commit", "-q", "-m", "fixture")
        sha = git(work, "rev-parse", "HEAD")
        read = staged_tests.git_reader(work, sha)
        expected = [(rel, read(rel)) for rel in paths]
        with patch.object(staged_tests, "run_bounded", wraps=staged_tests.run_bounded) as calls:
            self.assertEqual(list(staged_tests.git_read_many(work, sha, paths)), expected)
        self.assertEqual(calls.call_count, 4, "two bounded calls for each of two batches")
        self.assertEqual(list(staged_tests.git_read_many(work, sha, [])), [])

    def test_batch_falls_back_without_accepting_partial_output(self) -> None:
        work = self.tmp / "work"
        write(work, "tests/a.py", "new a\n")
        git(work, "init", "-q")
        git(work, "add", "-A")
        git(work, "commit", "-q", "-m", "fixture")
        sha = git(work, "rev-parse", "HEAD")
        run = staged_tests.run_bounded

        def broken_batch(command, **kwargs):
            if "--batch" in command:
                return subprocess.CompletedProcess(command, 0, b"truncated\n", b"")
            return run(command, **kwargs)

        with patch.object(staged_tests, "run_bounded", side_effect=broken_batch):
            self.assertEqual(list(staged_tests.git_read_many(work, sha, ["tests/a.py", "tests/missing.py"])),
                             [("tests/a.py", b"new a\n"), ("tests/missing.py", None)])

    def test_keep_reads_each_staged_path_once(self) -> None:
        root = self.stable_tree()
        pr = self.tmp / "pr"
        write(pr, "tests/a.py", "new a\n")
        write(pr, "tests/b.py", "unstaged b\n")
        read = staged_tests.tree_reader(pr)
        paths = []

        def counted(rel):
            paths.append(rel)
            return read(rel)

        with redirect_stdout(io.StringIO()):
            self.assertEqual(staged_tests.keep(root, counted), ["tests/a.py"])
        self.assertEqual(paths, ["tests/a.py", "tests/b.py"])
        self.assertEqual((root / "tests/b.py").read_text(), "old b\n")

    def test_keep_cli_reuses_the_staged_inventory(self) -> None:
        root = self.stable_tree()
        pr = self.tmp / "pr"
        write(pr, "tests/a.py", "new a\n")
        write(pr, "tests/b.py", "unstaged b\n")
        with patch.object(staged_tests, "staged_copies", wraps=staged_tests.staged_copies) as copies:
            with redirect_stdout(io.StringIO()) as out:
                self.assertEqual(staged_tests.main(["keep", "--root", str(root), "--tree", str(pr)]), 0)
        self.assertEqual(copies.call_count, 1)
        self.assertIn("1 staged test(s) kept as the tree has them; 2 staged in all", out.getvalue())

    def test_nothing_staged_keeps_nothing(self) -> None:
        root = self.tmp / "s"
        write(root, "tests/a.py", "old a\n")
        self.assertEqual(staged_tests.keep(root, staged_tests.tree_reader(root)), [])
        self.assertTrue((root / "tests/a.py").exists())

    def test_run_guards_keeps_a_cmux_test_with_staged_bytes(self) -> None:
        src = self.tmp / "infra"
        write(src, "tests/a.py", "old a\n")
        write(src, "tests/b.py", "old b\n")
        write(src, "staged/tests/a.py", "new a\n")
        write(src, "staged/tests/b.py", "new b\n")
        cmux = self.tmp / "cmux"
        write(cmux, "tests/a.py", "new a\n")  # the cmux pull request landed
        write(cmux, "tests/b.py", "something else\n")
        with redirect_stdout(io.StringIO()):
            run_guards.overlay(src, cmux)
        self.assertEqual((cmux / "tests/a.py").read_text(), "new a\n")
        self.assertEqual((cmux / "tests/b.py").read_text(), "old b\n")

    def test_land_gate_overlay_runs_a_pr_test_renamed_with_its_job_once_staged(self) -> None:
        """cmux#81940 (2026-12-13): a PR renamed job nightly-next-one's pre-sign work into nightly-next-one-presign and
        edited tests/test_nightly_next_one_job.py with it. The land gate laid ci-stable's older copy, which still looked
        for the old job, so the PR's own rename went red. RFD 0284: a PR never blesses its own test, so only a staged
        copy of the exact bytes keeps the worktree's test; then the renamed job and its test pass together."""
        old_test = "import sys\nsys.exit(0 if 'nightly-next-one:' in open('wf.yml').read() else 1)\n"
        new_test = "import sys\nsys.exit(0 if 'nightly-next-one-presign:' in open('wf.yml').read() else 1)\n"
        root = self.tmp / "stable"
        write(root, "scripts/ci/runner.sh", "trusted\n")
        write(root, "tests/test_job.py", old_test)

        def land_gate_tree(name: str) -> Path:
            tree = self.tmp / name
            write(tree, "wf.yml", "jobs:\n  nightly-next-one-presign:\n    runs-on: x\n")
            write(tree, "tests/test_job.py", new_test)
            write(tree, "scripts/ci/runner.sh", "pr edit\n")
            return tree

        def run(tree: Path) -> int:
            with redirect_stdout(io.StringIO()):
                staged_tests.overlay(root, tree)
            return subprocess.run([sys.executable, "-I", "tests/test_job.py"], cwd=tree,
                                  stdin=subprocess.DEVNULL, timeout=300).returncode

        unstaged = land_gate_tree("unstaged")
        self.assertEqual(run(unstaged), 1, "an unstaged PR test edit must not replace ci-stable's copy")
        write(root, "staged/tests/test_job.py", new_test)
        staged = land_gate_tree("staged")
        self.assertEqual(run(staged), 0, "the staged rename and its test must pass together")
        self.assertEqual((staged / "tests/test_job.py").read_text(), new_test)
        self.assertEqual((staged / "scripts/ci/runner.sh").read_text(), "trusted\n", "runner scripts come from ci-stable")
        self.assertTrue((root / "staged/tests/test_job.py").is_file(), "overlay must not consume the shared staged copy")

    def test_publish_carries_the_staged_copies(self) -> None:
        self.assertIn("cmux/staged", publish_stable.SOURCES)
        repo = self.tmp / "repo"
        repo.mkdir()
        git(repo, "init", "-q")
        write(repo, "cmux/tests/a.py", "old a\n")
        write(repo, "cmux/staged/tests/a.py", "new a\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "x")
        rels = [rel for _, _, rel in publish_stable.listing(repo, git(repo, "rev-parse", "HEAD"))]
        self.assertEqual(sorted(rels), ["staged/tests/a.py", "tests/a.py"])

    def test_stage_writes_only_changed_guarded_tests_and_promote_moves_landed_ones(self) -> None:
        infra = self.tmp / "infra"
        write(infra, "cmux/tests/a.py", "old a\n")
        write(infra, "cmux/tests/b.py", "same b\n")
        wrote = staged_tests.stage(infra, {"tests/a.py": b"new a\n", "tests/b.py": b"same b\n",
                                           "tests/own.py": b"cmux-owned\n"})
        self.assertEqual(wrote, ["tests/a.py"])
        self.assertEqual((infra / "cmux/staged/tests/a.py").read_text(), "new a\n")
        self.assertFalse((infra / "cmux/staged/tests/own.py").exists())
        cmux = self.tmp / "cmux"
        write(cmux, "tests/a.py", "old a\n")
        self.assertEqual(staged_tests.promote(infra, cmux), [], "promoted before cmux holds the bytes")
        write(cmux, "tests/a.py", "new a\n")
        self.assertEqual(staged_tests.promote(infra, cmux), ["tests/a.py"])
        self.assertEqual((infra / "cmux/tests/a.py").read_text(), "new a\n")
        self.assertFalse((infra / "cmux/staged").exists())

    def test_two_prs_stage_two_copies_of_one_test_and_both_are_kept(self) -> None:
        infra = self.tmp / "infra"
        write(infra, "cmux/tests/a.py", "old a\n")
        self.assertEqual(staged_tests.stage(infra, {"tests/a.py": b"pr1 a\n"}, 1), ["tests/a.py"])
        self.assertEqual(staged_tests.stage(infra, {"tests/a.py": b"pr2 a\n"}, 2), ["tests/a.py.pr-2.staged"])
        self.assertEqual(staged_tests.stage(infra, {"tests/a.py": b"pr2 a\n"}, 3), [], "same bytes: nothing new")
        self.assertEqual((infra / "cmux/staged/tests/a.py").read_text(), "pr1 a\n")
        self.assertEqual(staged_tests.staged_files(infra / "cmux/staged"),
                         {"tests/a.py": {staged_tests.sha256(b"pr1 a\n"), staged_tests.sha256(b"pr2 a\n")}})
        for text in ("pr1 a\n", "pr2 a\n"):
            tree = self.tmp / f"tree-{text[:3]}"
            write(tree, "tests/a.py", text)
            self.assertEqual(staged_tests.kept(infra / "cmux/staged", staged_tests.tree_reader(tree)), ["tests/a.py"])
        other = self.tmp / "tree-other"
        write(other, "tests/a.py", "pr3 a\n")
        self.assertEqual(staged_tests.kept(infra / "cmux/staged", staged_tests.tree_reader(other)), [])

    def test_promote_drops_only_the_landed_copy(self) -> None:
        infra = self.tmp / "infra"
        write(infra, "cmux/tests/a.py", "old a\n")
        staged_tests.stage(infra, {"tests/a.py": b"pr1 a\n"}, 1)
        staged_tests.stage(infra, {"tests/a.py": b"pr2 a\n"}, 2)
        cmux = self.tmp / "cmux"
        write(cmux, "tests/a.py", "pr2 a\n")
        self.assertEqual(staged_tests.promote(infra, cmux), ["tests/a.py"])
        self.assertEqual((infra / "cmux/tests/a.py").read_text(), "pr2 a\n")
        self.assertEqual((infra / "cmux/staged/tests/a.py").read_text(), "pr1 a\n")
        self.assertFalse((infra / "cmux/staged/tests/a.py.pr-2.staged").exists())

    def test_check_names_an_owned_edit_ci_stable_would_replace_and_the_staging_step(self) -> None:
        root = self.stable_tree()
        write(root, "tests/c.py", "old c\n")
        write(root, "scripts/ci/s.py", "old s\n")
        write(root, "infra-only.txt", "tests/c.py\n")
        pr = self.tmp / "pr"
        write(pr, "tests/a.py", "new a\n")  # staged byte for byte: kept
        write(pr, "tests/b.py", "b edited\n")  # owned, differs, not staged
        write(pr, "tests/c.py", "c edited\n")  # infra-only: never laid
        write(pr, "tests/own.py", "own\n")  # ci-stable does not carry it
        write(pr, "scripts/ci/s.py", "s edited\n")
        changed = ["tests/a.py", "tests/b.py", "tests/c.py", "tests/own.py", "tests/gone.py", "scripts/ci/s.py", "README.md"]
        self.assertEqual(staged_tests.owned_edits(root, pr, changed),
                         [("scripts/ci/s.py", "infra"), ("tests/b.py", "restage")])  # staged as other bytes
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(staged_tests.main(["check", "--root", str(root), "--tree", str(pr), "--pr", "81732",
                                                "--changed", *changed]), 1)
        text = out.getvalue()
        self.assertIn("tests/b.py", text)
        self.assertIn("staged_tests.py stage --pr 81732 --open", text)
        self.assertIn("cmux-infra cmux/scripts/ci/", text)
        self.assertNotIn("tests/own.py", text)

    def test_replaced_scans_staged_inventory_once_only_when_needed(self) -> None:
        root = self.stable_tree()
        pr = self.tmp / "pr"
        for rel in ("tests/a.py", "tests/b.py", "tests/c.py", "scripts/ci/s.py"):
            write(root, rel, "old\n")
            write(pr, rel, "changed\n")
        read = staged_tests.tree_reader(pr)
        changed = ["tests/a.py", "tests/b.py", "tests/c.py", "scripts/ci/s.py"]
        with patch.object(staged_tests, "staged_copies", wraps=staged_tests.staged_copies) as scan:
            self.assertEqual(staged_tests.replaced(root, read, changed, set()),
                             [("scripts/ci/s.py", "infra"), ("tests/a.py", "restage"),
                              ("tests/b.py", "restage"), ("tests/c.py", "stage")])
            scan.assert_called_once_with(root / staged_tests.STAGED)
            scan.reset_mock()
            self.assertEqual(staged_tests.replaced(root, read, changed, set(changed[0:3])),
                             [("scripts/ci/s.py", "infra")])
            scan.assert_not_called()
            write(root, "staged/tests/c.py.pr-3.staged", "another edit\n")
            self.assertEqual(staged_tests.replaced(root, read, ["tests/c.py"], set()),
                             [("tests/c.py", "restage")])
            scan.assert_called_once_with(root / staged_tests.STAGED)

    def test_check_passes_when_every_changed_owned_file_is_staged_or_unchanged(self) -> None:
        root = self.stable_tree()
        pr = self.tmp / "pr"
        write(pr, "tests/a.py", "new a\n")
        write(pr, "tests/b.py", "old b\n")  # ci-stable's own bytes
        with redirect_stdout(io.StringIO()):
            self.assertEqual(staged_tests.main(["check", "--root", str(root), "--tree", str(pr),
                                                "--changed", "tests/a.py", "tests/b.py"]), 0)

    def test_only_changed_guarded_blobs_are_fetched_once(self) -> None:
        infra = self.tmp / "infra"
        write(infra, "cmux/tests/a.py", "old a")
        write(infra, "cmux/tests/b.py", "old b")
        write(infra, "cmux/tests/same.py", "same")
        write(infra, "cmux/tests/removed.py", "removed")

        def oid(data: bytes) -> str:
            return hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()

        files = [[{"filename": "tests/a.py", "sha": oid(b"new")},
                  {"filename": "tests/own.py", "sha": oid(b"own")},
                  {"filename": "tests/same.py", "sha": oid(b"same")}],
                 [{"filename": "tests/b.py", "sha": oid(b"new")},
                  {"filename": "tests/removed.py", "status": "removed"},
                  {"filename": "README.md", "sha": oid(b"other")}]]
        replies = [{"head": {"sha": "head"}}, files, {"content": base64.b64encode(b"new").decode()}]
        with patch.object(staged_tests, "gh_json", side_effect=replies) as gh:
            self.assertEqual(staged_tests.pr_test_versions("o/r", 1, infra),
                             ("head", None, {"tests/a.py": b"new", "tests/b.py": b"new"}))
            self.assertEqual(gh.call_count, 3)
            self.assertEqual(gh.call_args.args, (f"repos/o/r/git/blobs/{oid(b'new')}",))

    def test_unfiltered_call_keeps_legacy_contract(self) -> None:
        files = [[{"filename": "tests/a.py", "sha": "a"}, {"filename": "tests/b.py", "sha": "a"}]]
        replies = [{"head": {"sha": "head"}}, files, {"content": "bmV3"}]
        with patch.object(staged_tests, "gh_json", side_effect=replies) as gh:
            self.assertEqual(staged_tests.pr_test_versions("o/r", 1),
                             ("head", None, {"tests/a.py": b"new", "tests/b.py": b"new"}))
            self.assertEqual(gh.call_count, 3)

    def test_empty_guarded_change_uses_only_metadata(self) -> None:
        replies = [{"head": {"sha": "head"}}, [[{"filename": "tests/own.py", "sha": "a"}]]]
        with patch.object(staged_tests, "gh_json", side_effect=replies) as gh:
            self.assertEqual(staged_tests.pr_test_versions("o/r", 1, self.tmp), ("head", None, {}))
            self.assertEqual(gh.call_count, 2)

    # 2026-12-13: staged bytes went stale three times in a day, each a cmux-infra PR and ~45 min of ci-stable publish.
    LINES = "".join(f"line {n}\n" for n in range(1, 21))

    def cmux_history(self) -> tuple[Path, str, str]:
        """A cmux clone: B0 (tests/a.py as ci-stable carries it), then B1, a later feat-cmux-next commit that edits the
        bottom of tests/a.py. Returns (repo, B0, B1)."""
        repo = self.tmp / "cmux"
        write(repo, "tests/a.py", self.LINES)
        git(repo, "init", "-q", "-b", "feat-cmux-next")
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "b0")
        b0 = git(repo, "rev-parse", "HEAD")
        write(repo, "tests/a.py", self.LINES.replace("line 20\n", "line 20, edited on the base\n"))
        git(repo, "commit", "-q", "-am", "b1")
        return repo, b0, git(repo, "rev-parse", "HEAD")

    def staged_root(self, staged: str, base: str | None) -> Path:
        """A fresh ci-stable checkout whose staged/tests/a.py is STAGED, made against BASE (None: no record)."""
        root = Path(tempfile.mkdtemp(prefix="stable-", dir=self.tmp))
        write(root, "scripts/ci/runner.sh", "trusted\n")
        write(root, "tests/a.py", self.LINES)
        write(root, "staged/tests/a.py", staged)
        if base is not None:
            write(root, "staged/tests/a.py.base", base + "\n")
        return root

    def test_a_base_edit_after_staging_keeps_the_staged_test(self) -> None:
        """(a) cmux#81951: #81533 changed tests/test_nightly_next_one_job.py on feat-cmux-next after the PR's edit was
        staged; the land gate's merge held both edits, matched no staged sha and failed until cmux-infra#7014."""
        repo, b0, b1 = self.cmux_history()
        pr_edit = self.LINES.replace("line 1\n", "line 1, the PR's reviewed edit\n")
        root = self.staged_root(pr_edit, b0)
        merged = pr_edit.replace("line 20\n", "line 20, edited on the base\n")
        write(repo, "tests/a.py", merged)  # the land gate's tree: B1 with the PR merged in
        args = ["check", "--root", str(root), "--tree", str(repo), "--pr", "81951", "--changed", "tests/a.py"]
        with redirect_stdout(io.StringIO()):
            self.assertEqual(staged_tests.main(args), 1, "without --base only exact bytes are kept")
            self.assertEqual(staged_tests.main([*args, "--base", b1]), 0)
            self.assertEqual(staged_tests.main([*args, "--base", "feat-cmux-next"]), 0)
            staged_tests.overlay(root, repo, b1)
        self.assertEqual((repo / "tests/a.py").read_text(), merged, "the overlay replaced the rebased staged test")

    def test_rebased_matches_share_one_inventory_walk(self) -> None:
        repo = self.tmp / "cmux"
        paths = ["tests/a.py", "tests/b.py"]
        for rel in paths:
            write(repo, rel, self.LINES)
        git(repo, "init", "-q", "-b", "feat-cmux-next")
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "b0")
        b0 = git(repo, "rev-parse", "HEAD")
        for rel in paths:
            write(repo, rel, self.LINES.replace("line 20\n", "line 20, edited on the base\n"))
        git(repo, "commit", "-q", "-am", "b1")
        b1 = git(repo, "rev-parse", "HEAD")
        pr_edit = self.LINES.replace("line 1\n", "line 1, the PR's reviewed edit\n")
        root = self.staged_root(pr_edit, b0)
        write(root, "staged/tests/b.py.pr-2.staged", pr_edit)
        write(root, "staged/tests/b.py.pr-2.staged.base", b0 + "\n")
        merged = pr_edit.replace("line 20\n", "line 20, edited on the base\n")
        for rel in paths:
            write(repo, rel, merged)
        read = staged_tests.tree_reader(repo)
        with patch.object(staged_tests, "staged_copies", wraps=staged_tests.staged_copies) as scan:
            self.assertEqual(staged_tests.kept(root / staged_tests.STAGED, read, repo, b1), paths)
            scan.assert_called_once_with(root / staged_tests.STAGED)

    def test_rebased_match_rejects_a_copy_that_changed_after_inventory(self) -> None:
        repo, b0, b1 = self.cmux_history()
        first = self.LINES.replace("line 1\n", "line 1, first reviewed edit\n")
        second = self.LINES.replace("line 1\n", "line 1, different edit\n")
        root = self.staged_root(first, b0)
        merged = second.replace("line 20\n", "line 20, edited on the base\n")
        write(repo, "tests/a.py", merged)
        read = staged_tests.tree_reader(repo)

        def changed_read(rel):
            write(root, "staged/tests/a.py", second)
            return read(rel)

        self.assertEqual(staged_tests.kept(root / staged_tests.STAGED, changed_read, repo, b1), [])
        self.assertEqual(staged_tests.kept(root / staged_tests.STAGED, read, repo, b1), ["tests/a.py"])

    def test_the_rebased_accept_admits_only_reviewed_bytes(self) -> None:
        repo, b0, b1 = self.cmux_history()
        pr_edit = self.LINES.replace("line 1\n", "line 1, the PR's reviewed edit\n")
        merged = pr_edit.replace("line 20\n", "line 20, edited on the base\n")
        read = staged_tests.tree_reader(repo)
        # One more unreviewed line in the tree than the staged copy and the base account for.
        write(repo, "tests/a.py", merged.replace("line 10\n", "line 10, unreviewed\n"))
        self.assertEqual(staged_tests.kept(self.staged_root(pr_edit, b0) / staged_tests.STAGED, read, repo, b1), [])
        write(repo, "tests/a.py", merged)
        # No recorded base, or one that is not an ancestor of the land's base: exact bytes only.
        self.assertEqual(staged_tests.kept(self.staged_root(pr_edit, None) / staged_tests.STAGED, read, repo, b1), [])
        side = git(repo, "commit-tree", f"{b0}^{{tree}}", "-p", b0, "-m", "side")  # off feat-cmux-next
        self.assertEqual(staged_tests.kept(self.staged_root(pr_edit, side) / staged_tests.STAGED, read, repo, b1), [])
        self.assertEqual(staged_tests.kept(self.staged_root(pr_edit, b0) / staged_tests.STAGED, read, repo, b1), ["tests/a.py"])
        # A staged edit that conflicts with the base's is never kept.
        clash = self.LINES.replace("line 20\n", "line 20, the PR's own\n")
        write(repo, "tests/a.py", merged)
        self.assertEqual(staged_tests.kept(self.staged_root(clash, b0) / staged_tests.STAGED, read, repo, b1), [])

    def test_a_moved_pr_head_fails_with_the_one_line_restage(self) -> None:
        """(b) cmux#82009: the PR's own edit moved after staging. Not automatable safely (those bytes are unreviewed),
        so check fails and prints the one line that restages that pull request."""
        repo, b0, b1 = self.cmux_history()
        staged = self.LINES.replace("line 1\n", "line 1, staged edit\n")
        root = self.staged_root(staged, b0)
        write(repo, "tests/a.py", self.LINES.replace("line 1\n", "line 1, staged edit, then moved\n")
              .replace("line 20\n", "line 20, edited on the base\n"))
        self.assertEqual(staged_tests.owned_edits(root, repo, ["tests/a.py"], b1), [("tests/a.py", "restage")])
        with redirect_stdout(io.StringIO()) as out, patch.dict("os.environ", {"CMUX_PR_NUMBER": "82009"}):
            self.assertEqual(staged_tests.main(["check", "--root", str(root), "--tree", str(repo), "--base", b1,
                                                "--changed", "tests/a.py"]), 1)
        text = out.getvalue()
        self.assertIn("restage it", text)
        self.assertIn("\n    python3 cmux/scripts/ci/staged_tests.py stage --pr 82009 --open\n", text)

    def test_keep_fails_loudly_when_a_changed_tests_staged_copy_is_stale(self) -> None:
        """cmux#82289: each push after staging left the staged copy stale; changed-tests laid ci-stable's copy over the
        edit and ran it silently. With --changed-file, keep still lays it but exits 1 naming "staged copy stale,
        restage" and the one line, and never keeps the head's unreviewed bytes."""
        root = self.stable_tree()
        write(root, "tests/c.py", "old c\n")
        pr = self.tmp / "pr"
        write(pr, "tests/a.py", "new a, pushed again\n")  # staged once, then the head moved
        write(pr, "tests/b.py", "new b\n")  # staged byte for byte
        write(pr, "tests/c.py", "c edited\n")  # never staged
        write(pr, "tests/own.py", "own\n")
        changed = self.tmp / "changed"
        write(root, "scripts/ci/s.py", "old s\n")
        write(pr, "scripts/ci/s.py", "s edited\n")  # keep lays tests only: not this job's finding
        changed.write_text("tests/a.py\ntests/b.py\ntests/c.py\ntests/own.py\nREADME.md\nscripts/ci/s.py\n")
        args = ["keep", "--root", str(root), "--tree", str(pr), "--changed-file", str(changed), "--pr", "82289"]
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(staged_tests.main(args), 1)
        text = out.getvalue()
        self.assertIn("::error file=tests/a.py::tests/a.py: staged copy stale, restage.", text)
        self.assertIn("::error file=tests/c.py::tests/c.py: not staged.", text)
        self.assertIn("staged_tests.py stage --pr 82289 --open", text)
        self.assertNotIn("file=tests/b.py", text)
        self.assertNotIn("tests/own.py", text)
        self.assertNotIn("scripts/ci/s.py", text)
        self.assertEqual((root / "tests/a.py").read_text(), "old a\n", "the head's unreviewed bytes were trusted")
        self.assertFalse((root / "tests/b.py").exists(), "the exactly staged copy is still laid")

    def test_the_stale_error_puts_its_step_first_and_names_only_this_pull_request(self) -> None:
        """cmux#79461 run 49206354006: the ::error:: was 308 characters with the step last, so a reader cutting at 300
        printed "stage --pr 7946" (no such pull request), and its hardcoded "cmux#82289" read as the culprit."""
        step = "python3 cmux/scripts/ci/staged_tests.py stage --pr 79461 --open"
        for why in ("restage", "stage"):
            [line] = staged_tests.stale_errors([("tests/test_ci_nightly_off_blacksmith.py", why)], "79461")
            message = line.split("::", 2)[2]
            self.assertIn(step, message[:200], message)
            self.assertEqual(set(re.findall(r"#(\d+)|--pr (\d+)", message)), {("", "79461")}, message)

    def test_the_stale_error_names_the_laid_ci_stable_so_a_publish_lag_reads_as_rerun(self) -> None:
        """cmux#83927 run 49435893523 attempt 3: cmux-infra#8570 had staged the head's exact bytes, but the job laid
        ci-infra/stable from cmux-infra 4d8b62a1 (published 01:51Z; the staging reached it at 06:41Z) and said
        "your edit moved after staging". The error now names the laid cmux-infra commit and says to rerun once
        ci-infra/stable carries a later staging, and the step stays first."""
        root = self.stable_tree()
        (root / ".cmux-infra-sha").write_text("4d8b62a1ed95e9272b5413f95a2e53522646e48a\n")
        write(root, "tests/c.py", "old c\n")
        pr = self.tmp / "pr"
        write(pr, "tests/a.py", "new a, staged after this ci-stable\n")
        write(pr, "tests/c.py", "c staged after this ci-stable\n")
        changed = self.tmp / "changed"
        changed.write_text("tests/a.py\ntests/c.py\n")
        args = ["keep", "--root", str(root), "--tree", str(pr), "--changed-file", str(changed), "--pr", "83927"]
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(staged_tests.main(args), 1)
        errors = [line for line in out.getvalue().splitlines() if line.startswith("::error")]
        self.assertEqual(len(errors), 2, errors)
        for line in errors:
            message = line.split("::", 2)[2]
            self.assertIn("This job laid ci-stable at cmux-infra 4d8b62a1ed95", message)
            self.assertIn("rerun once ci-infra/stable moves, do not restage", message)
            self.assertIn("staged_tests.py stage --pr 83927 --open", message[:200], message)
            self.assertEqual(set(re.findall(r"#(\d+)|--pr (\d+)", message)), {("", "83927")}, message)
        (root / ".cmux-infra-sha").write_text("not a sha\n")
        self.assertIsNone(staged_tests.laid_infra_sha(root))
        [line] = staged_tests.stale_errors([("tests/a.py", "restage")], "83927", None)
        self.assertNotIn("This job laid", line)

    def test_keep_with_every_changed_test_staged_passes(self) -> None:
        root = self.stable_tree()
        pr = self.tmp / "pr"
        write(pr, "tests/a.py", "new a\n")
        write(pr, "tests/b.py", "old b\n")  # ci-stable's own bytes: nothing to replace
        changed = self.tmp / "changed"
        changed.write_text("tests/a.py\ntests/b.py\n")
        with redirect_stdout(io.StringIO()):
            self.assertEqual(staged_tests.main(["keep", "--root", str(root), "--tree", str(pr),
                                                "--changed-file", str(changed)]), 0)
            self.assertEqual(staged_tests.main(["keep", "--root", str(root), "--tree", str(pr)]), 0,
                             "without --changed-file keep never fails (the overlay producer)")

    def test_stage_records_the_base_and_a_restage_moves_it(self) -> None:
        infra = self.tmp / "infra"
        write(infra, "cmux/tests/a.py", "old a\n")
        b0, b1 = "0" * 40, "1" * 40
        self.assertEqual(staged_tests.stage(infra, {"tests/a.py": b"pr1 a\n"}, 1, b0), ["tests/a.py"])
        self.assertEqual((infra / "cmux/staged/tests/a.py.base").read_text(), b0 + "\n")
        self.assertEqual(staged_tests.staged_files(infra / "cmux/staged"), {"tests/a.py": {staged_tests.sha256(b"pr1 a\n")}})
        self.assertEqual(staged_tests.stage(infra, {"tests/a.py": b"pr1 a\n"}, 1, b0), [], "same bytes, same base")
        self.assertEqual(staged_tests.stage(infra, {"tests/a.py": b"pr1 a\n"}, 1, b1), ["tests/a.py"])
        self.assertEqual(staged_tests.staged_base(infra / "cmux/staged/tests/a.py"), b1)
        self.assertEqual(staged_tests.stage(infra, {"tests/a.py": b"pr2 a\n"}, 2, b1), ["tests/a.py.pr-2.staged"])
        self.assertEqual(staged_tests.staged_base(infra / "cmux/staged/tests/a.py.pr-2.staged"), b1)
        cmux = self.tmp / "cmux"
        write(cmux, "tests/a.py", "pr2 a\n")
        self.assertEqual(staged_tests.promote(infra, cmux), ["tests/a.py"])
        self.assertFalse((infra / "cmux/staged/tests/a.py.pr-2.staged.base").exists(), "promote left the base behind")
        with self.assertRaises(ValueError):
            staged_tests.stage(infra, {"tests/a.py": b"x\n"}, 3, "feat-cmux-next")

    def test_stage_from_a_local_checkout_stages_an_unpushed_edit(self) -> None:
        # cmux#84099 (2026-12-15): the pre-push CI-copy guard refused its tests/ edit until staged, and `stage --pr N`
        # reads the edit from the pull request, which therefore never had it. --from-checkout stages the local bytes.
        cmux = self.tmp / "cmux"
        cmux.mkdir()
        git(cmux, "init", "-q", "-b", "feat-cmux-next")
        write(cmux, "tests/a.py", "old a\n")
        write(cmux, "tests/b.py", "old b\n")
        write(cmux, "tests/new.py", "new file\n")
        git(cmux, "add", "-A")
        git(cmux, "commit", "-q", "-m", "base")
        base = git(cmux, "rev-parse", "HEAD")
        git(cmux, "switch", "-q", "-c", "lane/x")
        write(cmux, "tests/a.py", "pr a\n")
        write(cmux, "tests/new.py", "edited, but cmux-infra does not carry it\n")
        write(cmux, "scripts/ci/s.sh", "not a test\n")
        git(cmux, "add", "-A")
        git(cmux, "commit", "-q", "-m", "edit")
        head = git(cmux, "rev-parse", "HEAD")
        infra = self.tmp / "infra"
        write(infra, "cmux/guards.txt", "")
        write(infra, "cmux/tests/a.py", "old a\n")
        write(infra, "cmux/tests/b.py", "old b\n")
        self.assertEqual(staged_tests.local_test_versions(cmux, "HEAD", "feat-cmux-next", infra),
                         (head, base, {"tests/a.py": b"pr a\n"}))
        with patch.object(staged_tests, "pr_test_versions", side_effect=AssertionError("read GitHub")), \
                redirect_stdout(io.StringIO()) as said:
            rc = staged_tests.main(["stage", "--pr", "7", "--infra", str(infra), "--from-checkout", str(cmux),
                                    "--base-ref", "feat-cmux-next"])
        self.assertEqual(rc, 0, said.getvalue())
        self.assertEqual((infra / "cmux/staged/tests/a.py").read_bytes(), b"pr a\n")
        self.assertEqual(staged_tests.staged_base(infra / "cmux/staged/tests/a.py"), base)
        self.assertFalse((infra / "cmux/staged/tests/b.py").exists())
        # What the land gate then does: the tree holding exactly these bytes keeps its own copy.
        stable = self.tmp / "stable"
        write(stable, "tests/a.py", "old a\n")
        write(stable, "staged/tests/a.py", "pr a\n")
        tree = self.tmp / "tree"
        write(tree, "tests/a.py", "pr a\n")
        self.assertEqual(staged_tests.owned_edits(stable, tree, ["tests/a.py"]), [])

    def test_stage_prefers_the_merge_commits_bytes(self) -> None:
        """stage --pr reads the file from GitHub's merge of the head onto the base branch when it is current, so the
        staged bytes are the land gate's from the start; the base is the merge's first parent."""
        infra = self.tmp / "infra"
        write(infra, "cmux/tests/a.py", "old a")
        base, head, merge = "b" * 40, "c" * 40, "d" * 40
        details = {"head": {"sha": head}, "base": {"sha": "e" * 40}, "mergeable": True, "merge_commit_sha": merge}
        files = [[{"filename": "tests/a.py", "sha": "headblob"}]]
        merge_blob = "d" * 40
        replies = [details, files, {"parents": [{"sha": base}, {"sha": head}]},
                   {"encoding": "base64", "sha": merge_blob}, {"content": base64.b64encode(b"merged").decode()}]
        with patch.object(staged_tests, "gh_json", side_effect=replies) as gh:
            self.assertEqual(staged_tests.pr_test_versions("o/r", 1, infra), (head, base, {"tests/a.py": b"merged"}))
            self.assertEqual(gh.call_args.args, (f"repos/o/r/git/blobs/{merge_blob}",))

        # GitHub omits inline content for large files but still returns the file's blob object ID.
        replies = [details, files, {"parents": [{"sha": base}, {"sha": head}]},
                   {"type": "file", "encoding": "none", "sha": merge_blob},
                   {"content": base64.b64encode(b"merged large").decode()}]
        with patch.object(staged_tests, "gh_json", side_effect=replies) as gh:
            self.assertEqual(staged_tests.pr_test_versions("o/r", 1, infra),
                             (head, base, {"tests/a.py": b"merged large"}))
            self.assertEqual(gh.call_args.args, (f"repos/o/r/git/blobs/{merge_blob}",))
        # A stale merge (its second parent is an older head): the head's bytes against the compare merge base.
        replies = [details, files, {"parents": [{"sha": base}, {"sha": "f" * 40}]},
                   {"merge_base_commit": {"sha": base}}, {"content": base64.b64encode(b"head").decode()}]
        with patch.object(staged_tests, "gh_json", side_effect=replies) as gh:
            self.assertEqual(staged_tests.pr_test_versions("o/r", 1, infra), (head, base, {"tests/a.py": b"head"}))
            self.assertEqual(gh.call_args.args, ("repos/o/r/git/blobs/headblob",))

    def test_every_real_staged_copy_has_a_guarded_twin(self) -> None:
        orphans = [rel for rel in staged_tests.staged_files(HERE / "staged") if not (HERE / rel).is_file()]
        self.assertEqual(orphans, [], "cmux/staged holds a test cmux/tests does not carry; nothing lays it")



class OpenBranchName(unittest.TestCase):
    def test_open_pushes_a_lane_branch(self) -> None:
        """--open pushed stage/cmux-N-HEAD8, which the lane push guard refuses on agent hosts (only lane/ is theirs):
        on 2026-12-14 cmux-infra#7945 (cmux#83096) failed at the push and was pushed by hand as a lane/ branch, as
        #6902, #7874, #7908 and #7057 were before it. One branch per head still: a restage never collides."""
        branch = staged_tests.open_branch(83096, "951ab8e06765cc2874dc5ede28f12f6136d2324c")
        self.assertTrue(branch.startswith("lane/"), branch)
        self.assertEqual(branch, "lane/stage-cmux-83096-951ab8e0")
        self.assertNotEqual(branch, staged_tests.open_branch(83096, "2405298da17101fd709b3cb5beb68d94d0f57673"))

class KeepLsTreePrefilter(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _init_repo(self, files: dict[str, str]) -> tuple[Path, str]:
        repo = self.tmp / "repo"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        for rel, body in files.items():
            write(repo, rel, body)
        subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
        subprocess.run(["git", "-C", str(repo), "commit", "-qm", "init"], env=env, check=True)
        sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
        return repo, sha

    def test_keep_git_sha_prefilters_nonmatching_blobs_via_ls_tree(self) -> None:
        repo_files = {f"tests/t_{i:02d}.py": f"repo version {i}\n" for i in range(25)}
        repo_files["tests/t_07.py"] = "staged match 7\n"
        repo, sha = self._init_repo(repo_files)

        root = self.tmp / "stable"
        for i in range(25):
            write(root, f"tests/t_{i:02d}.py", f"stable version {i}\n")
            write(root, f"staged/tests/t_{i:02d}.py",
                  "staged match 7\n" if i == 7 else f"other staged version {i}\n")

        seen_paths: list[list[str]] = []
        real_read_many = staged_tests.git_read_many

        def spy_read_many(r, s, paths):
            seen_paths.append(list(paths))
            return real_read_many(r, s, paths)

        with patch.object(staged_tests, "git_read_many", side_effect=spy_read_many):
            with redirect_stdout(io.StringIO()):
                rc = staged_tests.main(["keep", "--root", str(root), "--git-sha", sha, "--git-dir", str(repo)])
        self.assertEqual(rc, 0)
        self.assertEqual(seen_paths, [["tests/t_07.py"]], "only the single OID-matching candidate should fetch a blob")
        self.assertFalse((root / "tests/t_07.py").exists())
        self.assertTrue((root / "tests/t_00.py").exists())

    def test_keep_git_sha_zero_matches_makes_zero_cat_file_calls(self) -> None:
        repo, sha = self._init_repo({f"tests/t_{i:02d}.py": f"repo {i}\n" for i in range(20)})
        root = self.tmp / "stable"
        for i in range(20):
            write(root, f"tests/t_{i:02d}.py", f"stable {i}\n")
            write(root, f"staged/tests/t_{i:02d}.py", f"other staged {i}\n")

        with patch.object(staged_tests, "git_read_many", side_effect=AssertionError("should not fetch blobs")):
            with redirect_stdout(io.StringIO()):
                rc = staged_tests.main(["keep", "--root", str(root), "--git-sha", sha, "--git-dir", str(repo)])
        self.assertEqual(rc, 0)

    def test_keep_git_sha_falls_back_when_ls_tree_unavailable(self) -> None:
        repo, sha = self._init_repo({"tests/a.py": "staged a\n"})
        root = self.tmp / "stable"
        write(root, "tests/a.py", "stable a\n")
        write(root, "staged/tests/a.py", "staged a\n")

        with patch.object(staged_tests, "git_tree_blob_oids", return_value=None):
            with redirect_stdout(io.StringIO()):
                rc = staged_tests.main(["keep", "--root", str(root), "--git-sha", sha, "--git-dir", str(repo)])
        self.assertEqual(rc, 0)
        self.assertFalse((root / "tests/a.py").exists())


if __name__ == "__main__":
    unittest.main()
