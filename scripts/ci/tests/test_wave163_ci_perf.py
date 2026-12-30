#!/usr/bin/env python3
"""Deterministic concurrency and spawn-reduction tests for Wave 163 CI tooling optimizations."""
from __future__ import annotations

import collections
import contextlib
import io
import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import affected_jobs_replay  # noqa: E402
import affected_set_replay  # noqa: E402
import main_compile_attribution as mca  # noqa: E402
import web_bundle_culprit  # noqa: E402
import workflow_liveness_audit as wla  # noqa: E402


class MainCompileAttributionConcurrencyTests(unittest.TestCase):
    def test_collect_states_overlaps_workflow_listings_and_per_sha_runs(self) -> None:
        sha = "a" * 40
        list_barrier = threading.Barrier(2, timeout=5)
        run_barrier = threading.Barrier(2, timeout=5)

        class FakeSource:
            def runs(self, workflow_file: str):
                list_barrier.wait()
                if workflow_file == mca.SEED_WORKFLOW_FILE:
                    return [{"id": 1, "event": "push", "head_sha": sha, "status": "completed", "conclusion": "failure"}]
                return [{"id": 2, "event": "workflow_dispatch", "head_sha": "b" * 40,
                         "display_title": f"probe {sha}", "status": "completed", "conclusion": "failure"}]

        def fake_run_state(_source, run, wf, _log_wait):
            run_barrier.wait()
            return mca.State(sha, "green", source=wf, run_url=f"https://example.invalid/{run['id']}")

        with mock.patch.object(mca, "run_state", side_effect=fake_run_state):
            states, in_flight, _busy = mca.collect_states(FakeSource(), [sha], log_wait=0)

        self.assertEqual(states[sha].state, "green")
        self.assertEqual(in_flight, {})

    def test_suspects_overlaps_file_diff_reads_across_commits(self) -> None:
        barrier = threading.Barrier(3, timeout=5)
        err = mca.CompileError("Sources/App.swift", 10, "cannot find 'Foo' in scope")

        def fake_files(sha: str) -> list[str]:
            barrier.wait()
            return ["Sources/App.swift"] if sha == "c2" else ["README.md"]

        top, scores = mca.suspects(["c1", "c2", "c3"], [err], files_of=fake_files, text_of=lambda _sha: "")
        self.assertEqual(top, ["c2"])
        self.assertEqual(scores, {"c1": 0, "c2": 2, "c3": 0})

    def test_command_analyze_overlaps_culprit_pull_and_recent_pulls(self) -> None:
        barrier = threading.Barrier(2, timeout=5)
        sha = "a" * 40

        class FakeGH:
            repo = "manaflow-ai/cmux"
            calls = 2

            def __init__(self, _repo, _token):
                pass

            def pull(self, number: int):
                barrier.wait()
                return {"number": number, "merged_at": "2026-12-20T00:00:00Z", "merge_commit_sha": sha}

            def get(self, route: str):
                barrier.wait()
                assert "/pulls?state=all" in route
                return []

        fake_report = {
            "head": sha,
            "state": "red",
            "newest_known": sha,
            "newest_run": "https://example.invalid/run/1",
            "headline": "culprit",
            "probes": [],
            "breaks": [{
                "base": "b" * 40,
                "head": sha,
                "commits": [sha],
                "confirmed": True,
                "culprits": [{"pr": 55, "sha": sha, "author": "alice", "merger": "bob"}],
                "errors": ["Sources/App.swift:10: error: boom"],
                "error_keys": ["Sources/App.swift: boom"],
                "files": ["Sources/App.swift"],
                "evidence": "https://example.invalid/job/1",
                "probing": [],
            }],
        }
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "report.json"
            args = SimpleNamespace(head=sha, out=str(out), summary_out=None, log_wait=0)
            with mock.patch.object(mca, "GitHub", FakeGH), \
                 mock.patch.object(mca, "analyze", return_value=fake_report), \
                 contextlib.redirect_stdout(io.StringIO()):
                rc = mca.command_analyze(args)
            self.assertEqual(rc, 0)
            written = json.loads(out.read_text())
            self.assertEqual(written["fix"]["culprit"]["merge_sha"], sha)

    def test_command_report_prefetches_comments_for_multiple_culprits_concurrently(self) -> None:
        barrier = threading.Barrier(2, timeout=5)
        upserts: list[int] = []

        class FakeGH:
            def __init__(self, _repo, _token):
                pass

            def comments(self, pr: int):
                barrier.wait()
                return [{"id": pr * 10, "body": "old"}]

        report = {
            "breaks": [{
                "base": "a" * 40,
                "head": "b" * 40,
                "commits": ["b" * 40],
                "confirmed": True,
                "culprits": [
                    {"pr": 101, "sha": "b" * 40, "author": "a"},
                    {"pr": 102, "sha": "c" * 40, "author": "b"},
                ],
                "errors": ["Sources/A.swift:1: error: bad"],
                "evidence": "https://example.invalid/job/1",
            }],
        }
        with tempfile.TemporaryDirectory() as tmp:
            rep = Path(tmp) / "rep.json"
            rep.write_text(json.dumps(report))
            args = SimpleNamespace(report=str(rep), fix_pr="", revert_pr="", dry_run=True)
            with mock.patch.dict(mca.os.environ, {"GH_TOKEN": "tok", "GITHUB_REPOSITORY": "o/r"}), \
                 mock.patch.object(mca, "GitHub", FakeGH), \
                 mock.patch.object(mca, "upsert_comment", side_effect=lambda _w, _r, pr, *_a: upserts.append(pr)):
                rc = mca.command_report(args)
        self.assertEqual(rc, 0)
        self.assertEqual(upserts, [101, 102])


