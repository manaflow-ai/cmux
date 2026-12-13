"""scripts/ci/fleet_client_fetch.py is the one fleet client fetch: no curl, a loud error, exit 7 for no route.

The guard half refuses a new copy: 13 workflows and scripts fetched the controller's manifest with `curl` plus an inline
Python heredoc, and on an image without curl (cmux#66610) the step failed, or soft-failed into a slow fallback with
nothing in the log to say why.
"""
from __future__ import annotations

import hashlib
import http.server
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/ci/fleet_client_fetch.py"
# Readers that may name the client endpoints: the helper, and fleet-test-products.py (urllib, its own manifest use).
ALLOWED = {"scripts/ci/fleet_client_fetch.py", "scripts/ci/fleet-test-products.py"}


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


# A job with `id-token: write` has these: the helper would then try the real public route. Tests set their own.
REACH_ENV = ("ACTIONS_ID_TOKEN_REQUEST_URL", "ACTIONS_ID_TOKEN_REQUEST_TOKEN", "CMUX_CI_REACH", "CMUX_CI_PUBLIC_URL")


def run(*args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
    base = {k: v for k, v in os.environ.items() if k not in REACH_ENV}
    return subprocess.run([sys.executable, "-I", str(HELPER), *args], capture_output=True, text=True, timeout=60,
                          env={**base, **(env or {})})


def serve_public(files: dict[str, bytes], unrouted: tuple[str, ...] = ()):
    """The controller's public route (RFD 0253): POST {"op":"call",...} with the run's OIDC token, which this
    server mints at GET /token for the runner secret, audience cmux-fleet-client."""
    manifest = {"files": {n: hashlib.sha256(d).hexdigest() for n, d in files.items()}}
    seen: list[dict] = []

    class H(http.server.BaseHTTPRequestHandler):
        def _send(self, code: int, body: bytes):
            self.send_response(code)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):  # noqa: N802
            if (self.path.startswith("/token?") and "audience=cmux-fleet-client" in self.path
                    and self.headers.get("Authorization") == "bearer runner-secret"):
                self._send(200, b'{"value":"oidc"}')
            else:
                self._send(401, b"no")

        def do_POST(self):  # noqa: N802
            envelope = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            seen.append(envelope)
            path = envelope.get("path", "")
            if self.path != "/github/ci" or self.headers.get("Authorization") != "Bearer oidc":
                self._send(401, b"unauthorized")
            elif envelope.get("op") != "call" or envelope.get("method") != "GET":
                self._send(400, b"bad op")
            elif path in unrouted:
                self._send(404, json.dumps({"error": "not on the public route: " + path}).encode())
            elif path == "/v1/client/manifest":
                self._send(200, json.dumps(manifest).encode())
            elif path.startswith("/v1/client/files/") and path.rsplit("/", 1)[1] in files:
                self._send(200, files[path.rsplit("/", 1)[1]])
            else:
                self._send(404, b"no such file")

        def log_message(self, *a):
            pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{srv.server_address[1]}"
    env = {"ACTIONS_ID_TOKEN_REQUEST_URL": base + "/token?api-version=2.0",
           "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "runner-secret", "CMUX_CI_PUBLIC_URL": base + "/github/ci"}
    return srv, env, seen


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

    def test_live_build_fetches_with_an_empty_worker_home(self):
        client = b"""import os, pathlib, sys
assert sys.argv[1:3] == ['artifact', 'exact-build']
assert os.environ['CMUX_CI_CONTROLLER'].startswith('http://127.0.0.1:')
pathlib.Path(sys.argv[3]).write_bytes(b'exact-build archive')
"""
        with tempfile.TemporaryDirectory() as home:
            srv, url = serve({"ci-client.py": client})
            dest = Path(home) / "app.zip"
            try:
                env = git_fixture_env.fixture_env({
                    "HOME": home, "PATH": "/usr/bin:/bin", "CMUX_CI_STEP_KEY": "isolated",
                    "CMUX_CI_CONTROLLER": url,
                })
                script = "import sys; sys.path.insert(0, sys.argv[1]); from live_build import fetch_build; fetch_build('exact-build', sys.argv[2])"
                result = subprocess.run(
                    [sys.executable, "-I", "-c", script, str(ROOT / "scripts/cmux-next"), str(dest)],
                    env=env, capture_output=True, text=True, timeout=60,
                )
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(dest.read_bytes(), b"exact-build archive")
            finally:
                srv.shutdown()
                srv.server_close()

    def test_no_route_is_exit_7_and_keeps_the_address_out(self):
        url = f"http://127.0.0.1:{closed_port()}"
        r = run("fetch", str(self.tmp / "c"), url, "--tries", "2", "--sleep", "0")
        self.assertEqual(r.returncode, 7, r.stderr)
        self.assertIn("no route to the controller", r.stderr)
        self.assertNotIn("127.0.0.1", r.stderr)

    def test_no_route_names_the_controller_when_the_runner_is_on_the_tailnet(self):
        # 12-01 01:35-02:14Z: every fleet Mac (on the tailnet) failed "this runner is not on the tailnet" while the
        # controller was the one down. A runner whose route to the controller leaves from a 100.64/10 address blames it.
        sys.path.insert(0, str(HELPER.parent))
        try:
            import fleet_client_fetch as f
        finally:
            sys.path.pop(0)
        url = f"http://127.0.0.1:{closed_port()}"
        msgs: list[str] = []
        orig_err, orig_on = f._error, f.runner_on_tailnet
        f._error = lambda m, q=False: msgs.append(m)
        try:
            f.runner_on_tailnet = lambda c: True
            self.assertEqual(f.run(1, False, "client fetch", lambda: f._get(url + "/v1/client/manifest", 2), 0, url), 8)
            self.assertIn("controller did not answer", msgs[-1])
            self.assertNotIn("not on the tailnet", msgs[-1])
            f.runner_on_tailnet = lambda c: False
            f.run(1, False, "client fetch", lambda: f._get(url + "/v1/client/manifest", 2), 0, url)
            self.assertIn("this runner is not on the tailnet", msgs[-1])
        finally:
            f._error, f.runner_on_tailnet = orig_err, orig_on
        # Loopback is no tailnet address, so a local closed port reads as off the tailnet.
        self.assertFalse(f.runner_on_tailnet(url))

    def test_probe(self):
        srv, url = serve({"ci-client.py": b"a"})
        try:
            self.assertEqual(run("probe", url).returncode, 0)
        finally:
            srv.shutdown()
        self.assertEqual(run("probe", f"http://127.0.0.1:{closed_port()}", "--sleep", "0", "--quiet").returncode, 7)


class ActionFailsFastWithNoRoute(unittest.TestCase):
    """The action probes the controller (5 s, 2 tries) before the fetch. A fleet mini's runner 12 on mac-gateway has no route:
    the fetch alone took ~105 s to say so (3 tries of a 30 s timeout plus sleeps) and the job ~3.5 min (job
    46559667654), so a no-route runner now exits 7 in seconds and the head is rerun elsewhere."""

    def _run_action(self, controller: str) -> tuple[subprocess.CompletedProcess, float]:
        import time

        import yaml

        steps = yaml.safe_load((ROOT / ACTION / "action.yml").read_text())["runs"]["steps"]
        script = next(s["run"] for s in steps if s.get("name") == "Fetch the fleet client")
        tmp = Path(tempfile.mkdtemp())
        env = git_fixture_env.fixture_env({
            "PATH": "/usr/bin:/bin:/usr/local/bin", "CONTROLLER": controller, "RUNNER_TEMP": str(tmp),
            "GITHUB_ACTION_PATH": str(ROOT / ACTION), "GITHUB_ENV": str(tmp / "env"), "RUNNER_NAME": "test-runner",
            "HOME": str(tmp)})
        t0 = time.monotonic()
        r = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=120)
        return r, time.monotonic() - t0

    def test_no_route_exits_7_in_seconds(self):
        r, took = self._run_action(f"http://127.0.0.1:{closed_port()}")
        self.assertEqual(r.returncode, 7, r.stdout + r.stderr)
        self.assertIn("has no route to the controller (probe", r.stdout)
        self.assertNotIn("127.0.0.1", r.stdout + r.stderr)
        self.assertLess(took, 15)

    def test_a_reachable_controller_goes_on_to_the_fetch(self):
        srv, url = serve({"ci-client.py": b"import sys\nsys.exit(0)\n"})
        try:
            r, _ = self._run_action(url)
        finally:
            srv.shutdown()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


