#!/usr/bin/env python3
"""Deterministic concurrency and spawn-reduction tests for Wave 161 CI tooling optimizations."""
from __future__ import annotations

import base64
import json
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

import base_red_fix_dedup  # noqa: E402
import cmux_next_route_replay  # noqa: E402
import gh_pages  # noqa: E402
import main_fix_evidence  # noqa: E402
import sealed_secrets  # noqa: E402


class RouteReplayConcurrencyTests(unittest.TestCase):
    def test_recent_prs_fetches_pr_files_concurrently_and_preserves_order(self) -> None:
        pulls = [
            {"number": 101, "merged_at": "2026-12-20T01:00:00Z"},
            {"number": 102, "merged_at": "2026-12-20T02:00:00Z"},
            {"number": 103, "merged_at": None},
            {"number": 104, "merged_at": "2026-12-20T03:00:00Z"},
        ]
        barrier = threading.Barrier(3, timeout=5)

        def fake_run(cmd, **_kwargs):
            return subprocess.CompletedProcess(cmd, 0, json.dumps(pulls), "")

        def fake_items(_fetch, route):
            barrier.wait()
            if "/pulls/102/" in route:
                raise gh_pages.PageCapError("too many pages")
            num = route.split("/pulls/")[1].split("/")[0]
            return [{"filename": f"file_{num}.swift"}]

        with mock.patch.object(cmux_next_route_replay.subprocess, "run", side_effect=fake_run), \
             mock.patch.object(cmux_next_route_replay.gh_pages, "items", side_effect=fake_items):
            got = cmux_next_route_replay.recent_prs("manaflow-ai/cmux", 10)

        self.assertEqual(got, [(101, ["file_101.swift"]), (104, ["file_104.swift"])])

    def test_load_router_fetches_git_show_files_concurrently(self) -> None:
        total_files = len(cmux_next_route_replay.ROUTER_FILES) + len(cmux_next_route_replay.OPTIONAL_ROUTER_FILES)
        barrier = threading.Barrier(total_files, timeout=5)

        def fake_run(cmd, **_kwargs):
            barrier.wait()
            spec = cmd[2]
            if spec.endswith("cmux_next_route.py"):
                body = (
                    "from types import SimpleNamespace\n"
                    "def route(root, event, files, labels):\n"
                    "    return SimpleNamespace(reasons=[])\n"
                    "def outputs(res):\n"
                    "    return {'macos': 'false'}\n"
                )
                return subprocess.CompletedProcess(cmd, 0, body, "")
            if spec.endswith("select_package_tests.py"):
                return subprocess.CompletedProcess(cmd, 0, "# helper\n", "")
            return subprocess.CompletedProcess(cmd, 1, "", "missing optional")

        with tempfile.TemporaryDirectory() as tmp, \
             mock.patch.object(cmux_next_route_replay.subprocess, "run", side_effect=fake_run):
            router = cmux_next_route_replay.load_router(Path(tmp), "HEAD^1")
            outputs, reasons = router(["README.md"])

        self.assertEqual(outputs, {"macos": "false"})
        self.assertEqual(reasons, [])