class WorkflowLivenessAuditConcurrencyTests(unittest.TestCase):
    def test_main_overlaps_git_workflow_reads_and_title_fetch(self) -> None:
        barrier = threading.Barrier(3, timeout=5)

        def fake_git_workflows(ref: str):
            barrier.wait()
            return [(".github/workflows/ci.yml", "name: CI\non: [push]\njobs: {}\n")]

        def fake_fetch_titles(_since: int, _until: int):
            barrier.wait()
            return collections.Counter({"CI": 5})

        buf = io.StringIO()
        with mock.patch.object(wla, "git_workflows", side_effect=fake_git_workflows), \
             mock.patch.object(wla, "fetch_titles", side_effect=fake_fetch_titles), \
             contextlib.redirect_stdout(buf):
            rc = wla.main(["--ref", "origin/feat-cmux-next", "--ref", "origin/main", "--since", "100", "--until", "200", "--json"])
        self.assertEqual(rc, 0)
        data = json.loads(buf.getvalue())
        self.assertEqual(data["refs"], {"origin/feat-cmux-next": 1, "origin/main": 1})
        self.assertEqual(data["records"], 5)


class AffectedJobsReplayConcurrencyTests(unittest.TestCase):
    def test_base_router_fetches_all_router_files_concurrently(self) -> None:
        barrier = threading.Barrier(1 + len(affected_jobs_replay.ROUTER_FILES), timeout=5)

        def fake_git(*args: str) -> str:
            barrier.wait()
            return "# stub\n"

        sentinel = object()
        with tempfile.TemporaryDirectory() as tmp, \
             mock.patch.object(affected_jobs_replay, "git", side_effect=fake_git), \
             mock.patch.object(affected_jobs_replay, "load_router", return_value=sentinel):
            router, map_text = affected_jobs_replay.base_router("HEAD^1", Path(tmp))
            self.assertIs(router, sentinel)
            self.assertEqual(map_text, "# stub\n")
            for name in affected_jobs_replay.ROUTER_FILES:
                self.assertTrue((Path(tmp) / name).is_file())

    def test_gates_before_router_overlaps_and_reuses_cached_workflow_texts(self) -> None:
        barrier = threading.Barrier(2, timeout=5)
        git_calls: list[tuple[str, ...]] = []

        def fake_git(*args: str) -> str:
            git_calls.append(args)
            barrier.wait()
            return "on: push\n"

        router = SimpleNamespace(
            cargo_test_verdict=SimpleNamespace(ALWAYS=(), READ_AT_TEST_TIME={}),
            workflow_paths=lambda _text, _ev: None,
            glob_matches=lambda _g, _p: True,
        )
        jobs = [
            SimpleNamespace(id="j1", workflow=".github/workflows/a.yml"),
            SimpleNamespace(id="j2", workflow=".github/workflows/b.yml"),
        ]
        with mock.patch.object(affected_jobs_replay, "git", side_effect=fake_git):
            got = affected_jobs_replay.gates_before_router(router, None, ["README.md"], "HEAD^1", jobs)
        self.assertEqual(got, {"j1": True, "j2": True})
        self.assertEqual(len(git_calls), 2)

        with mock.patch.object(affected_jobs_replay, "git", side_effect=AssertionError("should use cached texts")):
            cached = affected_jobs_replay.gates_before_router(
                router, None, ["README.md"], "HEAD^1", jobs,
                workflow_texts={".github/workflows/a.yml": "on: push\n", ".github/workflows/b.yml": "on: push\n"},
            )
        self.assertEqual(cached, {"j1": True, "j2": True})


