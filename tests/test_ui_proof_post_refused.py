"""A built proof record GitHub refuses to take leaves cmux/ui-proof pending, names the real refusal, and is reposted.

cmux#77777 (run 48198573697, 2026-12-09 01:09Z): both cmux-bot tokens were refused "API rate limit exceeded for
installation ID ..." (reset 01:23Z), both pool tokens "Resource not accessible by integration" (they can never
comment), and cmux/ui-proof turned red as "record built, post refused: ... not accessible by integration", which named
the wrong token and hid the spent hour. A refused comment is GitHub's, not the proof's.
"""

from __future__ import annotations

import contextlib
import datetime as dt
import io
import pathlib
import sys
import tempfile
import unittest
import urllib.error
from email.message import Message
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ui_proof_verdict as v  # noqa: E402

NOW = 1_796_778_000
SHA = "9a69859f7a6931e02d22e97ae2717feee972dfbb"


def http(code: int, body: str, **headers: str) -> urllib.error.HTTPError:
    h = Message()
    for k, val in headers.items():
        h[k.replace("_", "-")] = val
    return urllib.error.HTTPError("https://api.github.com/x", code, "Forbidden", h, io.BytesIO(body.encode()))


def limited(reset: int) -> urllib.error.HTTPError:
    return http(403, '{"message": "API rate limit exceeded for installation ID 1."}',
                x_ratelimit_remaining="0", x_ratelimit_reset=str(reset))


NOT_ACCESSIBLE = '{"message":"Resource not accessible by integration"}'


class Api:
    """api() stand-in: each token answers from its own list of outcomes (an exception raises, anything else returns)."""

    def __init__(self, answers: dict[str, list]):
        self.answers, self.calls = answers, []

    def __call__(self, path, token, method="GET", body=None):
        self.calls.append((method, path, token))
        got = self.answers[token].pop(0) if len(self.answers[token]) > 1 else self.answers[token][0]
        if isinstance(got, BaseException):
            raise got
        return got


class PostRefused(unittest.TestCase):
    def test_a_spent_hour_is_named_over_a_token_that_can_never_comment(self):
        api = Api({"bot": [limited(NOW + 840)], "bot2": [limited(NOW + 840)],
                   "pool1": [http(403, NOT_ACCESSIBLE)], "pool2": [http(403, NOT_ACCESSIBLE)]})
        slept = []
        with mock.patch.object(v, "api", api), contextlib.redirect_stderr(io.StringIO()):
            ok, why, reset = v.post_record("o/r", 77777, "record", ["bot", "bot2", "pool1", "pool2"],
                                           sleep=slept.append, now=lambda: NOW)
        self.assertFalse(ok)
        self.assertIn("rate limit exceeded", why)
        self.assertEqual(reset, NOW + 840)
        self.assertEqual(slept, [], "a reset 14 min away is not waited out inside a 5 min step")

    def test_a_reset_within_the_step_is_waited_out_and_posted(self):
        api = Api({"bot": [limited(NOW + 60), {"id": 1}], "pool1": [http(403, NOT_ACCESSIBLE)]})
        slept = []
        with mock.patch.object(v, "api", api), contextlib.redirect_stderr(io.StringIO()):
            ok, why, _ = v.post_record("o/r", 77777, "record", ["bot", "pool1"], sleep=slept.append, now=lambda: NOW)
        self.assertTrue(ok, why)
        self.assertEqual(slept, [62])
        self.assertEqual([c[2] for c in api.calls], ["bot", "pool1", "bot"])

    def test_the_built_record_leaves_the_status_pending_not_failure(self):
        api = Api({"bot": [limited(NOW + 840)], "pool1": [http(403, NOT_ACCESSIBLE)]})
        posted = []
        with tempfile.TemporaryDirectory() as d:
            rec = pathlib.Path(d) / "proof-record.md"
            rec.write_text("record")
            env = {"REPO": "o/r", "SHA": SHA, "POST_TOKENS": "bot pool1", "TOKENS": "job", "RUN_URL": "u"}
            with mock.patch.object(v, "api", api), mock.patch.dict(v.os.environ, env), \
                    mock.patch.object(v, "current_status", lambda *a: {"state": "pending"}), \
                    mock.patch.object(v, "post_status", lambda *a: posted.append(a) or True), \
                    mock.patch.object(v.time, "time", lambda: NOW), \
                    contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
                rc = v.main(["post-record", "--file", str(rec), "--pr", "77777"])
        self.assertEqual(rc, 0)
        state, desc = posted[0][0], posted[0][1]
        self.assertEqual(state, "pending")
        self.assertTrue(desc.startswith(v.POST_REFUSED), desc)
        self.assertIn("rate limit", desc)
        self.assertIn("reposts after", desc)
        self.assertNotIn("::error", out.getvalue())


def pr(desc: str, at: str, state: str = "PENDING") -> dict:
    return {"number": 77777, "headRefOid": SHA, "commits": {"nodes": [{"commit": {"status": {"context": {
        "state": state, "description": desc, "createdAt": at,
        "targetUrl": "https://github.com/o/r/actions/runs/48198573697"}}}}]}}


class SweepReposts(unittest.TestCase):
    def sweep(self, prs, rerun_post):
        posted = []
        now = dt.datetime(2026, 12, 9, 1, 40, tzinfo=dt.timezone.utc)
        with mock.patch.object(v.proof_record, "with_tokens", lambda f, t: prs), \
                contextlib.redirect_stderr(io.StringIO()):
            out = v.sweep("o/r", ["t"], 6, now=now, post=lambda *a: posted.append(a) or True,
                          answered=lambda *a: "", rerun=lambda *a: "", rules_at="", rerun_post=rerun_post)
        return out, posted

    def test_a_refused_post_is_rerun_once_its_hour_has_reset(self):
        runs = []
        desc = f"{v.POST_REFUSED}: HTTPError 403 rate limit; the sweep reposts after 01:29Z"
        out, posted = self.sweep([pr(desc, "2026-12-09T01:09:48Z")], lambda run: runs.append(run) or f"reran run {run}")
        self.assertEqual(runs, ["48198573697"])
        self.assertEqual(posted, [])
        self.assertEqual(out[0]["rerun"], "reran run 48198573697")

    def test_a_fresh_refusal_waits_for_the_reset(self):
        runs = []
        desc = f"{v.POST_REFUSED}: HTTPError 403 rate limit; the sweep reposts after 01:55Z"
        self.sweep([pr(desc, "2026-12-09T01:35:00Z")], runs.append)
        self.assertEqual(runs, [])

    def test_a_post_refused_on_every_rerun_turns_failure_saying_so(self):
        desc = f"{v.POST_REFUSED}: HTTPError 403 not accessible; the sweep reposts after 01:29Z"
        _, posted = self.sweep([pr(desc, "2026-12-09T01:09:48Z")],
                               lambda run: f"gave up: run {run} refused its post on 4 attempts")
        self.assertEqual(posted[0][0], "failure")
        self.assertIn("gave up", posted[0][1])


if __name__ == "__main__":
    unittest.main()
