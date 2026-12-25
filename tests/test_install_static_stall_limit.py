#!/usr/bin/env python3
"""A download of the install script that brings nothing does not hang: it stops, says so and is tried again.

On 2026-12-25 the line in Add Device stood still for four minutes on a new Linux computer, inside the installer. Its
curl calls had no limit for a connection that is open and silent. The real curl runs here against a local server; only
the 30 s of the limit and the waits between the tries are shortened."""
import hashlib
import os
import re
import shutil
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

COPY = Path(__file__).resolve().parents[1] / "web/public/tui/install-static/e97619bbbd1f6891385612e48bc8a21640a353c46332443cd6c290533f598a31.sh"
BODY = b"x" * 4096


class Silent(BaseHTTPRequestHandler):
    """Answers the first `stalls` requests with half the file and then nothing, the rest whole."""

    def do_GET(self) -> None:
        self.server.asked += 1
        self.send_response(200)
        self.send_header("content-length", str(len(BODY)))
        self.end_headers()
        if self.server.asked <= self.server.stalls:
            self.wfile.write(BODY[:2048])
            self.wfile.flush()
            self.server.over.wait(60)
            return
        self.wfile.write(BODY)

    def log_message(self, *args) -> None:
        pass


class StallLimit(unittest.TestCase):
    def fetch(self, stalls: int, seconds: int = 20) -> tuple[subprocess.CompletedProcess, bytes]:
        server = ThreadingHTTPServer(("127.0.0.1", 0), Silent)
        server.daemon_threads, server.asked, server.stalls, server.over = True, 0, stalls, threading.Event()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        # The script takes https only, the test server speaks http; 30 s of silence become 2.
        (root / "curl").write_text(f"""#!/bin/bash
args=() last=
for a in "$@"; do
  case "$a" in --proto|--proto-redir|--tlsv1.2|=https) last="$a"; continue ;; esac
  [ "$last" = --speed-time ] && a=2
  args+=("$a") last="$a"
done
exec {shutil.which('curl')} "${{args[@]}}"
""")
        (root / "sleep").write_text("#!/bin/sh\nexit 0\n")
        for tool in ("curl", "sleep"):
            (root / tool).chmod(0o755)
        text = COPY.read_text()
        functions = "\n".join(re.search(rf"^{name}\(\) \{{.*?(?:^\}}| \}})$", text, re.M | re.S)[0] for name in ("clr_size", "clr_curl"))
        try:
            return subprocess.run(
                ["sh", "-c", f"{functions}\nclr_curl http://127.0.0.1:{server.server_port}/cmux {root}/out 8192"], capture_output=True,
                text=True, timeout=seconds, env={"PATH": f"{root}:{os.environ['PATH']}"}), (root / "out").read_bytes()
        except subprocess.TimeoutExpired:
            self.fail(f"the download still hangs after {seconds} s")
        finally:
            server.over.set()
            server.shutdown()

    def test_a_silent_download_is_tried_again(self) -> None:
        done, got = self.fetch(stalls=1)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(got, BODY)
        self.assertIn("the network dropped http://127.0.0.1", done.stderr)
        self.assertIn("retrying in 2 s", done.stderr)

    def test_one_that_stays_silent_ends(self) -> None:
        self.assertEqual(self.fetch(stalls=9, seconds=60)[0].returncode, 28)

    def test_every_download_has_a_limit(self) -> None:
        calls = re.findall(r"^[^#\n]*\bcurl --proto (?:[^\n]*\\\n)*[^\n]*", COPY.read_text(), re.M)
        self.assertTrue(calls)
        self.assertEqual([c for c in calls if "--speed-time" not in c and "--max-time" not in c], [])

    def test_the_copy_is_named_by_its_sha256(self) -> None:
        self.assertEqual(hashlib.sha256(COPY.read_bytes()).hexdigest(), COPY.stem)


if __name__ == "__main__":
    unittest.main()
