#!/usr/bin/env python3
"""Exercise the NIGHTLY download used by scripts/perf-bench/fetch_browsers.py."""
import os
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
