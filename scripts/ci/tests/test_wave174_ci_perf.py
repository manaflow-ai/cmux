#!/usr/bin/env python3
"""Wave 174 CI performance verification tests.

Covers:
1. cmux/refresh_guard_times.py: concurrent run-jobs and shard-log fetches in fetch() with deterministic merge order.
2. cmux/ci_stable_candidate.py: HTTP/1.1 keep-alive connection pooling in api() + stale-socket retry + concurrent status listing in main() + bounded batch probing in select().
3. cmux/scripts/ci/db_expand_contract.py: single `git cat-file --batch` in write_baseline() and check() replacing N per-file `git show` forks.
4. cmux/scripts/ci/media_module_cache_stamp.py: folded single `git ls-files -z` call, streaming Package.resolved SHA-256, parallel Package.swift scan, and concurrent rmtree in clear().
5. cmux/scripts/ci/package-test-lane/swift_suite_outcomes.py: streaming SHA-256 overlapped with toolchain probes in fingerprint(), line-aligned 256 KiB chunked ANSI-aware log scanning in host_failure_anywhere(), and hoisted phase env parsing.
"""
from __future__ import annotations

import http.client
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[4]
CMUX_DIR = REPO_ROOT / "cmux"
CI_DIR = CMUX_DIR / "scripts" / "ci"
PKG_LANE_DIR = CI_DIR / "package-test-lane"

for d in (str(CMUX_DIR), str(CI_DIR), str(PKG_LANE_DIR)):
    if d not in sys.path:
        sys.path.insert(0, d)

import ci_stable_candidate  # noqa: E402
import db_expand_contract  # noqa: E402
import media_module_cache_stamp  # noqa: E402
import refresh_guard_times  # noqa: E402
import swift_suite_outcomes  # noqa: E402


def _git_env() -> dict[str, str]:
    e = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    e.update(
        GIT_AUTHOR_NAME="t",
        GIT_AUTHOR_EMAIL="t@t",
        GIT_COMMITTER_NAME="t",
        GIT_COMMITTER_EMAIL="t@t",
        GIT_CONFIG_GLOBAL=os.devnull,
        GIT_CONFIG_NOSYSTEM="1",
    )
    return e


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
        env=_git_env(),
        timeout=30,
    ).stdout.strip()


class TestRefreshGuardTimesPerf(unittest.TestCase):
    def test_fetch_parallelizes_jobs_and_logs_and_preserves_order(self) -> None:
        runs = [{"id": 100 + i} for i in range(6)]
        jobs_by_run = {
            100 + i: [
                {"id": 1000 + i * 10 + s, "name": f"guards shard {s} of 3", "conclusion": "success"}
                for s in (1, 2, 3)
            ] + [{"id": 9000 + i, "name": "resolve-product", "conclusion": "success"}]
            for i in range(6)
        }
        active = 0
        peak_jobs = 0
        peak_logs = 0
        lock = threading.Lock()

        def fake_gh(path: str) -> str:
            nonlocal active, peak_jobs, peak_logs
            if "/workflows/cmux-guards.yml/runs" in path:
                return json.dumps({"workflow_runs": runs})
            with lock:
                active += 1
                if "/jobs?per_page=50" in path:
                    peak_jobs = max(peak_jobs, active)
                elif "/logs" in path:
                    peak_logs = max(peak_logs, active)
            try:
                time.sleep(0.03)
                if "/jobs?per_page=50" in path:
                    rid = int(path.split("/runs/")[1].split("/")[0])
                    return json.dumps({"jobs": jobs_by_run[rid]})
                if "/logs" in path:
                    jid = int(path.split("/jobs/")[1].split("/")[0])
                    shard = jid % 10
                    run_idx = (jid - 1000) // 10
                    return (
                        f"2026-12-30T00:00:00Z ok {run_idx + shard}.5s tests/s{shard}.py\n"
                        f"2026-12-30T00:00:01Z ok {shard}.0s tests/shared.py\n"
                    )
                raise AssertionError(f"unexpected path: {path}")
            finally:
                with lock:
                    active -= 1

        with mock.patch.object(refresh_guard_times, "gh", side_effect=fake_gh):
            out = refresh_guard_times.fetch("example/repo", 6)

        self.assertGreaterEqual(peak_jobs, 2)
        self.assertGreaterEqual(peak_logs, 2)
        self.assertEqual(len(out), 6)
        for i, merged in enumerate(out):
            # Shard 3 overwrites shared.py in deterministic job order (same as serial loop).
            self.assertEqual(merged["tests/s1.py"], i + 1.5)
            self.assertEqual(merged["tests/s2.py"], i + 2.5)
            self.assertEqual(merged["tests/s3.py"], i + 3.5)
            self.assertEqual(merged["tests/shared.py"], 3.0)


