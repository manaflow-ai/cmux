#!/usr/bin/env python3
"""Tests for scripts/ci/sync_labels.py's HTTP layer (no network).

Labels sync / apply went red on main four times in ten days (runs 44767029660,
44891074411, 45911658017, 46302705333). The three newest
each failed on one 403 from the first GET, the newest spelled out as "API rate
limit exceeded for installation". The sync now waits for the limit to refill;
a permission 403 must still fail at once.
"""

from __future__ import annotations

import email.message
import importlib.util
import io
import json
import re
import sys
import unittest
import urllib.error
from pathlib import Path
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/sync_labels.py"
WORKFLOW = ROOT / ".github/workflows/labels-sync.yml"
SPEC = importlib.util.spec_from_file_location("sync_labels", SCRIPT)
sync_labels = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
sys.modules["sync_labels"] = sync_labels
SPEC.loader.exec_module(sync_labels)

URL = "https://api.github.com/repos/o/r/labels?per_page=100&page=1"
RATE_BODY = json.dumps({"message": "API rate limit exceeded for installation.", "status": "403"})


def http_error(code: int, body: str, headers: dict[str, str] | None = None) -> urllib.error.HTTPError:
    message = email.message.Message()
    for key, value in (headers or {}).items():
        message[key] = value
    return urllib.error.HTTPError(URL, code, "refused", message, io.BytesIO(body.encode()))


class Response:
    def __init__(self, payload: object) -> None:
        self.payload = payload

    def __enter__(self) -> "Response":
        return self

    def __exit__(self, *exc: object) -> None:
        return None

    def read(self) -> bytes:
        return json.dumps(self.payload).encode()


class RequestTests(unittest.TestCase):
    def call(
        self, outcomes: list[object], method: str = "GET", fits: bool = True
    ) -> tuple[object, list[float], mock.Mock]:
        pauses: list[float] = []
        with mock.patch.object(sync_labels.urllib.request, "urlopen", side_effect=outcomes) as urlopen:
            with mock.patch("builtins.print"):
                result = sync_labels.request(
                    method,
                    URL,
                    "t",
                    {"name": "x"} if method != "GET" else None,
                    pause=pauses.append,
                    clock=lambda: 1000.0,
                    fits=lambda *args, **kwargs: fits,
                )
        return result, pauses, urlopen

    def test_rate_limit_waits_until_the_reset_then_succeeds(self) -> None:
        refused = http_error(403, RATE_BODY, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "1570"})
        result, pauses, urlopen = self.call([refused, Response([{"name": "a"}])])
        self.assertEqual(result, [{"name": "a"}])
        self.assertEqual(pauses, [575.0])
        self.assertEqual(urlopen.call_count, 2)

    def test_retry_after_header_wins(self) -> None:
        refused = http_error(429, "{}", {"Retry-After": "42"})
        _, pauses, _ = self.call([refused, Response([])])
        self.assertEqual(pauses, [42.0])

    def test_rate_limit_message_without_headers_waits_a_minute(self) -> None:
        _, pauses, _ = self.call([http_error(403, RATE_BODY), Response([])])
        self.assertEqual(pauses, [60.0])

    def test_permission_403_fails_at_once(self) -> None:
        denied = http_error(
            403,
            json.dumps({"message": "Resource not accessible by integration"}),
            {"x-ratelimit-remaining": "4000", "x-ratelimit-reset": "1570"},
        )
        with self.assertRaises(SystemExit) as raised:
            self.call([denied])
        self.assertIn("403", str(raised.exception))

    def test_a_reset_past_the_bound_fails_at_once(self) -> None:
        far = str(1000 + sync_labels.RATE_WAIT_MAX_S + 100)
        refused = http_error(403, RATE_BODY, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": far})
        with self.assertRaises(SystemExit):
            self.call([refused])

    def test_a_wait_past_the_jobs_deadline_fails_without_pausing(self) -> None:
        refused = http_error(403, RATE_BODY, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "1570"})
        pauses: list[float] = []
        with mock.patch.object(sync_labels.urllib.request, "urlopen", side_effect=[refused]):
            with mock.patch("builtins.print"), self.assertRaises(SystemExit) as raised:
                sync_labels.request(
                    "GET", URL, "t", pause=pauses.append, clock=lambda: 1000.0, fits=lambda *a, **k: False
                )
        self.assertEqual(pauses, [])
        self.assertIn("does not fit", str(raised.exception))

    def test_the_default_deadline_check_is_the_shared_one(self) -> None:
        # JOB_END_EPOCH 100 s away: a 575 s wait must be refused by job_deadline.fits.
        refused = http_error(403, RATE_BODY, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "1570"})
        pauses: list[float] = []
        import time as _time

        env = {"JOB_END_EPOCH": str(int(_time.time()) + 100)}
        with mock.patch.dict(sync_labels.os.environ, env):
            with mock.patch.object(sync_labels.urllib.request, "urlopen", side_effect=[refused]):
                with mock.patch("builtins.print"), self.assertRaises(SystemExit):
                    sync_labels.request("GET", URL, "t", pause=pauses.append, clock=lambda: 1000.0)
        self.assertEqual(pauses, [])

    def test_repeated_refusals_stop_at_the_bound(self) -> None:
        # Each refusal asks for 2000 s; the second would pass RATE_WAIT_MAX_S.
        outcomes = [
            http_error(403, RATE_BODY, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "2995"})
            for _ in range(3)
        ]
        with self.assertRaises(SystemExit):
            self.call(outcomes)

    def test_5xx_is_sent_again_then_fails(self) -> None:
        result, pauses, _ = self.call([http_error(502, "bad gateway"), Response([])])
        self.assertEqual((result, pauses), ([], [5]))
        with self.assertRaises(SystemExit):
            self.call([http_error(502, "x") for _ in range(4)])

    def test_dropped_connection_resends_a_read_but_not_a_create(self) -> None:
        dropped = urllib.error.URLError("connection reset by peer")
        result, pauses, _ = self.call([dropped, Response([])])
        self.assertEqual((result, pauses), ([], [5]))
        with self.assertRaises(SystemExit):
            self.call([urllib.error.URLError("connection reset by peer")], method="POST")

    def test_404_fails_at_once(self) -> None:
        with self.assertRaises(SystemExit):
            self.call([http_error(404, "{}")])


class WorkflowTests(unittest.TestCase):
    def test_apply_job_has_room_for_the_wait(self) -> None:
        apply = WORKFLOW.read_text().split("\n  apply:\n", 1)[1]
        minutes = int(re.search(r"^    timeout-minutes: (\d+)$", apply, re.M).group(1))
        self.assertGreater(minutes * 60, sync_labels.RATE_WAIT_MAX_S + sum(sync_labels.TRANSIENT_PAUSES_S))

    def test_apply_job_records_its_deadline_from_its_timeout(self) -> None:
        apply = WORKFLOW.read_text().split("\n  apply:\n", 1)[1]
        minutes = re.search(r"^    timeout-minutes: (\d+)$", apply, re.M).group(1)
        self.assertIn(f"bash scripts/ci/job_deadline.sh --set {minutes}\n", apply)
        self.assertLess(apply.index("job_deadline.sh --set"), apply.index("python3 scripts/ci/sync_labels.py"))

    def test_pull_requests_run_these_tests(self) -> None:
        text = WORKFLOW.read_text()
        self.assertEqual(text.count("tests/test_ci_sync_labels.py"), 3)


if __name__ == "__main__":
    unittest.main()
