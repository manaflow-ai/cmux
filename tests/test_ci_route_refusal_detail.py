#!/usr/bin/env python3
"""A refused routing read says why, and retries once only when GitHub says when.

On 2026-10-26 (22:47 and 22:54Z) the macOS placement logged only "HTTP Error 403:
Forbidden" for its runner reads, which cannot tell a secondary rate limit from a
missing permission. pr_runner_pool.GitHub.get_api and next_macos_cascade.Api._get now
print the status, Retry-After, X-RateLimit-Remaining, X-RateLimit-Resource and the
start of the body. The pool client retries once after Retry-After on a 403 or 429 that
carries one only when its caller opts in (retry_cap > 0, the cap): side-lane placement
does, at 5 s, with one retry shared by both its tokens. Every other caller, the cascade included (its
reads share a 45 s budget), logs and raises after one attempt, as before.
"""
from __future__ import annotations

import contextlib
import datetime as dt
import importlib
import io
import sys
import threading
import unittest
import urllib.error
import urllib.parse
from email.message import Message
from pathlib import Path
from unittest import mock
import runpy  # noqa: E402
own_sleep = runpy.run_path(str(Path(__file__).resolve().parent / "own_clock.py"))["own_sleep"]  # patches one module's time.sleep, never the process-wide one

ROOT = Path(__file__).resolve().parents[1]


def load(name: str):
    # Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
    if str(ROOT / "scripts/ci") not in sys.path:
        sys.path.insert(0, str(ROOT / "scripts/ci"))
    return importlib.import_module(name)


pool = load("pr_runner_pool")
cascade = load("next_macos_cascade")


def load_side():
    return load("side_lane_placement")


def refused(code: int, body: str, **headers: str) -> urllib.error.HTTPError:
    message = Message()
    for key, value in headers.items():
        message[key.replace("_", "-")] = value
    return urllib.error.HTTPError("https://api.github.com/x", code, "Forbidden", message, io.BytesIO(body.encode()))


class Ok:
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def read(self, *args):
        return b'{"runners": []}'


def as_request(answer):
    """pr_runner_pool's calls go through deadline_http.request: an answer as urlopen gives it (a raised
    HTTPError, or a response read whole), as request() gives it."""
    if isinstance(answer, BaseException):
        raise answer
    return 200, answer.read(), {}


def answering(answers):
    left = iter(answers)
    return lambda *args, **kwargs: as_request(next(left))


def clients():
    return (("pool", pool, lambda: pool.GitHub("t", "o/r", retry_cap=60).get_api("/orgs/o/actions/runners?per_page=100"), 60.0),)


def no_retry_clients():
    return (("cascade", cascade, None),
            ("pool default", pool, lambda: pool.GitHub("t", "o/r").get_api("/orgs/o/x?y=1")))