class AffectedSetReplayConcurrencyTests(unittest.TestCase):
    def test_fetch_overlaps_runs_api_and_git_diff(self) -> None:
        barrier = threading.Barrier(2, timeout=5)
        sha = "a" * 40
        pr_payload = {
            "number": 42,
            "author": {"login": "dev", "is_bot": False},
            "headRefOid": "b" * 40,
            "mergedAt": "2026-12-20T01:00:00Z",
            "baseRefName": "feat-cmux-next",
            "statusCheckRollup": [{
                "__typename": "CheckRun",
                "name": "web",
                "conclusion": "SUCCESS",
                "startedAt": "2026-12-20T00:00:00Z",
                "completedAt": "2026-12-20T00:05:00Z",
                "detailsUrl": "https://github.com/manaflow-ai/cmux/actions/runs/777/job/1",
            }],
        }

        def fake_git(*args: str) -> str:
            if args[0] == "log":
                return f"{sha} feat: polish (#42)\n"
            if args[0] == "diff":
                barrier.wait()
                return "web/app.tsx\n"
            raise AssertionError(args)

        def fake_gh(*args: str) -> str:
            if args[0] == "pr":
                return json.dumps(pr_payload)
            if args[0] == "api":
                barrier.wait()
                return json.dumps({"workflow_runs": [{"id": 777, "path": ".github/workflows/web.yml"}]})
            raise AssertionError(args)

        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / "cache.json"
            with mock.patch.object(affected_set_replay, "git", side_effect=fake_git), \
                 mock.patch.object(affected_set_replay, "gh", side_effect=fake_gh), \
                 contextlib.redirect_stdout(io.StringIO()):
                affected_set_replay.fetch("origin/feat-cmux-next", 1, cache)
            saved = json.loads(cache.read_text())
        self.assertEqual(len(saved), 1)
        self.assertEqual(saved[0]["files"], ["web/app.tsx"])
        self.assertEqual(saved[0]["checks"][0]["workflow"], "web.yml")
        self.assertTrue(affected_set_replay.could_fail("web", ["web/app.tsx"]))
        self.assertFalse(affected_set_replay.could_fail("ios-tests", ["web/app.tsx"]))


class WebBundleCulpritPerformanceTests(unittest.TestCase):
    def test_blame_reads_summary_from_porcelain_without_git_log_spawn(self) -> None:
        sha = "a" * 40
        calls: list[tuple[str, ...]] = []

        def fake_git(_repo: Path, *args: str) -> str:
            calls.append(args)
            if args[0] == "blame":
                return f"{sha} 10 10 1\nauthor Dev\nsummary fix layout (#900)\n\tconst x = 1;\n"
            raise AssertionError(f"unexpected extra git spawn: {args}")

        with mock.patch.object(web_bundle_culprit, "git", side_effect=fake_git):
            got = web_bundle_culprit.blame(Path("."), sha, "web/a.ts", 10)
        self.assertEqual(got, (sha, "fix layout (#900)"))
        self.assertEqual(len(calls), 1)

    def test_main_overlaps_two_blames_and_skips_rev_list_for_single_culprit(self) -> None:
        sha_head = "c" * 40
        sha_one = "a" * 40
        sha_two = "b" * 40
        barrier = threading.Barrier(2, timeout=5)
        rev_list_calls: list[tuple[str, ...]] = []

        def fake_git(_repo: Path, *args: str) -> str:
            if args[0] == "show":
                return "import { foo } from './x';\nconst y = 1;\nimport { foo } from './y';\n"
            if args[0] == "rev-list":
                rev_list_calls.append(args)
                return f"{sha_head}\n{sha_two}\n{sha_one}\n"
            raise AssertionError(args)

        def fake_blame(_repo: Path, _sha: str, _path: str, line: int):
            barrier.wait()
            if line == 3:
                return sha_two, "second (#202)"
            return sha_one, "first (#101)"

        with tempfile.TemporaryDirectory() as tmp:
            failure = Path(tmp) / "failure.tsv"
            failure.write_text("web|web/a.ts|3|Identifier 'foo' has already been declared\n")
            gh_out = Path(tmp) / "out.txt"
            with mock.patch.object(web_bundle_culprit, "git", side_effect=fake_git), \
                 mock.patch.object(web_bundle_culprit, "blame", side_effect=fake_blame), \
                 contextlib.redirect_stdout(io.StringIO()):
                rc = web_bundle_culprit.main(["--failure", str(failure), "--sha", sha_head, "--github-output", str(gh_out)])
            self.assertEqual(rc, 0)
            self.assertIn("pr=202\n", gh_out.read_text())
            self.assertEqual(len(rev_list_calls), 1)

            # Single-line blame with no duplicate identifier must skip `git rev-list` completely.
            failure_one = Path(tmp) / "failure1.tsv"
            failure_one.write_text("web|web/a.ts|3|Type 'string' is not assignable\n")
            with mock.patch.object(web_bundle_culprit, "git", side_effect=AssertionError("rev-list must not run")), \
                 mock.patch.object(web_bundle_culprit, "blame", return_value=(sha_one, "only (#101)")), \
                 contextlib.redirect_stdout(io.StringIO()):
                rc2 = web_bundle_culprit.main(["--failure", str(failure_one), "--sha", sha_head])
            self.assertEqual(rc2, 0)


if __name__ == "__main__":
    unittest.main()
