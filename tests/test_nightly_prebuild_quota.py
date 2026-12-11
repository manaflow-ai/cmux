#!/usr/bin/env python3
"""nightly_prebuild.py take: a spent GitHub hour waits for the prebuild instead of compiling on the signer.

Run 48218940652 (2026-12-09 03:29Z) compiled on the signer on github.token's "API rate limit exceeded for
installation"; the prebuild it waited for finished 10 min later. Handbook: cmuxterm-hq
docs/handbook/own-run-state-read-over-the-shared-rest-bucket.md.
"""
from __future__ import annotations

import email.message
import io
import sys
import unittest
import urllib.error
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
for candidate in (ROOT / "scripts" / "ci", Path(__file__).resolve().parent):
    if (candidate / "nightly_prebuild.py").exists():
        sys.path.insert(0, str(candidate))
        break
import nightly_prebuild as np  # noqa: E402

RUN = "1"
ART = f"/repos/o/r/actions/runs/{RUN}/artifacts?name={np.artifact_name(RUN)}"
JOBS = f"/repos/o/r/actions/runs/{RUN}/jobs?per_page=100&filter=latest"


def refused(code: int, remaining: str | None = "0", reset: int = 1000, message: str = "API rate limit exceeded for installation"):
    headers = email.message.Message()
    if remaining is not None:
        headers["X-RateLimit-Remaining"] = remaining
        headers["X-RateLimit-Reset"] = str(reset)
    body = ('{"message": "%s"}' % message).encode()
    return urllib.error.HTTPError("u", code, "refused", headers, io.BytesIO(body))


class Clock:
    def __init__(self):
        self.t = 0.0

    def __call__(self):
        return self.t

    def sleep(self, seconds):
        self.t += seconds


class TokensTest(unittest.TestCase):
    def test_spent_job_token_moves_to_the_pool_and_back_after_reset(self):
        clock = Clock()
        calls = []

        def opener(path, token):
            calls.append(token)
            if token == "pool" and clock.t < 50:
                raise refused(403, reset=50)
            return {"ok": token}

        tokens = np.Tokens(["pool", "job"], opener=opener, now=clock)
        self.assertEqual(tokens("/x"), {"ok": "job"})
        self.assertEqual(tokens("/x"), {"ok": "job"})
        self.assertEqual(calls, ["pool", "job", "job"])  # the spent pool sits out until its reset
        clock.t = 52
        self.assertEqual(tokens("/x"), {"ok": "pool"})

    def test_every_token_spent_raises_quota_wait_without_calling_again(self):
        clock = Clock()
        calls = []

        def opener(path, token):
            calls.append(token)
            raise refused(403, reset=900 if token == "a" else 600)

        tokens = np.Tokens(["a", "b"], opener=opener, now=clock)
        with self.assertRaises(np.QuotaWait) as wait:
            tokens("/x")
        self.assertEqual(wait.exception.reset_at, 601)
        with self.assertRaises(np.QuotaWait):
            tokens("/x")
        self.assertEqual(calls, ["a", "b"])

    def test_dead_pool_token_is_dropped_and_job_token_answers(self):
        def opener(path, token):
            if token == "dead":
                raise refused(401, remaining=None, message="Bad credentials")
            return {}

        self.assertEqual(np.Tokens(["dead", "job"], opener=opener)("/x"), {})

    def test_secondary_limit_without_headers_is_a_wait(self):
        def opener(path, token):
            raise refused(403, remaining=None, message="You have exceeded a secondary rate limit")

        with self.assertRaises(np.QuotaWait):
            np.Tokens(["job"], opener=opener, now=lambda: 0)("/x")

    def test_all_tokens_unable_to_read_is_an_error_not_a_wait(self):
        def opener(path, token):
            raise refused(403, remaining=None, message="Resource not accessible by integration")

        with self.assertRaises(RuntimeError):
            np.Tokens(["a", "b"], opener=opener)("/x")

    def test_server_error_is_a_wait(self):
        def opener(path, token):
            raise urllib.error.HTTPError("u", 502, "bad gateway", email.message.Message(), io.BytesIO(b""))

        with self.assertRaises(np.QuotaWait):
            np.Tokens(["a"], opener=opener, now=lambda: 0)("/x")


class TakeWaitTest(unittest.TestCase):
    def test_quota_mid_wait_keeps_waiting_and_takes_the_prebuild(self):
        """The 03:29Z case: the prebuild is running, the hour runs out, then it resets and the archive is there."""
        clock = Clock()

        def fetch(path):
            if clock.t < 600:
                if path == ART:
                    return {"artifacts": []}
                return {"jobs": [{"name": np.PREBUILD_JOB, "status": "in_progress"}]}
            if clock.t < 1200:
                raise np.QuotaWait(1200, "HTTP 403 (API rate limit exceeded for installation)")
            if path == ART:
                return {"artifacts": [{"name": np.artifact_name(RUN), "expired": False}]}
            raise AssertionError(path)

        verdict, why = np.take_wait(fetch, "o/r", RUN, sleep=clock.sleep, clock=clock)
        self.assertEqual((verdict, why), ("ready", ""))

    def test_quota_past_the_bound_compiles_and_names_it(self):
        clock = Clock()

        def fetch(path):
            raise np.QuotaWait(10**9, "HTTP 403 (spent)")

        verdict, why = np.take_wait(fetch, "o/r", RUN, sleep=clock.sleep, clock=clock)
        self.assertEqual(verdict, "compile")
        self.assertIn("stayed refused", why)
        self.assertGreaterEqual(clock.t, np.RUN_WAIT_SECONDS)

    def test_other_errors_ask_again_within_the_api_error_bound(self):
        clock = Clock()

        def fetch(path):
            raise RuntimeError("every token was refused: HTTP 403 (no grant)")

        verdict, why = np.take_wait(fetch, "o/r", RUN, sleep=clock.sleep, clock=clock)
        self.assertEqual(verdict, "compile")
        self.assertIn("the API failed", why)
        self.assertGreaterEqual(clock.t, np.API_ERROR_WAIT_SECONDS)
        self.assertLess(clock.t, np.RUN_WAIT_SECONDS)

if __name__ == "__main__":
    unittest.main()
