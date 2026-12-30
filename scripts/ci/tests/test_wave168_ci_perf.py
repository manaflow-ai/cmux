#!/usr/bin/env python3
"""Wave 168 CI performance verification tests.

Covers:
1. web_coalesce: single batched `git diff-tree --stdin` in routed_points() and single `git log` in bisect().
2. cmux_next_base_merge_carry: concurrent parent `in_base` checks and concurrent `passed_at` + `merge_base`.
3. pr_owned_findings: concurrent `git show`/`diff` in manifest_changes_rules(), concurrent manifests, and batched baseline diff.
4. tip_compile_watch: in-memory log buffering in compile_here() (no disk re-read) and concurrent `is_ancestor` checks.
"""
from __future__ import annotations

import argparse
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import cmux_next_base_merge_carry as carry  # noqa: E402
import pr_owned_findings  # noqa: E402
import tip_compile_watch  # noqa: E402
import web_coalesce  # noqa: E402


class Wave168CiPerfTests(unittest.TestCase):
    def test_web_coalesce_routed_points_folds_diffs_into_single_git_diff_tree(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            env = {
                **os.environ,
                "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@t",
                "GIT_COMMITTER_NAME": "t",
                "GIT_COMMITTER_EMAIL": "t@t",
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_NOSYSTEM": "1",
            }

            def g(*args: str) -> str:
                return subprocess.run(
                    ["git", "-C", str(repo), *args],
                    check=True, capture_output=True, text=True, env=env,
                ).stdout.strip()

            g("init", "-q")
            (repo / "README.md").write_text("base\n", encoding="utf-8")
            g("add", ".")
            g("commit", "-qm", "c0 base")
            c0 = g("rev-parse", "HEAD")

            (repo / "docs").mkdir()
            (repo / "docs/a.md").write_text("doc\n", encoding="utf-8")
            g("add", ".")
            g("commit", "-qm", "c1 docs")
            c1 = g("rev-parse", "HEAD")

            (repo / "webviews/src").mkdir(parents=True)
            (repo / "webviews/src/app.tsx").write_text("export const x = 1;\n", encoding="utf-8")
            g("add", ".")
            g("commit", "-qm", "c2 webview (#101)")
            c2 = g("rev-parse", "HEAD")

            g("commit", "--allow-empty", "-qm", "c3 empty")
            c3 = g("rev-parse", "HEAD")

            (repo / "webviews/src/app.tsx").write_text("export const x = 2;\n", encoding="utf-8")
            g("add", ".")
            g("commit", "-qm", "c4 webview (#102)")
            c4 = g("rev-parse", "HEAD")

            commits = [c0, c1, c2, c3, c4]
            real_run = subprocess.run
            calls: list[list[str]] = []

            def spy_run(cmd, *a, **kw):
                calls.append(list(cmd))
                return real_run(cmd, *a, **kw)

            prev_cwd = os.getcwd()
            try:
                os.chdir(repo)
                with mock.patch.object(web_coalesce.subprocess, "run", side_effect=spy_run):
                    points = web_coalesce.routed_points(commits)
            finally:
                os.chdir(prev_cwd)

            self.assertEqual(points, [2, 4])
            diff_tree_calls = [c for c in calls if c[:2] == ["git", "diff-tree"]]
            self.assertEqual(len(diff_tree_calls), 1)
            self.assertEqual([c for c in calls if c[:2] == ["git", "diff"]], [])

    def test_web_coalesce_bisect_folds_rev_list_and_subjects_into_single_git_log(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            env = {
                **os.environ,
                "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@t",
                "GIT_COMMITTER_NAME": "t",
                "GIT_COMMITTER_EMAIL": "t@t",
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_NOSYSTEM": "1",
            }

            def g(*args: str) -> str:
                return subprocess.run(
                    ["git", "-C", str(repo), *args],
                    check=True, capture_output=True, text=True, env=env,
                ).stdout.strip()

            g("init", "-q")
            (repo / "README.md").write_text("0\n", encoding="utf-8")
            g("add", ".")
            g("commit", "-qm", "base")
            base = g("rev-parse", "HEAD")

            (repo / "docs.md").write_text("1\n", encoding="utf-8")
            g("add", ".")
            g("commit", "-qm", "docs only (#77)")
            head = g("rev-parse", "HEAD")

            results_file = repo / "res.json"
            results_file.write_text(json.dumps({"a.test.ts": False}), encoding="utf-8")
            report_file = repo / "report.json"

            real_run = subprocess.run
            git_cmds: list[list[str]] = []

            def spy_run(cmd, *a, **kw):
                if cmd and cmd[0] == "git":
                    git_cmds.append(list(cmd))
                return real_run(cmd, *a, **kw)

            args = argparse.Namespace(
                base=base,
                last_known_green="",
                head=head,
                results=[str(results_file)],
                history=None,
                probe=str(repo / "probe.sh"),
                report=str(report_file),
                max_probes=2,
                run_url="",
            )
            prev_cwd = os.getcwd()
            try:
                os.chdir(repo)
                with mock.patch.object(web_coalesce.subprocess, "run", side_effect=spy_run), \
                        mock.patch("sys.stdout", io.StringIO()):
                    rc = web_coalesce.bisect(args)
            finally:
                os.chdir(prev_cwd)

            self.assertEqual(rc, 0)
            self.assertEqual([c for c in git_cmds if c[:2] == ["git", "rev-list"]], [])
            log_cmds = [c for c in git_cmds if c[:2] == ["git", "log"]]
            self.assertEqual(len(log_cmds), 1)
            self.assertIn("--format=%H%x00%s", log_cmds[0])

    def test_base_merge_carry_overlaps_parent_checks_and_passed_at_with_merge_base(self) -> None:
        h, b, x, m = "a" * 40, "b" * 40, "c" * 40, "d" * 40
        parent_barrier = threading.Barrier(2, timeout=5.0)
        detail_barrier = threading.Barrier(2, timeout=5.0)

        class ConcurrentApi:
            def get(self, path: str):
                if path.endswith("...feat-cmux-next?per_page=1"):
                    parent_barrier.wait()
                    sha = path.split("/compare/", 1)[1].split("...", 1)[0]
                    return {"status": "ahead" if sha == b else "diverged"}
                if "/actions/workflows/cmux-next.yml/runs?head_sha=" in path:
                    detail_barrier.wait()
                    return {"workflow_runs": [{"id": 99, "head_sha": h, "status": "completed", "conclusion": "success"}]}
                if f"/compare/{h}...{b}?per_page=1" in path:
                    detail_barrier.wait()
                    return {"status": "diverged", "merge_base_commit": {"sha": x}}
                raise AssertionError(path)

        def fake_git(*args: str, cwd: str | None = None) -> str:
            return f"tree {'e' * 40}\nparent {h}\nparent {b}\n\nMerge"

        older, run_id, _why = carry.decide(
            ConcurrentApi(),
            "manaflow-ai/cmux",
            m,
            "feat-cmux-next",
            "",
            git=fake_git,
            tree_check=lambda *a, **k: True,
        )
        self.assertEqual((older, run_id), (h, 99))

    def test_pr_owned_findings_parallelizes_manifest_git_calls_and_batches_baselines(self) -> None:
        # 1. manifest_changes_rules runs show old, show new, and diff concurrently.
        git_barrier = threading.Barrier(3, timeout=5.0)
        old_manifest = "let p = Package(\n  dependencies: [\n    .package(path: \"A\"),\n  ]\n)\n"
        new_manifest = "let p = Package(\n  dependencies: [\n    .package(path: \"A\"),\n    .package(path: \"B\"),\n  ]\n)\n"
        diff_out = "@@ -3,0 +4,1 @@\n+    .package(path: \"B\"),\n"

        def fake_git(*cmd: str) -> str:
            git_barrier.wait()
            if cmd == ("show", "base123:Packages/Demo/Package.swift"):
                return old_manifest
            if cmd == ("show", "HEAD:Packages/Demo/Package.swift"):
                return new_manifest
            if cmd[0] == "diff":
                return diff_out
            raise AssertionError(cmd)

        with mock.patch.object(pr_owned_findings, "git", side_effect=fake_git):
            self.assertFalse(pr_owned_findings.manifest_changes_rules("Packages/Demo/Package.swift", "base123"))

        # 2. rule_changes_for checks multiple manifests concurrently.
        mf_barrier = threading.Barrier(2, timeout=5.0)

        def fake_check(path: str, base_parent: str) -> bool:
            mf_barrier.wait()
            return path.endswith("B/Package.swift")

        with mock.patch.object(pr_owned_findings, "manifest_changes_rules", side_effect=fake_check):
            got = pr_owned_findings.rule_changes_for(
                {"Packages/A/Package.swift", "Packages/B/Package.swift"},
                re.compile(r"Package\.swift$"),
                re.compile(r"Package\.swift$"),
                "base123",
            )
        self.assertEqual(got, ["Packages/B/Package.swift"])

        # 3. baseline_owned_paths folds N baseline files into 1 single git diff call.
        diff_calls: list[tuple[str, ...]] = []

        def fake_baseline_git(*cmd: str) -> str:
            diff_calls.append(cmd)
            return "+Packages/Core/Sources/A.swift:12\n-ios/App/B.swift:4\n"

        with mock.patch.object(pr_owned_findings, "git", side_effect=fake_baseline_git):
            owned = pr_owned_findings.baseline_owned_paths("base123", ["b1.txt", "b2.txt", "b3.txt"])
        self.assertEqual(len(diff_calls), 1)
        self.assertEqual(diff_calls[0][-3:], ("b1.txt", "b2.txt", "b3.txt"))
        self.assertEqual(owned, {"Packages/Core/Sources/A.swift", "ios/App/B.swift"})

    def test_tip_compile_watch_streams_without_rereading_log_and_parallelizes_ancestry(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / "tip.log"
            with mock.patch.dict(os.environ, {"TIP_COMPILE_COMMAND": "printf 'line1\\nline2\\n'"}), \
                    mock.patch("sys.stdout", io.StringIO()), \
                    mock.patch.object(Path, "read_text", side_effect=AssertionError("should not re-read log")):
                rc, text = tip_compile_watch.compile_here(root, log)
            self.assertEqual(rc, 0)
            self.assertEqual(text, "line1\nline2\n")
            self.assertEqual(log.read_bytes(), b"line1\nline2\n")

            tip, good, known = "1" * 40, "2" * 40, "3" * 40
            anc_barrier = threading.Barrier(3, timeout=5.0)

            def fake_is_ancestor(_repo: Path, older: str, newer: str) -> bool:
                anc_barrier.wait()
                if (older, newer) == (good, tip):
                    return True
                if (older, newer) == (known, tip):
                    return True
                if (older, newer) == (known, good):
                    return False
                raise AssertionError((older, newer))

            def fake_git(_repo: Path, *args: str, check: bool = True) -> str:
                if args == ("rev-parse", "HEAD"):
                    return tip
                if args[:3] == ("log", "-1", "--format=%s"):
                    return "break build (#42)"
                raise AssertionError(args)

            out_json = root / "out.json"
            watch_args = argparse.Namespace(
                repo=str(root),
                good=good,
                known_culprit=known,
                out=str(out_json),
                logs=str(root / "logs"),
            )
            red_output = "error[E0308]: mismatched types\n  --> src/lib.rs:10:5\n"
            with mock.patch.object(tip_compile_watch, "git", side_effect=fake_git), \
                    mock.patch.object(tip_compile_watch, "compile_here", return_value=(1, red_output)), \
                    mock.patch.object(tip_compile_watch, "is_ancestor", side_effect=fake_is_ancestor), \
                    mock.patch("sys.stdout", io.StringIO()):
                rc = tip_compile_watch.watch(watch_args)

            self.assertEqual(rc, 0)
            saved = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual(saved["culprit"], known)
            self.assertEqual(saved["pr"], 42)


if __name__ == "__main__":
    unittest.main()