class MainFixEvidenceConcurrencyTests(unittest.TestCase):
    def test_validate_overlaps_build_jobs_and_swift_logs(self) -> None:
        repo = "manaflow-ai/cmux"
        head = "a" * 40
        base = "b" * 40
        build_barrier = threading.Barrier(3, timeout=5)
        log_barrier = threading.Barrier(2, timeout=5)

        failing_step = "Run package tests (excluding control deadline and WebKit driver tests)"
        log_line = (
            f"job\t{failing_step}\t"
            "✘ Test FooTests.testBar recorded an issue at FooTests.swift:10:5: boom\n"
            f"job\t{failing_step}\t"
            "✘ Test run with 1 test failed after 0.1 seconds with 1 issue.\n"
        )

        class FakeGitHub:
            def json(self, route, *, paginate=False, per_page=100):
                if route == f"repos/{repo}/pulls/42":
                    return {
                        "state": "open",
                        "mergeable": True,
                        "head": {"sha": head},
                        "base": {"sha": base, "ref": "feat-cmux-next"},
                    }
                if f"/commits/{head}/check-runs" in route:
                    return [{
                        "check_runs": [
                            {"id": 10, "name": main_fix_evidence.RELEASE, "status": "completed",
                             "conclusion": "success", "app": {"slug": "github-actions"},
                             "check_suite": {"id": 1},
                             "details_url": f"https://github.com/{repo}/actions/runs/500/job/10"},
                            {"id": 11, "name": main_fix_evidence.DEBUG, "status": "completed",
                             "conclusion": "success", "app": {"slug": "github-actions"},
                             "check_suite": {"id": 1},
                             "details_url": f"https://github.com/{repo}/actions/runs/500/job/11"},
                            {"id": 12, "name": main_fix_evidence.SWIFT, "status": "completed",
                             "conclusion": "failure", "app": {"slug": "github-actions"},
                             "check_suite": {"id": 1},
                             "details_url": f"https://github.com/{repo}/actions/runs/500/job/12"},
                            {"id": 13, "name": "web-validation", "status": "completed",
                             "conclusion": "success", "app": {"slug": "github-actions"},
                             "check_suite": {"id": 2}},
                            {"id": 14, "name": "ci-status", "status": "completed",
                             "conclusion": "failure", "app": {"slug": "github-actions"},
                             "check_suite": {"id": 3}},
                        ]
                    }]
                if f"/commits/{base}/check-runs" in route:
                    return [{
                        "check_runs": [
                            {"id": 22, "name": main_fix_evidence.SWIFT, "status": "completed",
                             "conclusion": "failure", "app": {"slug": "github-actions"},
                             "check_suite": {"id": 9},
                             "details_url": f"https://github.com/{repo}/actions/runs/600/job/22"},
                        ]
                    }]
                if route.endswith("/actions/jobs/10"):
                    build_barrier.wait()
                    return {
                        "id": 10, "run_id": 500, "head_sha": head, "name": main_fix_evidence.RELEASE,
                        "status": "completed", "conclusion": "success",
                        "steps": [{"name": main_fix_evidence.BUILDS[main_fix_evidence.RELEASE],
                                   "status": "completed", "conclusion": "success"}],
                    }
                if route.endswith("/actions/jobs/11"):
                    build_barrier.wait()
                    return {
                        "id": 11, "run_id": 500, "head_sha": head, "name": main_fix_evidence.DEBUG,
                        "status": "completed", "conclusion": "success",
                        "steps": [{"name": main_fix_evidence.BUILDS[main_fix_evidence.DEBUG],
                                   "status": "completed", "conclusion": "success"}],
                    }
                if route.endswith("/actions/jobs/12"):
                    build_barrier.wait()
                    return {
                        "id": 12, "run_id": 500, "head_sha": head, "name": main_fix_evidence.SWIFT,
                        "status": "completed", "conclusion": "failure",
                        "steps": [
                            {"name": main_fix_evidence.BUILDS[main_fix_evidence.SWIFT],
                             "status": "completed", "conclusion": "success"},
                            {"name": failing_step, "status": "completed", "conclusion": "failure"},
                        ],
                    }
                if route.endswith("/actions/jobs/22"):
                    return {
                        "id": 22, "run_id": 600, "head_sha": base, "name": main_fix_evidence.SWIFT,
                        "status": "completed", "conclusion": "failure",
                        "steps": [
                            {"name": main_fix_evidence.BUILDS[main_fix_evidence.SWIFT],
                             "status": "completed", "conclusion": "success"},
                            {"name": failing_step, "status": "completed", "conclusion": "failure"},
                        ],
                    }
                if "/pulls/42/files" in route:
                    return [[{"filename": "Sources/App.swift", "patch": "+let ok = true"}]]
                raise AssertionError(f"unexpected route: {route}")

            def log(self, _repo, _job):
                log_barrier.wait()
                return log_line

        audit = main_fix_evidence.validate(repo, 42, FakeGitHub())
        self.assertIn("Matched base failure", audit)
        self.assertIn("FooTests.testBar", audit)


