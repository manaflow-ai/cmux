#!/usr/bin/env python3
"""A release download that stalls mid-transfer fails fast and retries; it never holds the job.

On 2026-12-14 the nightly golden Release compile (cmux run 49372187640, job 151947739087) failed with
"could not prepare app FFI cache: Command '['curl', ... releases/assets/881057283']' timed out after 1800
seconds": one stalled release-asset download used the whole 30-minute process timeout and nothing else ran.

Real curl against a local server that sends a few bytes and then stalls. The download runs in a child process
under a short process timeout (INJECTED_TIMEOUT), standing in for the job's: the old code's curl
(--max-time 1800, a 1 KB/s floor held for 120 s, four retries) is still waiting when it fires; the fixed code's
stall detection ends the stalled try, the retry downloads, or every try ends inside the download budget.
"""
from __future__ import annotations

import http.server
import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts" / "ci"
BODY = b"z" * (256 << 10)
# The stand-in for the job's process timeout: well under the old code's 120 s stall window and 1800 s try.
INJECTED_TIMEOUT = 75
# The download budget and stall window the child runs with (the script reads them from its environment).
CHILD_ENV = {"CMUX_SWIFTPM_DOWNLOAD_BUDGET_SECONDS": "12", "CMUX_SWIFTPM_DOWNLOAD_FLOOR_SECONDS": "2",
             "CMUX_CI_EGRESS_FRONT": "off", "GH_TOKEN": "", "GITHUB_TOKEN": "",
             "CMUX_CI_GITHUB_RELEASE_PROXY": ""}

CHILD = textwrap.dedent("""
    import sys, time
    sys.path.insert(0, sys.argv[1])
    import swiftpm_prefetch_binary_artifacts as P
    from pathlib import Path
    started = time.monotonic()
    try:
        P.curl_download(sys.argv[2], Path(sys.argv[3]))
        print("downloaded", round(time.monotonic() - started, 1), flush=True)
    except Exception as error:
        print("failed", type(error).__name__, round(time.monotonic() - started, 1), flush=True)
""")


def stalling_handler(stall_first: int):
    """A release host whose first `stall_first` responses send 1 KB and then nothing; later ones send the body."""
    state = {"served": 0}
    lock = threading.Lock()

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:  # noqa: N802
            with lock:
                state["served"] += 1
                stall = state["served"] <= stall_first
            self.send_response(200)
            self.send_header("Content-Length", str(len(BODY)))
            self.end_headers()
            try:
                if not stall:
                    self.wfile.write(BODY)
                    return
                self.wfile.write(BODY[:1024])
                self.wfile.flush()
                time.sleep(INJECTED_TIMEOUT + 30)  # the stall: the connection stays open, no byte comes
            except OSError:
                pass

        def log_message(self, *args) -> None:
            pass

    return Handler, state


@unittest.skipUnless(shutil.which("curl"), "needs curl")
class AStalledDownloadFailsFastAndRetries(unittest.TestCase):
    def serve(self, stall_first: int) -> tuple[str, dict]:
        handler, state = stalling_handler(stall_first)
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_address[1]}/asset.zip", state

    def download(self, url: str) -> tuple[str, float, Path]:
        scratch = Path(tempfile.mkdtemp(prefix="stall-"))
        self.addCleanup(shutil.rmtree, scratch, True)
        destination = scratch / "asset.zip"
        started = time.monotonic()
        try:
            done = subprocess.run([sys.executable, "-I", "-c", CHILD, str(SCRIPTS), url, str(destination)],
                                  env={**os.environ, **CHILD_ENV}, capture_output=True, text=True,
                                  timeout=INJECTED_TIMEOUT, start_new_session=True)
        except subprocess.TimeoutExpired:
            self.fail(f"the stalled download still held the process at the {INJECTED_TIMEOUT} s timeout "
                      "(run 49372187640: timed out after 1800 seconds)")
        verdict = [line for line in done.stdout.splitlines() if line.startswith(("downloaded", "failed"))]
        return (verdict[-1] if verdict else "") + "\n" + done.stdout[-600:] + done.stderr[-400:], \
            time.monotonic() - started, destination

    def test_a_stall_then_a_good_response_retries_and_downloads(self) -> None:
        url, state = self.serve(stall_first=1)
        out, elapsed, destination = self.download(url)
        self.assertTrue(out.startswith("downloaded"), out)
        self.assertEqual(destination.read_bytes(), BODY)
        self.assertGreaterEqual(state["served"], 2)  # the stalled try ended and a retry ran
        self.assertLess(elapsed, 30, out)

    def test_a_server_that_always_stalls_fails_inside_the_budget(self) -> None:
        url, _ = self.serve(stall_first=10_000)
        out, elapsed, _ = self.download(url)
        self.assertTrue(out.startswith("failed"), out)
        self.assertLess(elapsed, int(CHILD_ENV["CMUX_SWIFTPM_DOWNLOAD_BUDGET_SECONDS"]) + 25, out)


if __name__ == "__main__":
    unittest.main()
