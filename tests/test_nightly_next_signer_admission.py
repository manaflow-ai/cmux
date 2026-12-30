import hashlib
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import MagicMock, Mock, call, patch
from urllib.error import HTTPError

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import nightly_next_signer_admission as admission


SOURCE = "a" * 40
OTHER_SOURCE = "b" * 40
FIRST = admission.Owner(100, 1)
SECOND = admission.Owner(100, 2)
SIGNER = admission.Owner(100, 1, 456)
REPO = "repos/owner/repo"
API = "https://api.github.com"


class MemoryStore:
    def __init__(self):
        self.records = {}
        self.before_write = None

    def read(self, key, *, timeout=None, attempts=None):
        return self.records.get(key, (None, b"", 0))

    def put(self, key, body, *, etag, **_kwargs):
        if self.before_write is not None:
            action, self.before_write = self.before_write, None
            action()
        if etag != self.read(key)[0]:
            return False
        self.records[key] = (hashlib.sha256(body).hexdigest(), body, 60 * 60 * 24)
        return True


class ReservationTests(unittest.TestCase):
    def setUp(self):
        self.store = MemoryStore()
        self.reservation = admission.Reservation(SOURCE, SOURCE, store=self.store)
        self.now = 0
        self.sleeps = []

    def sleep(self, delay):
        self.sleeps.append(delay)
        self.now += delay

    def acquire(self, owner, wait=0, terminal=None):
        if terminal is None:
            terminal = Mock(side_effect=AssertionError("Unexpected owner status read"))
        self.reservation.acquire(
            owner, wait=wait, terminal=terminal, clock=lambda: self.now, sleep=self.sleep,
        )

    def test_same_source_wait_is_bounded_and_different_source_does_not_wait(self):
        self.acquire(FIRST)
        self.acquire(FIRST)
        active = Mock(return_value=False)
        with self.assertRaises(admission.Contended):
            self.acquire(SECOND, wait=135, terminal=active)
        self.assertEqual(self.now, 135)
        self.assertEqual(active.call_args_list, [call(FIRST)] * 2)
        self.assertEqual(self.reservation.read()[1], FIRST)
        other = admission.Reservation(OTHER_SOURCE, OTHER_SOURCE, store=self.store)
        other.acquire(SECOND, wait=0, terminal=active)
        self.assertEqual(other.read()[1], SECOND)

    def test_exit_if_building_ends_a_duplicate_at_once_instead_of_waiting(self):
        self.acquire(FIRST)
        active = Mock(return_value=False)
        with self.assertRaises(admission.Duplicate):
            self.reservation.acquire(
                SECOND, wait=21600, terminal=active, clock=lambda: self.now, sleep=self.sleep,
                exit_if_building=True,
            )
        self.assertEqual(self.now, 0)
        self.assertEqual(self.sleeps, [])
        self.assertEqual(active.call_args_list, [call(FIRST)])
        self.assertEqual(self.reservation.read()[1], FIRST)

    def test_exit_if_building_still_takes_over_a_finished_owner(self):
        self.acquire(FIRST)
        finished = Mock(return_value=True)
        self.reservation.acquire(
            SECOND, wait=21600, terminal=finished, clock=lambda: self.now, sleep=self.sleep,
            exit_if_building=True,
        )
        self.assertEqual(self.reservation.read()[1], SECOND)
        self.assertEqual(self.sleeps, [])

    def test_exit_if_building_waits_while_the_owner_status_is_unknown(self):
        self.acquire(FIRST)
        unknown = Mock(return_value=None)
        with self.assertRaisesRegex(admission.AdmissionError, "Could not verify") as raised:
            self.reservation.acquire(
                SECOND, wait=30, terminal=unknown, clock=lambda: self.now, sleep=self.sleep,
                exit_if_building=True,
            )
        self.assertNotIsInstance(raised.exception, admission.Duplicate)
        self.assertEqual(self.reservation.read()[1], FIRST)

    def test_contender_can_take_over_released_key_without_status_read(self):
        self.acquire(FIRST)

        def release_then_advance(delay):
            self.reservation.update(FIRST, adopt=False, sleep=lambda _: None)
            self.sleep(delay)

        active = Mock(return_value=False)
        self.reservation.acquire(
            SECOND, wait=120, terminal=active, clock=lambda: self.now, sleep=release_then_advance,
        )
        active.assert_called_once_with(FIRST)
        self.assertEqual(self.now, 5)
        self.assertEqual(self.reservation.read()[1], SECOND)

    def test_adoption_and_release_require_exact_owners(self):
        self.acquire(FIRST)
        self.reservation.update(SECOND, adopt=False, sleep=self.sleep)
        with self.assertRaises(admission.AdmissionError):
            self.reservation.update(admission.Owner(100, 2, 456), adopt=True, sleep=self.sleep)
        self.reservation.update(SIGNER, adopt=True, sleep=self.sleep)
        etag = self.reservation.read()[0]
        self.reservation.update(SIGNER, adopt=True, sleep=self.sleep)
        self.acquire(FIRST)
        self.reservation.update(FIRST, adopt=False, sleep=self.sleep)
        self.reservation.update(admission.Owner(100, 1, 789), adopt=False, sleep=self.sleep)
        self.assertEqual(self.reservation.read(), (etag, SIGNER))
        self.reservation.update(SIGNER, adopt=False, sleep=self.sleep)
        released, current = self.reservation.read()
        self.assertIsNone(current)
        self.assertNotEqual(released, etag)
        self.acquire(FIRST)
        self.reservation.update(SIGNER, adopt=True, sleep=self.sleep)
        self.assertNotEqual(self.reservation.read()[0], etag)

    def test_terminal_takeover_checks_the_adopted_owner_and_fences_stale_cleanup(self):
        self.acquire(FIRST)
        self.reservation.update(SIGNER, adopt=True, sleep=self.sleep)
        terminal = Mock(return_value=True)
        self.acquire(SECOND, terminal=terminal)
        terminal.assert_called_once_with(SIGNER)
        self.reservation.update(SIGNER, adopt=False, sleep=self.sleep)
        self.assertEqual(self.reservation.read()[1], SECOND)

    def test_stale_attempt_terminal_proof_cannot_overwrite_concurrent_adoption(self):
        self.acquire(FIRST)
        self.store.before_write = lambda: self.reservation.update(SIGNER, adopt=True, sleep=self.sleep)
        terminal = Mock(side_effect=[True, False])
        with self.assertRaises(admission.Contended):
            self.acquire(SECOND, wait=6, terminal=terminal)
        self.assertEqual(terminal.call_args_list, [call(FIRST), call(SIGNER)])
        self.assertEqual(self.reservation.read()[1], SIGNER)

    def test_unknown_github_owner_and_malformed_r2_fence_takeover(self):
        self.acquire(FIRST)
        before = dict(self.store.records)
        unknown = Mock(side_effect=admission.AdmissionError("Unknown GitHub owner"))
        with self.assertRaisesRegex(admission.AdmissionError, "Unknown GitHub owner"):
            self.acquire(SECOND, wait=30, terminal=unknown)
        self.assertEqual(self.store.records, before)
        etag, body, age = self.store.records[SOURCE]
        malformed = json.loads(body)
        malformed["owner"]["attempt"] = True
        self.store.records[SOURCE] = (etag, json.dumps(malformed).encode(), age)
        with self.assertRaisesRegex(admission.AdmissionError, "invalid signer reservation"):
            self.acquire(SECOND)
        with self.assertRaisesRegex(admission.AdmissionError, "invalid signer reservation"):
            self.reservation.update(FIRST, adopt=False, sleep=self.sleep)

    def test_public_unknown_owner_observes_release_without_another_api_call(self):
        self.acquire(FIRST)
        self.reservation.update(SIGNER, adopt=True, sleep=self.sleep)
        unknown = Mock(return_value=None)

        def release_then_advance(delay):
            self.reservation.update(SIGNER, adopt=False, sleep=lambda _: None)
            self.sleep(delay)

        self.reservation.acquire(
            SECOND, wait=60, terminal=unknown, status_interval=admission.PUBLIC_STATUS_INTERVAL,
            clock=lambda: self.now, sleep=release_then_advance,
        )
        unknown.assert_called_once_with(SIGNER)
        self.assertEqual(self.now, 5)
        self.assertEqual(self.reservation.read()[1], SECOND)

    def test_public_unknown_owner_retry_is_bounded_and_cannot_grant_takeover(self):
        self.acquire(FIRST)
        checks = []

        def unknown(owner):
            checks.append((owner, self.now))
            return None

        with self.assertRaisesRegex(admission.AdmissionError, "Could not verify the exact"):
            self.reservation.acquire(
                SECOND, wait=310, terminal=unknown, status_interval=admission.PUBLIC_STATUS_INTERVAL,
                clock=lambda: self.now, sleep=self.sleep,
            )
        self.assertEqual(checks, [(FIRST, 0), (FIRST, 305)])
        self.assertEqual(self.now, 310)
        self.assertEqual(self.reservation.read()[1], FIRST)

    def test_ambiguous_storage_write_is_reconciled_if_the_owner_was_recorded(self):
        valid_put = self.store.put

        def committed_but_lost_reply(*args, **kwargs):
            valid_put(*args, **kwargs)
            raise TimeoutError

        with patch.object(self.store, "put", side_effect=committed_but_lost_reply) as put:
            self.acquire(FIRST, wait=5)
        self.assertEqual(self.reservation.read()[1], FIRST)
        self.assertEqual(put.call_count, 1)


