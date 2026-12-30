#!/usr/bin/env python3
"""Deterministic concurrency and ConnectionPool tests for Wave 162 CI tooling optimizations."""
from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import threading
import unittest
from pathlib import Path
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import nightly_fix_forward_issue  # noqa: E402


def _load_leo_archive():
    spec = importlib.util.spec_from_file_location(
        "leo_session_archive_bucket_under_test",
        CI_DIR / "leo-session-archive-bucket.py",
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class NightlyFixForwardIssueConcurrencyTests(unittest.TestCase):
    def test_file_overlaps_edit_and_comment_on_failing_report(self) -> None:
        barrier = threading.Barrier(2, timeout=5)
        calls: list[tuple[str, ...]] = []
        lock = threading.Lock()

        def fake_gh(*args, stdin=None):
            if args[:2] in (("issue", "edit"), ("issue", "comment")):
                barrier.wait()
            with lock:
                calls.append(args[:2])
            return subprocess.CompletedProcess(["gh", *args], 0, "", "")

        with mock.patch.object(nightly_fix_forward_issue, "open_issue", return_value="77"), \
             mock.patch.object(nightly_fix_forward_issue, "gh", side_effect=fake_gh):
            rc = nightly_fix_forward_issue.file(
                "manaflow-ai/cmux",
                {"failed": [{"check": "check:design-tokens", "findings": ["bad token"]}]},
                "https://github.com/manaflow-ai/cmux/actions/runs/1",
                "abc1234",
            )

        self.assertEqual(rc, 0)
        self.assertEqual(sorted(calls), [("issue", "comment"), ("issue", "edit")])

    def test_file_overlaps_comment_and_close_on_clean_report(self) -> None:
        barrier = threading.Barrier(2, timeout=5)
        calls: list[tuple[str, ...]] = []
        lock = threading.Lock()

        def fake_gh(*args, stdin=None):
            if args[:2] in (("issue", "comment"), ("issue", "close")):
                barrier.wait()
            with lock:
                calls.append(args[:2])
            return subprocess.CompletedProcess(["gh", *args], 0, "", "")

        with mock.patch.object(nightly_fix_forward_issue, "open_issue", return_value="77"), \
             mock.patch.object(nightly_fix_forward_issue, "gh", side_effect=fake_gh):
            rc = nightly_fix_forward_issue.file(
                "manaflow-ai/cmux",
                {"failed": []},
                "https://github.com/manaflow-ai/cmux/actions/runs/2",
                "def5678",
            )

        self.assertEqual(rc, 0)
        self.assertEqual(sorted(calls), [("issue", "close"), ("issue", "comment")])


class LeoSessionArchiveBucketTests(unittest.TestCase):
    def test_check_assert_private_and_can_mint_overlap_gets(self) -> None:
        mod = _load_leo_archive()
        check_barrier = threading.Barrier(4, timeout=5)
        private_barrier = threading.Barrier(3, timeout=5)
        mint_barrier = threading.Barrier(2, timeout=5)

        def fake_check_api(path, method="GET", value=None):
            if path in ("r2/buckets?per_page=1", "tokens/permission_groups", "tokens?per_page=1", f"r2/buckets/{mod.BUCKET}"):
                check_barrier.wait()
                return {}
            if path.endswith(("/domains/managed", "/domains/custom", "/lifecycle")) and method == "GET":
                private_barrier.wait()
                if path.endswith("/domains/managed"):
                    return {"enabled": False}
                if path.endswith("/domains/custom"):
                    return {"domains": []}
                return {"rules": []}
            raise AssertionError(f"unexpected api call: {method} {path}")

        with mock.patch.object(mod, "api", side_effect=fake_check_api):
            mod.check()

        def fake_mint_api(path, method="GET", value=None):
            mint_barrier.wait()
            return {}

        with mock.patch.object(mod, "api", side_effect=fake_mint_api):
            self.assertTrue(mod.can_mint())

    def test_api_uses_connection_pool_and_honors_monkeypatch(self) -> None:
        mod = _load_leo_archive()
        pool_calls: list[str] = []
        patched_calls: list[str] = []
        body = json.dumps({"success": True, "result": {"ok": True}}).encode()

        with mock.patch.dict(os.environ, {"CLOUDFLARE_API_TOKEN": "tok", "CLOUDFLARE_ACCOUNT_ID": "a" * 32}):
            with mock.patch.object(
                mod._HTTP_POOL, "request",
                side_effect=lambda req, timeout, **kw: (pool_calls.append(req.full_url), (200, body, {}))[1],
            ):
                self.assertEqual(mod.api("r2/buckets?per_page=1"), {"ok": True})
            self.assertEqual(len(pool_calls), 1)
            with mock.patch.object(
                mod.deadline_http, "request",
                side_effect=lambda req, timeout, **kw: (patched_calls.append(req.full_url), (200, body, {}))[1],
            ):
                self.assertEqual(mod.api("r2/buckets?per_page=1"), {"ok": True})
            self.assertEqual(len(patched_calls), 1)


if __name__ == "__main__":
    unittest.main()
