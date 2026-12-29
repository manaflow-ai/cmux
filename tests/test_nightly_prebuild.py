"""nightly_prebuild.py: the gate, the bounded take wait and its fallbacks (no network, no real clock)."""

import contextlib
import base64
import errno
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
import urllib.error
from pathlib import Path
from unittest.mock import patch

from own_clock import own_sleep

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
import nightly_prebuild as pb  # noqa: E402

REPO, RUN = "o/r", "7"


def fetcher(jobs=(), artifact=False, fail=False):
    def fetch(path):
        if fail:
            raise OSError("down")
        if "/artifacts" in path:
            return {"artifacts": [{"name": pb.artifact_name(RUN), "expired": False}] if artifact else []}
        return {"jobs": list(jobs)}
    return fetch


def job(name, status, conclusion=None, steps=()):
    return {"name": name, "status": status, "conclusion": conclusion, "steps": list(steps)}


class Gate(unittest.TestCase):
    def test_go_while_consumer_has_not_taken(self):
        running = job(pb.CONSUMER_JOB, "in_progress", steps=[{"name": pb.TAKE_STEP, "status": "in_progress"}])
        self.assertEqual(pb.gate(fetcher([running]), REPO, RUN), "go")

    def test_skip_after_take_step(self):
        done = job(pb.CONSUMER_JOB, "in_progress", steps=[{"name": pb.TAKE_STEP, "status": "completed"}])
        self.assertEqual(pb.gate(fetcher([done]), REPO, RUN), "skip")

    def test_skip_when_consumer_finished(self):
        self.assertEqual(pb.gate(fetcher([job(pb.CONSUMER_JOB, "completed", "success")]), REPO, RUN), "skip")

    def test_go_when_api_down(self):
        self.assertEqual(pb.gate(fetcher(fail=True), REPO, RUN), "go")


