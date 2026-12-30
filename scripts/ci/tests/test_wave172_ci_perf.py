#!/usr/bin/env python3
"""Wave 172 CI performance verification tests.

Covers:
1. piece_swap: single `git log -1 --format=%P%n%s` overlapped with `changed()` in manifest(), concurrent `git var` probes in identity_env(), and parallel per-piece diff checks in live_verdicts().
2. oops/fixit_lint: concurrent preflight git checks (`rev-parse`, `status`, `diff`) in fix().
3. affected_tests_replay: batched `git log --no-walk` subjects + deduplicated parallel `git grep` in tap_failures(), atomic `cached_gh`, and parallel run-jobs / failed-job log reads in collect().
4. app_ffi_pin: parallel multi-crate directory scanning in not_built().
5. display_suites: parallel multi-target Swift test directory scanning in display_suites().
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
OOPS_DIR = CI_DIR / "oops"
for d in (str(CI_DIR), str(OOPS_DIR)):
    if d not in sys.path:
        sys.path.insert(0, d)

import affected_tests_replay  # noqa: E402
import app_ffi_pin  # noqa: E402
import display_suites  # noqa: E402
import fixit_lint  # noqa: E402
import piece_swap  # noqa: E402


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


class Wave172CiPerfTests(unittest.TestCase):
    def test_piece_swap_manifest_folds_log_parents_and_identity_env_overlaps(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q")
            (repo / "a.txt").write_text("1\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "base")
            (repo / "a.txt").write_text("2\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "change a (#42)")
            sha = _git(repo, "rev-parse", "HEAD")

            classifier = piece_swap.Classifier({"classes": [], "piece_roots": []})
            real_run = subprocess.run
            calls: list[list[str]] = []
            lock = threading.Lock()

            def spy_run(cmd, *a, **kw):
                with lock:
                    calls.append(list(cmd))
                return real_run(cmd, *a, **kw)

            with mock.patch.object(piece_swap.subprocess, "run", side_effect=spy_run):
                m = piece_swap.manifest(sha, classifier, cwd=repo, live=False)
            self.assertEqual(m["subject"], "change a (#42)")
            self.assertEqual(m["parents"], 1)
            rev_list_calls = [c for c in calls if "rev-list" in c]
            self.assertEqual(rev_list_calls, [], f"expected 0 git rev-list forks, got {rev_list_calls}")

            # identity_env overlaps GIT_AUTHOR_IDENT and GIT_COMMITTER_IDENT probes.
            barrier = threading.Barrier(2, timeout=5.0)

            def fake_var(cmd, *a, **kw):
                barrier.wait()
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")

            with mock.patch.object(piece_swap.subprocess, "run", side_effect=fake_var):
                env = piece_swap.identity_env(cwd=repo)
            self.assertEqual(env["GIT_AUTHOR_NAME"], piece_swap.SWAP_IDENT[0])
            self.assertEqual(env["GIT_COMMITTER_NAME"], piece_swap.SWAP_IDENT[0])

    def test_fixit_lint_overlaps_preflight_git_checks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            barrier = threading.Barrier(3, timeout=5.0)

            def fake_git(_repo: Path, *args: str, check: bool = True) -> str:
                barrier.wait()
                if args[0] == "rev-parse":
                    return "deadbeef"
                if args[0] == "status":
                    return ""
                return "web/a.ts\n"

            with mock.patch.object(fixit_lint, "git", side_effect=fake_git):
                res = fixit_lint.fix(repo, "00000000", "11111111", "lint.py", repo / "out", 30.0)
            self.assertIsNone(res)

    def test_affected_tests_replay_batches_subjects_and_parallelizes_greps_and_collect(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q")
            (repo / "tests").mkdir()
            (repo / "tests" / "test_a.py").write_text("def test_alpha():\n    pass\n", encoding="utf-8")
            (repo / "tests" / "test_b.py").write_text("def test_beta():\n    pass\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "c0 (#10)")
            c0 = _git(repo, "rev-parse", "HEAD")

            (repo / "tests" / "test_a.py").write_text("def test_alpha():\n    assert True\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "c1 (#11)")
            c1 = _git(repo, "rev-parse", "HEAD")

            (repo / "tests" / "test_b.py").write_text("def test_beta():\n    assert True\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "c2 (#12)")
            c2 = _git(repo, "rev-parse", "HEAD")

            history = {
                "tests": {
                    "t1": {
                        "workflow": "ci.yml",
                        "job": "guards",
                        "test": "test_alpha (tests.test_a.T)",
                        "events": {
                            c0: {"outcome": "pass"},
                            c1: {"outcome": "fail"},
                            c2: {"outcome": "fail"},
                        },
                    },
                    "t2": {
                        "workflow": "ci.yml",
                        "job": "guards",
                        "test": "test_beta (tests.test_b.T)",
                        "events": {
                            c0: {"outcome": "pass"},
                            c1: {"outcome": "fail"},
                            c2: {"outcome": "fail"},
                        },
                    },
                }
            }
            real_run = subprocess.run
            calls: list[list[str]] = []
            lock = threading.Lock()

            def spy_run(cmd, *a, **kw):
                with lock:
                    calls.append(list(cmd))
                return real_run(cmd, *a, **kw)

            with mock.patch.object(affected_tests_replay, "ROOT", repo), \
                    mock.patch.object(affected_tests_replay.subprocess, "run", side_effect=spy_run):
                out = affected_tests_replay.tap_failures(history, [c0, c1, c2])

            self.assertEqual(out["prs"], [11])
            self.assertEqual({f["test"] for f in out["failures"]}, {"tests/test_a.py", "tests/test_b.py"})
            log_calls = [c for c in calls if "log" in c]
            self.assertEqual(len(log_calls), 1, f"expected 1 git log call for unique SHAs, got {log_calls}")

            # Verify collect() fetches failed-job logs concurrently.
            log_barrier = threading.Barrier(2, timeout=5.0)
            out_file = repo / "collected.json"

            def fake_gh(*args: str) -> str:
                ep = args[-1]
                if "/pulls?" in ep:
                    return json.dumps([{"number": 7, "merged_at": "2026-12-01T01:00:00Z", "updated_at": "2026-12-01T01:00:00Z", "head": {"ref": "lane/x"}}])
                if "/workflows/" in ep:
                    return json.dumps({"workflow_runs": [{"id": 99, "head_branch": "lane/x", "head_sha": c1, "pull_requests": [{"number": 7}]}]})
                if "/runs/99/jobs" in ep:
                    return json.dumps({"jobs": [
                        {"id": 1001, "name": "job-1", "conclusion": "failure"},
                        {"id": 1002, "name": "job-2", "conclusion": "failure"},
                    ]})
                if "/jobs/" in ep and "/logs" in ep:
                    log_barrier.wait()
                    return "##[group]Run pytest\nFAILED tests/test_a.py::test_alpha\n##[error]fail\n"
                return "{}"

            with mock.patch.object(affected_tests_replay, "TEST_WORKFLOWS", ("ci.yml",)), \
                    mock.patch.object(affected_tests_replay, "gh", side_effect=fake_gh), \
                    mock.patch.object(affected_tests_replay.glaeda_log, "cached_job_log", return_value=None):
                rc = affected_tests_replay.collect("2026-12-01T00:00:00Z", "2026-12-02T00:00:00Z", out_file, 10)
            self.assertEqual(rc, 0)
            saved = json.loads(out_file.read_text(encoding="utf-8"))
            self.assertEqual(saved["prs"], [7])

    def test_app_ffi_pin_not_built_scans_multiple_crates_accurately(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for i in range(4):
                crate = root / "crates" / f"c{i}"
                (crate / "src").mkdir(parents=True)
                (crate / "Cargo.toml").write_text(f'[package]\nname = "c{i}"\nversion = "0.1.0"\n', encoding="utf-8")
                if i == 1:
                    (crate / "src" / "lib.rs").write_text('const X: &str = include_str!("../tests/v.txt");\n', encoding="utf-8")
                else:
                    (crate / "src" / "lib.rs").write_text("pub fn ok() {}\n", encoding="utf-8")
            got = app_ffi_pin.not_built(root, [f"crates/c{i}" for i in range(4)])
            self.assertNotIn("crates/c1/tests", got)
            self.assertIn("crates/c0/tests", got)
            self.assertIn("crates/c2/benches", got)
            self.assertIn("crates/c3/examples", got)

    def test_display_suites_scans_multiple_targets_concurrently(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Packages" / "Demo"
            pkg.mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n", encoding="utf-8")
            for t in ("TargetA", "TargetB", "TargetC"):
                td = pkg / "Tests" / t
                td.mkdir(parents=True)
                (td / "S.swift").write_text(
                    f'@Suite(.enabled(if: NSScreen.main != nil))\nstruct {t}Suite {{\n}}\n',
                    encoding="utf-8",
                )
            barrier = threading.Barrier(3, timeout=5.0)
            real_scan = display_suites._scan_target_swift

            def wrapped_scan(path: str, rel: str, name: str, rows: set[str]) -> None:
                barrier.wait()
                real_scan(path, rel, name, rows)

            with mock.patch.object(display_suites, "_scan_target_swift", side_effect=wrapped_scan):
                got = display_suites.display_suites(root)
            self.assertEqual(got, [
                "Packages/Demo TargetA.TargetASuite",
                "Packages/Demo TargetB.TargetBSuite",
                "Packages/Demo TargetC.TargetCSuite",
            ])


if __name__ == "__main__":
    unittest.main()