class GitHubTests(unittest.TestCase):
    def test_exact_run_attempt_required_before_adoption(self):
        record = {"id": 100, "run_attempt": 1, "status": "completed", "conclusion": "cancelled"}
        api = Mock(return_value=record)
        self.assertTrue(admission.exact_status(REPO, API, FIRST, read_api=api))
        api.assert_called_once_with(f"{REPO}/actions/runs/100/attempts/1")
        for field, value in (("run_attempt", 2), ("id", 101), ("conclusion", None), ("status", "unknown")):
            with self.subTest(field=field):
                api.return_value = {**record, field: value}
                with self.assertRaises(admission.AdmissionError):
                    admission.exact_status(REPO, API, FIRST, read_api=api)

    def test_adopted_owner_uses_unique_check_url_on_exact_attempt(self):
        job = {
            "id": 9876, "run_id": 100, "check_run_url": f"{API}/{REPO}/check-runs/456",
            "status": "completed", "conclusion": "cancelled",
        }
        api = Mock(return_value=[{"jobs": []}, {"jobs": [job]}])
        self.assertTrue(admission.exact_status(REPO, API, SIGNER, read_api=api))
        api.assert_called_once_with(f"{REPO}/actions/runs/100/attempts/1/jobs?per_page=100", paginate=True)
        api.return_value = [{"jobs": [{**job, "status": "in_progress", "conclusion": None}]}]
        self.assertFalse(admission.exact_status(REPO, API, SIGNER, read_api=api))
        for jobs in ([], [job, job], [{**job, "run_id": 101}], [{**job, "check_run_url": ""}]):
            api.return_value = [{"jobs": jobs}]
            with self.assertRaises(admission.AdmissionError):
                admission.exact_status(REPO, API, SIGNER, read_api=api)