class Take(unittest.TestCase):
    def run_take(self, fetch):
        now = [0.0]

        def sleep(seconds):
            now[0] += seconds
        return pb.take_wait(fetch, REPO, RUN, sleep=sleep, clock=lambda: now[0])

    def test_ready_when_archive_exists(self):
        self.assertEqual(self.run_take(fetcher(artifact=True))[0], "ready")

    def test_compile_without_prebuild_job(self):
        self.assertEqual(self.run_take(fetcher())[0], "compile")

    def test_compile_when_guest_never_starts(self):
        verdict, why = self.run_take(fetcher([job(pb.PREBUILD_JOB, "queued")]))
        self.assertEqual(verdict, "compile")
        self.assertIn("had not started", why)

    def test_compile_when_prebuild_hangs(self):
        verdict, why = self.run_take(fetcher([job(pb.PREBUILD_JOB, "in_progress")]))
        self.assertEqual(verdict, "compile")
        self.assertIn("did not finish", why)

    def test_compile_when_prebuild_failed(self):
        verdict, why = self.run_take(fetcher([job(pb.PREBUILD_JOB, "completed", "failure")]))
        self.assertEqual(verdict, "compile")
        self.assertIn("failure", why)

    def test_compile_when_api_down(self):
        self.assertEqual(self.run_take(fetcher(fail=True))[0], "compile")

    def test_r2_handoff_wins_when_github_answers_403(self):
        calls = []

        def refused(path):
            calls.append(path)
            raise urllib.error.HTTPError(path, 403, "rate limited", {}, None)

        class ReadyR2:
            def ready(self):
                return True

        self.assertEqual(pb.take_wait(refused, REPO, RUN, r2=ReadyR2()), ("ready", ""))
        self.assertEqual(calls, [])

    def test_github_artifact_is_the_fallback_when_r2_readiness_fails(self):
        class BrokenR2:
            def ready(self):
                raise OSError("cache unavailable")

        self.assertEqual(self.run_take(fetcher(artifact=True))[0], "ready")
        now = [0.0]
        self.assertEqual(pb.take_wait(fetcher(artifact=True), REPO, RUN, r2=BrokenR2(),
                                     sleep=lambda seconds: now.__setitem__(0, now[0] + seconds),
                                     clock=lambda: now[0])[0], "ready")

    def test_wait_is_bounded(self):
        self.assertLessEqual(pb.RUN_WAIT_SECONDS, 30 * 60)

    def test_download_timeout_compiles_and_discards_partial_archive(self):
        # A prebuild that finished at the end of the wait still gets the whole download budget (run 48510828754 gave
        # it the 43 s left of the wait and compiled for 31 min).
        for waited, expected_timeout in [(0, pb.DOWNLOAD_WAIT_SECONDS), (pb.RUN_WAIT_SECONDS - 10, pb.DOWNLOAD_WAIT_SECONDS),
                                         (pb.RUN_WAIT_SECONDS + 60, pb.DOWNLOAD_WAIT_SECONDS)]:
            with self.subTest(waited=waited), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                output, github_env = root / "output", root / "env"
                workdir = root / "downloads"
                stage = root / "staging"
                log = io.StringIO()

                def stall(command, *, check, timeout, env):
                    self.assertEqual(timeout, expected_timeout)
                    self.assertTrue(check)
                    (Path(env["TMPDIR"]) / "partial.zip").write_bytes(b"incomplete")
                    raise subprocess.TimeoutExpired(command, timeout)

                with (
                    patch.dict(os.environ, GITHUB_OUTPUT=str(output), GITHUB_ENV=str(github_env)),
                    patch.object(pb, "STAGING", stage),
                    patch.object(pb, "take_wait", return_value=("ready", "")),
                    patch.object(pb, "sign_only", return_value=False),
                    patch.object(pb, "archive_size", return_value=None),
                    patch.object(pb.time, "monotonic", return_value=waited),
                    patch.object(pb, "run_bounded", side_effect=stall) as run,
                    contextlib.redirect_stdout(log),
                ):
                    self.assertEqual(pb.main(["take", "--workdir", str(workdir)]), 0)

                run.assert_called_once()
                self.assertIn(f"compiling here: downloading the archive timed out after {expected_timeout}s", log.getvalue())
                self.assertEqual(output.read_text(), "hit=false\n")
                self.assertFalse(github_env.exists())
                self.assertFalse(stage.exists())
                self.assertEqual(list(workdir.iterdir()), [])


    def test_sign_only_download_gets_the_long_budget(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            seen = []

            def stall(command, *, check, timeout, env):
                seen.append(timeout)
                raise subprocess.TimeoutExpired(command, timeout)

            with (
                patch.dict(os.environ, GITHUB_OUTPUT=str(root / "output"), GITHUB_ENV=str(root / "env")),
                patch.object(pb, "STAGING", root / "staging"),
                patch.object(pb, "take_wait", return_value=("ready", "")),
                patch.object(pb, "sign_only", return_value=True),
                patch.object(pb, "archive_size", return_value=None),
                patch.object(pb.time, "monotonic", return_value=100.0),
                patch.object(pb, "run_bounded", side_effect=stall),
                contextlib.redirect_stdout(io.StringIO()) as log,
            ):
                self.assertEqual(pb.main(["take", "--workdir", str(root / "downloads")]), 1)
            self.assertEqual(seen, [pb.SIGN_ONLY_DOWNLOAD_WAIT_SECONDS])
            self.assertGreater(pb.SIGN_ONLY_DOWNLOAD_WAIT_SECONDS, pb.DOWNLOAD_WAIT_SECONDS)
            self.assertIn("the signer does not compile", log.getvalue())

class ServiceStall(unittest.TestCase):
    def test_a_stalled_artifact_service_leaves_rest_most_of_the_budget(self):
        seen = {}

        def service(run_id, download, timeout):
            seen["service"] = timeout
            return False

        def rest(command, *, check, timeout, env):
            seen["rest"] = timeout
            raise subprocess.TimeoutExpired(command, timeout)

        with tempfile.TemporaryDirectory() as tmp, \
                patch.object(pb, "service_download", side_effect=service), \
                patch.object(pb, "run_bounded", side_effect=rest), \
                patch.object(pb, "stage_direct_archive", return_value=None):
            with self.assertRaises(subprocess.TimeoutExpired):
                pb.stage_archive("1", Path(tmp) / "w", 900.0)
        self.assertLessEqual(seen["service"], 900.0 / 3 + 1)
        self.assertGreaterEqual(seen["rest"], 900.0 * 2 / 3 - 5)


class SignerOnly(unittest.TestCase):
    """Leo, 2026-12-08: signer Macs do nothing but sign; builds and compiles go elsewhere."""

    def test_the_sign_app_job_is_a_consumer(self):
        done = job("nightly-next-sign-app", "in_progress", steps=[{"name": pb.TAKE_STEP, "status": "completed"}])
        skipped = job(pb.CONSUMER_JOB, "completed", "skipped")
        self.assertEqual(pb.gate(fetcher([skipped, done]), REPO, RUN), "skip")

    def test_waits_on_the_off_signer_build(self):
        build = job(pb.BUILD_JOB, "in_progress")
        guest = job(pb.PREBUILD_JOB, "completed", "skipped")
        self.assertEqual(pb.decide(fetcher([guest, build]), REPO, RUN, 0, False), ("wait", True))

    def test_sign_only_while_the_build_job_runs(self):
        self.assertTrue(pb.sign_only(fetcher([job(pb.BUILD_JOB, "completed", "failure")]), REPO, RUN))
        self.assertFalse(pb.sign_only(fetcher([job(pb.BUILD_JOB, "completed", "skipped")]), REPO, RUN))
        # The prebuild guest is the rollback producer: the signer may compile when it is the active producer.
        self.assertFalse(pb.sign_only(fetcher([job(pb.PREBUILD_JOB, "in_progress")]), REPO, RUN))
        with patch.dict(os.environ, NIGHTLY_NEXT_BUILD_OFF_SIGNER="off"):
            self.assertFalse(pb.sign_only(fetcher([job(pb.PREBUILD_JOB, "in_progress")]), REPO, RUN))
            self.assertTrue(pb.sign_only(fetcher([job(pb.BUILD_JOB, "in_progress")]), REPO, RUN))

    def test_a_miss_fails_instead_of_compiling_on_the_signer(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "output"
            with (
                patch.dict(os.environ, GITHUB_OUTPUT=str(output), GITHUB_ENV=str(Path(tmp) / "env")),
                patch.object(pb, "STAGING", Path(tmp) / "staging"),
                patch.object(pb, "take_wait", return_value=("compile", "the prebuild job ended failure")),
                patch.object(pb, "sign_only", return_value=True),
                contextlib.redirect_stdout(io.StringIO()) as log,
            ):
                self.assertEqual(pb.main(["take"]), 1)
            self.assertIn("the signer does not compile", log.getvalue())
            self.assertEqual(output.read_text(), "hit=false\n")


class R2PublishKeys(unittest.TestCase):
    """Run 48805536335: no CI-cache keys in the job must skip the publish, never upload to an empty endpoint."""

    EMPTY = {"AWS_ACCESS_KEY_ID": "", "AWS_SECRET_ACCESS_KEY": "",
             "CI_CACHE_R2_ENDPOINT": "https://.r2.cloudflarestorage.com", "CI_CACHE_R2_BUCKET": "cmux-ci-cache"}
    FULL = {"AWS_ACCESS_KEY_ID": "k", "AWS_SECRET_ACCESS_KEY": "s",
            "CI_CACHE_R2_ENDPOINT": "https://acct.r2.cloudflarestorage.com", "CI_CACHE_R2_BUCKET": "cmux-ci-cache",
            "CI_CACHE_R2_PUBLIC_URL": "https://ci-cache.cmux.com", "GITHUB_REPOSITORY": REPO, "GITHUB_RUN_ID": RUN,
            "GITHUB_RUN_ATTEMPT": "1"}

    def publish(self, env):
        err = io.StringIO()
        with patch.dict(os.environ, env), patch.object(pb.R2Handoff, "publish") as publish, \
                patch.object(pb, "emit"), contextlib.redirect_stderr(err):
            code = pb.main(["publish"])
        return code, publish.call_count, err.getvalue()

    def test_no_keys_and_an_empty_account_endpoint_skip_with_a_warning(self):
        self.assertEqual(pb.r2_publish_missing(self.EMPTY),
                         ["AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "CI_CACHE_R2_ENDPOINT"])
        code, calls, err = self.publish(self.EMPTY)
        self.assertEqual((code, calls), (0, 0))
        self.assertIn("R2 publish skipped", err)

    def test_partial_keys_or_no_bucket_fail_naming_what_is_empty(self):
        code, calls, err = self.publish({**self.FULL, "CI_CACHE_R2_ENDPOINT": "https://.r2.cloudflarestorage.com"})
        self.assertEqual((code, calls), (1, 0))
        self.assertIn("empty: CI_CACHE_R2_ENDPOINT", err)
        code, calls, err = self.publish({**self.FULL, "CI_CACHE_R2_BUCKET": ""})
        self.assertEqual((code, calls), (1, 0))
        self.assertIn("empty: CI_CACHE_R2_BUCKET", err)

    def test_all_keys_publish(self):
        code, calls, _ = self.publish(self.FULL)
        self.assertEqual((code, calls), (0, 1))


class R2Take(unittest.TestCase):
    SOURCE = "a" * 40

    def test_readiness_probes_the_marker_first_and_reuses_the_size(self):
        r2 = pb.R2Handoff("https://ci-cache.cmux.com", REPO, RUN, "1")
        with patch.object(r2, "_head", side_effect=[None, 10, 64, 712]) as head:
            self.assertFalse(r2.ready())
            self.assertEqual([call.args[0] for call in head.call_args_list], [pb.MANIFEST_NAME])
            self.assertTrue(r2.ready())
            self.assertEqual(r2.size(), 712)
            self.assertEqual([call.args[0] for call in head.call_args_list],
                             [pb.MANIFEST_NAME, pb.MANIFEST_NAME, pb.ARCHIVE_DIGEST_NAME, pb.ARCHIVE_NAME])

    def test_readiness_requires_every_object_and_clears_a_previous_size(self):
        r2 = pb.R2Handoff("https://ci-cache.cmux.com", REPO, RUN, "1")
        with patch.object(r2, "_head", side_effect=[10, 64, 712, 10, None, 900]) as head:
            self.assertTrue(r2.ready())
            self.assertEqual(r2.size(), 712)
            self.assertFalse(r2.ready())
            self.assertEqual(r2.size(), 900)
            self.assertEqual(head.call_count, 6)
        with patch.object(r2, "_head", side_effect=[10, 64, None]):
            self.assertFalse(r2.ready())

    def test_unknown_size_is_retried_and_a_new_handoff_has_no_cached_size(self):
        r2 = pb.R2Handoff("https://ci-cache.cmux.com", REPO, RUN, "1")
        with patch.object(r2, "_head", side_effect=[10, 64, 0, 712]) as head:
            self.assertTrue(r2.ready())
            self.assertEqual(r2.size(), 712)
            self.assertEqual(head.call_count, 4)
        other = pb.R2Handoff("https://ci-cache.cmux.com", REPO, RUN, "2")
        with patch.object(other, "_head", return_value=123) as head:
            self.assertEqual(other.size(), 123)
            head.assert_called_once_with(pb.ARCHIVE_NAME)

    def test_publish_writes_archive_manifest_and_digest_to_one_immutable_prefix(self):
        with tempfile.TemporaryDirectory() as tmp:
            handoff = Path(tmp)
            for name in (pb.ARCHIVE_NAME, pb.MANIFEST_NAME, pb.ARCHIVE_DIGEST_NAME):
                (handoff / name).write_bytes(b"handoff")
            with (
                patch.dict(os.environ, {"CI_CACHE_R2_ENDPOINT": "https://account.r2.cloudflarestorage.com",
                                        "CI_CACHE_R2_BUCKET": "cmux-ci-cache"}, clear=False),
                patch.object(pb, "run_bounded") as run,
            ):
                r2 = pb.R2Handoff("https://ci-cache.cmux.com", REPO, RUN, "1")
                r2.publish(handoff / pb.ARCHIVE_NAME)
            self.assertEqual(run.call_count, 3)
            keys = [call.args[0][call.args[0].index("--key") + 1] for call in run.call_args_list]
            self.assertEqual(keys, [f"{r2.prefix}/{name}" for name in
                                    (pb.ARCHIVE_NAME, pb.ARCHIVE_DIGEST_NAME, pb.MANIFEST_NAME)])

    def test_take_downloads_and_verifies_r2_before_a_403_github_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            handoff = root / "handoff"
            handoff.mkdir()
            archive = handoff / pb.ARCHIVE_NAME
            archive.write_bytes(b"unsigned app bytes")
            with patch.dict(os.environ, {"GITHUB_RUN_ID": RUN, "GITHUB_RUN_ATTEMPT": "1",
                                         "GITHUB_REPOSITORY": REPO, "GITHUB_REF": "refs/heads/nightly-next",
                                         "NIGHTLY_BUILD_SHA": self.SOURCE, "CMUX_BUILD_CLEAN_ENV": "trusted-only-runner",
                                         "CMUX_CI_FLEET_CACHE_OFF": "1"}):
                manifest = pb.write_manifest(archive)
            (handoff / pb.ARCHIVE_DIGEST_NAME).write_text(f"{manifest['sha256']}  {pb.ARCHIVE_NAME}\n")

            class ReadyR2:
                def __init__(self):
                    self.ready_calls = 0
                    self.downloaded = False
                    self.prefix = "nightly-prebuild/v1/o/r/7/1"

                def ready(self):
                    self.ready_calls += 1
                    return True

                def size(self):
                    return archive.stat().st_size

                def download(self, destination, timeout):
                    self.downloaded = True
                    for path in handoff.iterdir():
                        (destination / path.name).write_bytes(path.read_bytes())

            r2 = ReadyR2()
            calls = []

            def refused(path):
                calls.append(path)
                raise urllib.error.HTTPError(path, 403, "rate limited", {}, None)

            output, github_env = root / "output", root / "env"
            with (
                patch.dict(os.environ, {"GITHUB_OUTPUT": str(output), "GITHUB_ENV": str(github_env),
                                        "GITHUB_RUN_ID": RUN, "GITHUB_RUN_ATTEMPT": "1",
                                        "GITHUB_REPOSITORY": REPO, "GITHUB_REF": "refs/heads/nightly-next",
                                        "NIGHTLY_BUILD_SHA": self.SOURCE, "CI_CACHE_R2_PUBLIC_URL": "https://cache"},
                               clear=False),
                patch.object(pb, "R2Handoff") as r2_type,
                patch.object(pb, "api_fetch", side_effect=refused),
                patch.object(pb, "sign_only", return_value=False),
                patch.object(pb, "STAGING", root / "staging"),
                patch("nightly_release_product_reuse.unpack"),
                contextlib.redirect_stdout(io.StringIO()),
            ):
                r2_type.from_env.return_value = r2
                self.assertEqual(pb.main(["take", "--workdir", str(root / "downloads")]), 0)
            self.assertTrue(r2.downloaded)
            self.assertGreater(r2.ready_calls, 0)
            self.assertEqual(calls, [])
            self.assertEqual(output.read_text(), "hit=true\n")


class SignOnlyDownload(unittest.TestCase):
    """Run 48486480319 (2026-12-10): the prebuild stalled in xcodebuild, rebuilt, and uploaded its app; the take found
    it, 3 of 16 ranges were reset, and one failed try ended the run. A sign-only take has no compile to fall back on, so a
    download that fails outright is tried again within the sign-only budget."""

    def run_take(self, tries, spend=60, size=None, signer_only=True):
        clock = {"t": 0.0}
        seen = []

        def download(command, *, check, timeout, env):
            seen.append(timeout)
            outcome = tries[min(len(seen), len(tries)) - 1]
            if outcome == "timeout":
                clock["t"] += timeout
                raise subprocess.TimeoutExpired(command, timeout)
            clock["t"] += spend
            if outcome == "exit":
                raise subprocess.CalledProcessError(1, command)

        def sleep(seconds):
            clock["t"] += seconds

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            output, github_env = root / "output", root / "env"
            log, err = io.StringIO(), io.StringIO()
            with (
                patch.dict(os.environ, GITHUB_OUTPUT=str(output), GITHUB_ENV=str(github_env)),
                patch.object(pb, "STAGING", root / "staging"),
                patch.object(pb, "take_wait", return_value=("ready", "")),
                patch.object(pb, "sign_only", return_value=signer_only),
                patch.object(pb, "archive_size", return_value=size),
                patch.object(pb, "check_handoff", return_value={"sha256": "x", "source_sha": "y"}),
                patch.object(pb, "source_sha", return_value="y"),
                patch("nightly_release_product_reuse.unpack"),
                own_sleep(pb, sleep),
                patch.object(pb.time, "monotonic", side_effect=lambda: clock["t"]),
                patch.object(pb, "run_bounded", side_effect=download),
                contextlib.redirect_stdout(log),
                contextlib.redirect_stderr(err),
            ):
                code = pb.main(["take", "--workdir", str(root / "downloads")])
            return code, output.read_text(), log.getvalue() + err.getvalue(), seen, clock["t"]

    def test_a_failed_download_is_tried_again_and_takes_the_app(self):
        code, output, log, seen, _ = self.run_take(["exit", "ok"])
        self.assertEqual(code, 0)
        self.assertEqual(output, "hit=true\n")
        self.assertEqual(len(seen), 2)
        self.assertLess(seen[1], seen[0])  # the second try gets only what is left of the budget
        self.assertIn("download try 1: downloading the archive exited 1", log)

    def test_the_retries_stay_inside_the_sign_only_budget_and_fail_with_the_reason(self):
        code, output, log, seen, spent = self.run_take(["exit"])
        self.assertEqual(code, 1)
        self.assertEqual(output, "hit=false\n")
        self.assertIn("downloading the archive exited 1", log)
        self.assertIn("the signer does not compile", log)
        self.assertGreater(len(seen), 1)
        self.assertLessEqual(spent, pb.SIGN_ONLY_DOWNLOAD_WAIT_SECONDS + pb.POLL_SECONDS + 60)

    def test_a_big_archive_gets_a_scaled_budget_and_the_failure_says_what_it_got(self):
        # Detector (run 48486480319; CI review: scale the bound with the archive, log bytes and time on a failure).
        size = 4 * 712_104_879
        code, _, log, seen, _ = self.run_take(["timeout"], size=size)
        self.assertEqual(code, 1)
        self.assertEqual(seen, [pb.download_bound(size)])
        self.assertGreater(seen[0], pb.SIGN_ONLY_DOWNLOAD_WAIT_SECONDS)
        self.assertRegex(log, r"timed out after \d+s \(\d+ of 2848 MB received in \d+s, [\d.]+ MB/s\)")

    def test_download_bound_scales_with_the_archive(self):
        self.assertEqual(pb.download_bound(None), pb.DOWNLOAD_WAIT_SECONDS)
        self.assertEqual(pb.download_bound(1_000_000), pb.DOWNLOAD_WAIT_SECONDS)
        big = 2_848_000_000  # the 2848 MB archive of run 48542727643: past the 10 min floor
        self.assertEqual(pb.download_bound(big), pb.DOWNLOAD_SLACK_SECONDS + big / pb.DOWNLOAD_MIN_BYTES_PER_SECOND)
        self.assertGreater(pb.download_bound(big), 300)

    def test_a_slow_rest_read_of_a_full_size_app_fits_the_bound(self):
        # Detector (run 48629897618): 722 MB over REST at 1.2 MB/s took about 600 s, the old bound exactly, and the
        # take fell back to compiling with every byte received. The bound must cover that link with room to spare.
        size, rate = 722_307_782, 1.2e6
        self.assertGreater(pb.download_bound(size), size / rate + 60)
        # Run 48725806355 lowered the floor to 0.5 MiB/s. Pin the exact budget
        # for this archive, including the minute of slack (about 24 minutes).
        self.assertEqual(pb.download_bound(size), 60 + size / (512 * 1024))

    def test_archive_size_reads_the_service_first_and_survives_failed_reads(self):
        name = pb.artifact_name(RUN)

        own = pb.OwnRun(types.SimpleNamespace(listed=lambda: {name: 712}))

        def no_rest(path):
            raise AssertionError("the service answered; no REST read")
        self.assertEqual(pb.archive_size(own, no_rest, REPO, RUN), 712)
        listing = {"artifacts": [{"name": name, "size_in_bytes": 9, "expired": False}]}
        self.assertEqual(pb.archive_size(None, lambda path: listing, REPO, RUN), 9)

        def refused(path):
            raise OSError("HTTP 403")
        self.assertIsNone(pb.archive_size(None, refused, REPO, RUN))

    def test_artifact_size_reuses_only_confirmed_readiness_for_the_same_name(self):
        from unittest.mock import Mock
        import fetch_run_artifact

        name = pb.artifact_name(RUN)
        api = Mock()
        api.listed.return_value = {name: 712, "other": 123}
        own = pb.OwnRun(api)

        def no_rest(path):
            raise AssertionError("the service answered; no REST read")

        self.assertTrue(own.has(name))
        self.assertEqual(pb.archive_size(own, no_rest, REPO, RUN), 712)
        api.listed.assert_called_once_with()
        api.artifact.assert_called_once_with(name)
        self.assertEqual(own.size("other"), 123)
        self.assertEqual(api.listed.call_count, 2)

        # The unfiltered listing can precede the finalized by-name lookup.
        api.artifact.side_effect = fetch_run_artifact.Failed("not yet visible")
        self.assertFalse(own.has(name))
        api.listed.return_value = {name: 900}
        self.assertEqual(pb.archive_size(own, no_rest, REPO, RUN), 900)
        self.assertEqual(api.listed.call_count, 4)

        api.artifact.side_effect = None
        self.assertTrue(own.has(name))
        api.listed.return_value = {}
        self.assertFalse(own.has(name))
        api.listed.return_value = {name: 1100}
        self.assertEqual(own.size(name), 1100)
        self.assertEqual(api.artifact.call_count, 3)

        # An exceptional poll must also invalidate a prior sizing hint.
        self.assertTrue(own.has(name))
        api.listed.side_effect = OSError("service unavailable")
        with self.assertRaises(OSError):
            own.has(name)
        listing = {"artifacts": [{"name": name, "size_in_bytes": 22, "expired": False}]}
        self.assertEqual(pb.archive_size(own, lambda path: listing, REPO, RUN), 22)
        self.assertEqual(pb.archive_size(pb.OwnRun(types.SimpleNamespace(listed=lambda: {name: 42})),
                                         no_rest, REPO, RUN), 42)

    def test_retry_sleep_does_not_run_past_the_remaining_budget(self):
        clock = [0.0]
        slept = []

        def fail(*_args):
            clock[0] = 55.0
            raise OSError("transfer failed")

        def sleep(seconds):
            slept.append(seconds)
            clock[0] += seconds

        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(pb, "STAGING", Path(tmp) / "staging"),
            patch.object(pb, "download_bound", return_value=60.0),
            patch.object(pb, "stage_archive", side_effect=fail) as stage,
            own_sleep(pb, sleep),
            patch.object(pb.time, "monotonic", side_effect=lambda: clock[0]),
        ):
            verdict, reason = pb.download_until_verified(RUN, Path(tmp), floor=60.0)
        self.assertEqual(verdict, "compile")
        self.assertIn("transfer failed", reason)
        self.assertEqual(slept, [5.0])
        stage.assert_called_once()

    def test_a_timed_out_try_spent_the_budget_and_is_not_repeated(self):
        code, _, log, seen, _ = self.run_take(["timeout"])
        self.assertEqual(code, 1)
        self.assertEqual(seen, [pb.SIGN_ONLY_DOWNLOAD_WAIT_SECONDS])
        self.assertIn("timed out", log)

    def test_a_ready_app_is_downloaded_again_not_recompiled(self):
        # Run 48542727643: the blob download was reset, the one try's 120 s ran out, and the signer recompiled a ready
        # app. A take that may compile now tries again within DOWNLOAD_WAIT_SECONDS too.
        code, output, log, seen, _ = self.run_take(["exit", "ok"], signer_only=False)
        self.assertEqual(code, 0)
        self.assertEqual(output, "hit=true\n")
        self.assertEqual(len(seen), 2)
        self.assertEqual(seen[0], pb.DOWNLOAD_WAIT_SECONDS)
        self.assertIn("a ready app is downloaded again, not compiled", log)

    def test_a_take_that_may_compile_compiles_once_its_budget_is_spent(self):
        code, output, log, seen, spent = self.run_take(["exit"], signer_only=False)
        self.assertEqual(code, 0)
        self.assertEqual(output, "hit=false\n")
        self.assertIn(f"tries used the {pb.DOWNLOAD_WAIT_SECONDS}s download budget", log)
        self.assertLessEqual(spent, pb.DOWNLOAD_WAIT_SECONDS + pb.POLL_SECONDS + 60)
        self.assertLess(pb.DOWNLOAD_WAIT_SECONDS, pb.SIGN_ONLY_DOWNLOAD_WAIT_SECONDS)


class BasisTimeout(unittest.TestCase):
    def test_take_reports_stalled_basis_before_cleanup_without_changing_retries(self):
        # A LAN patch arrived. The missing base, not the current run's archive, timed out.
        for staged in (None, b"", b"partial"):
            with self.subTest(staged=staged), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                now = [0.0]
                expected = []
                basis = {"run_id": "49784878368", "run_attempt": "2", "artifact": "archive",
                         "archive_sha256": "a" * 64}

                def stall(command, *, timeout, **kwargs):
                    now[0] += timeout
                    if staged is not None:
                        archive = Path(command[command.index("--resume-dir") + 1]) / "artifact.zip"
                        archive.write_bytes(staged)
                        with archive.open("r+b") as handle:
                            handle.truncate(1 << 28)  # sparse ZIP length is not progress
                        expected.append(archive.stat().st_blocks * 512)
                    raise subprocess.TimeoutExpired("https://example.invalid/?sig=PRIVATE", timeout)

                def stage(*args, **kwargs):
                    pb._fetch_basis_archive(basis, root / "fetch", 600)

                env = {"GITHUB_OUTPUT": str(root / "output"), "GITHUB_RUN_ID": RUN,
                       "GITHUB_REPOSITORY": REPO, "CI_CACHE_R2_PUBLIC_URL": ""}
                with (patch.dict(os.environ, env, clear=True), patch.object(pb, "STAGING", root / "stage"),
                      patch.object(pb, "stage_direct_archive", return_value=None),
                      patch.object(pb, "take_wait", return_value=("ready", "")),
                      patch.object(pb, "sign_only", return_value=True),
                      patch.object(pb, "archive_size", return_value=123),
                      patch.object(pb, "stage_archive", side_effect=stage),
                      patch.object(pb, "_fetch_basis_via_peer", return_value=None),
                      patch.object(pb, "run_bounded", side_effect=stall),
                      patch.object(pb.time, "monotonic", side_effect=lambda: now[0]),
                      contextlib.redirect_stderr(io.StringIO()) as err,
                      contextlib.redirect_stdout(io.StringIO()) as out):
                    self.assertEqual(pb.main(["take", "--workdir", str(root / "work")]), 1)
                self.assertEqual((root / "output").read_text(), "hit=false\n")
                self.assertNotIn("PRIVATE", err.getvalue() + out.getvalue())
                self.assertNotIn("MB received in 0s", out.getvalue())
                rows = [json.loads(line) for line in err.getvalue().splitlines() if line.startswith("{")]
                self.assertEqual(rows, [{"event": "nightly_basis_timeout", "operation": "github_download",
                                         "basis_run_id": "49784878368", "basis_run_attempt": "2",
                                         "observed_bytes": sum(expected) if expected else None,
                                         "measurement": "staged_zip_allocated_bytes", "github_tries": 1}])

    def test_a_cut_basis_download_is_kept_between_two_tries_and_gone_after_the_take(self):
        # About 650 MB: the second try goes on from it, and a job that failed for good must not leave it on the Mac.
        for end in ("ready", "gives up", "crashes"):
            with self.subTest(end=end), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                kept = root / "work" / "basis-kept"
                kept.mkdir(parents=True)
                (kept / "of-a-killed-run").write_bytes(b"x")
                found = []

                def stage(*args, **kwargs):
                    found.append(sorted(p.name for p in kept.iterdir()) if kept.is_dir() else [])
                    kept.mkdir(exist_ok=True)
                    (kept / "artifact.zip").write_bytes(b"half")
                    if len(found) == 1:
                        raise subprocess.CalledProcessError(1, "download")
                    if end == "gives up":
                        raise subprocess.TimeoutExpired("download", 1)
                    if end == "crashes":
                        raise RuntimeError("a bug")

                env = {"GITHUB_OUTPUT": str(root / "output"), "GITHUB_ENV": str(root / "env"), "GITHUB_RUN_ID": RUN,
                       "GITHUB_REPOSITORY": REPO, "CI_CACHE_R2_PUBLIC_URL": ""}
                with (patch.dict(os.environ, env, clear=True), patch.object(pb, "STAGING", root / "stage"),
                      patch.object(pb, "stage_direct_archive", return_value=None),
                      patch.object(pb, "take_wait", return_value=("ready", "")),
                      patch.object(pb, "sign_only", return_value=True),
                      patch.object(pb, "archive_size", return_value=123),
                      patch.object(pb, "stage_archive", side_effect=stage),
                      patch.object(pb, "POLL_SECONDS", 0),
                      contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO())):
                    try:
                        code = pb.main(["take", "--workdir", str(root / "work")])
                    except RuntimeError:
                        code = "raised"
                self.assertEqual(code, {"ready": 0, "gives up": 1, "crashes": "raised"}[end])
                self.assertEqual(found, [[], ["artifact.zip"]])
                self.assertFalse(kept.exists())

    def test_direct_retake_does_not_log_r2_url_or_untrusted_attempt(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            url = "https://example.invalid/?sig=PRIVATE"
            basis = {"run_id": "10", "run_attempt": url * 100, "archive_sha256": "a" * 64, "artifact": "a"}

            def stage(*args, **kwargs):
                pb._fetch_basis_archive(basis, root, 30)

            with (patch.dict(os.environ, GITHUB_REPOSITORY=REPO, CI_CACHE_R2_PUBLIC_URL=url),
                  patch.object(pb, "STAGING", root / "stage"), patch.object(pb, "stage_archive", side_effect=stage),
                  patch.object(pb, "_fetch_basis_via_peer", return_value=None),
                  patch.object(pb, "R2Handoff") as r2,
                  patch.object(pb, "download_until_verified", return_value=("ready", "")) as retry,
                  contextlib.redirect_stderr(io.StringIO()) as err):
                r2.return_value.download.side_effect = subprocess.TimeoutExpired(url, 30)
                self.assertEqual(pb.take_direct(RUN, root, root / "peer"), ("ready", ""))
            retry.assert_called_once()
            self.assertNotIn("PRIVATE", err.getvalue())
            self.assertLess(len(err.getvalue()), 512)
            [row] = [json.loads(line) for line in err.getvalue().splitlines() if line.startswith("{")]
            self.assertEqual(row["operation"], "r2_download")
            self.assertIsNone(row["basis_run_attempt"])
            self.assertIsNone(row["observed_bytes"])


class HandoffContract(unittest.TestCase):
    SOURCE = "a" * 40
    REF = "refs/heads/nightly-next"

    def setUp(self):
        ref = patch.dict(os.environ, {"GITHUB_REF": self.REF})
        ref.start()
        self.addCleanup(ref.stop)

    def packed(self, tmp: Path) -> tuple[Path, dict]:
        out = tmp / "handoff"
        out.mkdir()
        archive = out / pb.ARCHIVE_NAME
        archive.write_bytes(b"unsigned app bytes")
        env = {"GITHUB_RUN_ID": RUN, "GITHUB_RUN_ATTEMPT": "1", "GITHUB_JOB": pb.BUILD_JOB, "RUNNER_NAME": "m4pro-3",
               "NIGHTLY_BUILD_SHA": self.SOURCE, "GITHUB_REF": self.REF, "CMUX_BUILD_CLEAN_ENV": "trusted-only-runner",
               "CMUX_CI_FLEET_CACHE_OFF": "1"}
        with patch.dict(os.environ, env):
            manifest = pb.write_manifest(archive)
        return out, manifest

    def test_r2_handoff_reuses_digest_only_for_identical_expectations(self):
        import nightly_release_product_reuse as reuse

        for case in ("matching", "different producer source", "bad R2 sidecar"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                handoff, manifest = self.packed(root)
                if case == "bad R2 sidecar":
                    (handoff / pb.ARCHIVE_DIGEST_NAME).write_text("bad\\n", encoding="utf-8")

                def download(destination, timeout):
                    for path in handoff.iterdir():
                        (destination / path.name).write_bytes(path.read_bytes())

                def service(_run_id, destination, timeout):
                    download(destination, timeout)
                    # A failed R2 attempt must not lend its verification to a
                    # different download, even when the manifest is identical.
                    (destination / pb.ARCHIVE_NAME).write_bytes(b"tampered fallback")
                    return True

                env = {"GITHUB_REF": self.REF, "GITHUB_RUN_ID": RUN,
                       "NIGHTLY_BUILD_SHA": self.SOURCE,
                       "PREBUILT_APP_SOURCE_SHA": "b" * 40 if case == "different producer source" else self.SOURCE,
                       "PREBUILT_APP_SHA256": manifest["sha256"]}
                with (
                    patch.dict(os.environ, env),
                    patch.object(pb, "stage_direct_archive", return_value=None),
                    patch.object(pb, "service_download", side_effect=service) as fallback,
                    patch.object(pb, "sha256_file", wraps=pb.sha256_file) as hash_file,
                    patch.object(reuse, "unpack") as unpack,
                ):
                    r2 = types.SimpleNamespace(download=download)
                    if case == "matching":
                        pb.stage_archive(RUN, root / "downloads", 60, r2=r2)
                        self.assertEqual(hash_file.call_count, 1)
                        unpack.assert_called_once()
                    else:
                        with self.assertRaises(reuse.reuse.Miss):
                            pb.stage_archive(RUN, root / "downloads", 60, r2=r2)
                        self.assertEqual(hash_file.call_count, 2)
                        unpack.assert_not_called()
                    self.assertEqual(fallback.call_count, int(case == "bad R2 sidecar"))

    def test_pack_writes_the_manifest_and_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            out, manifest = self.packed(Path(tmp))
            self.assertEqual(manifest["schema"], pb.HANDOFF_SCHEMA)
            self.assertEqual(manifest["sha256"], pb.sha256_file(out / pb.ARCHIVE_NAME))
            self.assertEqual(manifest["source_sha"], self.SOURCE)
            self.assertEqual(manifest["producer_job"], pb.BUILD_JOB)
            self.assertEqual((out / f"{pb.ARCHIVE_NAME}.sha256").read_text(), f"{manifest['sha256']}  {pb.ARCHIVE_NAME}\n")

    def test_a_matching_handoff_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            out, manifest = self.packed(Path(tmp))
            self.assertEqual(pb.check_handoff(out, RUN, self.SOURCE, manifest["sha256"])["sha256"], manifest["sha256"])

    def test_every_mismatch_is_refused(self):
        import nightly_release_product_reuse as reuse

        cases = {
            "tampered bytes": lambda out, m: (out / pb.ARCHIVE_NAME).write_bytes(b"other bytes, other app"),
            "other source": lambda out, m: None,
            "other run": lambda out, m: None,
            "producer output": lambda out, m: None,
        }
        for name, change in cases.items():
            with self.subTest(name), tempfile.TemporaryDirectory() as tmp:
                out, manifest = self.packed(Path(tmp))
                change(out, manifest)
                run = "8" if name == "other run" else RUN
                source = "b" * 40 if name == "other source" else self.SOURCE
                expected = "c" * 64 if name == "producer output" else ""
                with self.assertRaises(reuse.reuse.Miss):
                    pb.check_handoff(out, run, source, expected)

    def test_a_pre_contract_archive_is_checked_against_the_job_output(self):
        import nightly_release_product_reuse as reuse

        with tempfile.TemporaryDirectory() as tmp:
            out, manifest = self.packed(Path(tmp))
            (out / pb.MANIFEST_NAME).unlink()
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(pb.check_handoff(out, RUN, self.SOURCE, manifest["sha256"])["sha256"], manifest["sha256"])
            with self.assertRaises(reuse.reuse.Miss):
                pb.check_handoff(out, RUN, self.SOURCE, "c" * 64)

    def test_pack_records_the_provenance(self):
        with tempfile.TemporaryDirectory() as tmp:
            _, manifest = self.packed(Path(tmp))
            self.assertEqual((manifest["ref"], manifest["clean_env"], manifest["cache_trust"]),
                             (self.REF, "trusted-only-runner", "off"))

    def test_direct_lan_handoff_materializes_the_archive_and_manifest(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / pb.ARCHIVE_NAME
            archive.write_bytes(b"direct nightly app")
            env = {
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_RUN_ID": RUN,
                "GITHUB_RUN_ATTEMPT": "1",
                "GITHUB_REF": self.REF,
                "PREBUILT_APP_SHA256": pb.sha256_file(archive),
                "PREBUILT_APP_SOURCE_SHA": self.SOURCE,
                "PREBUILT_APP_MANIFEST": base64.urlsafe_b64encode(json.dumps({
                    "schema": pb.HANDOFF_SCHEMA,
                    "archive": pb.ARCHIVE_NAME,
                    "sha256": pb.sha256_file(archive),
                    "bytes": archive.stat().st_size,
                    "source_sha": self.SOURCE,
                    "run_id": RUN,
                    "run_attempt": "1",
                    "producer_job": pb.BUILD_JOB,
                    "producer_runner": "builder-glaeda-nightly-only-xl-2",
                    "ref": self.REF,
                    "clean_env": "trusted-only-runner",
                    "cache_trust": "off",
                }).encode()).decode(),
                "RUNNER_NAME": "ultra1-glaeda",
            }

            class Identity:
                def __init__(self, **values):
                    self.values = values
                    self.archive_digest = values["archive_digest"]

            fake_cache = types.SimpleNamespace(Identity=Identity, configured_existing_store=lambda: None,
                                               materialize_nightly=lambda *args: False)

            def fetch(_identity, destination, _helper):
                destination.mkdir(parents=True)
                (destination / "app-host-products.tar.gz").write_bytes(archive.read_bytes())
                return {"hit": True, "lan_peer": "peer", "bytes_transferred": archive.stat().st_size, "lan_seconds": 0.2}

            fake_peer = types.SimpleNamespace(lan_helper=lambda: Path("/root/glaeda-lan-fetch"), lan_fetch_exact=fetch)
            with patch.dict(os.environ, env), patch.dict(sys.modules, {"node_product_cache": fake_cache, "peer_product_source": fake_peer}):
                result = pb.stage_direct_archive(root / "downloads", RUN)
            self.assertIsNotNone(result)
            self.assertEqual((result / pb.ARCHIVE_NAME).read_bytes(), archive.read_bytes())
            self.assertEqual(json.loads((result / pb.MANIFEST_NAME).read_text())["source_sha"], self.SOURCE)

    def test_admitted_receiver_can_serve_exact_retry_without_peer_or_origin(self):
        import node_product_cache as cache

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out, manifest = self.packed(root)
            env = {
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_RUN_ID": RUN,
                # The signer has retried; the producer's original attempt
                # is still the identity of the bytes.
                "GITHUB_RUN_ATTEMPT": "2",
                "PREBUILT_APP_SHA256": manifest["sha256"],
                "PREBUILT_APP_SOURCE_SHA": self.SOURCE,
                "PREBUILT_APP_MANIFEST": base64.urlsafe_b64encode(json.dumps(manifest).encode()).decode(),
                "CMUX_NODE_PRODUCT_CACHE_ROOT": str(root / "cache"),
                "NIGHTLY_PREBUILD_RELAY": "on",
            }
            fake_peer = types.SimpleNamespace(lan_helper=lambda: self.fail("local hit contacted LAN"))
            with patch.dict(os.environ, env), patch.dict(sys.modules, {"peer_product_source": fake_peer}):
                pb.retain_admitted_archive(out, RUN, manifest, "github")
                identity = pb._peer_identity(manifest["sha256"], self.SOURCE, RUN, "1")
                store = cache.configured_existing_store()
                self.assertIsNotNone(store)
                metadata = json.loads((store.entry(identity.key()) / cache.METADATA_NAME).read_text())
                self.assertEqual(metadata["source_class"], "github")
                copy = pb.stage_direct_archive(root / "downloads", RUN)
                self.assertIsNotNone(copy)
                self.assertEqual((copy / pb.ARCHIVE_NAME).read_bytes(), (out / pb.ARCHIVE_NAME).read_bytes())
                self.assertEqual(pb.check_handoff(copy, RUN, self.SOURCE, manifest["sha256"])["sha256"],
                                 manifest["sha256"])
                # Reclaim the original after materialization: the independent
                # copy must remain readable for the canonical unpacker.
                cache.reclaim(store, 0)
                self.assertEqual((copy / pb.ARCHIVE_NAME).read_bytes(), (out / pb.ARCHIVE_NAME).read_bytes())

    def test_same_node_uses_seed_written_before_github_assigns_transport_id(self):
        import node_product_cache as cache
        from dataclasses import replace

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out, manifest = self.packed(root)
            env = {
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_RUN_ATTEMPT": "1",
                "PREBUILT_APP_SHA256": manifest["sha256"],
                "PREBUILT_APP_MANIFEST": base64.urlsafe_b64encode(json.dumps(manifest).encode()).decode(),
                "PREBUILT_APP_ARTIFACT_ID": "12345",
                "PREBUILT_APP_PROVIDER_DIGEST": "b" * 64,
                "CMUX_NODE_PRODUCT_CACHE_ROOT": str(root / "cache"),
                "NIGHTLY_PREBUILD_RELAY": "on",
            }
            fake_peer = types.SimpleNamespace(lan_helper=lambda: self.fail("same-node hit contacted LAN"))
            with patch.dict(os.environ, env), patch.dict(sys.modules, {"peer_product_source": fake_peer}):
                identity = pb._peer_identity(manifest["sha256"], self.SOURCE, RUN, "1")
                seed = replace(identity, artifact_id=1, provider_digest=manifest["sha256"])
                store = cache.configured_store()
                for wrong_seed in (replace(seed, producer_run_attempt=2), replace(seed, source_revision="f" * 40)):
                    self.assertEqual(cache.seed_nightly(store, wrong_seed, out / pb.ARCHIVE_NAME)["status"],
                                     "seeded")
                with patch.object(fake_peer, "lan_helper", return_value=None):
                    self.assertIsNone(pb.stage_direct_archive(root / "downloads", RUN))
                self.assertEqual(cache.seed_nightly(store, seed, out / pb.ARCHIVE_NAME)["status"], "seeded")
                copy = pb.stage_direct_archive(root / "downloads", RUN)
                self.assertIsNotNone(copy)
                self.assertEqual(pb.check_handoff(copy, RUN, self.SOURCE, manifest["sha256"])["sha256"],
                                 manifest["sha256"])

    def test_stage_direct_archive_logs_skip_and_miss_reasons(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _, manifest = self.packed(root)
            env = {
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_RUN_ATTEMPT": "1",
                "PREBUILT_APP_SHA256": manifest["sha256"],
                "PREBUILT_APP_SOURCE_SHA": self.SOURCE,
                "PREBUILT_APP_MANIFEST": base64.urlsafe_b64encode(json.dumps(manifest).encode()).decode(),
                "NIGHTLY_PREBUILD_RELAY": "off",
            }
            with patch.dict(os.environ, env):
                fake_peer = types.SimpleNamespace(
                    LAN_FETCH_HELPER=Path("/Library/Application Support/glaeda/bin/glaeda-lan-fetch"),
                    lan_helper=lambda: None,
                )
                out = io.StringIO()
                with (
                    patch.dict(sys.modules, {"peer_product_source": fake_peer}),
                    contextlib.redirect_stdout(out),
                ):
                    self.assertIsNone(pb.stage_direct_archive(root / "downloads", RUN))
                self.assertIn("direct LAN handoff skipped", out.getvalue())
                self.assertIn("glaeda-lan-fetch", out.getvalue())

                miss = {"hit": False, "lan_status": "miss", "lan_seconds": 0.4, "miss_detail": "no mesh config"}
                fake_peer_miss = types.SimpleNamespace(
                    lan_helper=lambda: Path("/root/glaeda-lan-fetch"),
                    lan_fetch_exact=lambda *_args: miss,
                )
                out = io.StringIO()
                with (
                    patch.dict(sys.modules, {"peer_product_source": fake_peer_miss}),
                    contextlib.redirect_stdout(out),
                ):
                    self.assertIsNone(pb.stage_direct_archive(root / "downloads", RUN))
                self.assertIn("direct LAN handoff miss (miss in 0.4 s, no mesh config)", out.getvalue())

    def test_receiver_does_not_seed_without_exact_producer_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            out, manifest = self.packed(Path(tmp))
            with patch.dict(os.environ, {"PREBUILT_APP_SHA256": "", "NIGHTLY_PREBUILD_RELAY": "on"}):
                import node_product_cache as cache
                with patch.object(cache, "seed_nightly", side_effect=AssertionError("unadmitted seed")):
                    pb.retain_admitted_archive(out, RUN, manifest, "github")

    def test_a_direct_hit_skips_the_github_api_wait(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "output"
            env_file = Path(tmp) / "env"
            direct = Path(tmp) / "direct"
            with (
                patch.dict(os.environ, GITHUB_OUTPUT=str(output), GITHUB_ENV=str(env_file)),
                patch.object(pb, "stage_direct_archive", return_value=direct),
                patch.object(pb, "stage_archive") as stage,
                patch.object(pb, "take_wait", side_effect=AssertionError("direct hit must not poll GitHub")),
            ):
                self.assertEqual(pb.main(["take"]), 0)
            stage.assert_called_once()
            self.assertIs(stage.call_args.kwargs["direct"], direct)
            self.assertEqual(output.read_text(), "hit=true\n")

    def test_the_build_anywhere_rule_refuses_each_misfit(self):
        """The signer admits by digest plus provenance, never by host (signer-service.md, the build-anywhere rule)."""
        import nightly_release_product_reuse as reuse

        cases = {
            "pull request ref": ({"ref": "refs/pull/1/merge"}, None, "not a trusted ref"),
            "no ref": ({"ref": ""}, None, "not a trusted ref"),
            "another trusted ref": ({"ref": "refs/heads/main"}, None, "not this run's"),
            "unclean environment": ({"clean_env": "unknown"}, None, "environment is unknown"),
            "unrecorded environment": ({"clean_env": None}, None, "environment is unrecorded"),
            "pull-request-written cache": ({"cache_trust": "pr-writable"}, None, "caches that are pr-writable"),
            "unrecorded cache": ({"cache_trust": None}, None, "caches that are unrecorded"),
        }
        for name, (change, expected_ref, needle) in cases.items():
            with self.subTest(name), tempfile.TemporaryDirectory() as tmp:
                out, manifest = self.packed(Path(tmp))
                manifest = {**manifest, **change}
                manifest = {k: v for k, v in manifest.items() if v is not None}
                (out / pb.MANIFEST_NAME).write_text(json.dumps(manifest))
                with self.assertRaises(reuse.reuse.Miss) as raised:
                    pb.check_handoff(out, RUN, self.SOURCE, manifest["sha256"], expected_ref)
                self.assertIn(needle, str(raised.exception))
        for env in pb.CLEAN_ENVS:
            with self.subTest(env), tempfile.TemporaryDirectory() as tmp:
                out, manifest = self.packed(Path(tmp))
                (out / pb.MANIFEST_NAME).write_text(json.dumps({**manifest, "clean_env": env}))
                pb.check_handoff(out, RUN, self.SOURCE, manifest["sha256"])

    def test_provenance_defaults_refuse_an_unknown_builder(self):
        self.assertEqual(pb.provenance({})["clean_env"], "unknown")
        self.assertEqual(pb.provenance({})["cache_trust"], "unknown")
        self.assertEqual(pb.provenance({"RUNNER_ENVIRONMENT": "github-hosted"})["clean_env"], "ephemeral-vm")
        self.assertEqual(pb.provenance({"CMUX_CACHE_TRUST": "trusted-writes-only"})["cache_trust"], "trusted-writes-only")


    def test_a_failed_r2_upload_still_hands_the_app_over_the_lan(self):
        """Leo: "it should be able to just pass it thourhg lan too". The producer's R2 upload failed, so R2 has
        nothing and the R2 read fails; the signer still gets the exact, sha256-verified archive from the builder
        over the LAN, and neither R2 nor GitHub is read."""
        import nightly_release_product_reuse as reuse

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            handoff, manifest = self.packed(root)
            archive = handoff / pb.ARCHIVE_NAME
            env = {
                "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_RUN_ID": RUN, "GITHUB_RUN_ATTEMPT": "1",
                "GITHUB_REF": self.REF, "NIGHTLY_BUILD_SHA": self.SOURCE,
                "PREBUILT_APP_SHA256": manifest["sha256"], "PREBUILT_APP_SOURCE_SHA": self.SOURCE,
                "PREBUILT_APP_MANIFEST": base64.urlsafe_b64encode(json.dumps(manifest).encode()).decode(),
                "RUNNER_NAME": "signer-glaeda", "NIGHTLY_PREBUILD_RELAY": "on",
            }

            class Identity:
                def __init__(self, **values):
                    self.archive_digest = values["archive_digest"]

            fake_cache = types.SimpleNamespace(Identity=Identity, configured_existing_store=lambda: None,
                                               materialize_nightly=lambda *args: False)
            asked = []

            def fetch(identity, destination, _helper):
                asked.append(identity.archive_digest)
                destination.mkdir(parents=True)
                (destination / "app-host-products.tar.gz").write_bytes(archive.read_bytes())
                return {"hit": True, "lan_peer": "builder-peer", "bytes_transferred": archive.stat().st_size,
                        "lan_seconds": 7.1}

            fake_peer = types.SimpleNamespace(lan_helper=lambda: Path("/helper"), lan_fetch_exact=fetch)

            class FailedR2:
                prefix = "nightly-prebuild/v1/o/r/7/1"

                def download(self, destination, timeout):
                    raise pb.R2Absent("the producer's R2 upload failed")

            r2 = FailedR2()
            unpacked = []
            with (
                patch.dict(os.environ, env),
                patch.dict(sys.modules, {"node_product_cache": fake_cache, "peer_product_source": fake_peer}),
                patch.object(r2, "download", side_effect=AssertionError("R2 read after a LAN hit")),
                patch.object(pb, "service_download", side_effect=AssertionError("GitHub read after a LAN hit")),
                patch.object(pb, "retain_admitted_archive"),
                patch.object(reuse, "unpack", side_effect=lambda path, _to: unpacked.append(pb.sha256_file(path))),
                contextlib.redirect_stdout(io.StringIO()) as printed,
            ):
                pb.stage_archive(RUN, root / "downloads", 60, r2=r2)
            self.assertEqual(asked, [manifest["sha256"]])
            self.assertEqual(unpacked, [manifest["sha256"]])
            self.assertIn("direct LAN handoff hit from builder-peer", printed.getvalue())

            # Bytes that do not match the recorded sha256 never pass: the signer falls back and says so.
            def tampered(identity, destination, helper):
                fetch(identity, destination, helper)
                (destination / "app-host-products.tar.gz").write_bytes(b"tampered")
                return {"hit": True}

            fake_peer.lan_fetch_exact = tampered
            with (
                patch.dict(os.environ, env),
                patch.dict(sys.modules, {"node_product_cache": fake_cache, "peer_product_source": fake_peer}),
                patch.object(pb, "service_download", side_effect=RuntimeError("GitHub fallback")) as service,
                patch.object(reuse, "unpack") as unpack,
                contextlib.redirect_stderr(io.StringIO()),
                contextlib.redirect_stdout(io.StringIO()),
            ):
                with self.assertRaises(RuntimeError):
                    pb.stage_archive(RUN, root / "downloads2", 60, r2=FailedR2())
            unpack.assert_not_called()
            service.assert_called_once()

class GhosttyHandoff(unittest.TestCase):
    def setUp(self):
        cwd = os.getcwd()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.chdir, cwd)
        os.chdir(tmp.name)
        env = patch.dict(os.environ, {
            "GITHUB_REF": "refs/heads/nightly-next", "GITHUB_JOB": pb.BUILD_JOB,
            "GITHUB_RUN_ID": RUN, "GITHUB_RUN_ATTEMPT": "1", "GITHUB_OUTPUT": "outputs",
            "GITHUB_ENV": "env", "NIGHTLY_HELPER_SOURCE": "a" * 40, "NIGHTLY_BUILD_SHA": "a" * 40,
            "NIGHTLY_COMPILE_ARCHS": "arm64", "CMUX_BUILD_CLEAN_ENV": "trusted-only-runner",
            "CMUX_CI_FLEET_CACHE_OFF": "1", "NIGHTLY_PREBUILD_CODEC": "gz", "HOME": tmp.name})
        env.start()
        self.addCleanup(env.stop)
        lipo = patch.object(pb, "run_bounded", return_value=types.SimpleNamespace(stdout="arm64\n"))
        self.lipo = lipo.start()
        self.addCleanup(lipo.stop)
        pb.HELPER.parent.mkdir()
        pb.HELPER.write_bytes(b"stripped helper")
        pb.HELPER.chmod(0o755)
        pb.BUNDLED.parent.mkdir(parents=True)
        app = pb.PRODUCTS / "cmux.app/Contents"
        (app / "Info.plist").write_text("<plist/>")
        (app / "Frameworks/Chromium Embedded Framework.framework").mkdir(parents=True)
        (app / "Helpers/cmux-remote-browser-host.app").mkdir(parents=True)

    def test_verified_archive_supplies_the_helper_and_preserves_the_kept_tree(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(pb.main(["pack"]), 0)
        self.assertFalse(pb.BUNDLED.exists())
        outputs = dict(line.split("=", 1) for line in Path("outputs").read_text().splitlines())
        self.assertEqual(outputs["helper_sha256"], pb.sha256_file(pb.HELPER))
        pb.HELPER.unlink()
        os.environ.update(GITHUB_JOB=pb.CONSUMER_JOB, PREBUILT_HELPER_SHA256=outputs["helper_sha256"],
                          PREBUILT_APP_SOURCE_SHA=outputs["source_sha"], PREBUILT_APP_SHA256=outputs["sha256"])
        folder = Path("prebuilt-app-handoff")
        manifest = pb.check_handoff(folder, RUN, "a" * 40, outputs["sha256"])
        pb.unpack_verified_handoff(folder / pb.ARCHIVE_NAME, manifest, pb.STAGING)
        self.assertEqual(pb.main(["install"]), 0)
        self.assertEqual(pb.HELPER.read_bytes(), b"stripped helper")
        self.assertTrue(os.access(pb.HELPER, os.X_OK))
        self.assertEqual(Path("env").read_text(), "NIGHTLY_LOCAL_HELPER_HIT=true\n")

    def test_cold_legacy_corrupt_wrong_source_and_wrong_arch_keep_the_fallback(self):
        os.environ.update(GITHUB_JOB=pb.CONSUMER_JOB, PREBUILT_HELPER_SHA256=pb.sha256_file(pb.HELPER),
                          PREBUILT_APP_SOURCE_SHA="a" * 40, PREBUILT_APP_SHA256="b" * 64)
        pb.install_helper()
        self.assertFalse(Path("env").exists())
        pb.BUNDLED.write_bytes(b"stripped helper")
        pb.BUNDLED.chmod(0o755)
        pb.HELPER.write_bytes(b"untouched")
        for key, value in (("PREBUILT_HELPER_SHA256", ""), ("PREBUILT_APP_SOURCE_SHA", "c" * 40),
                           ("PREBUILT_APP_SHA256", ""), ("NIGHTLY_COMPILE_ARCHS", "x86_64"),
                           ("GITHUB_REF", "refs/heads/rc/test"), ("NIGHTLY_BUILD_SHA", "d" * 40)):
            with self.subTest(key=key), patch.dict(os.environ, {key: value}):
                pb.install_helper()
                self.assertFalse(Path("env").exists())
        self.lipo.return_value.stdout = "x86_64 arm64"
        pb.install_helper()
        self.assertFalse(Path("env").exists())
        self.lipo.return_value.stdout = "arm64"
        pb.BUNDLED.write_bytes(b"damaged")
        pb.install_helper()
        self.assertFalse(Path("env").exists())
        self.assertEqual(pb.HELPER.read_bytes(), b"untouched")

    def test_pack_failure_cleans_up_and_never_replaces_a_kept_helper(self):
        with self.assertRaises(RuntimeError), pb.pack_helper() as digest:
            self.assertTrue(digest)
            raise RuntimeError("pack failed")
        self.assertFalse(pb.BUNDLED.exists())
        pb.BUNDLED.write_bytes(b"kept")
        with pb.pack_helper() as digest:
            self.assertFalse(digest)
        self.assertEqual(pb.BUNDLED.read_bytes(), b"kept")


class GhosttyLicensesHandoff(unittest.TestCase):
    def setUp(self):
        cwd = os.getcwd()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.chdir, cwd)
        os.chdir(tmp.name)
        self.runner_temp = Path(tmp.name) / "runner-temp"
        self.runner_temp.mkdir()
        src_archive = self.runner_temp / "source-archive"
        (src_archive / "ghostty-licenses").mkdir(parents=True)
        (src_archive / "ghostty-licenses" / "LICENSE.txt").write_text("MIT license\n")
        (src_archive / "ghostty-next-licenses").mkdir(parents=True)
        (src_archive / "ghostty-next-licenses" / "NOTICE.txt").write_text("MPL-2.0 notice\n")
        env = patch.dict(os.environ, {
            "GITHUB_REF": "refs/heads/nightly-next", "GITHUB_JOB": pb.BUILD_JOB,
            "GITHUB_RUN_ID": RUN, "GITHUB_RUN_ATTEMPT": "1", "GITHUB_OUTPUT": "outputs",
            "GITHUB_ENV": "env", "NIGHTLY_HELPER_SOURCE": "a" * 40,
            "NIGHTLY_LICENSES_SOURCE": "a" * 40, "NIGHTLY_BUILD_SHA": "a" * 40,
            "NIGHTLY_COMPILE_ARCHS": "arm64", "CMUX_BUILD_CLEAN_ENV": "trusted-only-runner",
            "CMUX_CI_FLEET_CACHE_OFF": "1", "NIGHTLY_PREBUILD_CODEC": "gz",
            "RUNNER_TEMP": str(self.runner_temp), "HOME": tmp.name})
        env.start()
        self.addCleanup(env.stop)
        lipo = patch.object(pb, "run_bounded", return_value=types.SimpleNamespace(stdout="arm64\n"))
        lipo.start()
        self.addCleanup(lipo.stop)
        pb.HELPER.parent.mkdir()
        pb.HELPER.write_bytes(b"stripped helper")
        pb.HELPER.chmod(0o755)
        pb.BUNDLED.parent.mkdir(parents=True)
        app = pb.PRODUCTS / "cmux.app/Contents"
        (app / "Info.plist").write_text("<plist/>")
        (app / "Frameworks/Chromium Embedded Framework.framework").mkdir(parents=True)
        (app / "Helpers/cmux-remote-browser-host.app").mkdir(parents=True)

    def test_verified_archive_carries_licenses_and_cleans_bundle_on_both_sides(self):
        expected_digest = pb.licenses_digest(self.runner_temp / "source-archive")
        self.assertTrue(pb.HEX64_RE.fullmatch(expected_digest))
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(pb.main(["pack"]), 0)
        self.assertFalse(pb.BUNDLED_LICENSES.exists())
        outputs = dict(line.split("=", 1) for line in Path("outputs").read_text().splitlines())
        self.assertEqual(outputs["licenses_sha256"], expected_digest)
        # Simulate fresh signer RUNNER_TEMP with no source-archive yet
        signer_temp = Path(os.getcwd()) / "signer-temp"
        signer_temp.mkdir()
        pb.HELPER.unlink()
        os.environ.update(
            GITHUB_JOB=pb.CONSUMER_JOB,
            RUNNER_TEMP=str(signer_temp),
            PREBUILT_HELPER_SHA256=outputs["helper_sha256"],
            PREBUILT_LICENSES_SHA256=outputs["licenses_sha256"],
            PREBUILT_APP_SOURCE_SHA=outputs["source_sha"],
            PREBUILT_APP_SHA256=outputs["sha256"],
        )
        folder = Path("prebuilt-app-handoff")
        manifest = pb.check_handoff(folder, RUN, "a" * 40, outputs["sha256"])
        pb.unpack_verified_handoff(folder / pb.ARCHIVE_NAME, manifest, pb.STAGING)
        self.assertEqual(pb.main(["install"]), 0)
        # Temporary handoff directory must be removed from cmux.app before signing
        self.assertFalse(pb.BUNDLED_LICENSES.exists())
        restored = signer_temp / "source-archive"
        self.assertEqual(pb.licenses_digest(restored), expected_digest)
        self.assertEqual((restored / "ghostty-licenses" / "LICENSE.txt").read_text(), "MIT license\n")
        self.assertEqual((restored / "ghostty-next-licenses" / "NOTICE.txt").read_text(), "MPL-2.0 notice\n")
        env_lines = Path("env").read_text().splitlines()
        self.assertIn("NIGHTLY_LOCAL_HELPER_HIT=true", env_lines)
        self.assertIn("NIGHTLY_LOCAL_LICENSES_HIT=true", env_lines)

    def test_corrupt_symlink_or_mismatched_licenses_fail_closed_and_still_clean_bundle(self):
        signer_temp = Path(os.getcwd()) / "signer-temp"
        signer_temp.mkdir()
        digest = pb.licenses_digest(self.runner_temp / "source-archive")
        os.environ.update(
            GITHUB_JOB=pb.CONSUMER_JOB,
            RUNNER_TEMP=str(signer_temp),
            PREBUILT_LICENSES_SHA256=digest,
            PREBUILT_APP_SOURCE_SHA="a" * 40,
            PREBUILT_APP_SHA256="b" * 64,
        )
        for key, value in (
            ("PREBUILT_LICENSES_SHA256", ""),
            ("PREBUILT_LICENSES_SHA256", "0" * 64),
            ("PREBUILT_APP_SOURCE_SHA", "c" * 40),
            ("PREBUILT_APP_SHA256", ""),
            ("NIGHTLY_COMPILE_ARCHS", "x86_64"),
            ("GITHUB_REF", "refs/heads/rc/test"),
        ):
            shutil.copytree(self.runner_temp / "source-archive", pb.BUNDLED_LICENSES)
            with self.subTest(key=key, value=value), patch.dict(os.environ, {key: value}):
                pb.install_licenses()
                self.assertFalse(pb.BUNDLED_LICENSES.exists())
                self.assertFalse(Path("env").exists())
        # Symlink inside handoff tree must be rejected and cleaned up
        shutil.copytree(self.runner_temp / "source-archive", pb.BUNDLED_LICENSES)
        (pb.BUNDLED_LICENSES / "ghostty-licenses" / "evil").symlink_to("/etc/hosts")
        pb.install_licenses()
        self.assertFalse(pb.BUNDLED_LICENSES.exists())
        self.assertFalse(Path("env").exists())

    def test_pack_licenses_cleans_up_on_error_and_never_overwrites_existing_dir(self):
        with self.assertRaises(RuntimeError), pb.pack_licenses() as digest:
            self.assertTrue(digest)
            self.assertTrue(pb.BUNDLED_LICENSES.is_dir())
            raise RuntimeError("pack failed")
        self.assertFalse(pb.BUNDLED_LICENSES.exists())
        pb.BUNDLED_LICENSES.mkdir(parents=True)
        (pb.BUNDLED_LICENSES / "kept").write_text("keep")
        with pb.pack_licenses() as digest:
            self.assertFalse(digest)
        self.assertEqual((pb.BUNDLED_LICENSES / "kept").read_text(), "keep")


class Install(unittest.TestCase):
    def test_install_replaces_a_kept_build_tree_that_is_not_empty(self):
        """A kept DerivedData leaves dSYMs and package products in Release; install must not fail on them."""
        cwd = os.getcwd()
        with tempfile.TemporaryDirectory() as tmp:
            os.chdir(tmp)
            try:
                (Path(tmp) / pb.PRODUCTS).mkdir(parents=True)
                (Path(tmp) / pb.PRODUCTS / "old.dSYM").write_text("stale")
                (Path(tmp) / pb.STAGING).mkdir()
                (Path(tmp) / pb.STAGING / "cmux.app").write_text("new")
                self.assertEqual(pb.main(["install"]), 0)
                self.assertEqual([p.name for p in (Path(tmp) / pb.PRODUCTS).iterdir()], ["cmux.app"])
                self.assertFalse((Path(tmp) / pb.STAGING).exists())
            finally:
                os.chdir(cwd)

    def test_install_copies_when_products_are_on_another_volume(self):
        cwd = os.getcwd()
        with tempfile.TemporaryDirectory() as tmp:
            os.chdir(tmp)
            try:
                stage = Path(tmp) / pb.STAGING
                stage.mkdir()
                (stage / "cmux.app").write_text("new")

                def cross_device(_target):
                    raise OSError(errno.EXDEV, "cross-device link")

                with patch.object(Path, "rename", side_effect=cross_device):
                    self.assertEqual(pb.main(["install"]), 0)
                self.assertEqual((Path(tmp) / pb.PRODUCTS / "cmux.app").read_text(), "new")
                self.assertFalse(stage.exists())
            finally:
                os.chdir(cwd)


class StoreSigning(unittest.TestCase):
    def test_the_signer_signs_the_guests_store_packages(self):
        root = Path(__file__).resolve().parents[1]
        text = (root / ".github/workflows/nightly.yml").read_text()
        self.assertIn("run: bash scripts/ci/nightly-steps/prebuild-sign-store.sh", text)
        script = (root / "scripts/ci/nightly-steps/prebuild-sign-store.sh").read_text()
        self.assertIn("store-package-sign.py", script)
        self.assertIn("AppPlatform/store", script)

    def test_malformed_store_key_falls_back_to_keyless_publish(self):
        root = Path(__file__).resolve().parents[1]
        script = (root / "scripts/ci/store-signing-key.sh").read_text()
        self.assertIn("not an approved Ed25519 private key", script)
        self.assertIn("ship unsigned (Unverified)", script)
        self.assertIn("store-keys.json", script)
        self.assertIn("hashlib.sha256(raw).hexdigest()[:16]", script)
        self.assertIn("base64.b64decode", script)
        self.assertIn("rm -rf \"$dir\"", script)


class R2MissFallsBack(unittest.TestCase):
    """nightly-next's prebuild has no R2 write credential (run 48793725119), so an R2 miss reads the GitHub artifact."""

    def test_r2_service_and_rest_share_one_transfer_deadline(self):
        for r2_spend, service_spend, expected in (
            (30, 20, [("r2", 60), ("service", 30), ("rest", 10)]),
            (60, 0, [("r2", 60)]),
            (10, 50, [("r2", 60), ("service", 50)]),
            (0, 0, [("r2", 60), ("service", 60), ("rest", 60)]),
        ):
            with self.subTest(r2=r2_spend, service=service_spend), tempfile.TemporaryDirectory() as tmp:
                clock = [0.0]
                seen = []

                def r2_download(_dest, timeout):
                    seen.append(("r2", timeout))
                    clock[0] += r2_spend
                    raise pb.R2Absent("missing")

                def service(_run_id, _dest, timeout):
                    seen.append(("service", timeout))
                    clock[0] += service_spend
                    return False

                def rest(_command, *, check, timeout, env):
                    seen.append(("rest", timeout))

                with (
                    patch.dict(os.environ, {"ACTIONS_RUNTIME_TOKEN": "fixture"}),
                    own_sleep(pb),
                    patch.object(pb.time, "monotonic", side_effect=lambda: clock[0]),
                    patch.object(pb, "stage_direct_archive", return_value=None),
                    patch.object(pb, "service_download", side_effect=service),
                    patch.object(pb, "run_bounded", side_effect=rest),
                    patch.object(pb, "source_sha", return_value="a" * 40),
                    patch.object(pb, "check_handoff", return_value={"sha256": "x", "source_sha": "a" * 40}),
                    patch("nightly_release_product_reuse.unpack") as unpack,
                ):
                    r2 = types.SimpleNamespace(download=r2_download)
                    if expected[-1][0] == "rest":
                        pb.stage_archive(RUN, Path(tmp), 60, r2=r2)
                        unpack.assert_called_once()
                    else:
                        with self.assertRaises(subprocess.TimeoutExpired):
                            pb.stage_archive(RUN, Path(tmp), 60, r2=r2)
                        unpack.assert_not_called()
                self.assertEqual(seen, expected)

    def test_an_r2_miss_downloads_the_github_artifact(self):
        class MissingR2:
            prefix = "nightly-prebuild/v1/o/r/7/1"

            def download(self, destination, timeout):
                raise pb.R2Absent("R2 has no cmux-prebuilt-app.json")

        with tempfile.TemporaryDirectory() as tmp, \
                patch.dict(os.environ, {"GITHUB_RUN_ID": RUN, "GITHUB_REPOSITORY": REPO}), \
                patch.object(pb, "stage_direct_archive", return_value=None), \
                patch.object(pb, "service_download", side_effect=RuntimeError("artifact read")) as service:
            with self.assertRaises(RuntimeError):
                pb.stage_archive(RUN, Path(tmp), 60, r2=MissingR2())
        service.assert_called_once()

    def test_r2_handoff_downloads_all_three_objects_concurrently(self):
        import threading

        r2 = pb.R2Handoff("https://ci-cache.cmux.com", REPO, RUN, "1")
        barrier = threading.Barrier(3, timeout=5.0)

        def fake_dl(name, dest, timeout):
            barrier.wait()
            dest.write_text(f"body:{name}")

        with tempfile.TemporaryDirectory() as tmp, patch.object(r2, "_download", side_effect=fake_dl):
            out = Path(tmp) / "dl"
            r2.download(out, 30)
            for name in (pb.MANIFEST_NAME, pb.ARCHIVE_DIGEST_NAME, pb.ARCHIVE_NAME):
                self.assertEqual((out / name).read_text(), f"body:{name}")


if __name__ == "__main__":
    unittest.main()
