#!/usr/bin/env python3
"""Exercise the NIGHTLY download used by scripts/perf-bench/fetch_browsers.py."""
from contextlib import redirect_stderr, redirect_stdout
import io
import os
import plistlib
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import fetch_browsers as fb  # noqa: E402


class NightlyBuild(unittest.TestCase):
    def test_build_bypasses_feed_and_default_tracks_latest(self):
        prefix = "https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-"
        with patch.object(fb, "get", return_value=f'<enclosure url="{prefix}456.dmg"/>'.encode()) as feed:
            self.assertEqual(fb.source("cmux-nightly", "123"), ("123", prefix + "123.dmg"))
            for bad in ("", "../latest", "１２３", "12.3"):
                with self.assertRaises(ValueError):
                    fb.source("cmux-nightly", bad)
            feed.assert_not_called()
            self.assertEqual(fb.source("cmux-nightly"), ("456", prefix + "456.dmg"))

    def test_cached_bundle_must_match_requested_build(self):
        with tempfile.TemporaryDirectory() as cache, patch.object(fb, "runs_here", return_value=True):
            bundle = Path(cache) / "cmux-nightly/123/App.app"
            (bundle / "Contents").mkdir(parents=True)
            info = bundle / "Contents/Info.plist"
            for actual in ("123", "456"):
                info.write_bytes(plistlib.dumps({"CFBundleVersion": actual}))
                out, err = io.StringIO(), io.StringIO()
                args = ["fetch_browsers.py", "--cache", cache, "--nightly-build=123", "cmux-nightly"]
                with patch.object(sys, "argv", args), redirect_stdout(out), redirect_stderr(err):
                    fb.main()
                if actual == "123":
                    self.assertEqual(out.getvalue().strip(), f"cmux-nightly={bundle}")
                else:
                    self.assertEqual(out.getvalue(), "")
                    self.assertIn("requested NIGHTLY 123, found 456", err.getvalue())

    def test_probes_pass_the_build_and_stop_when_it_is_unavailable(self):
        scripts = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as root:
            # Run the wrappers in an empty workspace. The fake fetcher has only a rival.
            for name, body in (("git", "pwd"), ("python3", 'echo "$@" >> calls; echo zed=/Zed.app')):
                tool = Path(root) / name
                tool.write_text("#!/bin/sh\n" + body + "\n")
                tool.chmod(0o755)
            for probe, extra in (("rivals", ["apps=cmux,zed"]), ("idle-renderer-born", [])):
                calls = Path(root) / "calls"
                calls.write_text("")
                result = subprocess.run(["bash", scripts / "measure" / (probe + ".sh"), "build=123", *extra],
                                        env=dict(os.environ, PATH=root + os.pathsep + os.environ["PATH"]),
                                        cwd=root, capture_output=True, text=True, timeout=15)
                self.assertNotEqual(result.returncode, 0)
                call, = calls.read_text().splitlines()
                self.assertIn("--nightly-build=123", call.split())
                self.assertIn("cmux-nightly", call.split())
                self.assertIn("NIGHTLY", result.stderr)


class NightlyDownload(unittest.TestCase):
    def test_resume_after_partial_response(self):
        data = b"PK\x03\x04" + b"x" * 4096
        ranges = []

        class Interrupted(BaseHTTPRequestHandler):
            def do_GET(self):
                ranges.append(self.headers.get("Range"))
                if ranges[-1] == "bytes=1024-":
                    self.send_response(206)
                    self.send_header("Content-Range", f"bytes 1024-{len(data) - 1}/{len(data)}")
                    body = data[1024:]
                else:
                    self.send_response(200)
                    body = data
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body[:1024] if len(ranges) == 1 else body)

        with HTTPServer(("127.0.0.1", 0), Interrupted) as server, tempfile.TemporaryDirectory() as dest:
            thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
            thread.start()
            try:
                with patch.dict(os.environ, no_proxy="127.0.0.1", NO_PROXY="127.0.0.1"), \
                        patch.object(fb, "install_zip") as install, patch.object(fb.time, "sleep"):
                    install.side_effect = lambda name, archive, dest, work: self.assertEqual(Path(archive).read_bytes(), data)
                    fb.install("cmux-nightly", f"http://127.0.0.1:{server.server_port}/nightly.dmg", dest)
                    install.assert_called_once()
            finally:
                server.shutdown()
                thread.join()
        self.assertEqual(ranges, [None, "bytes=1024-"])

    def test_persistent_stall_stops_before_install(self):
        with tempfile.TemporaryDirectory() as dest, patch.object(fb.time, "sleep") as delay, \
                patch.object(fb.subprocess, "run", side_effect=subprocess.TimeoutExpired("curl", 295)) as run:
            with self.assertRaises(subprocess.TimeoutExpired):
                fb.install("cmux-nightly", "https://example.invalid/build.dmg", dest)
            self.assertEqual(run.call_count, 6)
            self.assertEqual(delay.call_count, 5)
            self.assertLessEqual(sum(c.kwargs["timeout"] for c in run.call_args_list)
                                 + sum(c.args[0] for c in delay.call_args_list), 1800)
            args = run.call_args.args[0]
            self.assertIn("--speed-limit", args)
            self.assertIn("--speed-time", args)


if __name__ == "__main__":
    unittest.main()
