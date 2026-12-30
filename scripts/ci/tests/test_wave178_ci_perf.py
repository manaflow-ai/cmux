#!/usr/bin/env python3
"""Unit tests for Wave 178 non-Prism CI performance optimizations."""
from __future__ import annotations

import argparse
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

import base_merge_warning  # noqa: E402
import cmux_tui_branch_inputs  # noqa: E402
import count_caps  # noqa: E402
import relay_deploy_plan  # noqa: E402
import web_coalesce  # noqa: E402


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()


def _init_repo(repo: Path) -> None:
    _git(repo, "init", "-q", "-b", "main")
    _git(repo, "config", "user.email", "wave178@example.com")
    _git(repo, "config", "user.name", "Wave 178")


class Wave178CiPerfTests(unittest.TestCase):
    def test_count_caps_new_since_batches_base_blobs_and_deduplicates_files(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _init_repo(repo)
            crates = repo / "cmux-tui/crates/demo/src"
            crates.mkdir(parents=True)
            rs1 = crates / "one.rs"
            rs2 = crates / "two.rs"
            rs1.write_text(
                "const MAX_EXISTING: usize = 8;\n"
                "fn a() { if n >= MAX_EXISTING { return Err(1); } }\n",
                encoding="utf-8",
            )
            rs2.write_text("fn ok() {}\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "base")
            base_sha = _git(repo, "rev-parse", "HEAD")

            # Add two new caps in one.rs (alongside existing) and one cap in two.rs
            rs1.write_text(
                "const MAX_EXISTING: usize = 8;\n"
                "const MAX_ADDED_A: usize = 16;\n"
                "const MAX_ADDED_B: usize = 32;\n"
                "fn a() { if n >= MAX_EXISTING { return Err(1); } "
                "if n >= MAX_ADDED_A { return Err(2); } "
                "if n >= MAX_ADDED_B { return Err(3); } }\n",
                encoding="utf-8",
            )
            rs2.write_text(
                "const MAX_NEW_FILE_CAP: usize = 4;\n"
                "fn b() { if n >= MAX_NEW_FILE_CAP { return Err(1); } }\n",
                encoding="utf-8",
            )
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "head")

            caps = count_caps.scan(repo)
            orig_run = subprocess.run
            calls: list[list[str]] = []

            def spy(argv, *a, **kw):
                calls.append(list(argv))
                return orig_run(argv, *a, **kw)

            with mock.patch.object(count_caps.subprocess, "run", side_effect=spy):
                added = count_caps.new_since(repo, base_sha, caps)

            self.assertEqual(
                {c["name"] for c in added},
                {"MAX_ADDED_A", "MAX_ADDED_B", "MAX_NEW_FILE_CAP"},
            )
            batch_calls = [c for c in calls if "cat-file" in c and "--batch" in c]
            show_calls = [c for c in calls if "show" in c]
            self.assertEqual(len(batch_calls), 1)
            self.assertEqual(len(show_calls), 0)

    def test_relay_deploy_plan_batches_objects_and_detects_migrations(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _init_repo(repo)
            wrangler = repo / relay_deploy_plan.WRANGLER
            routing = repo / relay_deploy_plan.ROUTING
            wrangler.parent.mkdir(parents=True)
            routing.parent.mkdir(parents=True)
            wrangler.write_text('[[migrations]]\ntag = "v1"\n', encoding="utf-8")
            routing.write_text('fn r() { if path == "/version" {} }\n', encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "c1")
            c1 = _git(repo, "rev-parse", "HEAD")

            wrangler.write_text('[[migrations]]\ntag = "v1"\n[[migrations]]\ntag = "v2"\n', encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "c2")
            c2 = _git(repo, "rev-parse", "HEAD")

            orig_run = subprocess.run
            calls: list[list[str]] = []

            def spy(argv, *a, **kw):
                calls.append(list(argv))
                return orig_run(argv, *a, **kw)

            args = argparse.Namespace(
                repo=str(repo),
                tip=c2,
                event="push",
                ref="refs/heads/feat-cmux-next",
                action="deploy",
                target="both",
                rollback_to="",
                served_staging=c1,
                served_production=c1,
            )
            with mock.patch.object(relay_deploy_plan.subprocess, "run", side_effect=spy):
                res = relay_deploy_plan.plan(args)

            self.assertEqual(res["mode"], "deploy")
            self.assertEqual(res["migrations_changed"], "true")
            self.assertEqual(res["staging"], "true")
            self.assertEqual(res["production"], "true")
            batch_calls = [c for c in calls if "cat-file" in c and "--batch" in c]
            show_calls = [c for c in calls if "show" in c]
            self.assertEqual(len(batch_calls), 1)
            self.assertEqual(len(show_calls), 0)

            # Rollback by SHA also resolves via batch with zero `git show` forks.
            calls.clear()
            rb_args = argparse.Namespace(
                repo=str(repo),
                tip=c2,
                event="workflow_dispatch",
                ref="refs/heads/feat-cmux-next",
                action="rollback",
                target="staging",
                rollback_to=c1,
                served_staging=c2,
                served_production=c2,
            )
            with mock.patch.object(relay_deploy_plan.subprocess, "run", side_effect=spy):
                rb = relay_deploy_plan.plan(rb_args)
            self.assertEqual(rb["mode"], "sha")
            self.assertEqual(rb["sha"], c1)
            self.assertEqual(rb["migrations_changed"], "true")
            self.assertEqual(len([c for c in calls if "show" in c]), 0)

    def test_cmux_tui_branch_inputs_batches_prefetch_and_parallelizes_tree_keys(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _init_repo(repo)
            inputs_file = repo / cmux_tui_branch_inputs.tree_key.INPUTS_PATH
            inputs_file.parent.mkdir(parents=True)
            inputs_file.write_text("a.txt\n", encoding="utf-8")
            (repo / "a.txt").write_text("v1\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "c1")
            c1 = _git(repo, "rev-parse", "HEAD")

            (repo / "a.txt").write_text("v2\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "c2")
            c2 = _git(repo, "rev-parse", "HEAD")

            (repo / "a.txt").write_text("v3\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "c3")
            c3 = _git(repo, "rev-parse", "HEAD")

            orig_rb = cmux_tui_branch_inputs.run_bounded
            calls: list[list[str]] = []

            def spy(argv, *a, **kw):
                calls.append(list(argv))
                return orig_rb(argv, *a, **kw)

            with (
                mock.patch.object(cmux_tui_branch_inputs.tree_key, "ROOT", repo),
                mock.patch.object(cmux_tui_branch_inputs, "run_bounded", side_effect=spy),
            ):
                cmux_tui_branch_inputs._prefetch_inputs_blobs([c1, c2, c3, c1], time.monotonic() + 30)

            self.assertEqual(len(calls), 1)
            self.assertIn("--batch", calls[0])

            # Verify tree_key calls overlap concurrently inside verdict()
            active = 0
            peak = 0
            lock = threading.Lock()

            def fake_tree_key(rev: str, version: str) -> str:
                nonlocal active, peak
                with lock:
                    active += 1
                    peak = max(peak, active)
                time.sleep(0.05)
                with lock:
                    active -= 1
                return f"key-{rev[:8]}"

            def fake_git(*args: str, lazy: bool = False, deadline: float = 0.0) -> str:
                if args[0] == "log":
                    return ""
                if args[0] == "rev-parse" and "--is-shallow-repository" in args:
                    return "false"
                if args[0] == "merge-base":
                    return c1
                if args[0] == "rev-parse":
                    return c3
                return ""

            with (
                mock.patch.object(cmux_tui_branch_inputs, "git", side_effect=fake_git),
                mock.patch.object(cmux_tui_branch_inputs.tree_key, "tree_key", side_effect=fake_tree_key),
            ):
                unchanged, reason = cmux_tui_branch_inputs.verdict("refs/heads/fix/foo", c2, "feat-cmux-next", "21.days")
            self.assertTrue(unchanged)
            self.assertIn("moved its tree key", reason)
            self.assertGreaterEqual(peak, 3)

    def test_base_merge_warning_batches_commit_verification(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _init_repo(repo)
            (repo / "f.txt").write_text("1\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "c1")
            c1 = _git(repo, "rev-parse", "HEAD")
            (repo / "f.txt").write_text("2\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "c2")
            c2 = _git(repo, "rev-parse", "HEAD")
            missing = "deadbeef" * 5

            orig_rb = base_merge_warning.run_bounded
            calls: list[list[str]] = []

            def spy(argv, *a, **kw):
                calls.append(list(argv))
                return orig_rb(argv, *a, **kw)

            with mock.patch.object(base_merge_warning, "run_bounded", side_effect=spy):
                found = base_merge_warning._verify_commits_batch(repo, [c1, missing, c2, c1])

            self.assertEqual(found, {c1, c2})
            self.assertEqual(len(calls), 1)
            self.assertIn("--batch-check=%(objecttype)", calls[0])

    def test_web_coalesce_batches_exists_and_overlaps_choose_bisect_base(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _init_repo(repo)
            wv = repo / "webviews"
            wv.mkdir()
            (wv / "a.test.ts").write_text("test('a')\n", encoding="utf-8")
            (wv / "b.test.ts").write_text("test('b')\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "c1")
            c1 = _git(repo, "rev-parse", "HEAD")
            (wv / "c.test.ts").write_text("test('c')\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "c2")
            c2 = _git(repo, "rev-parse", "HEAD")

            orig_cwd = os.getcwd()
            try:
                os.chdir(repo)
                orig_run = subprocess.run
                calls: list[list[str]] = []

                def spy(argv, *a, **kw):
                    calls.append(list(argv))
                    return orig_run(argv, *a, **kw)

                with mock.patch.object(web_coalesce.subprocess, "run", side_effect=spy):
                    present = web_coalesce._existing_files(c1, ["a.test.ts", "c.test.ts", "b.test.ts", "missing.ts"])
                self.assertEqual(
                    present,
                    {"a.test.ts": True, "c.test.ts": False, "b.test.ts": True, "missing.ts": False},
                )
                self.assertEqual(len(calls), 1)
                self.assertIn("--batch-check=%(objecttype)", calls[0])

                # choose_bisect_base overlaps merge-base and rev-list
                active = 0
                peak = 0
                lock = threading.Lock()

                def fake_git(*args: str, cwd=None) -> str:
                    nonlocal active, peak
                    with lock:
                        active += 1
                        peak = max(peak, active)
                    time.sleep(0.05)
                    with lock:
                        active -= 1
                    return "5" if "rev-list" in args else ""

                with mock.patch.object(web_coalesce, "git", side_effect=fake_git):
                    chosen, source = web_coalesce.choose_bisect_base(c1, c1, c2)
                self.assertEqual((chosen, source), (c1, "last-known-green"))
                self.assertEqual(peak, 2)
            finally:
                os.chdir(orig_cwd)


if __name__ == "__main__":
    unittest.main()