class RefusalDetailTests(unittest.TestCase):
    def setUp(self):
        api = cascade.Api.__new__(cascade.Api)
        api.route_token = "t"
        self.cascade_api = api

    def call(self, module, fn, answers):
        sleeps: list[float] = []
        err = io.StringIO()
        if module is cascade:
            fn = lambda: self.cascade_api._get("/orgs/o/actions/runner-groups?x=1")  # noqa: E731
        if module is pool:
            opener = mock.patch.object(pool.deadline_http, "request", side_effect=answering(answers))
        else:
            opener = mock.patch.object(module.urllib.request, "urlopen", side_effect=answers)
        with opener as opened, \
                mock.patch.object(module.time, "sleep", side_effect=sleeps.append), contextlib.redirect_stderr(err):
            try:
                result = fn()
            except urllib.error.HTTPError as error:
                result = error
        return result, opened.call_count, sleeps, err.getvalue()

    def test_a_secondary_limit_with_retry_after_retries_once_and_says_why(self):
        for name, module, fn, cap in clients():
            with self.subTest(client=name):
                body = '{"message": "You have exceeded a secondary rate limit."}'
                result, calls, sleeps, err = self.call(module, fn, [
                    refused(403, body, Retry_After="7", X_RateLimit_Remaining="4000", X_RateLimit_Resource="core"), Ok()])
                self.assertEqual(result, {"runners": []})
                self.assertEqual((calls, sleeps), (2, [7.0]))
                self.assertIn("HTTP 403 Retry-After=7 X-RateLimit-Remaining=4000 X-RateLimit-Resource=core", err)
                self.assertIn("secondary rate limit", err)
                self.assertIn("retrying once in 7 s", err)
                self.assertNotIn("?", err.split("GET ", 1)[1].split(":", 1)[0])

    def test_the_wait_is_capped(self):
        for name, module, fn, cap in clients():
            with self.subTest(client=name):
                _, _, sleeps, _ = self.call(module, fn, [refused(429, "", Retry_After="3600"), Ok()])
                self.assertEqual(sleeps, [cap])

    def test_a_refusal_without_retry_after_raises_after_one_attempt(self):
        for name, module, fn, cap in clients():
            with self.subTest(client=name):
                body = '{"message": "Resource not accessible by integration"}'
                result, calls, sleeps, err = self.call(module, fn, [refused(403, body, X_RateLimit_Remaining="0")])
                self.assertIsInstance(result, urllib.error.HTTPError)
                self.assertEqual(result.code, 403)
                self.assertEqual((calls, sleeps), (1, []))
                self.assertIn("Resource not accessible by integration", err)
                self.assertIn("X-RateLimit-Remaining=0", err)

    def test_a_second_refusal_is_raised_not_retried_again(self):
        for name, module, fn, cap in clients():
            with self.subTest(client=name):
                result, calls, sleeps, _ = self.call(module, fn, [refused(403, "", Retry_After="1"),
                                                                  refused(403, "", Retry_After="1")])
                self.assertIsInstance(result, urllib.error.HTTPError)
                self.assertEqual((calls, sleeps), (2, [1.0]))

    def test_the_cascade_never_waits_but_says_why(self):
        for name, module, fn in no_retry_clients():
            with self.subTest(client=name):
                body = '{"message": "You have exceeded a secondary rate limit."}'
                result, calls, sleeps, err = self.call(module, fn, [refused(403, body, Retry_After="7"), Ok()])
                self.assertIsInstance(result, urllib.error.HTTPError)
                self.assertEqual((calls, sleeps), (1, []))
                self.assertIn("Retry-After=7", err)
                self.assertIn("secondary rate limit", err)

    def test_only_side_lane_placement_opts_in_and_fits_its_step(self):
        cascade_source = (ROOT / "scripts/ci/next_macos_cascade.py").read_text()
        self.assertNotIn("retry_cap", cascade_source)
        self.assertNotIn("time.sleep(wait)", cascade_source)
        side = (ROOT / "scripts/ci/side_lane_placement.py").read_text()
        self.assertIn("retry_cap=SIDE_RETRY_CAP_SECONDS, retries=retries", side)
        self.assertIn("retries = pool.RetryBudget(1)", side)
        self.assertIn("SIDE_RETRY_CAP_SECONDS = 5.0", side)
        users = [path.name for path in (ROOT / "scripts").rglob("*.py") if "retry_cap=" in path.read_text(errors="ignore")
                 and path.name not in ("pr_runner_pool.py",)]
        self.assertEqual(sorted(users), ["side_lane_placement.py"])

    def test_one_retry_per_client_whatever_the_reads(self):
        # Slow refusals on every read (the review's case): the client still retries only once,
        # so it adds one wait and one request to what it takes with no retry at all.
        now = [0.0]
        sleeps: list[float] = []

        def slow(*args, **kwargs):
            now[0] += 10
            raise refused(403, "", Retry_After="30")

        client = pool.GitHub("t", "o/r", retry_cap=5)
        err = io.StringIO()
        with mock.patch.object(pool.deadline_http, "request", side_effect=slow) as opened, \
                own_sleep(pool.job_deadline, side_effect=lambda s: (sleeps.append(s), now.__setitem__(0, now[0] + s))), \
                contextlib.redirect_stderr(err):
            for _ in range(3):
                with self.assertRaises(urllib.error.HTTPError):
                    client.get_api("/orgs/o/actions/runners")
        self.assertEqual(sleeps, [5.0])
        self.assertEqual(opened.call_count, 4)  # three reads, one of them retried
        self.assertEqual(now[0], 3 * 10 + 5 + 10)

    def test_placement_retries_once_across_both_tokens(self):
        # The review's case: every read on both tokens is slow (14 s) and refused with a Retry-After.
        # With no retry the reads take N x 14 s; the shared budget adds one 5 s wait and one request.
        side = load_side()
        now = [0.0]
        sleeps: list[float] = []

        def slow(*args, **kwargs):
            now[0] += 14
            raise refused(403, "", Retry_After="30")

        def run(cap):
            now[0] = 0.0
            sleeps.clear()
            env = {"GITHUB_REPOSITORY": "o/r", "ROUTE_TOKEN": "a", "ROUTE_TOKEN_FALLBACK": "b"}
            with mock.patch.object(pool.deadline_http, "request", side_effect=slow) as opened, \
                    mock.patch.object(pool.urllib.request, "urlopen", side_effect=AssertionError("bare urlopen")), \
                    mock.patch.object(pool.time, "sleep",
                                      side_effect=lambda s: (sleeps.append(s), now.__setitem__(0, now[0] + s))), \
                    mock.patch.object(side, "SIDE_RETRY_CAP_SECONDS", cap), \
                    mock.patch.object(side.cascade, "bot_rerun", return_value=False), \
                    mock.patch.object(side, "fast_route", side_effect=RuntimeError("stop after the read")), \
                    contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaises(RuntimeError):
                    side.main(env)
            return opened.call_count, list(sleeps), now[0]

        base_calls, base_sleeps, base_time = run(0.0)
        calls, sleeps_seen, elapsed = run(5.0)
        self.assertEqual(base_sleeps, [])
        self.assertEqual(sleeps_seen, [5.0])
        self.assertEqual(calls, base_calls + 1)
        self.assertLessEqual(elapsed - base_time, 5.0 + 15)

    def test_other_statuses_are_not_retried(self):
        for name, module, fn, cap in clients():
            with self.subTest(client=name):
                result, calls, sleeps, _ = self.call(module, fn, [refused(404, "{}", Retry_After="1")])
                self.assertEqual((result.code, calls, sleeps), (404, 1, []))


