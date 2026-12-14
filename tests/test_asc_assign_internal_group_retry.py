#!/usr/bin/env python3
"""asc_assign_internal_testflight_group retries a 404 from the beta-group assign.

App Store Connect answered 404 NOT_FOUND to the assign POST right after the
build first read processingState=VALID (main, 2026-12-09, runs 48349554181 and
48361353523), while the same POST 80 minutes after upload succeeded. The assign
must retry 404 within its window and still fail loudly on other errors.
"""

import importlib.util
import os
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(REPO_ROOT, "ios", "scripts", "asc_assign_internal_testflight_group.py")

_spec = importlib.util.spec_from_file_location("asc_assign_internal_testflight_group", SCRIPT)
asc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(asc)


class _Clock:
    def __init__(self):
        self.t = 1000.0
        self.sleeps = []

    def now(self):
        return self.t

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.t += seconds


class AssignRetryTests(unittest.TestCase):
    def setUp(self):
        self._orig_request = asc._request
        self.calls = []

    def tearDown(self):
        asc._request = self._orig_request

    def _answers(self, answers):
        answers = list(answers)

        def fake(token, method, path, payload=None):
            self.calls.append((method, path, payload))
            return answers.pop(0)

        asc._request = fake

    def test_404_then_success_retries(self):
        not_found = (404, {"errors": [{"code": "NOT_FOUND", "detail": "build not found"}]})
        self._answers([not_found, not_found, (204, {})])
        clock = _Clock()
        attempts = asc._assign_build(
            "group-1", "build-1", retry_seconds=900, poll_seconds=20,
            token_fn=lambda: "tok", sleep=clock.sleep, now=clock.now,
        )
        self.assertEqual(attempts, 3)
        self.assertEqual(clock.sleeps, [20, 20])
        method, path, payload = self.calls[-1]
        self.assertEqual(method, "POST")
        self.assertEqual(path, "/v1/betaGroups/group-1/relationships/builds")
        self.assertEqual(payload, {"data": [{"type": "builds", "id": "build-1"}]})

    def test_404_past_window_fails_with_detail(self):
        not_found = (404, {"errors": [{"code": "NOT_FOUND", "detail": "build not found"}]})
        self._answers([not_found] * 100)
        clock = _Clock()
        with self.assertRaises(RuntimeError) as ctx:
            asc._assign_build(
                "group-1", "build-1", retry_seconds=60, poll_seconds=20,
                token_fn=lambda: "tok", sleep=clock.sleep, now=clock.now,
            )
        message = str(ctx.exception)
        self.assertIn("HTTP 404", message)
        self.assertIn("detail=build not found", message)
        self.assertIn("4 attempt(s)", message)

    def test_non_retryable_error_fails_at_once(self):
        self._answers([(403, {"errors": [{"code": "FORBIDDEN_ERROR"}]})])
        clock = _Clock()
        with self.assertRaises(RuntimeError) as ctx:
            asc._assign_build(
                "group-1", "build-1", retry_seconds=900, poll_seconds=20,
                token_fn=lambda: "tok", sleep=clock.sleep, now=clock.now,
            )
        self.assertIn("HTTP 403", str(ctx.exception))
        self.assertEqual(clock.sleeps, [])
        self.assertEqual(len(self.calls), 1)


if __name__ == "__main__":
    unittest.main()