class GithubJsonPagingTests(unittest.TestCase):
    # `gh api --paginate` is one unbounded call the gh quota wrapper refuses (tests/test_gh_pages.py):
    # the jobs list is read one bounded page per call and stops at the first short page.
    def run_pages(self, sizes):
        calls = []

        def fake_run(args, **_kwargs):
            calls.append(args)
            jobs = [{"id": i} for i in range(sizes[len(calls) - 1])]
            return Mock(stdout=json.dumps({"total_count": 0, "jobs": jobs}).encode())

        with patch.dict(admission.os.environ, {"GH_TOKEN": "t"}), patch.object(admission, "run_bounded", fake_run):
            pages = admission.github_json(f"{REPO}/actions/runs/1/attempts/1/jobs?per_page=100", paginate=True)
        return calls, pages

    def test_pages_are_read_one_bounded_call_each_without_the_paginate_flag(self):
        calls, pages = self.run_pages([100, 7])
        self.assertEqual([len(page["jobs"]) for page in pages], [100, 7])
        self.assertEqual([args[-1] for args in calls], [f"{REPO}/actions/runs/1/attempts/1/jobs?per_page=100&page={n}"
                                                       for n in (1, 2)])
        self.assertFalse(any("--paginate" in args for args in calls))

    def test_a_list_past_the_page_cap_is_an_error_not_a_short_answer(self):
        with self.assertRaises(admission.AdmissionError):
            self.run_pages([100] * (admission.PUBLIC_MAX_JOB_PAGES + 1))

    def test_pages_past_first_run_concurrently_when_total_count_is_known(self):
        import threading

        barrier = threading.Barrier(2, timeout=5.0)

        def fake_run(args, **_kwargs):
            page = int(args[-1].rsplit("page=", 1)[1])
            if page > 1:
                barrier.wait()
            count = 100 if page < 3 else 15
            start = (page - 1) * 100
            return Mock(stdout=json.dumps({
                "total_count": 215,
                "jobs": [{"id": start + i} for i in range(count)],
            }).encode())

        with patch.dict(admission.os.environ, {"GH_TOKEN": "t"}), patch.object(admission, "run_bounded", fake_run):
            pages = admission.github_json(f"{REPO}/actions/runs/1/attempts/1/jobs?per_page=100", paginate=True)
        self.assertEqual([len(p["jobs"]) for p in pages], [100, 100, 15])
        self.assertEqual([j["id"] for p in pages for j in p["jobs"]], list(range(215)))