class PoolAndHeadTierConcurrencyTests(unittest.TestCase):
    def test_pull_request_routes_since_fetches_run_routes_concurrently(self):
        client = pool.GitHub("t", "o/r")
        now = dt.datetime(2026, 12, 29, 18, 0, tzinfo=dt.timezone.utc)
        created = (now - dt.timedelta(minutes=2)).strftime("%Y-%m-%dT%H:%M:%SZ")
        fake_runs = [
            {"id": 101, "event": "pull_request", "status": "in_progress", "created_at": created,
             "head_repository": {"id": 42}, "repository": {"id": 42}, "run_attempt": 1},
            {"id": 102, "event": "pull_request", "status": "in_progress", "created_at": created,
             "head_repository": {"id": 42}, "repository": {"id": 42}, "run_attempt": 1},
            {"id": 103, "event": "pull_request", "status": "in_progress", "created_at": created,
             "head_repository": {"id": 42}, "repository": {"id": 42}, "run_attempt": 1},
        ]
        barrier = threading.Barrier(3, timeout=5.0)
        answers = {101: ("glaeda-std-xcode-26.6", 4), 102: "ephemeral", 103: RuntimeError("boom")}

        def fake_route(run):
            barrier.wait()
            ans = answers[run["id"]]
            if isinstance(ans, Exception):
                raise ans
            return ans

        with mock.patch.object(client, "runs_since", return_value=fake_runs), \
                mock.patch.object(client, "run_route", side_effect=fake_route):
            routed = client.pull_request_routes_since(created, exclude_run_id=None, now=now)
        self.assertEqual(routed.owned, {"glaeda-std-xcode-26.6": 4})
        self.assertEqual(routed.ephemeral, 1)
        self.assertEqual(routed.unknown, 1)

    def test_runners_fetches_approved_org_groups_concurrently(self):
        client = pool.GitHub("t", "o/r")
        barrier = threading.Barrier(len(pool.APPROVED_RUNNER_GROUPS), timeout=5.0)
        groups = [{"id": 10 + i, "name": name} for i, name in enumerate(pool.APPROVED_RUNNER_GROUPS)]

        def fake_get_api(path):
            if "/runner-groups?" in path:
                return {"runner_groups": groups}
            raise AssertionError(f"unexpected get_api: {path}")

        def fake_pages(path):
            if "/runner-groups/" in path:
                barrier.wait()
                gid = int(path.split("/runner-groups/")[1].split("/")[0])
                return [{"id": gid * 100, "name": f"r-{gid}", "status": "online"}]
            return [{"id": 1, "name": "repo-runner", "status": "online"}]

        with mock.patch.object(client, "get_api", side_effect=fake_get_api), \
                mock.patch.object(client, "_runner_pages", side_effect=fake_pages):
            found = client.runners(use_state=False)
        ids = {r["id"] for r in found}
        self.assertIn(1, ids)
        for i in range(len(pool.APPROVED_RUNNER_GROUPS)):
            self.assertIn((10 + i) * 100, ids)

    def test_head_tier_checks_at_api_parallel_pages_and_early_abort(self):
        head_tier = load("head_tier")
        sha = "a" * 40
        barrier = threading.Barrier(2, timeout=5.0)
        seen_pages = []

        def fake_get_json(url, token):
            page = int(urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)["page"][0])
            seen_pages.append(page)
            if page == 1:
                return {"total_count": 250, "check_runs": [{"id": i} for i in range(100)]}
            barrier.wait()
            count = 100 if page == 2 else 50
            return {"total_count": 250, "check_runs": [{"id": page * 100 + i} for i in range(count)]}

        with mock.patch.object(head_tier, "_get_json", side_effect=fake_get_json):
            got = head_tier._checks_at_api("o/r", sha, "tok")
        self.assertIsNotNone(got)
        self.assertEqual(len(got), 250)
        self.assertEqual(sorted(seen_pages), [1, 2, 3])

        # Early abort when total_count exceeds CHECK_PAGES * 100 (only page 1 is read).
        overflow_pages = []

        def fake_overflow(url, token):
            overflow_pages.append(url)
            return {"total_count": head_tier.CHECK_PAGES * 100 + 1, "check_runs": [{"id": i} for i in range(100)]}

        with mock.patch.object(head_tier, "_get_json", side_effect=fake_overflow):
            self.assertIsNone(head_tier._checks_at_api("o/r", sha, "tok"))
        self.assertEqual(len(overflow_pages), 1)

    def test_head_tier_same_head_reuses_checks_for_in_flight(self):
        head_tier = load("head_tier")
        sha = "b" * 40
        event = {
            "action": "labeled",
            "label": {"name": head_tier.LAND_LABEL},
            "pull_request": {
                "draft": False,
                "updated_at": "2026-12-29T18:00:00Z",
                "base": {"ref": head_tier.LAND_BASE, "repo": {"full_name": "o/r"}},
                "head": {"sha": sha, "repo": {"full_name": "o/r"}},
                "labels": [{"name": head_tier.LAND_LABEL}],
            },
        }
        statuses = [{"context": head_tier.LAND_STATUS, "state": "success", "updated_at": "2026-12-29T17:55:00Z"}]
        checks = [{"id": 1, "name": "ci-check", "status": "in_progress", "conclusion": None,
                   "started_at": "2026-12-29T17:56:00Z"}]
        runs = [{"id": 999, "path": f".github/workflows/{head_tier.PR_ROUTER_WORKFLOW}",
                 "status": "in_progress", "created_at": "2026-12-29T17:54:00Z"}]
        env = {
            "GITHUB_REPOSITORY": "o/r",
            "GITHUB_TOKEN": "tok",
            "GITHUB_RUN_ID": "1000",
            "GITHUB_WORKFLOW_REF": f"o/r/.github/workflows/{head_tier.PR_ROUTER_WORKFLOW}@refs/heads/main",
        }
        with mock.patch.dict(head_tier.os.environ, env, clear=False), \
                mock.patch.object(head_tier, "statuses_at", return_value=statuses), \
                mock.patch.object(head_tier, "runs_at", return_value=runs), \
                mock.patch.object(head_tier, "checks_at", return_value=checks) as checks_mock:
            decided, facts = head_tier.decide_with_facts("pull_request", event)
        self.assertEqual(decided[0], "none")
        self.assertTrue(facts.get("same_head_in_flight"))
        self.assertEqual(checks_mock.call_count, 1)


if __name__ == "__main__":
    unittest.main()
