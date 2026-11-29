""".github/actions/fleet-client/fleet_client_fetch.py is the one fleet client fetch: no curl, a loud error, exit 7 for no route.

The guard half refuses a new copy: 13 workflows and scripts fetched the controller's manifest with `curl` plus an inline
Python heredoc, and on an image without curl (cmux#66610) the step failed, or soft-failed into a slow fallback with
nothing in the log to say why.
"""
from __future__ import annotations

import hashlib
import http.server
import json
import re
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / ".github/actions/fleet-client/fleet_client_fetch.py"
# Readers that may name the client endpoints: the helper, and fleet-test-products.py (urllib, its own manifest use).
ALLOWED = {".github/actions/fleet-client/fleet_client_fetch.py", "scripts/ci/fleet-test-products.py"}


def serve(files: dict[str, bytes], manifest: dict | None = None):
    manifest = manifest or {"files": {n: hashlib.sha256(d).hexdigest() for n, d in files.items()}}

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            if self.path == "/v1/client/manifest":
                body = json.dumps(manifest).encode()
            elif self.path.startswith("/v1/client/files/") and self.path.rsplit("/", 1)[1] in files:
                body = files[self.path.rsplit("/", 1)[1]]
            else:
                self.send_error(404)
                return
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"http://127.0.0.1:{srv.server_address[1]}"


def closed_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def run(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, "-I", str(HELPER), *args], capture_output=True, text=True, timeout=60)


class Fetch(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())

    def test_fetches_and_checks_every_file(self):
        srv, url = serve({"ci-client.py": b"print('hi')\n", "fleet_client.py": b"X = 1\n"})
        try:
            r = run("fetch", str(self.tmp / "c"), url)
        finally:
            srv.shutdown()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.tmp / "c/fleet_client.py").read_bytes(), b"X = 1\n")
        self.assertTrue((self.tmp / "c/manifest.json").is_file())

    def test_sha_mismatch_is_a_loud_failure(self):
        srv, url = serve({"ci-client.py": b"a"}, {"files": {"ci-client.py": "0" * 64}})
        try:
            r = run("fetch", str(self.tmp / "c"), url)
        finally:
            srv.shutdown()
        self.assertEqual(r.returncode, 1)
        self.assertIn("::error title=fleet client::", r.stderr)
        self.assertIn("sha256 mismatch", r.stderr)

    def test_no_route_is_exit_7_and_keeps_the_address_out(self):
        url = f"http://127.0.0.1:{closed_port()}"
        r = run("fetch", str(self.tmp / "c"), url, "--tries", "2", "--sleep", "0")
        self.assertEqual(r.returncode, 7, r.stderr)
        self.assertIn("no route to the controller", r.stderr)
        self.assertNotIn("127.0.0.1", r.stderr)

    def test_probe(self):
        srv, url = serve({"ci-client.py": b"a"})
        try:
            self.assertEqual(run("probe", url).returncode, 0)
        finally:
            srv.shutdown()
        self.assertEqual(run("probe", f"http://127.0.0.1:{closed_port()}", "--sleep", "0", "--quiet").returncode, 7)


class NoCopies(unittest.TestCase):
    def test_no_curl_or_inline_copy_of_the_fetch(self):
        out = subprocess.run(["git", "ls-files", ".github", "scripts"], cwd=ROOT, capture_output=True, text=True).stdout
        bad = []
        for rel in out.split():
            if rel in ALLOWED or not rel.endswith((".yml", ".yaml", ".sh", ".py")):
                continue
            text = (ROOT / rel).read_text(errors="replace")
            for n, line in enumerate(text.splitlines(), 1):
                if re.search(r"v1/client/(manifest|files/)", line) and not line.lstrip().startswith("#"):
                    bad.append(f"{rel}:{n}: {line.strip()[:120]}")
        self.assertEqual(bad, [], "fetch the fleet client with .github/actions/fleet-client/fleet_client_fetch.py, not curl or a copy")


class ActionIsSelfContained(unittest.TestCase):
    def test_fleet_client_action_runs_only_files_in_its_own_folder(self):
        # Ten workflows check out only .github/actions/fleet-client (sparse); when the action ran
        # $GITHUB_ACTION_PATH/../../../scripts/ci/fleet_client_fetch.py (cmux#66719) every one of them failed with
        # "can't open file" (chief-evals run 46234488010). The fetch lives beside action.yml so that checkout is enough.
        text = (ROOT / ".github/actions/fleet-client/action.yml").read_text()
        escapes = [ln.strip() for ln in text.splitlines()
                   if re.search(r"(GITHUB_ACTION_PATH|github\.action_path *\}\})/\.\.", ln) and not ln.lstrip().startswith("#")]
        self.assertEqual(escapes, [], "the fleet-client action must not read outside its folder: sparse checkouts lack it")
        self.assertTrue(HELPER.is_file())


if __name__ == "__main__":
    unittest.main()
