"""scripts/ci/fleet_client_fetch.py is the one fleet client fetch: no curl, a loud error, exit 7 for no route.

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
import types
import unittest
from unittest import mock
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
import multiprocessing
import os
import time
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
    threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
    return srv, f"http://127.0.0.1:{srv.server_address[1]}"


def closed_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def run(*args: str, env: dict | None = None) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, "-I", str(HELPER), *args], capture_output=True, text=True, timeout=60,
                          env=env)


def serve_public(files: dict[str, bytes], seen: list):
    """The controller's public route (/github/ci op "call") and GitHub's OIDC token endpoint on one server: GET /token
    mints "tok" for audience cmux-fleet-client; POST /github/ci answers a call with the bearer tok for the client
    manifest and files, as github_ci_call.go relays them."""
    manifest = {"files": {n: hashlib.sha256(d).hexdigest() for n, d in files.items()}}

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            if self.path == "/token?audience=cmux-fleet-client" and self.headers.get("Authorization") == "bearer req":
                self._send(200, json.dumps({"value": "tok"}).encode())
            else:
                self._send(403, b"no")

        def do_POST(self):  # noqa: N802
            doc = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            seen.append(doc)
            if self.path != "/github/ci" or self.headers.get("Authorization") != "Bearer tok" or doc.get("op") != "call":
                self._send(403, b"refused")
            elif doc["method"] == "GET" and doc["path"] == "/v1/client/manifest":
                self._send(200, json.dumps(manifest).encode())
            elif doc["method"] == "GET" and doc["path"].rsplit("/", 1)[-1] in files:
                self._send(200, files[doc["path"].rsplit("/", 1)[-1]])
            else:
                self._send(404, b"not on the public route")

        def _send(self, code, body):
            self.send_response(code)
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
    return srv, f"http://127.0.0.1:{srv.server_address[1]}"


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
            r = run("fetch", str(self.tmp / "c"), url, "--sleep", "0")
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

    def test_a_controller_that_misses_an_answer_is_asked_again(self):
        # 12-25 09:06Z: one unanswered file made the typecheck submit red (cmux#88767); the caller names no --tries.
        sys.path.insert(0, str(HELPER.parent))
        try:
            import fleet_client_fetch as f
        finally:
            sys.path.pop(0)
        files = {"ci-client.py": b"a", "fleet_client.py": b"b"}
        manifest = json.dumps({"files": {n: hashlib.sha256(d).hexdigest() for n, d in files.items()}}).encode()
        asked: list[str] = []
        waits: list[float] = []
        clock = types.SimpleNamespace(sleep=waits.append)
        misses = {"fleet_client.py": 2}

        def get(url, _timeout):
            name = url.rsplit("/", 1)[1]
            asked.append(name)
            if misses.get(name, 0) > 0:
                misses[name] -= 1
                raise TimeoutError("no answer")
            return manifest if name == "manifest" else files[name]
        with mock.patch.object(f, "_get", get), mock.patch.object(f, "time", clock), \
                mock.patch.object(f, "runner_on_tailnet", lambda _c: True):
            self.assertEqual(f.main(["fetch", str(self.tmp / "c"), "http://controller"]), 0)
            self.assertEqual((asked.count("ci-client.py"), asked.count("fleet_client.py"), waits), (1, 3, [5, 10]))
            misses["fleet_client.py"] = 99
            waits.clear()
            self.assertEqual(f.main(["fetch", str(self.tmp / "d"), "http://controller", "--quiet"]), f.CONTROLLER_DOWN)
            self.assertEqual(len(waits), f.PATIENT_TRIES - 1)
        waits.clear()
        with mock.patch.object(f, "_get", get), mock.patch.object(f, "time", clock), \
                mock.patch.object(f, "runner_on_tailnet", lambda _c: False):
            self.assertEqual(f.main(["fetch", str(self.tmp / "e"), "http://controller", "--quiet"]), f.NO_ROUTE)
        self.assertEqual(waits, [], "a runner with no route waits for nothing")

    def test_a_deploy_between_the_manifest_and_a_file_is_asked_again(self):
        sys.path.insert(0, str(HELPER.parent))
        try:
            import fleet_client_fetch as f
        finally:
            sys.path.pop(0)
        old = {"ci-client.py": b"old", "fleet_client.py": b"old lib"}
        new = {"ci-client.py": b"new", "fleet_client.py": b"new lib"}
        served = {"now": old}
        waits: list[float] = []

        def manifest(files):
            return json.dumps({"files": {n: hashlib.sha256(d).hexdigest() for n, d in files.items()}}).encode()

        def get(url, _timeout):
            name = url.rsplit("/", 1)[1]
            if name == "manifest":
                return manifest(served["now"])
            if name == "fleet_client.py":
                served["now"] = new  # the deploy lands after ci-client.py was read
            return served["now"][name]

        def wrong(url, _timeout):
            return manifest(old) if url.endswith("/manifest") else b"never right"
        clock = types.SimpleNamespace(sleep=waits.append)
        with mock.patch.object(f, "_get", get), mock.patch.object(f, "time", clock):
            self.assertEqual(f.main(["fetch", str(self.tmp / "c"), "http://controller"]), 0)
        self.assertEqual({n: (self.tmp / "c" / n).read_bytes() for n in new}, new, "one release, not a mix of two")
        self.assertEqual(waits, [5])
        waits.clear()
        with mock.patch.object(f, "_get", wrong), mock.patch.object(f, "time", clock):
            self.assertEqual(f.main(["fetch", str(self.tmp / "d"), "http://controller", "--quiet"]), 1)
        self.assertEqual(len(waits), f.MISMATCH_TRIES - 1, "a file that stays wrong still fails")

    def test_probe(self):
        srv, url = serve({"ci-client.py": b"a"})
        try:
            self.assertEqual(run("probe", url).returncode, 0)
        finally:
            srv.shutdown()
        self.assertEqual(run("probe", f"http://127.0.0.1:{closed_port()}", "--sleep", "0", "--quiet").returncode, 7)

    def test_fetch_once_downloads_multiple_files_concurrently(self):
        sys.path.insert(0, str(HELPER.parent))
        try:
            import fleet_client_fetch as f
        finally:
            sys.path.pop(0)
        files = {
            "ci-client.py": b"print(1)\n",
            "fleet_client.py": b"X = 2\n",
            "helper.py": b"Y = 3\n",
        }
        manifest = json.dumps({"files": {n: hashlib.sha256(d).hexdigest() for n, d in files.items()}}).encode()
        barrier = threading.Barrier(len(files), timeout=5)

        def _get(path: str) -> bytes:
            if path == "/v1/client/manifest":
                return manifest
            barrier.wait()
            return files[path.rsplit("/", 1)[1]]

        dest = self.tmp / "parallel"
        dest.mkdir()
        f.fetch_once(dest, "http://controller", 10.0, get=_get)
        self.assertEqual({n: (dest / n).read_bytes() for n in files}, files)


class PublicRoute(unittest.TestCase):
    """2026-12-12: the Swift packages Mac fallback failed on this fetch five runs in a row, "runner
    cmux-runner-pool-w1c-0014-2 has no route to the controller" (job 150593756417) among them: a pool VM is no tailnet
    peer, and OVH runners lost the controller's tailnet member 08:55-10:08Z. The public route answers from anywhere."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())

    def env(self, url: str) -> dict:
        import os
        return dict(os.environ, ACTIONS_ID_TOKEN_REQUEST_URL=f"{url}/token", ACTIONS_ID_TOKEN_REQUEST_TOKEN="req",
                    RUNNER_NAME="cmux-runner-pool-w1c-0014-2")

    def test_no_answer_on_the_tailnet_fetches_through_the_public_route(self):
        seen: list = []
        srv, url = serve_public({"ci-client.py": b"print('hi')\n", "fleet_client.py": b"X = 1\n"}, seen)
        try:
            r = run("fetch", str(self.tmp / "c"), f"http://127.0.0.1:{closed_port()}", "--tries", "2", "--sleep", "0",
                    "--public", f"{url}/github/ci", env=self.env(url))
        finally:
            srv.shutdown()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.tmp / "c/fleet_client.py").read_bytes(), b"X = 1\n")
        self.assertEqual((self.tmp / "c/public-route").read_text().strip(), f"{url}/github/ci")
        self.assertIn("fetched through the controller's public route", r.stderr)
        self.assertEqual(sorted(d["path"] for d in seen),
                         ["/v1/client/files/ci-client.py", "/v1/client/files/fleet_client.py", "/v1/client/manifest"])

    def test_a_controller_that_answers_keeps_the_tailnet(self):
        seen: list = []
        pub, purl = serve_public({"ci-client.py": b"a"}, seen)
        srv, url = serve({"ci-client.py": b"a"})
        try:
            r = run("fetch", str(self.tmp / "c"), url, "--public", f"{purl}/github/ci", env=self.env(purl))
        finally:
            srv.shutdown()
            pub.shutdown()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse((self.tmp / "c/public-route").exists())
        self.assertEqual(seen, [])

    def test_without_an_oidc_token_no_route_stays_exit_7(self):
        import os
        env = {k: v for k, v in os.environ.items() if not k.startswith("ACTIONS_ID_TOKEN_REQUEST")}
        r = run("fetch", str(self.tmp / "c"), f"http://127.0.0.1:{closed_port()}", "--tries", "1", "--sleep", "0",
                "--public", "http://127.0.0.1:9/github/ci", env=env)
        self.assertEqual(r.returncode, 7, r.stderr)
        self.assertIn("no id-token: write", r.stderr)
        self.assertFalse((self.tmp / "c/public-route").exists())

    def test_a_public_route_that_refuses_keeps_the_no_route_exit(self):
        seen: list = []
        srv, url = serve_public({"ci-client.py": b"a"}, seen)
        env = dict(self.env(url), ACTIONS_ID_TOKEN_REQUEST_TOKEN="req")
        try:
            r = run("fetch", str(self.tmp / "c"), f"http://127.0.0.1:{closed_port()}", "--tries", "1", "--sleep", "0",
                    "--public", f"{url}/elsewhere", env=env)
        finally:
            srv.shutdown()
        self.assertEqual(r.returncode, 7, r.stderr)
        self.assertIn("public route gave no client either", r.stderr)
        self.assertFalse((self.tmp / "c/public-route").exists())