class SealedSecretsConcurrencyTests(unittest.TestCase):
    def _sample_bundle(self, secrets: dict[str, str], env: str = "prod") -> dict:
        key_b64 = base64.b64encode(b"k" * 32).decode("ascii")
        return {
            "version": 1,
            "repo": "manaflow-ai/cmux",
            "environment": env,
            "key_id": "12345",
            "key": key_b64,
            "secrets": secrets,
        }

    def test_put_overlaps_secret_puts_and_logs_sorted_order(self) -> None:
        ct = base64.b64encode(b"x" * 64).decode("ascii")
        bundle = self._sample_bundle({"CHARLIE": ct, "ALPHA": ct, "BRAVO": ct})
        barrier = threading.Barrier(3, timeout=5)

        def fake_run(cmd, **_kwargs):
            if cmd[-1].endswith("/public-key"):
                return subprocess.CompletedProcess(
                    cmd, 0, json.dumps({"key_id": "12345", "key": bundle["key"]}), ""
                )
            barrier.wait()
            return subprocess.CompletedProcess(cmd, 0, "", "")

        logs: list[str] = []
        sealed_secrets.put(bundle, run=fake_run, log=logs.append)
        self.assertEqual(logs, [
            "stored ALPHA in manaflow-ai/cmux environment prod",
            "stored BRAVO in manaflow-ai/cmux environment prod",
            "stored CHARLIE in manaflow-ai/cmux environment prod",
        ])

    def test_main_directory_overlaps_multiple_bundles(self) -> None:
        ct = base64.b64encode(b"x" * 64).decode("ascii")
        barrier = threading.Barrier(2, timeout=5)
        seen: list[str] = []
        lock = threading.Lock()

        def fake_put(bundle):
            barrier.wait()
            with lock:
                seen.append(bundle["environment"])

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sealed_secrets.write_bundle(root / "bundle-a.json", self._sample_bundle({"ONE": ct}, env="env-a"))
            sealed_secrets.write_bundle(root / "bundle-b.json", self._sample_bundle({"TWO": ct}, env="env-b"))
            with mock.patch.object(sealed_secrets, "put", side_effect=fake_put):
                rc = sealed_secrets.main(["put", str(root)])

        self.assertEqual(rc, 0)
        self.assertEqual(sorted(seen), ["env-a", "env-b"])


class BaseRedFixDedupPerformanceTests(unittest.TestCase):
    def test_parse_create_overlaps_git_subprocesses(self) -> None:
        barrier = threading.Barrier(3, timeout=5)

        def fake_run(*args, cwd=None):
            barrier.wait()
            if args[:3] == ("git", "remote", "get-url"):
                return "git@github.com:manaflow-ai/cmux.git\n"
            if args[:3] == ("git", "rev-parse", "--abbrev-ref"):
                return "fix/base-red\n"
            if args[:3] == ("git", "diff", "--name-only"):
                return "Sources/A.swift\nSources/B.swift\n"
            raise AssertionError(f"unexpected git call: {args}")

        with mock.patch.object(base_red_fix_dedup, "run", side_effect=fake_run):
            parsed = base_red_fix_dedup.parse_create(
                'gh pr create --title "fix base red #75699" --body "restores build"',
                "/tmp",
            )

        self.assertIsNotNone(parsed)
        self.assertEqual(parsed["repo"], "manaflow-ai/cmux")
        self.assertEqual(parsed["branch"], "fix/base-red")
        self.assertEqual(parsed["files"], ["Sources/A.swift", "Sources/B.swift"])
        self.assertEqual(parsed["refs"], {75699})

    def test_claude_hook_spawns_zero_git_subprocesses_for_non_fix_and_override(self) -> None:
        calls: list[tuple[str, ...]] = []

        def fail_run(*args, cwd=None):
            calls.append(args)
            return ""

        with mock.patch.object(base_red_fix_dedup, "run", side_effect=fail_run):
            ordinary = base_red_fix_dedup.claude_hook({
                "tool_name": "Bash",
                "cwd": "/tmp",
                "tool_input": {"command": 'gh pr create --title "feat: add sidebar polish" --body "normal pr"'},
            })
            override = base_red_fix_dedup.claude_hook({
                "tool_name": "Bash",
                "cwd": "/tmp",
                "tool_input": {
                    "command": (
                        'gh pr create --title "fix base red #75699" '
                        '--body "base-red-fix-duplicate-ok: open PR fixes another target"'
                    )
                },
            })

        self.assertIsNone(ordinary)
        self.assertIsNone(override)
        self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main()
