#!/usr/bin/env python3
"""The docs-only fallback gate spends the repository's GITHUB_TOKEN hour (5,000 calls, shared by every workflow) only
where git cannot answer.

On 2026-12-13 that hour ran dry 24 minutes after each reset (GITHUB_TOKEN budget sampler, window 18:04:52Z, peak 5,000,
dry after 24.2 min). Gates of pull requests over 300 files then got `API rate limit exceeded for installation` on their
runs read and called every due workflow. Before the read that failed, each such gate had paged pulls/N/files 100 at a
time (19 of the 20 calls of gate job 151193139507) though its checkout, the merge commit and its parent, lists the same
paths with git, and its zero-job wait re-read its own run's created_at on every 20 s pass (57 calls in job
151178572446). Here the gate lists the files with git first, up to the files API's 3,000, and reads its own run once.
"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import threading
import unittest
import urllib.parse
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import docs_only_paths as docs  # noqa: E402

CALLS = {"ci.yml": {"branches": None, "types": ["opened", "synchronize", "reopened", "labeled", "ready_for_review"]}}
OWN = "900"
CREATED = "2026-12-13T18:09:50Z"


def run_gate(total: int, git_files: list[str] | None, passes_unsettled: int) -> list[str]:
    """Runs fallback_main once with the API mocked; returns the paths it read."""
    reads: list[str] = []
    listing = {"n": 0}

    def api(path: str) -> object:
        reads.append(path.split("?")[0])
        if "/pulls/" in path:
            return [{"filename": name} for name in (git_files or [])][:100]
        if path.endswith(f"/actions/runs/{OWN}"):
            return {"created_at": CREATED}
        if "/jobs" in path:
            return {"total_count": 0}
        listing["n"] += 1
        status = "queued" if listing["n"] <= passes_unsettled else "in_progress"
        return {"workflow_runs": [{"id": 1, "path": ".github/workflows/ci.yml", "created_at": CREATED,
                                   "status": status, "conclusion": None}]}

    event = {"action": "synchronize", "pull_request": {
        "number": 7, "changed_files": total, "base": {"ref": "feat-cmux-next"}, "head": {"sha": "a" * 40}}}
    with tempfile.TemporaryDirectory() as tmp:
        event_path = Path(tmp, "event.json")
        event_path.write_text(json.dumps(event))
        env = {"GITHUB_EVENT_PATH": str(event_path), "CALLS": json.dumps(CALLS), "REPOSITORY": "o/r",
               "GITHUB_RUN_ID": OWN, "GITHUB_OUTPUT": str(Path(tmp, "out"))}
        with mock.patch.dict(os.environ, env), mock.patch.object(docs, "_api", api), \
                mock.patch.object(docs, "merge_files", lambda *_a, **_k: None), \
                mock.patch.object(docs, "merge_commit_files", lambda n: git_files if git_files and len(set(git_files)) >= n else None), \
                mock.patch.object(docs, "ZERO_JOB_POLL_SECONDS", 0):  # sleep(0) returns at once: no sleep patch
            docs.fallback_main()
    return reads


class GateRestSpend(unittest.TestCase):
    def test_a_large_pull_request_lists_its_files_with_git_not_the_files_api(self):
        files = [f"docs/{i}.md" for i in range(1900)]
        reads = run_gate(1900, files, 0)
        self.assertEqual([p for p in reads if "/pulls/" in p], [],
                         "git lists the merge commit's 1,900 files; pulls/N/files would cost 19 calls")

    def test_the_files_api_answers_when_git_cannot(self):
        reads = run_gate(350, None, 0)
        self.assertIn("/repos/o/r/pulls/7/files", reads)

    def test_the_zero_job_wait_reads_its_own_run_once(self):
        reads = run_gate(1900, [f"docs/{i}.md" for i in range(1900)], 3)
        self.assertGreaterEqual(reads.count("/repos/o/r/actions/runs"), 4, "the wait polled the head's runs")
        self.assertEqual(reads.count(f"/repos/o/r/actions/runs/{OWN}"), 1,
                         "created_at never changes: one read, not one per pass")

    def test_read_runs_fetches_job_counts_concurrently(self):
        barrier = threading.Barrier(3, timeout=5.0)
        since = docs._epoch(CREATED)

        def api(path: str) -> object:
            if "/jobs" in path:
                barrier.wait()
                rid = int(path.split("/actions/runs/")[1].split("/")[0])
                return {"total_count": 0 if rid == 2 else 1}
            return {"workflow_runs": [
                {"id": 1, "path": ".github/workflows/ci.yml", "created_at": CREATED, "status": "queued", "conclusion": None},
                {"id": 2, "path": ".github/workflows/pr-checks.yml", "created_at": CREATED, "status": "completed", "conclusion": "failure"},
                {"id": 3, "path": ".github/workflows/web-validation.yml", "created_at": CREATED, "status": "queued", "conclusion": None},
            ]}

        with mock.patch.object(docs, "_api", api):
            runs = docs.read_runs("o/r", "a" * 40, OWN, since)
        self.assertEqual({r["id"]: r["jobs"] for r in runs}, {1: 1, 2: 0, 3: 1})

    def test_fallback_main_fetches_remaining_file_pages_concurrently(self):
        barrier = threading.Barrier(2, timeout=5.0)
        pages = {
            1: [{"filename": f"docs/{i}.md"} for i in range(100)],
            2: [{"filename": f"docs/{i}.md"} for i in range(100, 200)],
            3: [{"filename": f"docs/{i}.md"} for i in range(200, 250)],
        }

        def api(path: str) -> object:
            if "/pulls/" in path:
                page = int(urllib.parse.parse_qs(urllib.parse.urlparse(path).query)["page"][0])
                if page in (2, 3):
                    barrier.wait()
                return pages[page]
            if path.endswith(f"/actions/runs/{OWN}"):
                return {"created_at": CREATED}
            return {"workflow_runs": []}

        event = {"action": "synchronize", "pull_request": {
            "number": 7, "changed_files": 250, "base": {"ref": "feat-cmux-next"}, "head": {"sha": "a" * 40}}}
        with tempfile.TemporaryDirectory() as tmp:
            event_path = Path(tmp, "event.json")
            out_path = Path(tmp, "out")
            event_path.write_text(json.dumps(event))
            env = {"GITHUB_EVENT_PATH": str(event_path), "CALLS": json.dumps(CALLS), "REPOSITORY": "o/r",
                   "GITHUB_RUN_ID": OWN, "GITHUB_OUTPUT": str(out_path)}
            with mock.patch.dict(os.environ, env), mock.patch.object(docs, "_api", api), \
                    mock.patch.object(docs, "merge_files", lambda *_a, **_k: None), \
                    mock.patch.object(docs, "merge_commit_files", lambda _n: None):
                docs.fallback_main()
            self.assertEqual(out_path.read_text().strip(), "missing=[]")


if __name__ == "__main__":
    unittest.main()