class TestCiStableCandidatePerf(unittest.TestCase):
    def test_https_pool_reuses_connection_and_retries_stale_socket(self) -> None:
        created: list[object] = []

        class FakeResp:
            def __init__(self, status: int, body: bytes, will_close: bool = False):
                self.status = status
                self.reason = "OK" if status < 400 else "Forbidden"
                self.headers = {}
                self._body = body
                self.will_close = will_close

            def read(self) -> bytes:
                return self._body

        class FakeConn:
            def __init__(self, host: str, timeout: float = 15.0):
                self.host = host
                self.timeout = timeout
                self.sock = None
                self.closed = False
                self.calls = 0
                created.append(self)

            def request(self, method: str, path: str, headers=None) -> None:
                self.calls += 1
                # Simulate stale keep-alive socket on 2nd request of conn #1
                if self is created[0] and self.calls == 2 and path == "/stale":
                    raise http.client.RemoteDisconnected("stale")
                self._last_path = path

            def getresponse(self):
                if self._last_path == "/err403":
                    return FakeResp(403, b"forbidden")
                return FakeResp(200, json.dumps({"path": self._last_path, "n": self.calls}).encode())

            def close(self) -> None:
                self.closed = True

        pool = ci_stable_candidate._HTTPSPool("api.github.com", max_conns=4)
        with mock.patch.object(http.client, "HTTPSConnection", FakeConn):
            r1 = pool.get_json("/a", {})
            r2 = pool.get_json("/b", {})
            self.assertEqual(len(created), 1)
            self.assertEqual((r1["n"], r2["n"]), (1, 2))
            # Force stale disconnect on 3rd call? Reset calls=1 on created[0] to trigger stale path
            created[0].calls = 1
            r3 = pool.get_json("/stale", {})
            self.assertEqual(len(created), 2)
            self.assertTrue(created[0].closed)
            self.assertEqual(r3["path"], "/stale")
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                pool.get_json("/err403", {})
            self.assertEqual(ctx.exception.code, 403)
        pool.close()

    def test_select_batches_probes_concurrently_within_budget(self) -> None:
        repo = "example/infra"
        a, b = "a" * 40, "b" * 40
        green = {
            "head_sha": b, "id": 1, "run_attempt": 1, "head_branch": "main",
            "path": ci_stable_candidate.WORKFLOW, "event": "push",
            "status": "completed", "conclusion": "success",
            "repository": {"full_name": repo}, "head_repository": {"full_name": repo},
        }
        reds = [{**green, "head_sha": a, "id": i, "conclusion": "failure"} for i in range(2, 40)]
        jobs_green = {
            "total_count": len(ci_stable_candidate.EXPECTED),
            "jobs": [
                {"name": name, "head_sha": b, "run_id": 1, "run_attempt": 1, "status": "completed", "conclusion": "success"}
                for name in sorted(ci_stable_candidate.EXPECTED)
            ],
        }
        active = 0
        peak = 0
        seen: list[int] = []
        lock = threading.Lock()

        def read_jobs(rid: int):
            nonlocal active, peak
            with lock:
                seen.append(rid)
                active += 1
                peak = max(peak, active)
            try:
                time.sleep(0.02)
                return jobs_green if rid == 1 else {}
            finally:
                with lock:
                    active -= 1

        got = ci_stable_candidate.select(repo, [a, b], reds + [green], read_jobs)
        self.assertEqual(got, [(b, 1)])
        self.assertEqual(seen[0], 1)
        self.assertEqual(len(seen), ci_stable_candidate.MAX_PROBES)
        self.assertGreaterEqual(peak, 2)


