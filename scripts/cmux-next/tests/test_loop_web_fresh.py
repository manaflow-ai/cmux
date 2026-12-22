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
import multiprocessing
import os
import shutil
import subprocess
import sys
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


_TEMPLATE_CHECKOUT = None


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _run_web_fresh_case(name: str):
    assert _TEMPLATE_CHECKOUT is not None
    old_home = os.environ.get("HOME")
    names = ("web_stop", "web_server", "WEB_FRESH_S", "side_env")
    saved = {k: getattr(loop, k) for k in names}
    with tempfile.TemporaryDirectory(prefix=f"web-fresh-{name}-") as tmp_dir:
        home = Path(tmp_dir)
        os.environ["HOME"] = str(home)
        p = loop.slot_paths("a")
        p["cache"].mkdir(parents=True)
        shutil.copytree(_TEMPLATE_CHECKOUT, p["checkout"])
        server = FakeDevServer(p["checkout"])
        try:
            state = {"slot": "a", "web": {"port": server.port, "ok": True}}
            restarts = []
            after_restart = "live"
            loop.WEB_FRESH_S = 1.0
            loop.web_stop = lambda _p, _state: restarts.append("off")
            slot_state = home / "web-slot"
            slot_state.mkdir()
            (slot_state / "dev-server.log").write_text("9:23:59 AM [vite+] (client) hmr update /src/App.tsx\n")
            loop.side_env = lambda _p, _state, verb="env": {"CMUX_WEB_SLOT_STATE_DIR": str(slot_state)}

            def restart(_p, _state, mode="live"):
                restarts.append("server")
                server.mode, server.cache = after_restart, {}
                _state["web"] = {"port": server.port, "ok": True}
                return {"ok": True, "port": server.port, "seconds": 0.0, "detail": ""}

            loop.web_server = restart

            def ensure(sha="abc123def4567890"):
                out, phases = {}, {}
                loop.web_ensure_fresh(p, state, sha, out, phases)
                return out, phases

            if name == "live_watcher":
                out, phases = ensure()
                return name, {"out": out, "phases": phases, "restarts": restarts, "state": state}
            if name == "canary_stays_out_of_git":
                ensure()
                st = subprocess.run(
                    ["git", "-C", str(p["checkout"]), "status", "--porcelain", "--untracked-files=all"],
                    capture_output=True, text=True, check=True, timeout=60,
                ).stdout
                canary_exists = (p["checkout"] / loop.WEB_CANARY).is_file()
                ensure("fedcba9876543210")  # a second push adds no second exclude line
                exclude = (p["checkout"] / ".git/info/exclude").read_text().splitlines()
                return name, {"st": st, "canary_exists": canary_exists, "exclude": exclude}
            if name == "dead_watcher":
                server.mode = "dead"
                loop.web_canary_write(p, "an old push")
                loop.web_served(server.port)  # the dead server keeps this text from now on
                out, _ = ensure()
                stale_log_text = Path(out["web_stale_log"]).read_text()
                return name, {"out": out, "restarts": restarts, "stale_log_text": stale_log_text}
            if name == "still_stale":
                server.mode = after_restart = "dead"
                loop.web_canary_write(p, "an old push")
                loop.web_served(server.port)

                def restart_dead(_p, _state):
                    restarts.append("server")
                    return {"ok": True, "port": server.port, "seconds": 0.0, "detail": ""}  # cache kept: still dead

                loop.web_server = restart_dead
                raised = None
                try:
                    ensure()
                except RuntimeError as exc:
                    raised = str(exc)
                return name, {"raised": raised, "state": state}
            if name == "no_dev_server":
                state["web"] = None
                out, phases = ensure()
                return name, {"out": out, "phases": phases}
            raise AssertionError(f"unknown scenario: {name}")
        finally:
            for k, v in saved.items():
                setattr(loop, k, v)
            server.close()
            if old_home is None:
                os.environ.pop("HOME", None)
            else:
                os.environ["HOME"] = old_home


class WebFresh(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._base_root = Path(tempfile.mkdtemp(prefix="web-fresh-base-"))
        cls.addClassCleanup(shutil.rmtree, cls._base_root, True)
        template = cls._base_root / "checkout"
        (template / "webviews/src").mkdir(parents=True)
        (template / "webviews/package.json").write_text("{}\n")
        subprocess.run(["git", "init", "-q", str(template)], check=True, timeout=60)
        shutil.rmtree(template / ".git/hooks", ignore_errors=True)

        scenarios = (
            "live_watcher",
            "canary_stays_out_of_git",
            "dead_watcher",
            "still_stale",
            "no_dev_server",
        )
        global _TEMPLATE_CHECKOUT
        prev_template = _TEMPLATE_CHECKOUT
        _TEMPLATE_CHECKOUT = template
        try:
            workers = min(_usable_cpus(), len(scenarios), 5)
            if (
                workers >= 2
                and threading.active_count() == 1
                and getattr(sys.modules.get(__name__), "_run_web_fresh_case", None) is _run_web_fresh_case
            ):
                try:
                    ctx = multiprocessing.get_context("fork")
                    pool = ctx.Pool(processes=workers)
                    try:
                        items = pool.map(_run_web_fresh_case, scenarios)
                        pool.close()
                        pool.join()
                    except BaseException:
                        pool.terminate()
                        pool.join()
                        raise
                except (OSError, ValueError):
                    items = [_run_web_fresh_case(name) for name in scenarios]
            else:
                items = [_run_web_fresh_case(name) for name in scenarios]
        finally:
            _TEMPLATE_CHECKOUT = prev_template
        cls._results = dict(items)

    def test_live_watcher_passes_without_restart(self):
        d = self._results["live_watcher"]
        out, phases = d["out"], d["phases"]
        self.assertTrue(out["web_fresh"]["ok"], out)
        self.assertEqual(d["restarts"], [])
        self.assertEqual(d["state"]["web_sha"], "abc123def4567890")
        self.assertIn("web_fresh", phases)

    def test_canary_stays_out_of_git(self):
        d = self._results["canary_stays_out_of_git"]
        self.assertNotIn("cmux-slot-watch-canary", d["st"])
        self.assertTrue(d["canary_exists"])
        self.assertEqual(d["exclude"].count("/" + loop.WEB_CANARY), 1)

    def test_dead_watcher_is_restarted_then_passes(self):
        d = self._results["dead_watcher"]
        out = d["out"]
        self.assertEqual(d["restarts"], ["off", "server"])
        self.assertIn("stale", out["web_restarted"])
        self.assertIn("9:23:59", d["stale_log_text"])  # the stale server's log outlives it
        self.assertTrue(out["web_fresh"]["ok"], out)

    def test_still_stale_after_restart_fails_loudly(self):
        d = self._results["still_stale"]
        self.assertIsNotNone(d["raised"], "expected RuntimeError when server stays stale after restart")
        self.assertRegex(d["raised"], "serves stale code even after a restart")
        self.assertNotIn("web_sha", d["state"])

    def test_no_dev_server_is_no_check(self):
        d = self._results["no_dev_server"]
        self.assertEqual(d["out"], {})
        self.assertEqual(d["phases"], {})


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
