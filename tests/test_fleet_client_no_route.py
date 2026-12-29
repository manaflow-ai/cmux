#!/usr/bin/env python3
"""The fleet-client action names a runner with no route to the controller.

The controller answers on the tailnet only, and the cmux-runner-pool-* VMs behind `cmux-linux` are not tailnet
members. On 2026-11-28 every fleet-client job on those VMs (c1a-0174, c1a-0182, w4b-0106-2, e4a-0280-2, w3c-0207-2)
spent 2 min on three 30 s timeouts and ended "could not be fetched after 3 tries", which names no cause. The step now
tells "no route" (every connect failed) apart from a controller that answered with an error.
cmuxterm-hq docs/handbook/fleet-waiter-job-holds-its-mini.md, "The cmux-linux pool is off the tailnet".
"""

from __future__ import annotations

import http.server
import os
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

import yaml
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
ACTION = ROOT / ".github" / "actions" / "fleet-client" / "action.yml"


def fetch_step() -> str:
    steps = yaml.safe_load(ACTION.read_text(encoding="utf-8"))["runs"]["steps"]
    return next(s for s in steps if s.get("name") == "Fetch the fleet client")["run"]


def closed_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class NotFound(http.server.BaseHTTPRequestHandler):
    def do_GET(self) -> None:  # noqa: N802
        self.send_error(404)

    def log_message(self, *args) -> None:
        pass


class FleetClientNoRouteTests(unittest.TestCase):
    def run_step(self, controller: str) -> subprocess.CompletedProcess:
        """The step's log: since #66719 the fetch is scripts/ci/fleet_client_fetch.py, whose ::error lines go to
        stderr, so stdout here carries both streams (Actions shows them as one log)."""
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "sleep").write_text("#!/bin/sh\nexit 0\n")  # the retry backoff, not under test
        (bin_dir / "sleep").chmod(0o755)
        # fleet_client_fetch.py sleeps in Python between tries; zero that retry backoff without altering sys.argv.
        wrap = tmp / "_py_wrap.py"
        wrap.write_text(
            "import os, sys\n"
            "args = sys.argv[1:]\n"
            "script_idx = next((i for i, a in enumerate(args) if a.endswith('fleet_client_fetch.py')), None)\n"
            "if script_idx is not None:\n"
            "    runner = 'import runpy, sys, time; time.sleep = lambda _s: None; sys.argv = sys.argv[1:]; runpy.run_path(sys.argv[0], run_name=\"__main__\")'\n"
            f"    os.execv({sys.executable!r}, [{sys.executable!r}, *args[:script_idx], '-c', runner, *args[script_idx:]])\n"
            "else:\n"
            f"    os.execv({sys.executable!r}, [{sys.executable!r}, *args])\n"
        )
        (bin_dir / "python3").write_text(
            f"#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(str(wrap))} \"$@\"\n"
        )
        (bin_dir / "python3").chmod(0o755)
        env = dict(os.environ, CONTROLLER=controller, RUNNER_TEMP=str(tmp), GITHUB_ENV=str(tmp / "env"),
                   RUNNER_NAME="cmux-runner-pool-c1a-0182", GITHUB_ACTION_PATH=str(ACTION.parent), PATH=f"{bin_dir}:{os.environ['PATH']}", HOME=str(tmp),
                   PYTHONDONTWRITEBYTECODE="1")
        return subprocess.run(["bash", "--noprofile", "--norc", "-e", "-o", "pipefail", "-c", fetch_step()],
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=120,
                              stdin=subprocess.DEVNULL)

    def test_a_runner_with_no_route_is_named(self) -> None:
        out = self.run_step(f"http://127.0.0.1:{closed_port()}")
        self.assertEqual(out.returncode, 7, out.stdout)  # the probe fails fast (#70889)
        self.assertIn("runner cmux-runner-pool-c1a-0182 has no route to the controller", out.stdout)
        self.assertIn("the-cmux-linux-pool-is-off-the-tailnet", out.stdout)
        self.assertNotIn("127.0.0.1", out.stdout)  # the controller's address stays out of a public log

    def test_a_controller_that_answers_an_error_is_not_called_no_route(self) -> None:
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), NotFound)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        out = self.run_step(f"http://127.0.0.1:{server.server_address[1]}")
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertNotIn("no route", out.stdout)
        # The probe's HTTP error goes on to the fetch, which names it: under Actions' `bash -e` a bare probe call
        # ended the step at the probe instead.
        self.assertIn("client fetch failed after 3 tries", out.stdout)

    def test_a_tailnet_runner_rides_out_a_down_controller(self) -> None:
        """Probe exit 8 (a tailnet runner, no answer): the fetch retries longer instead of the job failing in 11 s
        (run 46589283933, 12-01 06:20Z). A stub fleet_client_fetch.py stands in, so the test needs no tailnet."""
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        action = tmp / ".github" / "actions" / "fleet-client"
        action.mkdir(parents=True)
        stub = tmp / "scripts" / "ci" / "fleet_client_fetch.py"
        stub.parent.mkdir(parents=True)
        log = tmp / "calls"
        stub.write_text("import sys\nfrom pathlib import Path\n"
                        f"open({str(log)!r}, 'a').write(' '.join(sys.argv[1:2] + sys.argv[4:]) + '\\n')\n"
                        "if sys.argv[1] == 'probe':\n    sys.exit(8)\n"
                        "Path(sys.argv[2], 'ci-client.py').write_text('')\n")
        env = dict(os.environ, CONTROLLER="http://controller.invalid", RUNNER_TEMP=str(tmp), GITHUB_ENV=str(tmp / "env"),
                   RUNNER_NAME="cmux68s-glaeda-19", GITHUB_ACTION_PATH=str(action), HOME=str(tmp))
        out = subprocess.run(["bash", "--noprofile", "--norc", "-e", "-o", "pipefail", "-c", fetch_step()], env=env,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stdout)
        self.assertIn("controller did not answer the probe", out.stdout)
        calls = log.read_text().splitlines()
        self.assertEqual(calls[0].split()[0], "probe")
        self.assertEqual(calls[1], "fetch --tries 6 --sleep 10")


if __name__ == "__main__":
    unittest.main()
