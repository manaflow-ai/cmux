#!/usr/bin/env python3
"""A GitHub download that crawls ends at a throughput floor and the next route is tried.

On 2026-12-14 (run 49372187640): the golden Release compile pulled the 49 MB CCmuxAppFFI zip through
api.github.com above curl's 1 KB/s stall floor for 1800 s and timed out. Each GitHub route now ends under
1 MB/s for 30 s (or on a connect timeout), then the next: the authenticated API, anonymous github.com, the same
two through the host's egress front when it answers, and a last try with the stall bound alone.
"""
from __future__ import annotations

import contextlib
import http.server
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import swiftpm_prefetch_binary_artifacts as PREFETCH  # noqa: E402  by name (tests/test_script_module_loads.py)

URL = "https://github.com/getsentry/sentry-cocoa/releases/download/9.28.0/Sentry.xcframework.zip"


class ACrawlingRouteFallsBack(unittest.TestCase):
    """On 2026-12-14 (run 49372187640): the golden compile pulled the CCmuxAppFFI zip through api.github.com
    above the 1 KB/s stall floor for 1800 s and timed out; a crawl now ends a route and the next one is tried."""

    ASSET = "https://api.github.com/repos/getsentry/sentry-cocoa/releases/assets/1"

    def test_a_crawling_authenticated_route_ends_at_the_floor_and_github_anonymous_is_next(self) -> None:
        seen = []

        def run(args, **kwargs):
            limit = args[args.index("--speed-limit") + 1] if "--speed-limit" in args else None
            time_ = args[args.index("--speed-time") + 1] if "--speed-time" in args else None
            if "/releases/tags/" in args[-1]:
                assets = [{"name": URL.rsplit("/", 1)[1], "url": self.ASSET}]
                return PREFETCH.subprocess.CompletedProcess(args, 0, PREFETCH.json.dumps({"assets": assets}), "")
            seen.append((args[-1], limit, time_))
            return PREFETCH.subprocess.CompletedProcess(args, 28 if args[-1] == self.ASSET else 0, "", "")

        PREFETCH.github_download(URL, Path("/nonexistent"), environ={"GH_TOKEN": "t", "CMUX_CI_EGRESS_FRONT": "off"},
                                 run=run)
        self.assertEqual([s[0] for s in seen], [self.ASSET, URL])
        for source, limit, time_ in seen:
            self.assertGreaterEqual(int(limit), 1 << 20, source)  # 1 MB/s, not the 1 KB/s stall floor
            self.assertLessEqual(int(time_), 30, source)

    def test_when_both_direct_routes_crawl_the_egress_front_carries_the_download(self) -> None:
        seen = []

        def run(args, **kwargs):
            if "/releases/tags/" in args[-1]:
                assets = [{"name": URL.rsplit("/", 1)[1], "url": self.ASSET}]
                return PREFETCH.subprocess.CompletedProcess(args, 0, PREFETCH.json.dumps({"assets": assets}), "")
            proxy = args[args.index("--proxy") + 1] if "--proxy" in args else None
            seen.append((args[-1], proxy))
            if proxy is None:
                raise PREFETCH.subprocess.TimeoutExpired(args, 1900)  # a crawl that outlived its own bound
            return PREFETCH.subprocess.CompletedProcess(args, 0, "", "")

        front = "http://127.0.0.1:18430"
        with mock.patch("socket.create_connection"), contextlib.suppress(Exception):
            PREFETCH.github_download(URL, Path("/nonexistent"), environ={"GH_TOKEN": "t"}, run=run)
        self.assertEqual(seen, [(self.ASSET, None), (URL, None), (self.ASSET, front)])

    def test_a_front_that_does_not_answer_is_not_a_route(self) -> None:
        fronts = getattr(PREFETCH, "egress_fronts", lambda environ: None)
        with mock.patch("socket.create_connection", side_effect=ConnectionRefusedError):
            self.assertEqual(fronts({}), [])
        with mock.patch("socket.create_connection"):
            self.assertEqual(fronts({}), ["http://127.0.0.1:18430"])
        self.assertEqual(fronts({"CMUX_CI_EGRESS_FRONT": "off"}), [])


    def test_a_crawling_release_proxy_uses_the_throughput_floor_and_falls_back_to_github(self) -> None:
        seen = []

        def run(args, **kwargs):
            limit = args[args.index("--speed-limit") + 1] if "--speed-limit" in args else None
            speed_time = args[args.index("--speed-time") + 1] if "--speed-time" in args else None
            connect_timeout = args[args.index("--connect-timeout") + 1] if "--connect-timeout" in args else None
            retry = args[args.index("--retry") + 1] if "--retry" in args else None
            seen.append((args[-1], limit, retry, connect_timeout, speed_time))
            raise PREFETCH.subprocess.CalledProcessError(28, args)

        fetched = []
        PREFETCH.curl_download(
            URL,
            Path("/nonexistent"),
            environ={"CMUX_CI_GITHUB_RELEASE_PROXY": "http://127.0.0.1:18765/v1/release-proxy"},
            run=run,
            fetch=lambda u, d, e, r, dl: fetched.append(u),
        )
        self.assertEqual(len(seen), 1)
        self.assertGreaterEqual(int(seen[0][1]), 1 << 20)  # 1 MB/s floor, not 4 KB/s stall
        self.assertEqual(seen[0][2], "0")  # no retry on optional proxy; fail over to GitHub immediately
        self.assertLessEqual(int(seen[0][3]), 5)  # tight connect timeout on optional fleet proxy
        self.assertLessEqual(int(seen[0][4]), 10)  # tight throughput window before falling back to GitHub
        self.assertEqual(fetched, [URL])

    @unittest.skipUnless((ROOT / "Packages/macOS/CmuxNext/app-ffi-pin.json").is_file(), "cmux's tree only")
    def test_the_app_ffi_archive_takes_the_release_proxy_route(self) -> None:
        seen = []
        with mock.patch.object(PREFETCH, "stored_artifact", side_effect=lambda u, c, s, d: seen.append(d) or 1/0):
            with tempfile.TemporaryDirectory() as scratch, self.assertRaises(Exception):
                PREFETCH.prepare_app_ffi(ROOT / "Packages/macOS/CmuxNext", Path(scratch), Path(scratch))
        self.assertEqual(seen, [PREFETCH.curl_download])


