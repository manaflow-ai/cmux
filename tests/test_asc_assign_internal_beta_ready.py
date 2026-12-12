#!/usr/bin/env python3
"""asc_assign_internal_testflight_group waits for the build's beta side, with room to do it.

main, 2026-12-11: run 48783650384 (build 20261211123824) and run 48802724379 (build 20261211143100)
found their build at processingState=VALID, then got 404 NOT_FOUND ("There is no resource of type
'builds' with id ...") on every assign POST for the whole 900 s retry window. The poll asked for the right
build: re-running 48783650384 three hours later assigned the same build number on the first POST, and its
buildBetaDetail then read internalBuildState=IN_BETA_TESTING. On passing runs the same 404 cleared after
up to 19 retries (about 6 min). App Store Connect's beta side lags processingState=VALID, and 15 minutes
was not always enough.

The class this closes:
- before the first assign POST the script waits while buildBetaDetail reads internalBuildState=PROCESSING
  (within the processing deadline), and says what it read;
- the assign's 404 window is at least 30 minutes;
- the workflow job's bound covers the processing wait plus the assign window, so the job's own timeout
  never cuts the script before its own clear error.
"""

import importlib.util
import os
import re
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(REPO_ROOT, "ios", "scripts", "asc_assign_internal_testflight_group.py")
WORKFLOW = os.path.join(REPO_ROOT, ".github", "workflows", "ios-appstore-upload.yml")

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


def _detail(state):
    return (200, {"data": {"type": "buildBetaDetails", "id": "b", "attributes": {"internalBuildState": state}}})


class BetaReadyTests(unittest.TestCase):
    def setUp(self):
        self._orig_request = asc._request
        self.calls = []

    def tearDown(self):
        asc._request = self._orig_request

    def _answers(self, answers):
        answers = list(answers)

        def fake(token, method, path, payload=None):
            self.calls.append((method, path))
            return answers.pop(0)

        asc._request = fake

    def test_waits_while_internal_state_is_processing(self):
        self._answers([_detail("PROCESSING"), _detail("PROCESSING"), _detail("READY_FOR_BETA_TESTING")])
        clock = _Clock()
        state = asc._wait_internal_beta_ready(
            "build-1", deadline=clock.now() + 600, poll_seconds=20,
            token_fn=lambda: "tok", sleep=clock.sleep, now=clock.now,
        )
        self.assertEqual(state, "READY_FOR_BETA_TESTING")
        self.assertEqual(clock.sleeps, [20, 20])
        self.assertEqual(self.calls[-1], ("GET", "/v1/builds/build-1/buildBetaDetail"))

    def test_any_other_state_goes_straight_to_assign(self):
        self._answers([_detail("MISSING_EXPORT_COMPLIANCE")])
        clock = _Clock()
        state = asc._wait_internal_beta_ready(
            "build-1", deadline=clock.now() + 600, poll_seconds=20,
            token_fn=lambda: "tok", sleep=clock.sleep, now=clock.now,
        )
        self.assertEqual(state, "MISSING_EXPORT_COMPLIANCE")
        self.assertEqual(clock.sleeps, [])

    def test_still_processing_at_the_deadline_hands_over_to_the_assign_retry(self):
        self._answers([_detail("PROCESSING")] * 10)
        clock = _Clock()
        state = asc._wait_internal_beta_ready(
            "build-1", deadline=clock.now() + 50, poll_seconds=20,
            token_fn=lambda: "tok", sleep=clock.sleep, now=clock.now,
        )
        self.assertEqual(state, "PROCESSING")
        self.assertLessEqual(sum(clock.sleeps), 60)

    def test_assign_404_window_is_at_least_30_minutes(self):
        self.assertGreaterEqual(asc.DEFAULT_ASSIGN_RETRY_SECONDS, 1800)

    def test_job_bound_covers_processing_wait_and_assign_window(self):
        with open(WORKFLOW) as fh:
            text = fh.read()
        job = re.search(r"\n  assign-internal:\n(.*?)(?=\n  [A-Za-z0-9_-]+:\n|\Z)", text, re.S).group(1)
        job_minutes = int(re.search(r"\n    timeout-minutes: (\d+)\n", job).group(1))
        needed = (asc.DEFAULT_PROCESSING_TIMEOUT_SECONDS + asc.DEFAULT_ASSIGN_RETRY_SECONDS) / 60 + 5
        self.assertGreaterEqual(job_minutes, needed)


if __name__ == "__main__":
    unittest.main()
