#!/usr/bin/env python3
"""Unit tests for Wave 180 non-Prism CI performance optimizations."""
from __future__ import annotations

import datetime as dt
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

import app_client_contract  # noqa: E402
import build_graph_health  # noqa: E402
import dev_landing_place  # noqa: E402
import post_edit_checks  # noqa: E402
import web_test_verdict  # noqa: E402


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()


def _init_repo(repo: Path) -> None:
    _git(repo, "init", "-q", "-b", "main")
    _git(repo, "config", "user.email", "wave180@example.com")
    _git(repo, "config", "user.name", "Wave 180")


class Wave180CiPerfTests(unittest.TestCase):
    def test_dev_landing_place_parallelizes_in_flight_and_choose(self) -> None:
        active = 0
        peak = 0
        lock = threading.Lock()
        now = dt.datetime(2026, 12, 30, 12, 0, tzinfo=dt.timezone.utc)
        runs = [{"id": i, "created_at": "2026-12-30T11:55:00Z"} for i in range(1, 6)]

        def slow_jobs(run_id: int):
            nonlocal active, peak
            with lock:
                active += 1
                peak = max(peak, active)
            time.sleep(0.05)
            with lock:
                active -= 1
            return [{"name": dev_landing_place.COMPILE_JOB, "status": "in_progress", "runner_name": f"mac-{run_id}-root-1"}]

        taken, busy = dev_landing_place.in_flight(runs, slow_jobs, "999", now)
        self.assertEqual(taken, set())
        self.assertEqual(len(busy), 5)
        self.assertGreaterEqual(peak, 4)

        active = peak = 0

        def slow_dist(host: str):
            nonlocal active, peak
            with lock:
                active += 1
                peak = max(peak, active)
            time.sleep(0.05)
            with lock:
                active -= 1
            idx = int(host.split("-")[1])
            return f"{idx:040x}", idx

        roots = [f"mac-{i}-root-1" for i in range(1, 6)]
        picked = dev_landing_place.choose(roots, [], "glaeda-side-xcode-26.6", slow_dist)
        self.assertIsNotNone(picked)
        self.assertEqual(picked["host"], "mac-1-root")
        self.assertEqual(picked["gap"], "1")
        self.assertGreaterEqual(peak, 4)

    def test_post_edit_checks_parallelizes_paths_and_workflow_head_read(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            wf_dir = repo / ".github/workflows"
            wf_dir.mkdir(parents=True)
            paths = set()
            for i in range(4):
                rel = f".github/workflows/w{i}.yml"
                (repo / rel).write_text("name: test\non: push\njobs: {}\n", encoding="utf-8")
                paths.add(rel)

            active = 0
            peak = 0
            lock = threading.Lock()

            def slow_check(r, path, budget):
                nonlocal active, peak
                with lock:
                    active += 1
                    peak = max(peak, active)
                time.sleep(0.05)
                with lock:
                    active -= 1
                return [f"finding:{path}"]

            with mock.patch.object(post_edit_checks, "check_workflow", side_effect=slow_check):
                out = post_edit_checks.run(repo, paths, None, post_edit_checks.Budget(10))
            self.assertEqual(out, [f"finding:.github/workflows/w{i}.yml" for i in range(4)])
            self.assertGreaterEqual(peak, 4)

    def test_build_graph_health_folds_resolve_ref_and_overlaps_main_queries(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _init_repo(repo)
            (repo / "Sources").mkdir()
            (repo / "Sources/App.swift").write_text("struct App {}\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "init")
            head = _git(repo, "rev-parse", "HEAD")

            orig_cwd = os.getcwd()
            try:
                os.chdir(repo)
                orig_co = subprocess.check_output
                calls: list[list[str]] = []

                def spy(argv, *a, **kw):
                    calls.append(list(argv))
                    return orig_co(argv, *a, **kw)

                with mock.patch.object(build_graph_health.subprocess, "check_output", side_effect=spy):
                    sha, ts = build_graph_health.resolve_ref("HEAD")
                self.assertEqual(sha, head)
                self.assertIsInstance(ts, int)
                self.assertEqual(len(calls), 1)
            finally:
                os.chdir(orig_cwd)

    def test_web_test_verdict_batches_missing_commits_in_one_fork(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _init_repo(repo)
            shas = []
            for i in range(4):
                (repo / "a.txt").write_text(f"{i}\n", encoding="utf-8")
                _git(repo, "add", ".")
                _git(repo, "commit", "-q", "-m", f"c{i}")
                shas.append(_git(repo, "rev-parse", "HEAD"))
            missing1, missing2 = "1" * 40, "2" * 40

            orig_run = subprocess.run
            calls: list[list[str]] = []

            def spy(argv, *a, **kw):
                calls.append(list(argv))
                return orig_run(argv, *a, **kw)

            with mock.patch.object(web_test_verdict.subprocess, "run", side_effect=spy):
                missing = web_test_verdict._missing_commits(repo, [shas[0], missing1, shas[2], missing2, missing1])
            self.assertEqual(missing, [missing1, missing2])
            self.assertEqual(len(calls), 1)
            self.assertIn("--batch-check=%(objecttype)", calls[0])

    def test_app_client_contract_at_rev_uses_single_cat_file_batch(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _init_repo(repo)
            spec_path = repo / app_client_contract.SPEC
            spec_path.parent.mkdir(parents=True)
            spec_bytes = b'{"contract_version": 1, "commands": ["status"], "commands_built": [], "not_client": []}\n'
            spec_path.write_bytes(spec_bytes)
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "with spec")
            c1 = _git(repo, "rev-parse", "HEAD")

            spec_path.unlink()
            _git(repo, "add", "-A")
            _git(repo, "commit", "-q", "-m", "without spec")
            c2 = _git(repo, "rev-parse", "HEAD")

            orig_run = subprocess.run
            calls: list[list[str]] = []

            def spy(argv, *a, **kw):
                calls.append(list(argv))
                return orig_run(argv, *a, **kw)

            with mock.patch.object(app_client_contract.subprocess, "run", side_effect=spy):
                self.assertEqual(app_client_contract.at_rev(repo, c1), spec_bytes)
                self.assertIsNone(app_client_contract.at_rev(repo, c2))
                with self.assertRaises(subprocess.CalledProcessError):
                    app_client_contract.at_rev(repo, "0" * 40)
            self.assertEqual(len(calls), 3)
            self.assertTrue(all("--batch" in c for c in calls))


if __name__ == "__main__":
    unittest.main()
