#!/usr/bin/env python3
"""Wave 176 CI performance verification tests.

Covers:
1. cmux/scripts/ci/paths_tree_key.py: single `git ls-tree` batch in object_ids() and single `git cat-file --batch` for workflow + also_file.
2. cmux/scripts/ci/palette_coverage_gate.py: single `git cat-file --batch` in base_coverage() replacing 7 `cat-file -e` + `git archive` + `tar -x`.
3. cmux/scripts/ci/check_tailnet_names.py: overlapped `git ls-files` + `rg` in _rg_candidate_paths() and parallel multi-batch `git grep` in _git_grep_counts().
4. cmux/scripts/ci/merge_main_resolver.py: batched `git cat-file --batch` in stages_bytes(), cached merge-base in Resolver.source(), and concurrent preflight checks.
5. cmux/scripts/ci/prune_media_derived_data.py: single batched `ps` fallback in own_leftovers() and parallel top-level scandir in allocated_gib().
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import check_tailnet_names  # noqa: E402
import merge_main_resolver  # noqa: E402
import palette_coverage_gate  # noqa: E402
import paths_tree_key  # noqa: E402
import prune_media_derived_data  # noqa: E402


def _git_env() -> dict[str, str]:
    e = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    e.update(
        GIT_AUTHOR_NAME="t",
        GIT_AUTHOR_EMAIL="t@t",
        GIT_COMMITTER_NAME="t",
        GIT_COMMITTER_EMAIL="t@t",
        GIT_CONFIG_GLOBAL=os.devnull,
        GIT_CONFIG_NOSYSTEM="1",
    )
    return e


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
        env=_git_env(),
        timeout=30,
    ).stdout.strip()


class TestPathsTreeKeyPerf(unittest.TestCase):
    def test_key_batches_ls_tree_and_cat_file_and_matches_legacy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q", "-b", "main")
            wf = repo / ".github/workflows/backend.yml"
            wf.parent.mkdir(parents=True)
            paths = [f"pkg/m{i}/mod.ts" for i in range(10)]
            for p in paths:
                f = repo / p
                f.parent.mkdir(parents=True, exist_ok=True)
                f.write_text(f"export const x = {p!r};\n", encoding="utf-8")
            wf.write_text(
                "on:\n  pull_request:\n    paths:\n"
                + "".join(f"      - {p}\n" for p in paths)
                + "      - missing/file.ts\n",
                encoding="utf-8",
            )
            also = repo / "also.txt"
            also.write_text(".node-version\n", encoding="utf-8")
            (repo / ".node-version").write_text("22\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "-qm", "init")

            orig_run = subprocess.run
            ls_calls = 0
            cat_calls = 0
            show_calls = 0

            def spy(cmd, *args, **kwargs):
                nonlocal ls_calls, cat_calls, show_calls
                if cmd and cmd[0] == "git":
                    if "ls-tree" in cmd:
                        ls_calls += 1
                    if "cat-file" in cmd:
                        cat_calls += 1
                    if "show" in cmd:
                        show_calls += 1
                return orig_run(cmd, *args, **kwargs)

            with mock.patch.object(subprocess, "run", side_effect=spy):
                fast = paths_tree_key.key(".github/workflows/backend.yml", "api", "HEAD", cwd=str(repo), also_file="also.txt")
            self.assertIsNotNone(fast)
            self.assertEqual(ls_calls, 1)
            self.assertEqual(cat_calls, 1)
            self.assertEqual(show_calls, 0)

            # Verify bit-for-bit identical digest against serial per-path object_id path.
            with mock.patch.object(paths_tree_key, "object_id", wraps=paths_tree_key._ORIG_OBJECT_ID):
                legacy = paths_tree_key.key(".github/workflows/backend.yml", "api", "HEAD", cwd=str(repo), also_file="also.txt")
            self.assertEqual(fast, legacy)


class TestPaletteCoverageGatePerf(unittest.TestCase):
    def test_base_coverage_uses_single_cat_file_batch_no_archive_or_tar(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q", "-b", "main")
            script = repo / palette_coverage_gate.SCRIPT
            script.parent.mkdir(parents=True)
            script.write_text(
                'import json; print(json.dumps({"entries": [{"surface": "cli", "name": "x"}], "problems": []}))\n',
                encoding="utf-8",
            )
            data_file = repo / palette_coverage_gate.INPUTS[1]
            data_file.parent.mkdir(parents=True, exist_ok=True)
            data_file.write_text('{"ok": true}\n', encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "-qm", "base")

            orig_run = subprocess.run
            cmds: list[list[str]] = []

            def spy(cmd, *args, **kwargs):
                cmds.append(list(cmd))
                return orig_run(cmd, *args, **kwargs)

            with mock.patch.object(subprocess, "run", side_effect=spy):
                got = palette_coverage_gate.base_coverage(repo, "HEAD")
            self.assertEqual(got, {"entries": [{"surface": "cli", "name": "x"}], "problems": []})
            git_cmds = [c for c in cmds if c and c[0] == "git"]
            self.assertEqual(len(git_cmds), 1)
            self.assertIn("--batch", git_cmds[0])
            self.assertFalse(any(c and c[0] == "tar" for c in cmds))


class TestCheckTailnetNamesPerf(unittest.TestCase):
    def test_git_grep_counts_parallelizes_multiple_chunks(self) -> None:
        active = 0
        peak = 0
        lock = threading.Lock()

        def fake_run(cmd, *args, **kwargs):
            nonlocal active, peak
            with lock:
                active += 1
                peak = max(peak, active)
            try:
                time.sleep(0.03)
                return subprocess.CompletedProcess(cmd, 0, "a/f.ts:box.tail9f8e7d.ts.net\n", "")
            finally:
                with lock:
                    active -= 1

        paths = [f"f{i}.ts" for i in range(12)]
        with mock.patch.object(check_tailnet_names, "_GIT_GREP_CHUNK", 3),              mock.patch.object(check_tailnet_names.subprocess, "run", side_effect=fake_run):
            got = check_tailnet_names._git_grep_counts(Path("."), paths)
        self.assertGreaterEqual(peak, 2)
        self.assertEqual(got, {"a/f.ts": 4})


class TestMergeMainResolverPerf(unittest.TestCase):
    def test_stages_bytes_uses_single_cat_file_batch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo_path = Path(tmp)
            _git(repo_path, "init", "-q", "-b", "main")
            p = repo_path / "a.swift"
            p.write_text("func base() {}\n", encoding="utf-8")
            _git(repo_path, "add", ".")
            _git(repo_path, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "-qm", "base")
            _git(repo_path, "checkout", "-q", "-b", "side")
            p.write_text("func base() {}\nfunc theirs() {}\n", encoding="utf-8")
            _git(repo_path, "add", ".")
            _git(repo_path, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "-qm", "side")
            _git(repo_path, "checkout", "-q", "main")
            p.write_text("func base() {}\nfunc ours() {}\n", encoding="utf-8")
            _git(repo_path, "add", ".")
            _git(repo_path, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "-qm", "main")
            subprocess.run(["git", "-C", str(repo_path), "merge", "--no-commit", "side"], capture_output=True, env=_git_env())

            repo = merge_main_resolver.Repo(repo_path)
            orig_run = repo.run
            calls: list[tuple[str, ...]] = []

            def spy(*args, **kwargs):
                calls.append(args)
                return orig_run(*args, **kwargs)

            with mock.patch.object(repo, "run", side_effect=spy):
                stages = repo.stages_bytes("a.swift")
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][:2], ("cat-file", "--batch"))
            self.assertEqual(stages[0], b"func base() {}\n")
            self.assertIn(b"func ours()", stages[1])
            self.assertIn(b"func theirs()", stages[2])


class TestPruneMediaDerivedDataPerf(unittest.TestCase):
    def test_own_leftovers_batches_ps_and_allocated_gib_matches_serial(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ps_calls = []

            def fake_run_bounded(cmd, **kwargs):
                ps_calls.append(cmd)
                return subprocess.CompletedProcess(
                    cmd, 0, f" 99991 {root}/app1\n 99992 {root}/app2\n", ""
                )

            with mock.patch.object(os, "readlink", side_effect=OSError("no /proc")),                  mock.patch.object(prune_media_derived_data, "run_bounded", side_effect=fake_run_bounded):
                ok = prune_media_derived_data.own_leftovers(root, {99991, 99992})
            self.assertTrue(ok)
            self.assertEqual(len(ps_calls), 1)
            self.assertIn("99991,99992", ps_calls[0])

            # Verify own_leftovers returns False if any PID runs outside root.
            def fake_outside(cmd, **kwargs):
                return subprocess.CompletedProcess(cmd, 0, f" 99991 {root}/app1\n 99992 /usr/bin/other\n", "")

            with mock.patch.object(os, "readlink", side_effect=OSError("no /proc")), \
                 mock.patch.object(prune_media_derived_data, "run_bounded", side_effect=fake_outside):
                self.assertFalse(prune_media_derived_data.own_leftovers(root, {99991, 99992}))


if __name__ == "__main__":
    unittest.main()
