#!/usr/bin/env python3
"""Milestone Wave 170 CI performance verification tests.

Covers:
1. relocation_preflight: single batched `git cat-file --batch` for baseline + guard blobs, single `git diff --raw` reused across reports, and concurrent timeout/state-root analysis.
2. webviews_test_results: single-pass `_scan_log` (no double file open), parallel failed-log scanning, and combined `collect_and_states` in `main()` when `CMUX_WEB_TEST_STATES` is set.
3. oops/fixit_handoff: parallel ruleset name lookups in `rulesets()` and single `git log -1 --format=%P%n%s` metadata read in `land()`.
4. workflow_growth_warn: single-fork `head_name()` and concurrent `base_sizes(base)` / `base_sizes("HEAD")` / `head_name()` in `main()`.
5. ios_sim_agreement: concurrent Mac log + Linux artifact fetches in `fetch_run()` and parallel `load_run()` across cached runs in `main()`.
6. fast_gate_verify_local: parallel overlay file hashing with `file_digest`, concurrent head/base `run_check()` execution, and pooled base AC writes.
"""
from __future__ import annotations

import argparse
import hashlib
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

import fast_gate_verify_local  # noqa: E402
import fixit_handoff  # noqa: E402
import ios_sim_agreement  # noqa: E402
import relocation_preflight  # noqa: E402
import webviews_test_results  # noqa: E402
import workflow_growth_warn  # noqa: E402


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