class ActionFailsFastWithNoRoute(unittest.TestCase):
    """The action probes the controller (5 s, 2 tries) before the fetch. A fleet mini's runner 12 on mac-gateway has no route:
    the fetch alone took ~105 s to say so (3 tries of a 30 s timeout plus sleeps) and the job ~3.5 min (job
    46559667654), so a no-route runner now exits 7 in seconds and the head is rerun elsewhere."""

    def _run_action(self, controller: str) -> tuple[subprocess.CompletedProcess, float]:
        import time

        import yaml

        steps = yaml.load((ROOT / ACTION / "action.yml").read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))["runs"]["steps"]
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



class WorkflowFetchesRideOutAControllerHandoff(unittest.TestCase):
    """A controller deploy re-executes its binary, and a fetch made while that happens gets no answer for up to a
    minute. With the default single try, cmux next swift typecheck failed on 5 PRs in 30 min on 2026-12-15
    ("client fetch: runner ... is on the tailnet but the controller did not answer (1 tries, RequestTimeout)"). Every
    workflow fetch passes --tries 2 or more. The fleet-client action probes first, so its own single fetch is exempt."""

    def test_every_workflow_fetch_retries(self):
        bad = []
        for wf in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            for n, line in enumerate(wf.read_text().splitlines(), 1):
                if line.lstrip().startswith("#") or not re.search(r"fleet_client_fetch\.py\"? fetch\b", line):
                    continue
                m = re.search(r"--tries[ =](\d+)", line)
                if not m or int(m.group(1)) < 2:
                    bad.append(f"{wf.relative_to(ROOT)}:{n}")
        self.assertEqual(bad, [], "pass --tries 3 --sleep 10 so a controller deploy does not fail the job")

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

        loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
        bad = []
        for wf in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            raw = wf.read_text(encoding="utf-8")
            if "\\" not in raw and ACTION not in raw:
                continue
            jobs = (yaml.load(raw, Loader=loader) or {}).get("jobs") or {}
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



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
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
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_CI_FLEET_CLIENT_FETCH_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
