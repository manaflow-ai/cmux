#!/usr/bin/env python3
"""Wave 171 CI performance verification tests.

Covers:
1. build_metrics: concurrent toolchain/git probes + scheme log parsing in build_receipt() and zero redundant full-log joins in parse_log().
2. user_visible_defaults: concurrent diff/ls-tree discovery and batched cat-file reads per ref in run() (zero git show forks).
3. relocation_test_owners: single git diff --raw reused across audit() + declaration_report(), batched routes blobs, and concurrent manifest_owners().
4. cargo_lock_local_versions: single git ls-files (or single os.scandir walk) for both Cargo.toml and Cargo.lock + parallel TOML parsing.
5. merge_main: single git config --get-regexp in cmux_remote() (preserving origin tie-breaker) and concurrent status + branch + remote checks in merge_main().
"""
from __future__ import annotations

import json
import os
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

import build_metrics  # noqa: E402
import cargo_lock_local_versions  # noqa: E402
import merge_main  # noqa: E402
import relocation_test_owners  # noqa: E402
import user_visible_defaults  # noqa: E402


def _git_env() -> dict[str, str]:
    return {
        **os.environ,
        "GIT_AUTHOR_NAME": "t",
        "GIT_AUTHOR_EMAIL": "t@t",
        "GIT_COMMITTER_NAME": "t",
        "GIT_COMMITTER_EMAIL": "t@t",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
    }


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
        env=_git_env(),
    ).stdout.strip()