class Trickle(http.server.BaseHTTPRequestHandler):
    """A release host that crawls at about 8 KB/s: above curl's 1 KB/s stall floor, so only a time bound ends it."""

    def do_GET(self) -> None:  # noqa: N802
        self.send_response(200)
        self.send_header("Content-Length", str(1 << 30))
        self.end_headers()
        with contextlib.suppress(OSError):
            while True:
                self.wfile.write(b"x" * 4096)
                self.wfile.flush()
                time.sleep(0.5)

    def log_message(self, *args) -> None:
        pass


@unittest.skipUnless(shutil.which("curl"), "needs curl")
class ARealCrawlEndsInsideItsBudget(unittest.TestCase):
    """The last try and the release-proxy try allowed 1800 s each inside the golden compile's 1800 s job, so one
    crawl used up the job and no retry ran. Real curl against a local trickle: every route ends in the budget."""

    BUDGET = 8

    def setUp(self) -> None:
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Trickle)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}"
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def assert_ends_in_budget(self, download) -> None:
        with tempfile.TemporaryDirectory() as scratch, \
                mock.patch.object(PREFETCH, "DOWNLOAD_BUDGET_SECONDS", self.BUDGET):
            started = time.monotonic()
            with self.assertRaises((subprocess.CalledProcessError, subprocess.TimeoutExpired)):
                download(Path(scratch) / "a.zip")
            elapsed = time.monotonic() - started
        self.assertGreater(elapsed, self.BUDGET - 3)  # it did download, slowly, until its bound
        self.assertLess(elapsed, self.BUDGET + 20)  # slack for a loaded runner

    def test_the_release_proxy_try_ends_at_the_budget(self) -> None:
        environ = {"CMUX_CI_GITHUB_RELEASE_PROXY": self.base, "CMUX_CI_EGRESS_FRONT": "off"}
        self.assert_ends_in_budget(lambda destination: PREFETCH.curl_download(
            URL, destination, environ, fetch=lambda url, dest, env, run, deadline: PREFETCH.github_download(
                f"{self.base}/direct.zip", dest, env, run, deadline)))

    def test_the_floor_routes_and_the_last_try_end_at_the_budget(self) -> None:
        floor = ["2" if PREFETCH.FLOOR_CURL_ARGS[i - 1] == "--speed-time" else arg
                 for i, arg in enumerate(PREFETCH.FLOOR_CURL_ARGS)]
        with mock.patch.object(PREFETCH, "FLOOR_CURL_ARGS", floor):
            self.assert_ends_in_budget(lambda destination: PREFETCH.github_download(
                f"{self.base}/direct.zip", destination, {"CMUX_CI_EGRESS_FRONT": "off"}))

    def test_no_try_is_given_more_than_the_budget_or_its_cap(self) -> None:
        self.assertLessEqual(PREFETCH.DOWNLOAD_BUDGET_SECONDS, PREFETCH.JOB_TIMEOUT_SECONDS // 2)
        args, timeout = PREFETCH.bounded_try(PREFETCH.CURL_ARGS + [URL], time.monotonic() + 10_000)
        self.assertEqual(args[args.index("--max-time") + 1], str(PREFETCH.TRY_MAX_SECONDS))
        self.assertEqual(args[args.index("--retry-max-time") + 1], str(PREFETCH.TRY_MAX_SECONDS))
        self.assertLessEqual(timeout, PREFETCH.TRY_MAX_SECONDS + 5)
        with self.assertRaises(subprocess.TimeoutExpired):
            PREFETCH.bounded_try(PREFETCH.CURL_ARGS + [URL], time.monotonic())


class Wave56PrefetchCacheAndProxyCircuitTests(unittest.TestCase):
    def test_stored_artifact_stat_sidecar_skips_rehash_and_fails_closed_on_tamper(self) -> None:
        import hashlib
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "store"
            payload = b"xcframework-zip-bytes"
            checksum = hashlib.sha256(payload).hexdigest()
            downloads = []

            def fake_download(url: str, partial: Path) -> None:
                downloads.append(url)
                partial.write_bytes(payload)

            blob = PREFETCH.stored_artifact(URL, checksum, store, download=fake_download)
            self.assertEqual(downloads, [URL])
            self.assertTrue(PREFETCH._verified_stat_path(blob).is_file())

            # Warm hit uses verified .stat sidecar without re-hashing the blob.
            with mock.patch.object(PREFETCH, "sha256", side_effect=AssertionError("must not rehash verified blob")):
                blob2 = PREFETCH.stored_artifact(URL, checksum, store, download=fake_download)
            self.assertEqual(blob2, blob)
            self.assertEqual(downloads, [URL])

            # Mutating the blob on disk invalidates the .stat sidecar and triggers re-download.
            blob.write_bytes(b"corrupted-different-size")
            blob3 = PREFETCH.stored_artifact(URL, checksum, store, download=fake_download)
            self.assertEqual(blob3.read_bytes(), payload)
            self.assertEqual(downloads, [URL, URL])

    def test_release_tag_cache_coalesces_assets_and_proxy_circuit_skips_dead_proxy(self) -> None:
        tag_calls = []
        assets_json = PREFETCH.json.dumps({
            "assets": [
                {"name": "Sentry-Dynamic.xcframework.zip", "url": "https://api.github.com/repos/getsentry/sentry-cocoa/releases/assets/10"},
                {"name": "Sentry.xcframework.zip", "url": "https://api.github.com/repos/getsentry/sentry-cocoa/releases/assets/11"},
            ]
        })

        def fake_api(args, **kwargs):
            tag_calls.append(args[-1])
            return PREFETCH.subprocess.CompletedProcess(args, 0, assets_json, "")

        release_cache: dict = {}
        release_lock = threading.Lock()
        u1 = "https://github.com/getsentry/sentry-cocoa/releases/download/9.28.0/Sentry-Dynamic.xcframework.zip"
        u2 = "https://github.com/getsentry/sentry-cocoa/releases/download/9.28.0/Sentry.xcframework.zip"
        a1 = PREFETCH.github_release_asset_url(u1, "tok", run=fake_api, release_cache=release_cache, release_lock=release_lock)
        a2 = PREFETCH.github_release_asset_url(u2, "tok", run=fake_api, release_cache=release_cache, release_lock=release_lock)
        self.assertEqual(a1, "https://api.github.com/repos/getsentry/sentry-cocoa/releases/assets/10")
        self.assertEqual(a2, "https://api.github.com/repos/getsentry/sentry-cocoa/releases/assets/11")
        self.assertEqual(len(tag_calls), 1)

        # Proxy circuit breaker skips a failing controller proxy on subsequent calls in the same batch.
        proxy_calls = []
        fetched = []
        failed_proxies: set[str] = set()
        proxy_lock = threading.Lock()

        def failing_proxy_run(args, **kwargs):
            proxy_calls.append(args[-1])
            raise PREFETCH.subprocess.CalledProcessError(28, args)

        env = {"CMUX_CI_GITHUB_RELEASE_PROXY": "http://127.0.0.1:18765/v1/github-release"}
        for u in (u1, u2):
            PREFETCH.curl_download(
                u,
                Path("/nonexistent"),
                environ=env,
                run=failing_proxy_run,
                fetch=lambda url, _d, _e, _r, _dl: fetched.append(url),
                failed_proxies=failed_proxies,
                proxy_lock=proxy_lock,
            )
        self.assertEqual(len(proxy_calls), 1)
        self.assertEqual(fetched, [u1, u2])




def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_SWIFTPM_DOWNLOAD_FLOOR_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    ctx = _mp.get_context("fork")
    with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
