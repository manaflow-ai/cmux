#!/usr/bin/env python3
"""After every push, a warm slot's webviews dev server must serve the pushed commit, or the push fails saying so.

    python3 -m unittest scripts/cmux-next/tests/test_loop_web_fresh.py

2026-12-10: a warm slot's dev server stopped seeing file changes at a 09:23 checkout and served the old
code for 87 minutes while every push and lease read ok; an agent verified a PR against the old build. A fake dev
server stands in here: "live" serves the canary file as it is on disk, "dead" keeps serving the first text it read
(a watcher that no longer invalidates). Also: a push from a Mac with no ssh route to the slot Mac says so at once.
"""
import http.server
import importlib.util
import io
import json
import os
import subprocess
import tempfile
import threading
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop_web_fresh", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


class FakeDevServer:
    def __init__(self, root: Path):
        self.root, self.mode, self.cache = root, "live", {}
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                path = outer.root / "webviews" / self.path.lstrip("/")
                if outer.mode == "dead" and self.path in outer.cache:
                    body = outer.cache[self.path]
                elif path.is_file():
                    body = outer.cache[self.path] = path.read_bytes()
                else:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.httpd.daemon_threads = True
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()


class WebFresh(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.old_home = os.environ.get("HOME")
        os.environ["HOME"] = str(self.home)
        self.p = loop.slot_paths("a")
        self.p["cache"].mkdir(parents=True)
        (self.p["checkout"] / "webviews/src").mkdir(parents=True)
        (self.p["checkout"] / "webviews/package.json").write_text("{}\n")
        subprocess.run(["git", "init", "-q", str(self.p["checkout"])], check=True)
        self.server = FakeDevServer(self.p["checkout"])
        self.state = {"slot": "a", "web": {"port": self.server.port, "ok": True}}
        names = ("web_stop", "web_server", "WEB_FRESH_S", "side_env")
        self.saved = {k: getattr(loop, k) for k in names}
        self.restarts: list[str] = []
        loop.WEB_FRESH_S = 1.0
        loop.web_stop = lambda p, state: self.restarts.append("off")
        self.slot_state = self.home / "web-slot"
        self.slot_state.mkdir()
        (self.slot_state / "dev-server.log").write_text("9:23:59 AM [vite+] (client) hmr update /src/App.tsx\n")
        loop.side_env = lambda p, state, verb="env": {"CMUX_WEB_SLOT_STATE_DIR": str(self.slot_state)}

        def restart(p, state, mode="live"):
            self.restarts.append("server")
            self.server.mode, self.server.cache = self.after_restart, {}
            state["web"] = {"port": self.server.port, "ok": True}
            return {"ok": True, "port": self.server.port, "seconds": 0.0, "detail": ""}

        loop.web_server = restart
        self.after_restart = "live"

    def tearDown(self):
        for k, v in self.saved.items():
            setattr(loop, k, v)
        self.server.close()
        if self.old_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self.old_home
        self.tmp.cleanup()

    def ensure(self, sha="abc123def4567890"):
        out, phases = {}, {}
        loop.web_ensure_fresh(self.p, self.state, sha, out, phases)
        return out, phases

    def test_live_watcher_passes_without_restart(self):
        out, phases = self.ensure()
        self.assertTrue(out["web_fresh"]["ok"], out)
        self.assertEqual(self.restarts, [])
        self.assertEqual(self.state["web_sha"], "abc123def4567890")
        self.assertIn("web_fresh", phases)

    def test_canary_stays_out_of_git(self):
        self.ensure()
        st = subprocess.run(["git", "-C", str(self.p["checkout"]), "status", "--porcelain", "--untracked-files=all"],
                            capture_output=True, text=True, check=True).stdout
        self.assertNotIn("cmux-slot-watch-canary", st)
        self.assertTrue((self.p["checkout"] / loop.WEB_CANARY).is_file())
        self.ensure("fedcba9876543210")  # a second push adds no second exclude line
        exclude = (self.p["checkout"] / ".git/info/exclude").read_text().splitlines()
        self.assertEqual(exclude.count("/" + loop.WEB_CANARY), 1)

    def test_dead_watcher_is_restarted_then_passes(self):
        self.server.mode = "dead"
        loop.web_canary_write(self.p, "an old push")
        loop.web_served(self.server.port)  # the dead server keeps this text from now on
        out, _ = self.ensure()
        self.assertEqual(self.restarts, ["off", "server"])
        self.assertIn("stale", out["web_restarted"])
        self.assertIn("9:23:59", Path(out["web_stale_log"]).read_text())  # the stale server's log outlives it
        self.assertTrue(out["web_fresh"]["ok"], out)

    def test_still_stale_after_restart_fails_loudly(self):
        self.server.mode = self.after_restart = "dead"
        loop.web_canary_write(self.p, "an old push")
        loop.web_served(self.server.port)

        def restart_dead(p, state):
            self.restarts.append("server")
            return {"ok": True, "port": self.server.port, "seconds": 0.0, "detail": ""}  # cache kept: still dead

        loop.web_server = restart_dead
        with self.assertRaisesRegex(RuntimeError, "serves stale code even after a restart"):
            self.ensure()
        self.assertNotIn("web_sha", self.state)

    def test_no_dev_server_is_no_check(self):
        self.state["web"] = None
        out, phases = self.ensure()
        self.assertEqual(out, {})
        self.assertEqual(phases, {})


class WebStopStopsTheServer(unittest.TestCase):
    """The restart must stop the server: `web-overlay.sh off` alone leaves it running, and a start on the same tree
    then reuses the stale one."""

    def test_stop_runs_server_off(self):
        calls = []
        saved = loop.run, loop.web_env
        loop.run = lambda argv, **k: calls.append([str(a) for a in argv]) or None
        loop.web_env = lambda p, state: {}
        try:
            state = {"slot": "a", "web": {"port": 1}}
            loop.web_stop({"checkout": Path("/c")}, state)
        finally:
            loop.run, loop.web_env = saved
        self.assertEqual(calls, [["/c/scripts/cmux-next/web-overlay.sh", "server", "off"]])
        self.assertIsNone(state["web"])


class WebReload(unittest.TestCase):
    def test_waits_for_changed_modules_in_parallel(self):
        active = 0
        maximum = 0
        lock = threading.Lock()

        def slow_urlopen(url, timeout):
            nonlocal active, maximum
            with lock:
                active += 1
                maximum = max(maximum, active)
            time.sleep(0.05)
            with lock:
                active -= 1
            return io.BytesIO(b"ready")

        import urllib.request
        original = urllib.request.urlopen
        urllib.request.urlopen = slow_urlopen
        try:
            result = loop.web_reload({}, {"web": {"port": 4310}},
                                    ["webviews/src/one.ts", "webviews/src/two.ts"])
        finally:
            urllib.request.urlopen = original
        self.assertLess(result["seconds"], 0.09, result)
        self.assertEqual(maximum, 2)


class RemoteApplyChecksFreshness(unittest.TestCase):
    """The check runs inside `remote apply` on every rung and fails the push's JSON when the server stays stale."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        os.environ["HOME_SAVED"] = os.environ.get("HOME", "")
        os.environ["HOME"] = self.tmp.name
        self.p = loop.slot_paths("a")
        self.p["cache"].mkdir(parents=True)
        loop.save_state(self.p, {"slot": "a", "ready": True, "built_sha": "x", "cores": 4, "build": "debug",
                                 "app": "/old.app", "web": {"port": 1, "ok": True}})
        names = ("git", "changed_files", "sync_submodules", "wait_healthy", "host_idle", "web_ensure_fresh")
        self.saved = {k: getattr(loop, k) for k in names}
        loop.git = lambda p, *a, check=True: ""
        loop.changed_files = lambda p, old, new: [("M", "docs/x.md")]
        loop.sync_submodules = lambda p: None
        loop.wait_healthy = lambda *a, **k: {"ok": True}
        loop.host_idle = lambda state: False
        self.calls = []

    def tearDown(self):
        for k, v in self.saved.items():
            setattr(loop, k, v)
        os.environ["HOME"] = os.environ.pop("HOME_SAVED")
        self.tmp.cleanup()

    def apply(self):
        args = loop.build_parser().parse_args(["remote", "apply", "--slot", "a", "--sha", "y", "--branch", "b",
                                                "--json"])
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = args.fn(args)
        return code, json.loads(buf.getvalue().strip().splitlines()[-1])

    def test_fresh_server_push_ok(self):
        loop.web_ensure_fresh = lambda p, state, sha, out, phases: self.calls.append(sha)
        code, out = self.apply()
        self.assertEqual((code, out["ok"], self.calls), (0, True, ["y"]), out)

    def test_stale_server_fails_the_push(self):
        def stale(p, state, sha, out, phases):
            raise RuntimeError("the slot's dev server on :1 serves stale code even after a restart")

        loop.web_ensure_fresh = stale
        code, out = self.apply()
        self.assertEqual(code, 1)
        self.assertFalse(out["ok"])
        self.assertIn("stale code", out["error"])


class Unreachable(unittest.TestCase):
    def test_no_route_timeout_is_named(self):
        why = "ssh: connect to host slot-mac port 22: Operation timed out\r\nfatal: Could not read from remote"
        text = loop.unreachable_text("slot-mac", why)
        self.assertIn("no ssh route to slot-mac", text)
        self.assertIn("warm-slot push BRANCH", text)
        self.assertIn("Operation timed out", text)

    def test_other_failures_are_not(self):
        self.assertIsNone(loop.unreachable_text("h", "error: failed to push some refs (non-fast-forward)"))


if __name__ == "__main__":
    unittest.main()
