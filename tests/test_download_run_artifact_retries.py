#!/usr/bin/env python3
"""scripts/ci/download-run-artifact.py waits through a refused GitHub call instead of failing.

Run 40378565252 (2026-10-26): the prepare job's parallel download got HTTP 403 (the
installation's secondary limit, no rate-limit headers) on the artifact lookup, so the job fell
back to actions/download-artifact's single connection and spent 611 s fetching the unsigned app.
"""
import contextlib
import email.message
import email.utils
import hashlib
import importlib.util
import json
import os
import sys
import tempfile
from pathlib import Path
import time
import unittest
from unittest import mock
import urllib.error

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
spec = importlib.util.spec_from_file_location("artifact_download", ROOT / "scripts/ci/download-run-artifact.py")
download = importlib.util.module_from_spec(spec)
spec.loader.exec_module(download)


def refused(code: int, **headers: str) -> urllib.error.HTTPError:
    message = email.message.Message()
    for key, value in headers.items():
        message[key.replace("_", "-")] = value
    return urllib.error.HTTPError("https://api.github.invalid/x", code, "refused", message, None)


class RetryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.slept: list[float] = []
        self.now = [1000.0]

        def fake_sleep(seconds: float) -> None:
            self.slept.append(seconds)
            self.now[0] += seconds

        for name, value in (("sleep", fake_sleep), ("clock", lambda: self.now[0])):
            patcher = mock.patch.object(download, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        download.retry_deadline = None
        self.addCleanup(setattr, download, "retry_deadline", None)
        download.spares.clear()
        download.active = None
        self.addCleanup(download.spares.clear)
        self.addCleanup(setattr, download, "active", None)
        download.job_refusal = None
        self.addCleanup(setattr, download, "job_refusal", None)

    def flaky(self, errors: list[Exception], result: str = "ok"):
        def call() -> str:
            if errors:
                raise errors.pop(0)
            return result
        return call

    def test_dead_spares_hand_back_to_the_job_token_and_wait_for_its_reset(self) -> None:
        # Run 46125411693 (2026-11-28 09:46Z): github.token's hour was spent, both spares answered 401,
        # and the 401 ended keep-published-dsyms in 1 s with the reset 300 s away.
        download.spares.extend(["spare-1", "spare-2"])
        tokens: list[str | None] = []
        errors = [refused(403, X_RateLimit_Remaining="0", X_RateLimit_Reset=str(int(time.time()) + 300)),
                  refused(401), refused(401)]

        def call() -> str:
            tokens.append(download.active)
            if errors:
                raise errors.pop(0)
            return "ok"

        with mock.patch.object(download, "RETRY_BUDGET_SECONDS", 3600.0):
            self.assertEqual(download.with_retries(call, "GET x"), "ok")
        self.assertEqual(tokens, [None, "spare-1", "spare-2", None])
        self.assertEqual(len(self.slept), 1)
        self.assertGreaterEqual(self.slept[0], 290)

    def test_a_spent_hour_moves_to_a_spare_token_with_no_wait(self) -> None:
        # Runs 45823496118 and 45825165164 (2026-11-26): github.token's hour was spent and the reset was 1098 s
        # away, past the 240 s budget, so the dSYMs and the deltas' variant were never downloaded.
        download.spares.extend(["spare-1", "spare-2"])
        seen = []

        def call() -> str:
            seen.append(download.token_for("job"))
            if len(seen) == 1:
                raise refused(403, X_RateLimit_Remaining="0", X_RateLimit_Reset="9999999999")
            if len(seen) == 2:
                raise refused(401)  # a dead spare is skipped too
            return "ok"

        self.assertEqual(download.with_retries(call, "lookup"), "ok")
        self.assertEqual(seen, ["job", "spare-1", "spare-2"])
        self.assertEqual(self.slept, [])

    def test_a_permission_403_on_the_jobs_own_token_does_not_move(self) -> None:
        download.spares.append("spare-1")
        call = self.flaky([refused(403)])
        self.assertEqual(download.with_retries(call, "lookup"), "ok")
        self.assertEqual(download.spares, ["spare-1"])
        self.assertIsNone(download.active)

    def test_a_secondary_limit_403_without_headers_is_retried_with_backoff(self) -> None:
        call = self.flaky([refused(403), refused(403), refused(502), refused(501)])
        self.assertEqual(download.with_retries(call, "lookup"), "ok")
        self.assertEqual(self.slept, [10.0, 20.0, 40.0, 80.0])

    def test_retry_after_seconds_and_date_and_the_limit_reset_are_honoured(self) -> None:
        now = 1_800_000_000.0
        self.assertEqual(download.retry_wait(refused(429, Retry_After="7"), 1, now), 7.0)
        date = email.utils.formatdate(now + 30, usegmt=True)
        self.assertEqual(download.retry_wait(refused(429, Retry_After=date), 1, now), 30.0)
        reset = refused(403, X_RateLimit_Remaining="0", X_RateLimit_Reset=str(int(now + 44)))
        self.assertEqual(download.retry_wait(reset, 1, now), 45.0)

    def test_a_persistent_refusal_stops_after_max_attempts(self) -> None:
        self.assertEqual(download.retry_wait(refused(429, Retry_After="0"), 1), 1.0)
        calls = []

        def always():
            calls.append(1)
            raise refused(429, Retry_After="0")

        with self.assertRaises(urllib.error.HTTPError):
            download.with_retries(always, "lookup")
        self.assertEqual(len(calls), download.MAX_ATTEMPTS)

    def test_a_long_budget_is_not_cut_short_by_the_attempt_cap(self) -> None:
        # The sign stage's restore sets a 1800 s budget; a headerless 403 that clears after 600 s must
        # still be retried (2026-11-12: 8 attempts gave up at 510 s).
        with mock.patch.object(download, "RETRY_BUDGET_SECONDS", 1800.0), \
                mock.patch.object(download, "MAX_ATTEMPTS", max(8, int(1800.0 // 120) + 5)):
            start = self.now[0]

            def refused_for_600_s():
                if self.now[0] - start < 600:
                    raise refused(403)
                return "ok"

            self.assertEqual(download.with_retries(refused_for_600_s, "lookup"), "ok")
        self.assertGreaterEqual(sum(self.slept), 600)

    def test_the_default_budget_keeps_eight_attempts(self) -> None:
        self.assertEqual(max(8, int(240.0 // 120) + 5), 8)
        if download.RETRY_BUDGET_SECONDS == 240.0:
            self.assertEqual(download.MAX_ATTEMPTS, 8)

    def test_slow_calls_count_against_the_wall_clock_deadline(self) -> None:
        def slow_refusal():
            self.now[0] += 100  # each refused call itself takes 100 s
            raise refused(403)

        with self.assertRaises(urllib.error.HTTPError):
            download.with_retries(slow_refusal, "lookup")
        # Started at 1000; no retry may begin after the deadline.
        self.assertLessEqual(self.now[0] - 1000.0, download.RETRY_BUDGET_SECONDS + 100)

    def test_a_not_found_is_never_retried(self) -> None:
        with self.assertRaises(urllib.error.HTTPError):
            download.with_retries(self.flaky([refused(404)]), "lookup")
        self.assertEqual(self.slept, [])


class CallSiteTests(unittest.TestCase):
    """api_json and blob_url go through the retry, and share one deadline."""

    def setUp(self) -> None:
        self.slept: list[float] = []
        self.now = [1000.0]

        def fake_sleep(seconds: float) -> None:
            self.slept.append(seconds)
            self.now[0] += seconds

        for name, value in (("sleep", fake_sleep), ("clock", lambda: self.now[0])):
            patcher = mock.patch.object(download, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        download.retry_deadline = None
        self.addCleanup(setattr, download, "retry_deadline", None)
        download.spares.clear()
        download.active = None
        self.addCleanup(download.spares.clear)
        self.addCleanup(setattr, download, "active", None)
        download.job_refusal = None
        self.addCleanup(setattr, download, "job_refusal", None)

    def test_the_lookup_retries_a_403_then_returns_the_listing(self) -> None:
        body = json.dumps({"artifacts": [{"name": "app", "expired": False, "created_at": "1"}]}).encode()
        responses = [refused(403), body]

        def request(req, seconds, *, raise_errors=False):
            self.assertTrue(raise_errors, "with_retries retries on the HTTPError a refusal raises")
            item = responses.pop(0)
            if isinstance(item, Exception):
                raise item
            return 200, item, {}

        with mock.patch.object(download.deadline_http, "request", request):
            artifact = download.find_artifact("o/r", "1", "app", "token")
        self.assertEqual(artifact["name"], "app")
        self.assertEqual(self.slept, [10.0])

    def test_the_redirect_retries_a_refusal_and_a_missing_redirect_still_exits(self) -> None:
        redirect = refused(302, Location="https://blob.invalid/archive.zip")
        outcomes = [refused(403), redirect]

        class Opener:
            def open(self, req, timeout):
                item = outcomes.pop(0)
                if item is None:
                    return None
                raise item

        with mock.patch.object(download.urllib.request, "build_opener", lambda *a: Opener()):
            self.assertEqual(download.blob_url({"archive_download_url": "https://api.invalid/zip"}, "t"),
                             "https://blob.invalid/archive.zip")
            outcomes.append(None)
            with self.assertRaises(SystemExit):
                download.blob_url({"archive_download_url": "https://api.invalid/zip"}, "t")

    def test_the_redirect_retries_transient_socket_timeout(self) -> None:
        # Run 48783133945 attempt 5 (publish-nightly): blob_url hit TimeoutError while
        # refreshing a signed URL and aborted the whole parallel download.
        redirect = refused(302, Location="https://blob.invalid/archive.zip")
        outcomes = [TimeoutError("timed out"), urllib.error.URLError("reset"), redirect]

        class Opener:
            def open(self, req, timeout):
                item = outcomes.pop(0)
                raise item

        with mock.patch.object(download.urllib.request, "build_opener", lambda *a: Opener()):
            self.assertEqual(download.blob_url({"archive_download_url": "https://api.invalid/zip"}, "t"),
                             "https://blob.invalid/archive.zip")
        self.assertEqual(self.slept, [2.0, 4.0])

    def test_the_lookup_and_the_redirect_share_one_deadline(self) -> None:
        def lookup_refusal():
            self.now[0] += download.RETRY_BUDGET_SECONDS  # the lookup's retries use up the budget
            raise refused(403)

        with self.assertRaises(urllib.error.HTTPError):
            download.with_retries(lookup_refusal, "lookup")
        self.slept.clear()

        class Opener:
            def open(self, req, timeout):
                raise refused(403)

        with mock.patch.object(download.urllib.request, "build_opener", lambda *a: Opener()):
            with self.assertRaises(urllib.error.HTTPError):
                download.blob_url({"archive_download_url": "https://api.invalid/zip"}, "t")
        self.assertEqual(self.slept, [], "the redirect retried after the lookup spent the deadline")


class RangeStallTests(unittest.TestCase):
    def test_a_stalled_range_gives_up_in_30_seconds_not_120(self) -> None:
        # RC run 48262788994: 32 ranges stalled 120 s each, twice; the step timed out at 10 minutes and the
        # one-connection fallback then took 30 s. Three stalled attempts at 30 s end well inside the step timeout.
        self.assertEqual(download.RANGE_STALL_SECONDS, 30)
        self.assertLess(3 * download.RANGE_STALL_SECONDS + 2 + 4, 10 * 60 / 4)


class RangeResumeTests(unittest.TestCase):
    def test_range_attempt_budget_avoids_the_next_url_lookup_and_backoff(self) -> None:
        artifact = {"size_in_bytes": 100}
        with tempfile.TemporaryDirectory() as tmp:
            path = str(Path(tmp) / "archive.zip")
            for budget in (1, 2, 3):
                slept: list[float] = []
                with self.subTest(budget=budget), mock.patch.object(download, 'sleep', slept.append), mock.patch.object(
                    download, "blob_url", return_value="https://example.invalid/archive",
                ) as url, mock.patch.object(download, "fetch_range", side_effect=OSError("stalled")) as fetch:
                    with self.assertRaisesRegex(SystemExit, f"{budget} attempt"):
                        download.download(artifact, "token", path, 2, range_attempts=budget)
                    self.assertEqual(url.call_count, budget)
                    self.assertEqual(fetch.call_count, 2 * budget)
                    self.assertEqual(slept, [2 * i for i in range(1, budget)])

    def test_partial_ranges_resume_and_keep_completed_ranges(self) -> None:
        payload = b"abcdefghijklmnop"
        calls = []
        redirects = []
        case = self

        @contextlib.contextmanager
        def stream(req, *args, **kwargs):
            lo, hi = map(int, req.get_header("Range").removeprefix("bytes=").split("-"))
            calls.append((lo, hi))
            interrupted = (lo, hi) == (0, 7)
            data = payload[lo:hi + 1]
            answer = mock.Mock(status=206, headers={"content-range": f"bytes {lo}-{hi}/{len(payload)}"})
            if interrupted:
                answer.read.side_effect = [data[:3], TimeoutError("stalled")]
            else:
                answer.read.side_effect = [data]
            yield answer

        def redirect(artifact, token):
            redirects.append(token)
            return "https://blob.invalid/object"

        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "artifact"
            artifact = {"size_in_bytes": len(payload), "digest": "sha256:" + hashlib.sha256(payload).hexdigest()}
            with mock.patch.object(download, "blob_url", redirect), \
                    mock.patch.object(download.deadline_http, "stream", stream), \
                    mock.patch.object(download, "sleep"):
                download.download(artifact, "token", str(path), 2)
            download.verify(str(path), artifact)
            case.assertEqual(path.read_bytes(), payload)
        self.assertCountEqual(calls, [(0, 7), (8, 15), (3, 7)])
        self.assertEqual(redirects, ["token", "token"])

    def test_bad_content_range_is_rejected_before_any_write(self) -> None:
        for headers in ({}, {"content-range": "bytes 4-7/8"}, {"content-range": "bytes 0-3/16"}):
            with self.subTest(headers=headers), tempfile.TemporaryFile() as fd:
                fd.write(b"sentinel")
                fd.flush()
                answer = mock.Mock(status=206, headers=headers)
                with mock.patch.object(download.deadline_http, "stream", return_value=contextlib.nullcontext(answer)):
                    with self.assertRaises(download.RangeInterrupted) as error:
                        download.fetch_range("https://blob.invalid/object", fd.fileno(), 0, 3, 8)
                self.assertEqual(error.exception.next_offset, 0)
                answer.read.assert_not_called()
                fd.seek(0)
                self.assertEqual(fd.read(), b"sentinel")

    def test_short_positional_writes_are_completed(self) -> None:
        with tempfile.TemporaryFile() as fd:
            answer = mock.Mock(status=206, headers={"content-range": "bytes 0-3/4"})
            answer.read.return_value = b"abcd"
            actual = os.pwrite
            def partial_write(descriptor, data, offset):
                return actual(descriptor, data[:2], offset)
            with mock.patch.object(download.deadline_http, "stream", return_value=contextlib.nullcontext(answer)), \
                    mock.patch.object(download.os, "pwrite", side_effect=partial_write):
                download.fetch_range("https://blob.invalid/object", fd.fileno(), 0, 3, 4)
            fd.seek(0)
            self.assertEqual(fd.read(), b"abcd")

    def test_overlong_body_cannot_overwrite_a_neighbor_range(self) -> None:
        with tempfile.TemporaryFile() as fd:
            fd.write(b"sentinel")
            fd.flush()
            answer = mock.Mock(status=206, headers={"content-range": "bytes 0-3/8"})
            answer.read.return_value = b"too-long"
            with mock.patch.object(download.deadline_http, "stream", return_value=contextlib.nullcontext(answer)):
                with self.assertRaises(download.RangeInterrupted) as error:
                    download.fetch_range("https://blob.invalid/object", fd.fileno(), 0, 3, 8)
            self.assertEqual(error.exception.next_offset, 0)
            fd.seek(0)
            self.assertEqual(fd.read(), b"sentinel")


class WorkflowTests(unittest.TestCase):
    def test_every_ranged_download_with_a_fallback_has_its_own_step_timeout(self) -> None:
        # A range that trickles under the stall bound could hold the step past the job's timeout; the job is then
        # cancelled and the download-artifact fallback (no always()) never runs (Codex review of #42332).
        import yaml
        jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
        steps = [(job, step) for job, spec in jobs.items() for step in spec.get("steps") or []
                 if "download-run-artifact.py" in str(step.get("run", ""))]
        # Five since #51894 deleted the nightly-next sign stage's download.
        self.assertGreaterEqual(len(steps), 5)
        unbounded = [f"{job}: {step.get('name')}" for job, step in steps
                     if step.get("continue-on-error") and not step.get("timeout-minutes")]
        self.assertEqual(unbounded, [])


    def test_rc_publisher_range_miss_has_the_standard_artifact_fallback(self) -> None:
        import yaml
        doc = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())
        job = workflow_jobs.jobs(doc)["publish-nightly"]
        self.assertEqual(workflow_jobs.effective_env(doc, job).get("NIGHTLY_TRACK"), "${{ needs.decide.outputs.track }}")
        steps = job["steps"]
        index = next(i for i, step in enumerate(steps) if step.get("id") == "variants-parallel")
        fast, fallback = steps[index:index + 2]
        self.assertTrue(fast["continue-on-error"])
        self.assertIn("--pattern", fast["run"])
        self.assertEqual(fallback["if"], "steps.variants-parallel.outcome != 'success'")
        self.assertIn("download-artifact@", fallback["uses"])
        self.assertEqual(fallback["with"]["pattern"], fast["env"]["VARIANT_PATTERN"])
        self.assertEqual(fallback["with"]["path"], "nightly-out")


    def test_every_dsyms_download_action_is_a_fallback_behind_the_waiting_script(self) -> None:
        # Run 46137161280 (2026-11-28 10:53Z): sentry-dsyms-nightly's bare download-artifact died on
        # "API rate limit exceeded for installation"; the action cannot wait through a reset.
        import yaml
        jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
        bare = []
        for job in ("sentry-dsyms-nightly", "keep-published-dsyms"):
            steps = jobs[job]["steps"]
            ids = {step.get("id") for step in steps if "download-run-artifact.py" in str(step.get("run", ""))}
            for step in steps:
                # A continue-on-error download (#67107's scripts/ci pack: the host's git mirror, then the checkout,
                # back it) cannot fail the job when its call is refused; every other download needs the retry.
                if step.get("continue-on-error") is True:
                    continue
                if "download-artifact@" in str(step.get("uses", "")) and not any(
                        f"steps.{i}.outcome" in str(step.get("if", "")) for i in ids if i):
                    bare.append(f"{job}: {step.get('name')}")
        self.assertEqual(bare, [])


class ArtifactIdListTests(unittest.TestCase):
    def test_comma_separated_artifact_ids_each_download(self) -> None:
        # dsyms-find-attempt.sh's `artifacts` output is every found id, comma-separated.
        seen: list[str] = []

        def by_id(repo, run_id, artifact_id, token):
            seen.append(artifact_id)
            return {"name": f"a{artifact_id}"}

        argv = ["x", "--artifact-id", "11, 22,", "--run-id", "9", "--out", "/nonexistent/out"]
        env = {"GITHUB_TOKEN": "t", "GITHUB_REPOSITORY": "o/r"}
        with mock.patch.object(sys, "argv", argv), mock.patch.dict(os.environ, env), \
                mock.patch.object(download, "find_artifact_by_id", by_id), \
                mock.patch.object(download.os, "makedirs", side_effect=SystemExit("stop")):
            with self.assertRaises(SystemExit):
                download.main()
        self.assertEqual(seen, ["11", "22"])


if __name__ == "__main__":
    unittest.main()
