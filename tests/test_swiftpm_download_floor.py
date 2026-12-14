#!/usr/bin/env python3
"""A GitHub download that crawls ends at a throughput floor and the next route is tried.

On 2026-12-14 (run 49372187640): the golden Release compile pulled the 49 MB CCmuxAppFFI zip through
api.github.com above curl's 1 KB/s stall floor for 1800 s and timed out. Each GitHub route now ends under
1 MB/s for 30 s (or on a connect timeout), then the next: the authenticated API, anonymous github.com, the same
two through the host's egress front when it answers, and a last try with the stall bound alone.
"""
from __future__ import annotations

import contextlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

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

    @unittest.skipUnless((ROOT / "Packages/macOS/CmuxNext/app-ffi-pin.json").is_file(), "cmux's tree only")
    def test_the_app_ffi_archive_takes_the_release_proxy_route(self) -> None:
        seen = []
        with mock.patch.object(PREFETCH, "stored_artifact", side_effect=lambda u, c, s, d: seen.append(d) or 1/0):
            with tempfile.TemporaryDirectory() as scratch, self.assertRaises(Exception):
                PREFETCH.prepare_app_ffi(ROOT / "Packages/macOS/CmuxNext", Path(scratch), Path(scratch))
        self.assertEqual(seen, [PREFETCH.curl_download])


if __name__ == "__main__":
    unittest.main()