class PublicReach(unittest.TestCase):
    """RFD 0253: a runner off the tailnet reads the client through the controller's public route by its OIDC token."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.files = {"ci-client.py": b"print('hi')\n", "fleet_client.py": b"X = 1\n"}

    def test_public_reach_fetches_every_file_through_the_route(self):
        srv, env, seen = serve_public(self.files)
        try:
            r = run("fetch", str(self.tmp / "c"), "", "--reach", "public", env=env)
        finally:
            srv.shutdown()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.tmp / "c/fleet_client.py").read_bytes(), b"X = 1\n")
        self.assertEqual({e["path"] for e in seen},
                         {"/v1/client/manifest", "/v1/client/files/ci-client.py", "/v1/client/files/fleet_client.py"})

    def test_auto_takes_the_public_route_when_the_tailnet_gives_no_route(self):
        srv, env, _ = serve_public(self.files)
        dead = f"http://127.0.0.1:{closed_port()}"
        try:
            probe = run("probe", dead, "--sleep", "0", env=env)
            fetch = run("fetch", str(self.tmp / "c"), dead, "--sleep", "0", env=env)
        finally:
            srv.shutdown()
        self.assertEqual((probe.returncode, probe.stdout.strip()), (0, "reach=public"), probe.stderr)
        self.assertNotIn("::error", probe.stderr, "a public answer is no tailnet error")
        self.assertEqual(fetch.returncode, 0, fetch.stderr)
        self.assertTrue((self.tmp / "c/ci-client.py").is_file())

    def test_a_tailnet_answer_is_reach_yes_and_never_mints_a_token(self):
        srv, url = serve({"ci-client.py": b"a"})
        pub, env, seen = serve_public(self.files)
        try:
            r = run("probe", url, env=env)
        finally:
            srv.shutdown()
            pub.shutdown()
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "reach=yes"))
        self.assertEqual(seen, [])

    def test_tailnet_reach_never_goes_public(self):
        pub, env, seen = serve_public(self.files)
        try:
            r = run("probe", f"http://127.0.0.1:{closed_port()}", "--reach", "tailnet", "--sleep", "0", env=env)
        finally:
            pub.shutdown()
        self.assertEqual((r.returncode, r.stdout.strip()), (7, "reach=no"))
        self.assertEqual(seen, [])

    def test_neither_route_is_exit_7_naming_both(self):
        env = {"ACTIONS_ID_TOKEN_REQUEST_URL": f"http://127.0.0.1:{closed_port()}/token",
               "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "runner-secret",
               "CMUX_CI_PUBLIC_URL": f"http://127.0.0.1:{closed_port()}/github/ci"}
        r = run("probe", f"http://127.0.0.1:{closed_port()}", "--sleep", "0", env=env)
        self.assertEqual((r.returncode, r.stdout.strip()), (7, "reach=no"), r.stderr)
        self.assertIn("no route to the controller", r.stderr)
        self.assertIn("public route", r.stderr)
        self.assertNotIn("127.0.0.1", r.stderr)

    def test_public_reach_without_id_token_permission_says_so(self):
        r = run("probe", "", "--reach", "public", "--sleep", "0")
        self.assertEqual(r.returncode, 7)
        self.assertIn("id-token: write", r.stderr)

    def test_an_unrouted_path_fails_loudly(self):
        srv, env, _ = serve_public(self.files, unrouted=("/v1/client/files/fleet_client.py",))
        try:
            r = run("fetch", str(self.tmp / "c"), "", "--reach", "public", "--sleep", "0", env=env)
        finally:
            srv.shutdown()
        self.assertEqual(r.returncode, 1)
        self.assertIn("not on the public route", r.stderr)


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
        self.assertEqual(bad, [], "fetch the fleet client with scripts/ci/fleet_client_fetch.py, not curl or a copy")


ACTION = ".github/actions/fleet-client"


def _checkout_has(spec, cone: bool, rel: str) -> bool:
    """Whether a sparse-checkout spec (as actions/checkout takes it) brings `rel` into the tree."""
    if spec is None:
        return True
    for line in str(spec).split():
        pat = line.strip().strip("/")
        if not pat or pat.startswith("!"):
            continue
        if rel == pat or rel.startswith(pat + "/"):
            return True
        if cone and "/" in rel and rel.rsplit("/", 1)[0] == pat:
            return True
    return False


class SparseCheckoutsCarryTheFetch(unittest.TestCase):
    """The action runs ../../../scripts/ci/fleet_client_fetch.py from the checkout that holds it. #66719 moved the fetch
    there while 11 jobs still checked out only the action folder: every one failed in 45 ms with "can't open file"
    (Cloud MVP readback run 46233948824)."""

    def test_every_checkout_of_the_action_also_has_the_fetch_script(self):
        import yaml

        bad = []
        for wf in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            jobs = (yaml.safe_load(wf.read_text()) or {}).get("jobs") or {}
            for name, job in jobs.items():
                steps = job.get("steps") or []
                for i, step in enumerate(steps):
                    uses = str(step.get("uses", ""))
                    if not uses.startswith("./") or not uses.rstrip("/").endswith(ACTION):
                        continue
                    prefix = uses[2:-len(ACTION)].strip("/")
                    checkouts = [s for s in steps[:i] if str(s.get("uses", "")).startswith("actions/checkout")
                                 and str((s.get("with") or {}).get("path", "")).strip("/") == prefix]
                    if not checkouts:
                        continue
                    w = checkouts[-1].get("with") or {}
                    cone = str(w.get("sparse-checkout-cone-mode", True)).lower() != "false"
                    if not _checkout_has(w.get("sparse-checkout"), cone, "scripts/ci/fleet_client_fetch.py"):
                        bad.append(f"{wf.relative_to(ROOT)} job {name}")
        self.assertEqual(bad, [], "add scripts/ci/fleet_client_fetch.py to the sparse checkout that holds the action")

    def test_the_spec_reader(self):
        self.assertFalse(_checkout_has(".github/actions/fleet-client", True, "scripts/ci/fleet_client_fetch.py"))
        self.assertTrue(_checkout_has(None, True, "scripts/ci/fleet_client_fetch.py"))
        self.assertTrue(_checkout_has("a\nscripts/ci/fleet_client_fetch.py\n", False, "scripts/ci/fleet_client_fetch.py"))
        self.assertTrue(_checkout_has("/scripts/ci/fleet_client_fetch.py", False, "scripts/ci/fleet_client_fetch.py"))
        self.assertTrue(_checkout_has("scripts/ci", True, "scripts/ci/fleet_client_fetch.py"))


class ControllerClientWrappersCarrySiblingImports(unittest.TestCase):
    """A fetched ci-client.py imports fleet_client.py beside it, including in Python isolated mode.

    The packed controller-slot jobs use ``python3 -I`` so the runner's environment cannot leak into the client. A
    wrapper that invokes the fetched script by path without restoring its directory then fails before submitting any
    fleet work (``ModuleNotFoundError: No module named 'fleet_client'``).
    """

    def test_generated_wrappers_restore_the_client_directory(self):
        wrapper = re.compile(r"printf '#!/bin/sh\\n(?:CMUX_CI_CONTROLLER=%q )?exec python3 -I %q")
        bad = []
        for wf in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            text = wf.read_text(encoding="utf-8")
            for match in wrapper.finditer(text):
                window = text[max(0, match.start() - 600):match.end() + 300]
                if "sys.path.insert(0, d)" not in window or "runpy.run_path" not in window:
                    bad.append(f"{wf.relative_to(ROOT)}:{text.count(chr(10), 0, match.start()) + 1}")
        self.assertEqual(bad, [], "fetched ci-client.py wrappers must restore the sibling import path")


if __name__ == "__main__":
    unittest.main()
