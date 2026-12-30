#!/usr/bin/env python3
"""Deterministic concurrency, pooling, and spawn-reduction tests for Wave 164 CI tooling optimizations."""
from __future__ import annotations

import contextlib
import io
import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import changed_test_files_replay  # noqa: E402
import clippy_base_seed_due  # noqa: E402
import same_tree_reuse_measure  # noqa: E402


class ClippyBaseSeedDueTests(unittest.TestCase):
    def test_read_pointer_time_uses_pool_and_honors_monkeypatch(self) -> None:
        pool_calls: list[str] = []
        patched_calls: list[str] = []
        headers = {"Last-Modified": "Tue, 29 Dec 2026 01:00:00 GMT"}

        with mock.patch.object(
            clippy_base_seed_due._HTTP_POOL, "request",
            side_effect=lambda req, timeout, **kw: (pool_calls.append(req.full_url), (200, b"", headers))[1],
        ):
            when = clippy_base_seed_due.read_pointer_time()
        self.assertIsNotNone(when)
        self.assertEqual(len(pool_calls), 1)

        with mock.patch.object(
            clippy_base_seed_due.deadline_http, "request",
            side_effect=lambda req, timeout, **kw: (patched_calls.append(req.full_url), (200, b"", headers))[1],
        ):
            when2 = clippy_base_seed_due.read_pointer_time()
        self.assertIsNotNone(when2)
        self.assertEqual(len(patched_calls), 1)

    def test_main_skips_network_head_when_cargo_key_input_changed(self) -> None:
        commits = json.dumps([{"modified": ["cmux-tui/Cargo.lock"]}])
        stdout, stderr = io.StringIO(), io.StringIO()
        with mock.patch.object(
            clippy_base_seed_due, "read_pointer_time",
            side_effect=AssertionError("network HEAD must be skipped when Cargo.lock changed"),
        ), contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            rc = clippy_base_seed_due.main(["--minutes", "120", "--commits", commits, "--now", "2026-12-29T02:00:00Z"])
        self.assertEqual(rc, 0)
        self.assertEqual(stdout.getvalue().strip(), "due=true")
        self.assertIn("cmux-tui/Cargo.lock", stderr.getvalue())


class SameTreeReuseMeasureTests(unittest.TestCase):
    def test_main_overlaps_base_tips_and_run_loads_cleanly(self) -> None:
        barrier = threading.Barrier(2, timeout=5)
        orig_load = same_tree_reuse_measure.load_runs

        def overlap_load(directory: str, prs):
            barrier.wait()
            return orig_load(directory, prs)

        def overlap_tips(_repo_dir: str):
            barrier.wait()
            return [1700000000], ["base-tree-1"]

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            runs_dir = root / "runs"
            runs_dir.mkdir()
            for idx, (pr, run_id) in enumerate(((10, 1001), (11, 1002))):
                (runs_dir / f"{pr}.json").write_text(json.dumps({
                    "workflow_runs": [{
                        "id": run_id,
                        "path": ".github/workflows/ci.yml",
                        "head_commit": {"tree_id": "tree-same"},
                        "head_sha": f"{idx:040x}",
                        "created_at": "2026-12-20T00:00:00Z",
                    }]
                }))
            jobs_file = root / "jobs.jsonl"
            jobs_file.write_text("\n".join([
                json.dumps({"run": 1001, "job": "lint", "id": 1, "attempt": 1, "conclusion": "success", "seconds": 60}),
                json.dumps({"run": 1002, "job": "lint", "id": 2, "attempt": 1, "conclusion": "success", "seconds": 60}),
            ]) + "\n")
            out_json = root / "out.json"
            with mock.patch.object(same_tree_reuse_measure, "load_runs", side_effect=overlap_load), \
                 mock.patch.object(same_tree_reuse_measure, "base_tips", side_effect=overlap_tips), \
                 contextlib.redirect_stdout(io.StringIO()):
                rc = same_tree_reuse_measure.main([
                    "--runs", str(runs_dir), "--jobs", str(jobs_file), "--repo-dir", str(root), "--json", str(out_json),
                ])
            self.assertEqual(rc, 0)
            result = json.loads(out_json.read_text())
        self.assertEqual(result["runs"], 2)
        self.assertEqual(result["head_tree"]["dup_job_runs"], 1)
        self.assertEqual(result["merge_tree"]["dup_job_runs"], 1)


class ChangedTestFilesReplayTests(unittest.TestCase):
    def test_replay_overlaps_diffs_skips_ls_tree_on_non_test_commits_and_closes_blobs(self) -> None:
        diff_barrier = threading.Barrier(3, timeout=5)
        tree_calls: list[str] = []
        closed = []

        class FakeBlobs:
            def __init__(self, _root: Path):
                pass

            def __enter__(self):
                return self

            def __exit__(self, *_exc):
                closed.append(True)

            def text(self, _oid: str):
                return ""

        def fake_git(_root: Path, *args: str) -> str:
            if args[0] == "log":
                return "aaa111\tdocs update (#1)\nbbb222\treadme tweak (#2)\nccc333\tadd test (#3)\n"
            if args[0] == "diff":
                diff_barrier.wait()
                sha = args[-1]
                return "tests/test_demo.py\n" if sha == "ccc333" else "README.md\n"
            raise AssertionError(args)

        def fake_tree(_root: Path, sha: str):
            tree_calls.append(sha)
            return {"tests/test_demo.py": ("100644", "oid1")}

        fake_route = {"run": ["tests/test_demo.py"], "routed": {}, "allowed": {}, "unmapped": [], "suites": {}}
        with tempfile.TemporaryDirectory() as tmp, \
             mock.patch.object(changed_test_files_replay, "Blobs", FakeBlobs), \
             mock.patch.object(changed_test_files_replay, "git", side_effect=fake_git), \
             mock.patch.object(changed_test_files_replay, "tree", side_effect=fake_tree), \
             mock.patch.object(changed_test_files_replay.ctf, "kind_of", side_effect=lambda p: "py" if p.endswith("_demo.py") else None), \
             mock.patch.object(changed_test_files_replay.ctf, "route", return_value=fake_route), \
             mock.patch.object(changed_test_files_replay.ctf, "disk", return_value=lambda _p: ""):
            result = changed_test_files_replay.replay(Path(tmp), "origin/main", 3)

        self.assertEqual(tree_calls, ["ccc333"])
        self.assertEqual(closed, [True])
        self.assertEqual(result["commits"], 3)
        self.assertEqual(result["commits_changing_tests"], 1)


if __name__ == "__main__":
    unittest.main()