class KeyTests(unittest.TestCase):
    def test_source_reservation_uses_the_checked_nightly_prefix(self):
        with patch.dict(admission.os.environ, {"NIGHTLY_NEXT_R2_BUCKET": "nightly-next"}, clear=True):
            self.assertEqual(admission.r2_key(SOURCE), f"nightly-next/signer-admission/{SOURCE}.json")


class PublicStatusTests(unittest.TestCase):
    PATH = "repos/manaflow-ai/cmux/actions/runs/100/attempts/1"

    def test_public_response_sends_the_job_token_only_to_github_and_blocks_redirects(self):
        opener = MagicMock()
        response = opener.open.return_value.__enter__.return_value
        response.read.return_value = b'{"id":100}'
        response.headers = {}
        with patch.dict(admission.os.environ, {"GH_TOKEN": "test-token"}), patch.object(
            admission.urllib.request, "build_opener", return_value=opener,
        ) as build_opener:
            self.assertEqual(admission.public_owner_response(self.PATH), ({"id": 100}, ""))
        handler = build_opener.call_args.args[0]
        self.assertIsInstance(handler, admission.NoRedirect)
        self.assertIsNone(handler.redirect_request(None, None, 302, "", {}, "https://other.invalid"))
        request = opener.open.call_args.args[0]
        self.assertEqual(request.full_url, f"https://api.github.com/{self.PATH}")
        self.assertEqual(request.get_header("Authorization"), "Bearer test-token")
        self.assertEqual(opener.open.call_args.kwargs["timeout"], 5)

    def test_public_auth_and_rate_limit_failures_do_not_fall_back(self):
        for code in (401, 403, 404, 429):
            with self.subTest(code=code):
                opener = Mock()
                opener.open.side_effect = HTTPError("https://api.github.com", code, "", {}, None)
                with patch.object(admission.urllib.request, "build_opener", return_value=opener), patch.object(
                    admission.subprocess, "run",
                ) as auth:
                    self.assertIsNone(admission.public_terminal(FIRST))
                auth.assert_not_called()
                opener.open.assert_called_once()

    def test_public_pagination_uses_only_numeric_pages_with_a_hard_cap(self):
        path = f"{self.PATH}/jobs?per_page=100"
        page = ({"jobs": []}, '<https://other.invalid/untrusted>; rel="next"')
        read = Mock(return_value=page)
        with self.assertRaisesRegex(admission.AdmissionError, "exceeded the page limit"):
            admission.public_owner_json(path, paginate=True, read_page=read)
        self.assertEqual(read.call_args_list, [call(f"{path}&page={index}") for index in (1, 2, 3)])
        read.reset_mock()
        with self.assertRaisesRegex(admission.AdmissionError, "Invalid public GitHub owner attempt path"):
            admission.public_owner_json(self.PATH.replace("manaflow-ai/cmux", "other/repo"), read_page=read)
        read.assert_not_called()

    def test_public_missing_malformed_and_stale_attempts_are_unknown(self):
        for record in ({}, [], {"id": 100, "run_attempt": 2, "status": "completed", "conclusion": "success"}):
            with self.subTest(record=record), patch.object(admission, "public_owner_json", return_value=record):
                self.assertIsNone(admission.public_terminal(FIRST))

    def test_public_owner_response_uses_keepalive_pool_and_falls_back_anonymously_on_403(self):
        pool = admission._public_pool()
        self.assertIsNotNone(pool)
        auth_headers: list[str | None] = []

        def fake_req(request, timeout, follow_redirects=False):
            self.assertFalse(follow_redirects)
            auth = request.get_header("Authorization")
            auth_headers.append(auth)
            if auth:
                return 403, b'{"message":"rate limited"}', {}
            return 200, b'{"id":100}', {"Link": '<https://api.github.com/next>; rel="next"'}

        with patch.dict(admission.os.environ, {"GH_TOKEN": "tok"}), patch.object(pool, "request", side_effect=fake_req):
            payload, link = admission.public_owner_response(self.PATH)
        self.assertEqual(payload, {"id": 100})
        self.assertIn('rel="next"', link)
        self.assertEqual(auth_headers, ["Bearer tok", None])


if __name__ == "__main__":
    unittest.main()