class Wave171CiPerfTests(unittest.TestCase):
    def test_build_metrics_runs_probes_and_log_parsing_concurrently(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dd = Path(tmp)
            log_path = dd / "cmux-build.log"
            log_path.write_text(
                "COMPILATION_CACHE_ENABLE_PLUGIN = YES\n"
                "COMPILATION_CACHE_REMOTE_SERVICE_PATH = /tmp/cache.sock\n"
                "SwiftCompile normal arm64 Compiling Foo.swift (in target 'Demo' from project 'P')\n"
                "note: 3 hits / 5 cacheable tasks\n"
                "Build Timing Summary\n"
                "CompileSwiftSources (5 tasks) | 1.250 seconds\n",
                encoding="utf-8",
            )
            barrier = threading.Barrier(5, timeout=5.0)

            def fake_cmd(*argv: str) -> str:
                barrier.wait()
                return " ".join(argv)

            with mock.patch.dict(os.environ, {"GITHUB_SHA": ""}, clear=False), \
                    mock.patch.object(build_metrics, "command_output", side_effect=fake_cmd):
                receipt = build_metrics.build_receipt(dd, 2.5)

            self.assertEqual(receipt["aggregate"]["cache_backend"], "fleet")
            self.assertEqual(receipt["aggregate"]["cache_hits"], 3)
            self.assertEqual(receipt["aggregate"]["cache_misses"], 2)
            self.assertEqual(receipt["aggregate"]["swift_compile_events"], 1)
            self.assertEqual(receipt["source"]["revision"], "git rev-parse HEAD")
            self.assertEqual(receipt["source"]["tree"], "git rev-parse HEAD^{tree}")

    def test_user_visible_defaults_batches_reads_and_overlaps_discovery(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q")
            (repo / "schemas" / "settings" / "source").mkdir(parents=True)
            (repo / "plans" / "cmux-next").mkdir(parents=True)
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "schemas" / "settings" / "source" / "app.json").write_text(
                json.dumps({"key": "banner.show", "kind": "bool", "default": False}) + "\n",
                encoding="utf-8",
            )
            (repo / "plans" / "cmux-next" / "action-surfaces.json").write_text(
                json.dumps({"actions": []}) + "\n",
                encoding="utf-8",
            )
            (repo / "scripts" / "ci" / "user-visible-defaults.json").write_text(
                json.dumps({"watch": [{"name": "Banner", "ids": ["setting.banner.*"]}]}) + "\n",
                encoding="utf-8",
            )
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "base")
            base = _git(repo, "rev-parse", "HEAD")

            (repo / "schemas" / "settings" / "source" / "app.json").write_text(
                json.dumps({"key": "banner.show", "kind": "bool", "default": True}) + "\n",
                encoding="utf-8",
            )
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "flip")
            head = _git(repo, "rev-parse", "HEAD")

            real_run = subprocess.run
            calls: list[list[str]] = []
            lock = threading.Lock()

            def spy_run(cmd, *a, **kw):
                with lock:
                    calls.append(list(cmd))
                return real_run(cmd, *a, **kw)

            with mock.patch.object(user_visible_defaults, "ROOT", repo), \
                    mock.patch.object(user_visible_defaults.subprocess, "run", side_effect=spy_run):
                found = user_visible_defaults.run(base, head)

            self.assertEqual(len(found), 1)
            self.assertEqual(found[0].rule, "Banner")
            show_calls = [c for c in calls if "show" in c]
            cat_calls = [c for c in calls if "cat-file" in c]
            self.assertEqual(len(show_calls), 0, f"expected 0 git show forks, got {show_calls}")
            self.assertEqual(len(cat_calls), 2, f"expected 1 cat-file per ref, got {cat_calls}")

    def test_relocation_test_owners_batches_routes_and_reuses_single_diff(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q")
            (repo / "scripts" / "cmux-next").mkdir(parents=True)
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "cmux-tui" / "crates" / "a" / "src").mkdir(parents=True)
            (repo / "cmux-tui" / "crates" / "b" / "src").mkdir(parents=True)
            (repo / "scripts" / "cmux-next" / "fast-tier.json").write_text(json.dumps({"entries": []}) + "\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "swift-linux-packages.txt").write_text("# empty\n", encoding="utf-8")
            (repo / "cmux-tui" / "crates" / "a" / "Cargo.toml").write_text('[package]\nname = "a"\nversion = "0.1.0"\n', encoding="utf-8")
            (repo / "cmux-tui" / "crates" / "b" / "Cargo.toml").write_text('[package]\nname = "b"\nversion = "0.1.0"\n', encoding="utf-8")
            (repo / "cmux-tui" / "crates" / "a" / "src" / "t_tests.rs").write_text("#[test]\nfn my_case() {}\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "base")
            base = _git(repo, "rev-parse", "HEAD")

            (repo / "cmux-tui" / "crates" / "a" / "src" / "t_tests.rs").unlink()
            (repo / "cmux-tui" / "crates" / "b" / "src" / "t_tests.rs").write_text("#[test]\nfn my_case() {}\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "move")
            head = _git(repo, "rev-parse", "HEAD")

            real_run = subprocess.run
            calls: list[list[str]] = []
            lock = threading.Lock()

            def spy_run(cmd, *a, **kw):
                with lock:
                    calls.append(list(cmd))
                return real_run(cmd, *a, **kw)

            with mock.patch.object(relocation_test_owners.MOVE.subprocess, "run", side_effect=spy_run):
                rep = relocation_test_owners.audit(repo, base, head, split_tests=True)

            self.assertEqual(len(rep["findings"]), 1)
            self.assertEqual(rep["findings"][0]["status"], "review_owner_change")
            diff_calls = [c for c in calls if "diff" in c and "--raw" in c]
            show_calls = [c for c in calls if "show" in c]
            self.assertEqual(len(diff_calls), 1, f"expected single git diff --raw, got {diff_calls}")
            self.assertEqual(len(show_calls), 0, f"expected 0 git show forks for routes, got {show_calls}")

    def test_cargo_lock_local_versions_single_ls_files_call(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q")
            for i in range(6):
                d = repo / "crates" / f"c{i}"
                d.mkdir(parents=True)
                (d / "Cargo.toml").write_text(f'[package]\nname = "c{i}"\nversion = "0.2.0"\n', encoding="utf-8")
            (repo / "Cargo.lock").write_text(
                '[[package]]\nname = "c0"\nversion = "0.1.0"\n',
                encoding="utf-8",
            )
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "init")

            real_run = subprocess.run
            calls: list[list[str]] = []

            def spy_run(cmd, *a, **kw):
                calls.append(list(cmd))
                return real_run(cmd, *a, **kw)

            with mock.patch.object(cargo_lock_local_versions.subprocess, "run", side_effect=spy_run):
                problems = cargo_lock_local_versions.stale_entries(repo)

            self.assertEqual(len(problems), 1)
            self.assertIn("c0 0.1.0", problems[0])
            ls_calls = [c for c in calls if "ls-files" in c]
            self.assertEqual(len(ls_calls), 1, f"expected single git ls-files call, got {ls_calls}")

    def test_merge_main_cmux_remote_single_git_config_call_and_origin_tiebreak(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q")
            _git(repo, "remote", "add", "fork1", "https://github.com/someone/other.git")
            _git(repo, "remote", "add", "aaa.cmux", "https://github.com/manaflow-ai/cmux.git")
            _git(repo, "remote", "add", "origin", "https://github.com/manaflow-ai/cmux.git")

            real_run = subprocess.run
            calls: list[list[str]] = []

            def spy_run(cmd, *a, **kw):
                calls.append(list(cmd))
                return real_run(cmd, *a, **kw)

            with mock.patch.object(merge_main.subprocess, "run", side_effect=spy_run):
                found = merge_main.cmux_remote(repo)

            self.assertEqual(found, "origin")
            self.assertEqual(len(calls), 1, f"expected single git config call, got {calls}")


if __name__ == "__main__":
    unittest.main()