class TestDbExpandContractPerf(unittest.TestCase):
    def test_write_baseline_and_check_batch_git_reads(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-q", "-b", "main")
            for i in range(12):
                mig = repo / f"web/db/migrations/00{i:02d}_init/migration.sql"
                mig.parent.mkdir(parents=True, exist_ok=True)
                mig.write_text(f"-- phase: expand\nDROP TABLE legacy_{i};\n", encoding="utf-8")
            openapi = repo / "workers/cmux-vm/openapi.json"
            openapi.parent.mkdir(parents=True, exist_ok=True)
            openapi.write_text(json.dumps({"paths": {"/v1/old": {"get": {}}}}), encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "-qm", "base")
            base = _git(repo, "rev-parse", "HEAD")

            orig_run = subprocess.run
            git_cmds: list[list[str]] = []

            def spy_run(cmd, *args, **kwargs):
                if cmd and cmd[0] == "git":
                    git_cmds.append(list(cmd))
                return orig_run(cmd, *args, **kwargs)

            with mock.patch.object(db_expand_contract, "REPO", repo), mock.patch.object(subprocess, "run", side_effect=spy_run):
                rc = db_expand_contract.write_baseline("HEAD")
            self.assertEqual(rc, 0)
            cat_calls = [c for c in git_cmds if "cat-file" in c]
            show_calls = [c for c in git_cmds if "show" in c]
            self.assertEqual(len(cat_calls), 1)
            self.assertEqual(len(show_calls), 0)
            baseline_lines = (repo / db_expand_contract.BASELINE).read_text().splitlines()
            self.assertEqual(len(baseline_lines), 14)  # 2 comment lines + 12 migrations

            # Commit baseline + 3 new migrations + openapi removal
            for i in range(3):
                mig = repo / f"workers/cmux-vm/migrations/00{i}_new.sql"
                mig.parent.mkdir(parents=True, exist_ok=True)
                mig.write_text("-- phase: expand\nCREATE TABLE fresh(id int);\n", encoding="utf-8")
            openapi.write_text(json.dumps({"paths": {}}), encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "-qm", "head")
            head = _git(repo, "rev-parse", "HEAD")

            git_cmds.clear()
            with mock.patch.object(db_expand_contract, "REPO", repo), mock.patch.object(subprocess, "run", side_effect=spy_run):
                errors = db_expand_contract.check(base, head)
            self.assertEqual(len(errors), 1)
            self.assertIn("operation GET /v1/old", errors[0])
            self.assertEqual(len([c for c in git_cmds if "cat-file" in c]), 1)
            self.assertEqual(len([c for c in git_cmds if "show" in c]), 0)


class TestMediaModuleCacheStampPerf(unittest.TestCase):
    def test_pin_key_single_ls_files_and_parallel_clear(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "src"
            derived = root / "derived"
            src.mkdir()
            _git(src, "init", "-q", "-b", "main")
            h1, h2 = "a" * 64, "b" * 64
            for i, h in enumerate((h1, h2)):
                d = src / f"pkg{i}"
                d.mkdir()
                (d / "Package.swift").write_text(f'checksum: "{h}"\n', encoding="utf-8")
                (d / "Package.resolved").write_text(json.dumps({"pins": [i]}) + "\n", encoding="utf-8")
            _git(src, "add", ".")

            orig_run = subprocess.run
            ls_calls = 0

            def spy_run(cmd, *args, **kwargs):
                nonlocal ls_calls
                if "ls-files" in cmd:
                    ls_calls += 1
                return orig_run(cmd, *args, **kwargs)

            with mock.patch.object(subprocess, "run", side_effect=spy_run):
                fast_key = media_module_cache_stamp.pin_key(src)
            self.assertEqual(ls_calls, 1)

            # Verify bit-for-bit identical digest to legacy two-pass tracked() path.
            with mock.patch.object(media_module_cache_stamp, "tracked", wraps=media_module_cache_stamp._ORIG_TRACKED):
                legacy_key = media_module_cache_stamp.pin_key(src)
            self.assertEqual(fast_key, legacy_key)

            # Verify clear() removes all BUILD_STATE dirs and preserves output order.
            for rel in media_module_cache_stamp.BUILD_STATE:
                p = derived / rel
                p.mkdir(parents=True)
                (p / "file.pcm").write_bytes(b"x" * 1024)
            buf = io.StringIO()
            with mock.patch.object(sys, "stdout", buf):
                media_module_cache_stamp.clear(src, derived)
            for rel in media_module_cache_stamp.BUILD_STATE:
                self.assertFalse((derived / rel).exists())
            removed_lines = [l.strip() for l in buf.getvalue().splitlines() if l.strip().startswith("removed ")]
            self.assertEqual(removed_lines, [f"removed {rel}" for rel in media_module_cache_stamp.BUILD_STATE])
            self.assertEqual((derived / media_module_cache_stamp.STAMP).read_text().strip(), fast_key)


class TestSwiftSuiteOutcomesPerf(unittest.TestCase):
    def test_host_failure_anywhere_chunk_boundaries_and_ansi(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "build.log"
            # Place a colored host failure right across the 256 KiB chunk boundary.
            chunk = swift_suite_outcomes._LOG_SCAN_CHUNK
            prefix = ("x" * 99 + "\n") * (chunk // 100)
            p.write_bytes(prefix.encode() + b"\x1b[1;31merror: DaemonWireTypesPlugin needs Python 3.10+\x1b[0m\n")
            self.assertTrue(swift_suite_outcomes.host_failure_anywhere(p))

            # Mid-line quoted DaemonWireTypesPlugin echo must NOT match (^ anchor preserved).
            p.write_bytes(prefix.encode() + b'echo "error: DaemonWireTypesPlugin needs Python 3.10+"\n')
            self.assertFalse(swift_suite_outcomes.host_failure_anywhere(p))

            # Trailing line without newline still detected.
            p.write_bytes(prefix.encode() + b"fatal: No space left on device")
            self.assertTrue(swift_suite_outcomes.host_failure_anywhere(p))

    def test_sha256_file_matches_read_bytes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "big.bin"
            data = os.urandom(200_000)
            p.write_bytes(data)
            import hashlib
            self.assertEqual(swift_suite_outcomes._sha256_file(p), hashlib.sha256(data).hexdigest())


if __name__ == "__main__":
    unittest.main()