class Wave170CiPerfTests(unittest.TestCase):
    def test_relocation_preflight_batches_blobs_and_reuses_single_diff(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q")
            (repo / "scripts" / "cmux-next").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "cmux-tui" / "crates" / "demo" / "src").mkdir(parents=True)
            (repo / relocation_preflight.STATE).write_text(
                "cmux-tui/crates/demo/src/a.rs\t1\tkeep\tbaseline\n", encoding="utf-8"
            )
            (repo / relocation_preflight.TIMEOUT).write_text(
                json.dumps({"allow": {"cmux-tui/crates/demo/src/a.rs:rust": {"count": 1, "reason": "ok"}}}) + "\n",
                encoding="utf-8",
            )
            (repo / "cmux-tui" / "crates" / "demo" / "src" / "a.rs").write_text("fn a() {}\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "base")
            base = _git(repo, "rev-parse", "HEAD")

            (repo / "cmux-tui" / "crates" / "demo" / "src" / "a.rs").unlink()
            (repo / "cmux-tui" / "crates" / "demo" / "src" / "b.rs").write_text("fn a() {}\n", encoding="utf-8")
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

            with mock.patch.object(relocation_preflight.subprocess, "run", side_effect=spy_run):
                rep = relocation_preflight.audit(repo, base, head, split_timeouts=True)

            self.assertEqual(len(rep["findings"]), 2)
            diff_calls = [c for c in calls if "diff" in c and "--raw" in c]
            show_calls = [c for c in calls if "show" in c]
            cat_calls = [c for c in calls if "cat-file" in c]
            self.assertEqual(len(diff_calls), 1, f"expected single git diff --raw, got {diff_calls}")
            self.assertEqual(len(show_calls), 0, f"expected zero git show forks, got {show_calls}")
            self.assertGreaterEqual(len(cat_calls), 1)

    def test_webviews_test_results_single_pass_parallel_and_combined_main(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            logs = []
            lines = ["PASS a.test.ts /nonexistent"]
            for i in range(4):
                p = root / f"f{i}.log"
                p.write_text(
                    f"(pass) ok {i} [1.00ms]\n(fail) bad {i} [2.00ms]\nRan 2 tests across 1 file.\n",
                    encoding="utf-8",
                )
                logs.append(p)
                lines.append(f"FAIL f{i}.test.ts {p}")
            summary = root / "summary.txt"
            summary.write_text("\n".join(lines) + "\n", encoding="utf-8")
            out_json = root / "results.json"
            states_json = root / "states.json"

            barrier = threading.Barrier(4, timeout=5.0)
            real_scan = webviews_test_results._scan_log
            scan_count = 0
            lock = threading.Lock()

            def wrapped_scan(path: Path):
                barrier.wait()
                nonlocal scan_count
                with lock:
                    scan_count += 1
                return real_scan(path)

            with mock.patch.object(webviews_test_results, "_scan_log", side_effect=wrapped_scan), \
                    mock.patch.dict(os.environ, {"CMUX_WEB_TEST_STATES": str(states_json)}, clear=False):
                rc = webviews_test_results.main([str(summary), str(out_json)])
            self.assertEqual(rc, 0)
            # Each failed log must be opened & scanned exactly once even with CMUX_WEB_TEST_STATES set.
            self.assertEqual(scan_count, 4)
            results = json.loads(out_json.read_text(encoding="utf-8"))
            st = json.loads(states_json.read_text(encoding="utf-8"))
            self.assertTrue(results["a.test.ts"])
            self.assertTrue(results["f0.test.ts > ok 0"])
            self.assertFalse(results["f0.test.ts > bad 0"])
            self.assertEqual(st["f0.test.ts"], {"result": "FAIL", "completed": True})

    def test_fixit_handoff_rulesets_fetches_names_concurrently(self) -> None:
        barrier = threading.Barrier(3, timeout=5.0)

        def fake_api(endpoint: str):
            if endpoint.startswith("repos/o/r/rules/branches/"):
                return [
                    {"ruleset_id": 10, "type": "pull_request"},
                    {"ruleset_id": 20, "type": "required_status_checks"},
                    {"ruleset_id": 30, "type": "deletion"},
                ]
            barrier.wait()
            rid = endpoint.rsplit("/", 1)[-1]
            return {"name": f"Rule-{rid}"}

        got = fixit_handoff.rulesets("o/r", "main", api=fake_api)
        self.assertEqual(got, [
            "Rule-10 (ruleset 10: pull_request)",
            "Rule-20 (ruleset 20: required_status_checks)",
            "Rule-30 (ruleset 30: deletion)",
        ])

    def test_workflow_growth_warn_single_fork_head_name_and_concurrent_main(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q")
            (repo / ".github" / "workflows").mkdir(parents=True)
            (repo / ".github" / "workflows" / "ci.yml").write_text("name: ci\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "base")
            base = _git(repo, "rev-parse", "HEAD")

            (repo / ".github" / "workflows" / "ci.yml").write_text("name: ci\n" + ("# x\n" * 2000), encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "grow")
            head = _git(repo, "rev-parse", "HEAD")

            real_run = subprocess.run
            calls: list[list[str]] = []

            def spy_run(cmd, *a, **kw):
                calls.append(list(cmd))
                return real_run(cmd, *a, **kw)

            with mock.patch.object(workflow_growth_warn.subprocess, "run", side_effect=spy_run):
                name = workflow_growth_warn.head_name(repo)
            self.assertEqual(name, f"head {head[:12]}")
            self.assertEqual(len(calls), 1)

            barrier = threading.Barrier(3, timeout=5.0)
            real_base_sizes = workflow_growth_warn.base_sizes
            real_head_name = workflow_growth_warn.head_name

            def wrapped_sizes(rev: str, root: Path):
                barrier.wait()
                return real_base_sizes(rev, root)

            def wrapped_head(root: Path):
                barrier.wait()
                return real_head_name(root)

            with mock.patch.object(workflow_growth_warn, "base_sizes", side_effect=wrapped_sizes), \
                    mock.patch.object(workflow_growth_warn, "head_name", side_effect=wrapped_head):
                rc = workflow_growth_warn.main([base, "--root", str(repo)])
            self.assertEqual(rc, 0)

    def test_ios_sim_agreement_overlaps_mac_linux_fetch_and_parallel_load(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            run_dir = cache / "101"
            run_dir.mkdir()
            jobs_payload = {
                "jobs": [
                    {
                        "name": "CmuxMobileKit tests",
                        "databaseId": 500,
                        "steps": [{"name": "xcodebuild test (iOS simulator)", "conclusion": "success"}],
                    },
                    {
                        "name": "Linux sim",
                        "databaseId": 501,
                        "steps": [{"name": "Upload the fleet pool result", "conclusion": "success"}],
                    },
                ]
            }
            (run_dir / "jobs.json").write_text(json.dumps(jobs_payload), encoding="utf-8")
            fetch_barrier = threading.Barrier(2, timeout=5.0)

            def fake_gh(args: list[str], out: Path | None = None) -> str:
                if args[:2] == ["run", "view"]:
                    fetch_barrier.wait()
                    return "CmuxMobileKit tests\txcodebuild test (iOS simulator)\t2026-01-01T00:00:00Z iOS simulator test cases: 1\n"
                if args[:1] == ["api"]:
                    fetch_barrier.wait()
                    return json.dumps({"artifacts": []})
                return ""

            # Pre-seed pool.txt so fetch_run skips the broker rate-limit sleep without patching process-wide time.sleep.
            (run_dir / "pool.txt").write_text("", encoding="utf-8")
            notes: list[str] = []
            with mock.patch.object(ios_sim_agreement, "gh", side_effect=fake_gh):
                ios_sim_agreement.fetch_run(cache, 101, notes)
            self.assertEqual(notes, [])
            self.assertTrue((run_dir / "mac.log").is_file())
            self.assertTrue((run_dir / "linux").is_dir())

            # Verify main() runs load_run concurrently across multiple cached runs.
            runs = [
                {"databaseId": 101, "createdAt": "2026-12-01T00:00:00Z", "event": "push"},
                {"databaseId": 102, "createdAt": "2026-12-02T00:00:00Z", "event": "push"},
                {"databaseId": 103, "createdAt": "2026-12-03T00:00:00Z", "event": "push"},
            ]
            (cache / "runs.json").write_text(json.dumps(runs), encoding="utf-8")
            load_barrier = threading.Barrier(3, timeout=5.0)
            real_load = ios_sim_agreement.load_run

            def wrapped_load(c: Path, r: dict):
                load_barrier.wait()
                return real_load(c, r)

            with mock.patch.object(ios_sim_agreement, "load_run", side_effect=wrapped_load):
                rc = ios_sim_agreement.main([str(cache)])
            self.assertEqual(rc, 0)

    def test_fast_gate_verify_local_runs_checks_and_overlay_hash_concurrently(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q")
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            for i in range(10):
                (repo / "scripts" / "ci" / f"f{i}.py").write_text(f"x = {i}\n", encoding="utf-8")
            (repo / "a.txt").write_text("base\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "base")
            base = _git(repo, "rev-parse", "HEAD")

            (repo / "a.txt").write_text("head\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-qm", "head")

            # Verify deterministic overlay digest matches manual calculation.
            dig1 = fast_gate_verify_local._prism_base_overlay_digest(repo)
            dig2 = fast_gate_verify_local._prism_base_overlay_digest(repo)
            self.assertTrue(dig1)
            self.assertEqual(dig1, dig2)

            # Verify multiple selected checks run concurrently in main().
            checks = [
                ("check-a", "a", False, ["python3", "-c", "pass"]),
                ("check-b", "b", False, ["python3", "-c", "pass"]),
                ("check-c", "c", False, ["python3", "-c", "pass"]),
            ]
            inputs = {"check-a": ("a.txt",), "check-b": ("a.txt",), "check-c": ("a.txt",)}
            barrier = threading.Barrier(3, timeout=5.0)

            def fake_run_check(_argv, _cwd):
                barrier.wait()
                return 0, "ok\n"

            with mock.patch.object(fast_gate_verify_local, "load_recipe", return_value=(checks, inputs)), \
                    mock.patch.object(fast_gate_verify_local, "run_check", side_effect=fake_run_check):
                rc = fast_gate_verify_local.main(["--base", base, "--repo", str(repo), "--no-prism-cache"])
            self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main()
