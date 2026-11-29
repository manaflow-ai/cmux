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
import unittest
from pathlib import Path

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


# A sparse-checkout job that runs `python3 [-I] scripts/...py` itself must check that script out. #67988 made the iOS
# gesture-conflicts job run scripts/ci/ios_sim_run.py while its checkout carried only the fleet-client action, so
# every base run failed in 50 ms with "can't open file .../scripts/ci/ios_sim_run.py" (runs 46297667903, 46293452733).
LOCAL_PY = re.compile(r"(?m)^\s*(?:[^#\n]*?\|\s*)?python3(?: -I)? (scripts/[\w./-]+\.py)\b")
# Workflows this guard covers: jobs with one sparse checkout at the workspace root and no later checkout.
COVERED = (".github/workflows/cmux-next-ios-gestures.yml",)


def missing(wf: Path) -> list[str]:
    import yaml

    bad = []
    for name, job in ((yaml.safe_load(wf.read_text()) or {}).get("jobs") or {}).items():
        steps = job.get("steps") or []
        cos = [s for s in steps if str(s.get("uses", "")).startswith("actions/checkout")]
        if len(cos) != 1:
            continue
        w = cos[0].get("with") or {}
        if w.get("sparse-checkout") is None or str(w.get("path", "")).strip("/"):
            continue
        cone = str(w.get("sparse-checkout-cone-mode", True)).lower() != "false"
        for s in steps:
            for rel in LOCAL_PY.findall(str(s.get("run", ""))):
                if not _checkout_has(w.get("sparse-checkout"), cone, rel):
                    bad.append(f"{wf.relative_to(ROOT)} job {name}: {rel}")
    return bad


class SparseCheckoutRunsItsScripts(unittest.TestCase):
    def test_gesture_jobs_check_out_what_they_run(self):
        bad = [b for rel in COVERED for b in missing(ROOT / rel)]
        self.assertEqual(bad, [], "add each script the job runs to its sparse-checkout list")

    def test_the_ios_live_client_comes_too(self):
        # ios_sim_run.py tries a warm ios-live slot first through scripts/ios-live/ios-live.
        import yaml

        wf = yaml.safe_load((ROOT / COVERED[0]).read_text())
        co = next(s for s in wf["jobs"]["gestures-fleet"]["steps"] if str(s.get("uses", "")).startswith("actions/checkout"))
        self.assertTrue(_checkout_has(co["with"]["sparse-checkout"], False, "scripts/ios-live/ios-live"))


if __name__ == "__main__":
    unittest.main()
