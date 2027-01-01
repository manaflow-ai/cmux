#!/usr/bin/env python3
"""scripts/ci/ios_sim_public.py gives a requeued step its own run budget.

Kit run 46252208967: step 79149d2e31466a8f551a648d ran, was requeued at 1277 s, ran again at 1486 s, and the client
gave up at 2400 s from submit while the retry ran; Linux finished it 6 min later and the job had no verdict. This
runs the real client against a local route that runs, requeues, runs again and finishes, with budgets in seconds.
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
CLIENT = ROOT / "scripts" / "ci" / "ios_sim_public.py"


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4


def _make_handler(schedule: list[tuple[str, float]]):
    state_box = {"started": 0.0}

    class CaseHandler(http.server.BaseHTTPRequestHandler):
        # The route's state by wall time since the submit, not by poll count: on a loaded runner each poll costs more than
        # its 0.1 s, and a count-based schedule stretched a 1.2 s run past the 2 s budget (cmux#81847's land gate, 2026-12-12).
        def log_message(self, *args) -> None:
            pass

        def _json(self, body: dict) -> None:
            data = json.dumps(body).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self) -> None:  # the OIDC token request
            self._json({"value": "tok"})

        def do_POST(self) -> None:
            op = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))["op"]
            if op == "submit":
                state_box["started"] = time.monotonic()
                self._json({"step": "s" * 24, "state": "running"})
                return
            at, state = time.monotonic() - state_box["started"], schedule[-1][0]
            for name, seconds in schedule:
                if at < seconds:
                    state = name
                    break
                at -= seconds
            self._json({"state": state, **({"exit_code": 0} if state == "done" else {})})

    return CaseHandler


class RequeueTest(unittest.TestCase):
    @staticmethod
    def _run_case(item: tuple[str, Path, list[tuple[str, float]], tuple[str, ...]]):
        name, work_dir, schedule, budget = item
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _make_handler(schedule))
        thread = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        try:
            base = f"http://127.0.0.1:{srv.server_address[1]}"
            env = {**os.environ, "CMUX_IOS_SIM_PUBLIC": f"{base}/github/ios-sim",
                   "ACTIONS_ID_TOKEN_REQUEST_URL": f"{base}/token", "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "b"}
            result = subprocess.run(
                [sys.executable, "-I", str(CLIENT), "run", "--products", "p", "--out",
                 str(work_dir / "r.tgz"), "--poll", "0.1", *budget],
                env=env, capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL,
            )
            return name, result
        finally:
            srv.shutdown()
            thread.join()
            srv.server_close()

    @classmethod
    def setUpClass(cls) -> None:
        base_dir = Path(tempfile.mkdtemp(prefix="ios-sim-requeue-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        specs = (
            # Longest case first so all 4 overlap cleanly even on 2-CPU cgroup-throttled runners.
            ("fresh_budget", [("running", 1.2), ("queued", 0.6), ("running", 1.2), ("done", 0)],
             ("--timeout", "2", "--queue-timeout", "1", "--total", "30")),
            ("requeues_total", [("running", 0.5), ("queued", 0.5)] * 20 + [("done", 0)],
             ("--timeout", "1", "--queue-timeout", "1", "--total", "2")),
            ("one_run_past", [("running", 4.0), ("done", 0)],
             ("--timeout", "1", "--queue-timeout", "1", "--total", "30")),
            ("long_queue", [("queued", 4.0), ("done", 0)],
             ("--timeout", "5", "--queue-timeout", "1", "--total", "30")),
        )
        prepared = []
        for name, schedule, budget in specs:
            work_dir = base_dir / name
            work_dir.mkdir()
            prepared.append((name, work_dir, schedule, budget))
        cls._cases = {}
        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for name, result in pool.map(cls._run_case, prepared):
                cls._cases[name] = result

    def test_a_requeued_step_gets_a_fresh_run_budget(self) -> None:
        # 1.2 s running, 0.6 s queued, 1.2 s running, then done: 2.4 s running in all, over one 2 s budget, while each
        # run stays under it. The 0.8 s left per run is room for the polls' own calls (two requests each, a token and
        # the poll) on a loaded runner: with 0.3 s it went red there (cmux-infra#2577's guard run).
        r = self._cases["fresh_budget"]
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("done, exit 0", r.stdout)

    def test_one_run_past_its_budget_has_no_verdict(self) -> None:
        r = self._cases["one_run_past"]
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        self.assertIn("running for 1.0 s", r.stderr)

    def test_requeues_stop_at_the_total(self) -> None:
        r = self._cases["requeues_total"]
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        self.assertIn("in all", r.stderr)

    def test_a_long_queue_is_a_queue_timeout(self) -> None:
        r = self._cases["long_queue"]
        self.assertEqual(r.returncode, 4, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
