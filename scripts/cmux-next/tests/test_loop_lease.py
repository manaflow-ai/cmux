#!/usr/bin/env python3
"""loop.py's leases and web rung: the lease file's lifecycle, who may push to a leased slot, keep-warm freeing a lapsed
lease (and leaving a live one alone), and webviews-only changes taking the web-live rung.

    python3 -m unittest scripts/cmux-next/tests/test_loop_lease.py
"""
import argparse
import importlib.util
import io
import json
import multiprocessing
import os
import signal
import sys
import tempfile
import threading
import time
import types
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop_lease", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class Classify(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is Classify:
            _ensure_fork_pool()

    @_fork_case("Classify")
    def test_webviews_src_only_is_web_live(self):
        rows = [("M", "webviews/src/pages/settings/main.tsx"), ("A", "webviews/src/pages/settings/new.tsx")]
        self.assertEqual(loop.classify(rows), "web-live")

    @_fork_case("Classify")
    def test_web_package_change_rebuilds(self):
        self.assertEqual(loop.classify([("M", "webviews/src/a.tsx"), ("M", "webviews/package.json")]), "rebuild")

    @_fork_case("Classify")
    def test_web_and_swift_take_both_live_rungs(self):
        rows = [("M", "webviews/src/a.tsx"), ("M", "Packages/macOS/CmuxNext/Sources/CmuxNextHome/Home.swift")]
        self.assertEqual(loop.classify(rows), "swift-web-live")

    @_fork_case("Classify")
    def test_docs_beside_web_stay_web_live(self):
        self.assertEqual(loop.classify([("M", "webviews/src/a.tsx"), ("M", "docs/x.md")]), "web-live")

    @_fork_case("Classify")
    def test_existing_rungs_unchanged(self):
        self.assertEqual(loop.classify([("M", "Packages/macOS/CmuxNext/Sources/CmuxNextHome/Home.swift")]), "swift-live")
        self.assertEqual(loop.classify([("M", "cmux-tui/crates/x/src/lib.rs")]), "rust-swap")
        self.assertEqual(loop.classify([("M", "docs/a.md")]), "none")


class SideEnv(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is SideEnv:
            _ensure_fork_pool()

    @_fork_case("SideEnv")
    def test_one_export_line_sets_every_variable(self):
        printed = ("export CMUX_NEXT_CONFIG_FILE=/a/b\\ c/cmux-next.json CMUX_WEB_OVERLAY_DIR=/a/b\\ c/web-overlay\n"
                   "unset ACPMUX_HOME\nexport CMUX_TAG=warm-a\n")
        orig = loop.side
        loop.side = lambda p, *a, **k: argparse.Namespace(stdout=printed, returncode=0)
        os.environ["ACPMUX_HOME"] = "/x"
        try:
            env = loop.side_env({}, {"slot": "a"}, "env")
        finally:
            loop.side = orig
            os.environ.pop("ACPMUX_HOME", None)
        self.assertEqual(env["CMUX_NEXT_CONFIG_FILE"], "/a/b c/cmux-next.json")
        self.assertEqual(env["CMUX_WEB_OVERLAY_DIR"], "/a/b c/web-overlay")
        self.assertEqual(env["CMUX_TAG"], "warm-a")
        self.assertNotIn("ACPMUX_HOME", env)


class LeaseIds(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is LeaseIds:
            _ensure_fork_pool()

    @_fork_case("LeaseIds")
    def test_split(self):
        self.assertEqual(loop.split_lease("cmux35:a:1f2e3d4c"), ("cmux35", "a", "1f2e3d4c"))
        self.assertEqual(loop.split_lease("mac.tail:b:00ff"), ("mac.tail", "b", "00ff"))
        with self.assertRaises(SystemExit):
            loop.split_lease("nope")

    @_fork_case("LeaseIds")
    def test_host_and_slot_flags(self):
        self.assertEqual(loop.resolve_slot(argparse.Namespace(host="cmux35", slot="b")), ("cmux35", "b"))
        self.assertEqual(loop.resolve_slot(argparse.Namespace(host=None, slot="cmux35/a")), ("cmux35", "a"))
        self.assertEqual(loop.resolve_slot(argparse.Namespace(host="cmux35", slot=None)), ("cmux35", "a"))

    @_fork_case("LeaseIds")
    def test_who_may_push(self):
        lease = {"id": "h:a:1", "holder": "lane-x"}
        self.assertTrue(loop.lease_allows(None, None, None))
        self.assertTrue(loop.lease_allows(lease, "h:a:1", None))
        self.assertTrue(loop.lease_allows(lease, None, "lane-x"))
        self.assertFalse(loop.lease_allows(lease, "h:a:2", "lane-y"))
        self.assertFalse(loop.lease_allows(lease, None, None))
        # A named lease must be the live one: a lapsed or unknown id never runs, whoever the holder is.
        self.assertFalse(loop.lease_allows(None, "h:a:1", None))
        self.assertFalse(loop.lease_allows(lease, "h:a:2", "lane-x"))

    @_fork_case("LeaseIds")
    def test_free_for_a_new_lease(self):
        now = time.time()
        self.assertTrue(loop.lease_free({"slot": "a", "ready": True, "lease": None}, now))
        self.assertTrue(loop.lease_free({"slot": "a", "ready": True, "lease": {"expires_at": now - 1}}, now))
        self.assertFalse(loop.lease_free({"slot": "a", "ready": True, "lease": {"expires_at": now + 60}}, now))
        self.assertFalse(loop.lease_free({"slot": "a", "ready": False, "lease": None}, now))
        # A slot that lacks what a lease needs is never handed out, though it is set up and unleased.
        self.assertFalse(loop.lease_free({"slot": "a", "ready": True, "lease": None, "state": "unhealthy",
                                          "unhealthy": ["no side-instance.sh"]}, now))


class BuildTools(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is BuildTools:
            _ensure_fork_pool()

    def runner(self, py="3.13", xcode_rc=0):
        def run(argv, **kw):
            if argv[0] == "xcodebuild":
                return types.SimpleNamespace(returncode=xcode_rc, stdout="", stderr="xcode-select: error")
            return types.SimpleNamespace(returncode=0, stdout=py + "\n", stderr="")
        return run

    @_fork_case("BuildTools")
    def test_python_under_3_10_is_unmet(self):
        got = loop.build_tools_unmet(which=lambda n: "/usr/bin/python3", run=self.runner("3.9"), system="Linux")
        self.assertEqual(len(got), 1)
        self.assertIn("python3 is 3.9", got[0])

    @_fork_case("BuildTools")
    def test_a_good_python_and_xcode_are_met(self):
        self.assertEqual(loop.build_tools_unmet(which=lambda n: "/p", run=self.runner("3.10"), system="Darwin"), [])

    @_fork_case("BuildTools")
    def test_no_python_or_a_broken_xcode_is_unmet(self):
        self.assertIn("no python3", loop.build_tools_unmet(which=lambda n: None, run=self.runner(), system="Linux")[0])
        got = loop.build_tools_unmet(which=lambda n: "/p", run=self.runner(xcode_rc=1), system="Darwin")
        self.assertIn("xcodebuild -version exits 1", got[0])

    @_fork_case("BuildTools")
    def test_a_slot_with_old_python_reads_unmet(self):
        with tempfile.TemporaryDirectory() as raw, mock.patch.dict(os.environ, {"HOME": raw}), \
                mock.patch.object(loop, "build_tools_unmet", return_value=["python3 is 3.9"]), \
                mock.patch.object(loop, "capture_refusal", return_value=None):
            p = loop.slot_paths("a")
            (p["checkout"] / "scripts/cmux-next").mkdir(parents=True)
            (p["checkout"] / "scripts/cmux-next/side-instance.sh").write_text("")
            self.assertEqual(loop.slot_unmet(p, {"ready": True}), ["python3 is 3.9"])


class StandaloneCopy(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is StandaloneCopy:
            _ensure_fork_pool()

    """loop.py runs as one file on a slot Mac (~/.cache/cmux-loop/loop-HASH.py) and in warm-slot's state folder: the
    lease died on FileNotFoundError ~/.cache/measure/unattended_capture.py when it read the gate beside a checkout."""

    ENVS = ({}, {"CI": "true"}, {"CI": "false"}, {"CMUX_CI_JOB_ID": "j"}, {"GITHUB_ACTIONS": "true"},
            {"CI": "1", "CMUX_CAPTURE_ATTENDED": "1"}, {"CI": "0"})

    @_fork_case("StandaloneCopy")
    def test_inline_rule_matches_the_gate(self):
        gate_path = SCRIPT.parents[1] / "measure/unattended_capture.py"
        spec = importlib.util.spec_from_file_location("unattended_capture_ref", gate_path)
        gate = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(gate)
        with tempfile.TemporaryDirectory() as raw:
            plist = Path(raw) / "managed.plist"
            import plistlib
            for bypass in (None, True, False):
                if bypass is None:
                    managed = Path(raw) / "missing.plist"
                else:
                    plist.write_bytes(plistlib.dumps({gate.BYPASS_KEY: bypass}))
                    managed = plist
                for env in self.ENVS:
                    self.assertEqual(loop.capture_refusal_inline(env, managed), gate.capture_refusal(env, managed),
                                     (env, bypass))
        self.assertEqual(loop._CAPTURE_BYPASS_KEY, gate.BYPASS_KEY)
        self.assertEqual(loop._CAPTURE_MANAGED, gate.MANAGED)

    @_fork_case("StandaloneCopy")
    def test_a_lone_copy_answers_and_reads_its_slot_healthy(self):
        import shutil
        import subprocess
        import sys
        with tempfile.TemporaryDirectory() as raw:
            home = Path(raw)
            lone = home / ".cache/cmux-loop/loop-0123456789abcdef.py"
            lone.parent.mkdir(parents=True)
            shutil.copy2(SCRIPT, lone)
            probe = ("import importlib.util, json, sys\n"
                     "spec = importlib.util.spec_from_file_location('lone', sys.argv[1])\n"
                     "m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)\n"
                     "p = m.slot_paths('a')\n"
                     "(p['checkout'] / 'scripts/cmux-next').mkdir(parents=True)\n"
                     "(p['checkout'] / 'scripts/cmux-next/side-instance.sh').write_text('')\n"
                     "print(json.dumps({'gate': str(m.capture_gate_path()), 'refusal': m.capture_refusal(),"
                     " 'unmet': m.slot_unmet(p, {'ready': True})}))\n")
            env = {"HOME": str(home), "PATH": os.environ.get("PATH", "/usr/bin:/bin"), "CI": "true"}
            done = subprocess.run([sys.executable, "-I", "-c", probe, str(lone)], env=env, capture_output=True,
                                  text=True, timeout=60)
            self.assertEqual(done.returncode, 0, done.stderr)
            out = json.loads(done.stdout.strip().splitlines()[-1])
            self.assertEqual(out["gate"], "None")
            self.assertEqual(out["unmet"], [])
            self.assertIn("unattended Mac", out["refusal"] or "")

    # ioreg exists only on a Mac; status reads the console user through it, so the probe is stubbed to run anywhere.
    @mock.patch.object(loop, "on_console_user", lambda: "")
    @_fork_case("StandaloneCopy")
    def test_missing_prerequisites_read_unhealthy_and_lease_refuses(self):
        with tempfile.TemporaryDirectory() as raw:
            old_home = os.environ.get("HOME")
            os.environ["HOME"] = raw
            saved = loop.capture_refusal
            try:
                p = loop.slot_paths("a")
                p["cache"].mkdir(parents=True)
                loop.save_state(p, {"slot": "a", "ready": True})
                buf = io.StringIO()
                with redirect_stdout(buf):
                    loop.remote_status(argparse.Namespace(fast=True, json=True))
                row = json.loads(buf.getvalue())["slots"][0]
                self.assertEqual(row["state"], "unhealthy")
                self.assertIn("side-instance.sh", row["unhealthy"][0])
                self.assertFalse(loop.lease_free(dict(row, host="h"), time.time()))

                (p["checkout"] / "scripts/cmux-next").mkdir(parents=True)
                (p["checkout"] / "scripts/cmux-next/side-instance.sh").write_text("")

                def broken():
                    raise FileNotFoundError("unattended_capture.py")
                loop.capture_refusal = broken
                buf = io.StringIO()
                with redirect_stdout(buf):
                    code = loop.remote_lease(argparse.Namespace(slot="a", id="h:a:1", holder="x", branch="b", pr=None,
                                                                sha=None, release=False, ttl=60))
                out = json.loads(buf.getvalue())
                self.assertEqual(code, loop.EXIT_NONE_FREE)
                self.assertIn("capture gate does not load", out["error"])
                self.assertIn("next", out)
                self.assertIsNone(loop.read_lease(p), "a refused lease takes nothing")
                # A gate that breaks mid-lease skips the capture instead of raising.
                self.assertTrue(loop.shot(p, "a", str(Path(raw) / "x.png"))["skipped"])

                # Any crash after the lease was written gives the slot back instead of leaving it leased.
                loop.capture_refusal = saved
                saved_fetch, saved_preempt = loop.fetch_target, loop.preempt_keep_warm
                loop.preempt_keep_warm = lambda p: None

                def crash(p, args):
                    raise FileNotFoundError("~/.cache/measure/unattended_capture.py")
                loop.fetch_target = crash
                try:
                    buf = io.StringIO()
                    with redirect_stdout(buf):
                        code = loop.remote_lease(argparse.Namespace(slot="a", id="h:a:2", holder="x", branch="b",
                                                                    pr=None, sha=None, release=False, ttl=60))
                finally:
                    loop.fetch_target, loop.preempt_keep_warm = saved_fetch, saved_preempt
                self.assertEqual(code, 1)
                self.assertIn("given back", json.loads(buf.getvalue().strip().splitlines()[-1])["error"])
                self.assertIsNone(loop.read_lease(p), "a crashed lease leaves no lease behind")
            finally:
                loop.capture_refusal = saved
                if old_home is None:
                    os.environ.pop("HOME", None)
                else:
                    os.environ["HOME"] = old_home


class FakeClock:
    """Stands in for loop's `time` module: time() is the test's, the rest (sleep, monotonic, strftime) is real."""

    def __init__(self):
        self.now = time.time()

    def time(self) -> float:
        return self.now

    def __getattr__(self, name):
        return getattr(time, name)


class LeaseFileAndKeepWarm(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is LeaseFileAndKeepWarm:
            _ensure_fork_pool()

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.old_home = os.environ.get("HOME")
        os.environ["HOME"] = str(self.home)
        self.p = loop.slot_paths("a")
        self.p["cache"].mkdir(parents=True)
        loop.save_state(self.p, {"slot": "a", "ready": True, "built_sha": "x", "last": {"ts": time.time()}})
        self.saved = {k: getattr(loop, k) for k in ("trim_disk", "refresh_slot", "web_off", "side",
                                                     "host_capacity", "windowserver_check", "always_on")}
        self.refreshed = []
        loop.trim_disk = lambda slots: {"low": False}
        loop.refresh_slot = lambda p, state, exact_tip, owner: self.refreshed.append(owner) or {"slot": state["slot"]}
        loop.web_off = lambda p, state: None
        loop.host_capacity = lambda: {"cpu": {"startable": True, "load": [0.0], "cores": 4}}
        loop.windowserver_check = lambda: {"ok": True}
        loop.always_on = lambda: False
        # The slot's checkout is not here: stopping its side instance would run a script that is not.
        loop.side = lambda p, *args, **kw: types.SimpleNamespace(returncode=0, stdout="not running", stderr="")

    def tearDown(self):
        if not hasattr(self, "saved"):
            return
        # A beat a test left running (its stop is set) must end before its slot's files go.
        for t in loop.threading.enumerate():
            if t.name in ("initial-lease-beat", "push-lease-beat", "test-lease-beat"):
                t.join(5)
        for k, v in self.saved.items():
            setattr(loop, k, v)
        if self.old_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self.old_home
        self.tmp.cleanup()

    def fake_clock(self) -> "FakeClock":
        """loop's wall clock, moved only by the test. The beats are real threads, so a stall longer than a 0.3 s TTL
        lapsed a claim for good on a loaded runner (5 of 20 packed runs failed on 2026-12-16); on this clock a stall
        only delays the next beat, and each test waits for the beat it needs."""
        clock = FakeClock()
        patcher = mock.patch.object(loop, "time", clock)
        patcher.start()
        self.addCleanup(patcher.stop)
        return clock

    def wait_for_beat(self, until: float) -> None:
        """Wait (real time, bounded) until the slot's lease record runs to UNTIL on the fake clock."""
        deadline = time.monotonic() + 20
        while (loop.read_lease(self.p) or {}).get("expires_at", 0) < until - 1e-6:
            self.assertLess(time.monotonic(), deadline, f"no beat renewed the lease to {until}")
            time.sleep(0.01)

    def keep_warm(self) -> dict:
        buf = io.StringIO()
        with redirect_stdout(buf):
            loop.remote_keep_warm(argparse.Namespace(idle_after=600, idle_release=loop.IDLE_RELEASE_S, json=True))
        return json.loads(buf.getvalue().strip().splitlines()[-1])

    @_fork_case("LeaseFileAndKeepWarm")
    def test_lease_lifecycle(self):
        lease = {"id": "h:a:1", "holder": "x", "expires_at": time.time() + 60}
        loop.write_lease(self.p, lease)
        self.assertEqual(loop.live_lease(self.p)["id"], "h:a:1")
        lease["expires_at"] = time.time() - 1
        loop.write_lease(self.p, lease)
        self.assertIsNone(loop.live_lease(self.p))
        self.assertEqual(loop.read_lease(self.p)["id"], "h:a:1", "a lapsed lease stays until keep-warm frees it")
        loop.write_lease(self.p, None)
        self.assertIsNone(loop.read_lease(self.p))

    @_fork_case("LeaseFileAndKeepWarm")
    def test_keep_warm_leaves_a_live_lease_alone(self):
        loop.write_lease(self.p, {"id": "h:a:1", "holder": "x", "expires_at": time.time() + 600})
        out = self.keep_warm()
        self.assertEqual(self.refreshed, [])
        self.assertIn("leased", out["slots"][0]["skipped"])
        self.assertIsNotNone(loop.read_lease(self.p))

    @_fork_case("LeaseFileAndKeepWarm")
    def test_keep_warm_frees_a_lapsed_lease_and_resets_at_once(self):
        # The slot was pushed to a minute ago (not idle), but a lapsed lease resets it anyway.
        loop.write_lease(self.p, {"id": "h:a:1", "holder": "dead", "expires_at": time.time() - 5})
        out = self.keep_warm()
        self.assertIsNone(loop.read_lease(self.p))
        self.assertEqual(self.refreshed, [loop.KEEP_WARM_OWNER])
        self.assertEqual(out["slots"][0]["expired"], "h:a:1")

    @_fork_case("LeaseFileAndKeepWarm")
    def test_push_to_a_leased_slot_needs_the_lease(self):
        loop.write_lease(self.p, {"id": "h:a:1", "holder": "x", "expires_at": time.time() + 600})
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = loop.remote_apply(argparse.Namespace(slot="a", sha="y", fetch=None, want_sha=None, branch="b",
                                                        rebuild=False, background=False, json=True, lease="h:a:2",
                                                        holder="other"))
        self.assertEqual(code, loop.EXIT_LEASED)
        self.assertIn("leased", json.loads(buf.getvalue())["error"])

    def push_under(self, lease_id):
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = loop.remote_apply(argparse.Namespace(slot="a", sha="y", fetch=None, want_sha=None, branch="b",
                                                        rebuild=False, background=False, json=True, lease=lease_id,
                                                        holder="x"))
        return code, json.loads(buf.getvalue())

    @_fork_case("LeaseFileAndKeepWarm")
    def test_a_push_under_a_lapsed_lease_is_refused(self):
        # 2026-12-16: a push under a lease id that had lapsed minutes before rebuilt the slot unrefused.
        loop.write_lease(self.p, {"id": "h:a:1", "holder": "x", "expires_at": time.time() - 30})
        code, out = self.push_under("h:a:1")
        self.assertEqual(code, loop.EXIT_LEASED)
        self.assertIn("lease h:a:1 is lapsed at", out["error"])
        self.assertIn("not leased", out["error"])

    @_fork_case("LeaseFileAndKeepWarm")
    def test_a_push_under_an_unknown_lease_is_refused(self):
        code, out = self.push_under("h:a:9")
        self.assertEqual(code, loop.EXIT_LEASED)
        self.assertIn("lease h:a:9 is unknown on this slot", out["error"])
        loop.write_lease(self.p, {"id": "h:a:2", "holder": "x", "expires_at": time.time() + 600})
        code, out = self.push_under("h:a:9")  # the same holder's other lease is not this one
        self.assertEqual(code, loop.EXIT_LEASED)
        self.assertIn("leased to x", out["error"])

    def rollback_under(self, lease_id):
        calls = []
        loop.side = lambda p, *args, **kw: calls.append(args) or types.SimpleNamespace(returncode=0, stdout="",
                                                                                        stderr="")
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = loop.remote_side(argparse.Namespace(slot="a", op="rollback", lease=lease_id, holder="x", to=None))
        return code, json.loads(buf.getvalue().strip().splitlines()[-1]), calls

    @_fork_case("LeaseFileAndKeepWarm")
    def test_a_rollback_under_a_lapsed_or_unknown_lease_is_refused_and_leaves_the_slot(self):
        state = loop.load_state(self.p)
        loop.write_lease(self.p, {"id": "h:a:1", "holder": "x", "expires_at": time.time() - 30})
        code, out, calls = self.rollback_under("h:a:1")
        self.assertEqual((code, calls), (5, []))
        self.assertIn("lease h:a:1 is lapsed at", out["error"])
        code, out, calls = self.rollback_under("h:a:9")
        self.assertEqual((code, calls), (5, []))
        self.assertIn("lease h:a:9 is unknown on this slot", out["error"])
        self.assertEqual(loop.load_state(self.p), state)
        with mock.patch.object(loop, "app_commit", lambda p, slot: "c"), \
                mock.patch.object(loop, "health", lambda p, slot: {"ok": True}):
            code, out, calls = self.rollback_under(None)  # no lease named, none live: as before
        self.assertEqual(code, 0)
        self.assertEqual(calls[0][0], "rollback")

    @_fork_case("LeaseFileAndKeepWarm")
    def test_a_refusal_returns_the_lease_it_named(self):
        # A push checked against x's lease; y took the slot before the refusal: words and lease field both say y.
        loop.write_lease(self.p, {"id": "h:a:2", "holder": "y", "expires_at": time.time() + 600})
        words, lease = loop.lease_refusal(self.p, "a", "h:a:1", "push")
        self.assertIn("leased to y", words)
        self.assertEqual(lease["holder"], "y")
        loop.write_lease(self.p, {"id": "h:a:2", "holder": "y", "expires_at": time.time() - 1})
        self.assertIsNone(loop.lease_refusal(self.p, "a", "h:a:1", "push")[1])
        code, out = self.push_under("h:a:1")
        self.assertEqual((code, out["lease"]), (loop.EXIT_LEASED, None))

    @_fork_case("LeaseFileAndKeepWarm")
    def test_a_refusal_for_a_lease_gone_since_the_check_says_so(self):
        # The check saw y's live lease; it lapsed before the message: no "leased to None until 00:00:00Z".
        loop.write_lease(self.p, {"id": "h:a:2", "holder": "y", "expires_at": time.time() - 1})
        self.assertEqual(loop.lease_refusal(self.p, "a", None, "push")[0], "slot-a was leased when checked and is not now; push again")
        loop.write_lease(self.p, None)
        self.assertNotIn("None", loop.lease_refusal(self.p, "a", None, "roll back")[0])

    @_fork_case("LeaseFileAndKeepWarm")
    def test_a_refusal_names_the_holder_from_the_record_it_classified(self):
        # The id lapsed and someone else took the slot after the caller's check: the refusal says so.
        loop.write_lease(self.p, {"id": "h:a:2", "holder": "y", "expires_at": time.time() + 600})
        self.assertIn("is unknown on this slot; slot-a is leased to y", loop.lease_refusal(self.p, "a", "h:a:1", "push")[0])
        loop.write_lease(self.p, {"id": "h:a:1", "holder": "x", "expires_at": time.time() - 30})
        self.assertIn("is lapsed at", loop.lease_refusal(self.p, "a", "h:a:1", "push")[0])
        self.assertIn("slot-a is not leased", loop.lease_refusal(self.p, "a", "h:a:1", "push")[0])

    def busy_wait_for(self, owner, holder, busy_owner):
        """The wait_s remote_apply asks of the slot's lock when `busy_owner` holds it."""
        loop.write_lease(self.p, {"id": "h:a:2", "holder": holder, "expires_at": time.time() + 600})
        held = loop.load_state(self.p)
        held.update(busy=True, owner=busy_owner, busy_pid=1, busy_since=time.time())
        loop.save_state(self.p, held)
        seen = []

        class Stop(Exception):
            pass

        class FakeBusy:
            def __init__(self, p, state, owner, wait_s=0, slot=None):
                seen.append(wait_s)
                raise Stop()

        saved = {k: getattr(loop, k) for k in ("Busy", "preempt_keep_warm", "host_idle")}
        try:
            loop.Busy, loop.preempt_keep_warm, loop.host_idle = FakeBusy, (lambda p: None), (lambda state: True)
            with redirect_stdout(io.StringIO()):
                try:
                    loop.remote_apply(argparse.Namespace(slot="a", sha="y", fetch=None, want_sha=None, branch="b",
                                                         rebuild=False, background=False, json=True, lease="h:a:2",
                                                         holder=holder, owner=owner))
                except Stop:
                    pass
        finally:
            for k, v in saved.items():
                setattr(loop, k, v)
        return seen[0] if seen else None

    @_fork_case("LeaseFileAndKeepWarm")
    def test_a_lease_waits_for_its_own_holders_earlier_setup(self):
        """2026-12-16: a new lease by the same holder was refused "slot busy (lease NAME's setup)" while that
        holder's earlier lease's setup still ran."""
        self.assertEqual(self.busy_wait_for("lease x", "x", "lease x"), loop.HOLDER_WAIT_S)

    @_fork_case("LeaseFileAndKeepWarm")
    def test_a_lease_still_refuses_behind_another_holders_setup(self):
        self.assertEqual(self.busy_wait_for("lease x", "x", "lease other"), 0)

    @_fork_case("LeaseFileAndKeepWarm")
    def test_low_disk_lease_refusal_gives_back_the_claim(self):
        saved = {k: getattr(loop, k) for k in ("slot_unmet", "fetch_target", "preempt_keep_warm", "remote_apply")}
        try:
            loop.slot_unmet = lambda p, state: []
            loop.fetch_target = lambda p, args: ("sha", "branch")
            loop.preempt_keep_warm = lambda p: None

            def refused(args):
                print(json.dumps({"ok": False, "disk_refused": True,
                                  "error": "disk admission refused for lease: 1.0 GiB free"}))
                return 1

            loop.remote_apply = refused
            buf = io.StringIO()
            with redirect_stdout(buf):
                code = loop.remote_lease(argparse.Namespace(slot="a", id="h:a:disk", holder="x", branch="b",
                                                            pr=None, sha=None, release=False, ttl=60))
            out = json.loads(buf.getvalue().strip().splitlines()[-1])
        finally:
            for k, v in saved.items():
                setattr(loop, k, v)
        self.assertEqual(code, 1)
        self.assertTrue(out["apply"]["disk_refused"])
        self.assertIsNone(out["lease"])
        self.assertIsNone(loop.read_lease(self.p))

    @_fork_case("LeaseFileAndKeepWarm")
    def test_a_build_longer_than_the_ttl_keeps_its_own_lease(self):
        """2026-12-16: a 1320 s build under a 1200 s TTL: keep-warm lapsed the claim mid-build and the lease failed
        "initial lease lost or expired; lease again" on a build that succeeded. The claim now beats while it builds."""
        saved = {k: getattr(loop, k) for k in ("slot_unmet", "fetch_target", "preempt_keep_warm", "remote_apply")}
        ticks = []
        try:
            loop.slot_unmet = lambda p, state: []
            loop.fetch_target = lambda p, args: ("sha", "branch")
            loop.preempt_keep_warm = lambda p: None

            clock = self.fake_clock()

            def slow(args):
                for _ in range(4):  # four steps of 0.3 s under a 0.4 s TTL, with keep-warm ticking in between
                    clock.now += 0.3
                    self.wait_for_beat(clock.now + 0.4)
                    self.keep_warm()
                    ticks.append(loop.read_lease(self.p))
                print(json.dumps({"ok": False, "disk_refused": True, "error": "stop after the build"}))
                return 1

            loop.remote_apply = slow
            buf = io.StringIO()
            with redirect_stdout(buf):
                code = loop.remote_lease(argparse.Namespace(slot="a", id="h:a:long", holder="x", branch="b",
                                                            pr=None, sha=None, release=False, ttl=0.4))
            out = json.loads(buf.getvalue().strip().splitlines()[-1])
        finally:
            for k, v in saved.items():
                setattr(loop, k, v)
        self.assertNotIn("lost or expired", out.get("error") or "")
        self.assertEqual(out["apply"]["error"], "stop after the build")  # it got past the build with its claim
        self.assertTrue(all(t and t["id"] == "h:a:long" for t in ticks), ticks)  # keep-warm never lapsed it
        self.assertEqual(code, 1)

    def lease_with_app(self, app, rung, changed):
        """A lease whose apply says ok at `rung` while the running app's CMUXCommit is `app`."""
        names = ("slot_unmet", "fetch_target", "preempt_keep_warm", "remote_apply", "health", "shot", "app_commit",
                 "changed_files")
        saved = {k: getattr(loop, k) for k in names}
        try:
            loop.slot_unmet = lambda p, state: []
            loop.fetch_target = lambda p, args: ("6446f6fa", "branch")
            loop.preempt_keep_warm = lambda p: None
            loop.remote_apply = lambda args: print(json.dumps({"ok": True, "rung": rung})) or 0
            loop.health = lambda p, slot: {"ok": True}
            loop.shot = lambda p, slot, png: {"ok": True}
            loop.app_commit = lambda p, slot: app
            loop.changed_files = lambda p, old, new: changed
            buf = io.StringIO()
            with redirect_stdout(buf):
                code = loop.remote_lease(argparse.Namespace(slot="a", id="h:a:sha", holder="x", branch="b",
                                                            pr=None, sha=None, release=False, ttl=60))
            return code, json.loads(buf.getvalue().strip().splitlines()[-1])
        finally:
            for k, v in saved.items():
                setattr(loop, k, v)

    @_fork_case("LeaseFileAndKeepWarm")
    def test_applied_means_the_running_app_is_the_asked_sha(self):
        """2026-12-16: a lease at 6446f6fa reported applied, rung none, while the app's --version said 5a62d4d4."""
        code, out = self.lease_with_app("5a62d4d4", "none", [("M", "Packages/x/Sources/CmuxNextA/A.swift")])
        self.assertEqual(code, 1)
        self.assertFalse(out["ok"])
        self.assertIn("the app runs 5a62d4d4, not the asked 6446f6fa", out["error"])

    @_fork_case("LeaseFileAndKeepWarm")
    def test_rung_none_is_applied_when_only_unbuilt_files_differ_from_the_app(self):
        code, out = self.lease_with_app("5a62d4d4", "none", [("M", "docs/notes.md")])
        self.assertEqual((code, out["ok"]), (0, True), out)

    @_fork_case("LeaseFileAndKeepWarm")
    def test_a_live_patch_on_an_older_build_is_applied(self):
        code, out = self.lease_with_app("5a62d4d4", "swift-live", [("M", "Packages/x/Sources/CmuxNextA/A.swift")])
        self.assertEqual((code, out["ok"]), (0, True), out)

    @_fork_case("LeaseFileAndKeepWarm")
    def test_the_initial_beat_renews_only_its_own_live_claim_and_stops_at_hand_over(self):
        clock = self.fake_clock()
        mine = {"id": "h:a:1", "holder": "x", "taken_at": clock.now, "expires_at": clock.now + 0.3}
        loop.write_lease(self.p, dict(mine))
        stop = loop.threading.Event()
        beat = loop.threading.Thread(target=loop.keep_initial_lease, args=(self.p, dict(mine), 0.3, stop),
                                     name="test-lease-beat", daemon=True)
        beat.start()
        for _ in range(4):  # 1.0 s on, past three TTLs: still held
            clock.now += 0.25
            self.wait_for_beat(clock.now + 0.3)
        stop.set()
        beat.join(5)
        self.assertFalse(beat.is_alive())
        clock.now += 0.5
        self.assertIsNone(loop.live_lease(self.p))  # no beat after hand-over
        other = {"id": "h:a:2", "holder": "y", "taken_at": clock.now, "expires_at": clock.now + 0.3}
        loop.write_lease(self.p, dict(other))
        stop = loop.threading.Event()
        beat = loop.threading.Thread(target=loop.keep_initial_lease, args=(self.p, dict(mine), 0.3, stop),
                                     name="test-lease-beat", daemon=True)
        beat.start()
        clock.now += 0.1
        time.sleep(0.5)  # several beats' time
        stop.set()
        beat.join(5)
        self.assertEqual(loop.read_lease(self.p)["expires_at"], other["expires_at"])  # someone else's: untouched

    @_fork_case("LeaseFileAndKeepWarm")
    def test_a_holders_push_keeps_its_lease_alive_through_its_build(self):
        """2026-12-16: a 600 s lease lapsed at 17:16:42Z in its holder's rebuild that began 17:12:25Z."""
        clock = self.fake_clock()
        mine = {"id": "h:a:1", "holder": "x", "taken_at": clock.now, "expires_at": clock.now + 0.3, "ttl": 0.3}
        loop.write_lease(self.p, dict(mine))
        saved = {k: getattr(loop, k) for k in ("slot_paths", "_remote_apply")}
        seen = []

        def build(steps):
            def apply(args):
                for _ in range(steps):  # 1.0 s on, past three TTLs
                    clock.now += 0.25
                    self.wait_for_beat(clock.now + 0.3)
                seen.append(loop.live_lease(self.p))
                return 0
            return apply

        def unbeaten(args):
            clock.now += 0.25
            time.sleep(0.5)  # several beats' time: a beat here would run the lease to now + 0.3
            clock.now += 0.25
            seen.append(loop.live_lease(self.p))
            return 0

        try:
            loop.slot_paths = lambda slot: self.p
            loop._remote_apply = build(4)
            code = loop.remote_apply(argparse.Namespace(slot="a", lease="h:a:1", owner=None))
            self.assertEqual(code, 0)
            self.assertIsNotNone(seen[0])  # still held
            loop.write_lease(self.p, dict(mine, expires_at=clock.now + 0.3))
            seen.clear()
            loop._remote_apply = unbeaten
            loop.remote_apply(argparse.Namespace(slot="a", lease="h:a:1", owner="lease x"))
            self.assertIsNone(seen[0])  # the lease's own setup beats in remote_lease, not here
        finally:
            for k, v in saved.items():
                setattr(loop, k, v)


class ProbeTimeoutIsNotUnset(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is ProbeTimeoutIsNotUnset:
            _ensure_fork_pool()

    """2026-12-16: three set-up slots were refused "no slot a set up" because their busy host's 30 s status probe
    timed out; the host's own lease record now decides, and the refusal says the host was unread."""

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.saved = {k: getattr(loop, k) for k in ("all_slots", "remote")}
        self.calls = []
        loop.all_slots = lambda hosts: [{"host": h, "slot": None, "error": "ssh busy: no answer in 30 s"} for h in hosts]

        def remote(host, op, **kw):
            self.calls.append((host, op))
            return loop.subprocess.CompletedProcess(["ssh", host], loop.EXIT_NONE_FREE,
                                                    json.dumps({"ok": False, "error": "leased to x"}) + "\n", "")
        loop.remote = remote

    def tearDown(self):
        if not hasattr(self, "saved"):
            return
        for k, v in self.saved.items():
            setattr(loop, k, v)

    def lease(self, **kw):
        args = argparse.Namespace(**{"host": "busy", "slot": "a", "pr": None, "branch": "b", "sha": None,
                                     "holder": "x", "ttl": 60, "release": False, "idle_release": None,
                                     "json": True, **kw})
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = loop.cmd_lease(args)
        return code, json.loads(buf.getvalue().strip().splitlines()[-1])

    @_fork_case("ProbeTimeoutIsNotUnset")
    def test_a_named_slot_on_an_unread_host_is_asked_on_the_host(self):
        code, out = self.lease()
        self.assertEqual([(h, op[:3]) for h, op in self.calls], [("busy", ["lease", "--slot", "a"])])
        self.assertEqual((code, out["error"]), (loop.EXIT_NONE_FREE, "leased to x"))  # the host's own answer

    @_fork_case("ProbeTimeoutIsNotUnset")
    def test_an_unread_host_is_never_called_not_set_up(self):
        code, out = self.lease(slot=None)
        self.assertEqual(self.calls, [])
        self.assertEqual(code, loop.EXIT_NONE_FREE)
        self.assertNotIn("set up", out["error"])
        self.assertIn("did not answer the status probe", out["error"])
        self.assertIn("did not answer", loop.no_free_error(loop.all_slots(["busy"]), "a", time.time()))


class LostSshLeaseReadsTheHostRecord(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is LostSshLeaseReadsTheHostRecord:
            _ensure_fork_pool()

    """hosted#5527, 2026-12-16: the lease call's ssh exited 255 and the client said "no free slot" while the host had
    taken the lease and was building for it. The host's own lease record now decides."""

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.saved = {k: getattr(loop, k) for k in ("all_slots", "remote", "remote_json")}
        self.lease_ids = []
        loop.all_slots = lambda hosts: [{"host": h, "slot": "a", "ready": True, "state": "free"} for h in hosts]

        def remote(host, op, **kw):
            self.lease_ids.append(op[op.index("--id") + 1])
            return loop.subprocess.CompletedProcess(["ssh", host], loop.UNREACHABLE, "", "ssh: Operation timed out")
        loop.remote = remote
        self.sleeps = mock.patch.object(loop.time, "sleep", lambda _s: None)
        self.sleeps.start()

    def tearDown(self):
        if not hasattr(self, "saved"):
            return
        self.sleeps.stop()
        for k, v in self.saved.items():
            setattr(loop, k, v)

    def lease(self, answers, **kw):
        answers = iter(answers)
        loop.remote_json = lambda host, op, timeout=60: (lambda a: a(self.lease_ids[-1]) if callable(a) else a)(
            next(answers))
        args = argparse.Namespace(**{"host": "slow", "slot": "a", "pr": None, "branch": None, "sha": "abc123",
                                     "holder": "x", "ttl": 60, "release": False, "idle_release": None, "json": True,
                                     **kw})
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = loop.cmd_lease(args)
        return code, json.loads(buf.getvalue().strip().splitlines()[-1])

    @_fork_case("LostSshLeaseReadsTheHostRecord")
    def test_a_lease_the_host_took_is_the_answer_after_its_build(self):
        def row(busy):
            return lambda lid: {"slots": [{"slot": "a", "busy": busy, "lease": {"id": lid},
                                            "last": {"sha": "abc123", "ok": True, "rung": "rebuild"}}]}
        code, out = self.lease([{"error": "no answer in 60 s"}, row(True), row(False)])
        self.assertEqual(code, 0)
        self.assertTrue(out["ok"] and out["shows_sha"])
        self.assertEqual(out["lease"]["id"], self.lease_ids[-1])
        self.assertIn("release --lease", out["release"])

    @staticmethod
    def row(busy=False, sha="abc123", ok=True, error=None, lease_sha=None, built=False, last_sha=None):
        def answer(lid):
            lease = {"id": lid, "sha": lease_sha}
            if built:
                lease["built"] = {"at": 1.0, "sha": sha, "ok": ok, "error": error}
            return {"slots": [{"slot": "a", "busy": busy, "lease": lease,
                               "last": {"sha": last_sha or sha, "ok": ok, "rung": "rebuild", "error": error}}]}
        return answer

    @_fork_case("LostSshLeaseReadsTheHostRecord")
    def test_f1_a_sha_mismatch_or_a_running_build_exits_1(self):
        code, out = self.lease([self.row(sha="old999", built=True)])
        self.assertEqual((code, out["ok"]), (1, False))
        with mock.patch.object(loop, "LOST_LEASE_BUILD_WAIT_S", 0.0):
            code, out = self.lease([self.row(busy=True)])
        self.assertEqual((code, out["ok"]), (1, False))
        self.assertIn("still running", out["error"])

    @_fork_case("LostSshLeaseReadsTheHostRecord")
    def test_f2_under_a_branch_the_lease_is_judged_by_the_sha_the_host_resolved(self):
        code, out = self.lease([self.row(sha="old999", lease_sha="new111", built=True)], sha=None, branch="b")
        self.assertEqual((code, out["want_sha"]), (1, "new111"))
        self.assertIn("not the lease's new111", out["error"])
        code, out = self.lease([self.row(sha="new111", lease_sha="new111")], sha=None, branch="b")
        self.assertEqual((code, out["ok"]), (0, True))

    @_fork_case("LostSshLeaseReadsTheHostRecord")
    def test_f3_one_read_without_the_lease_is_not_never_taken(self):
        code, out = self.lease([{"slots": [{"slot": "a", "lease": None}]}, self.row()])
        self.assertEqual((code, out["ok"]), (0, True))
        self.assertEqual(out["lease"]["id"], self.lease_ids[-1])

    @_fork_case("LostSshLeaseReadsTheHostRecord")
    def test_f4_a_failed_build_keeps_the_sha_mismatch_in_its_error(self):
        code, out = self.lease([self.row(sha="old999", ok=False, error="cargo failed", built=True)])
        self.assertEqual(code, 1)
        self.assertIn("not the lease's abc123", out["error"])
        self.assertIn("cargo failed", out["error"])

    @_fork_case("LostSshLeaseReadsTheHostRecord")
    def test_a_host_that_answers_without_the_lease_is_not_taken(self):
        code, out = self.lease([{"slots": [{"slot": "a", "lease": None}]}] * loop.LOST_LEASE_ABSENT_READS)
        self.assertEqual(code, loop.EXIT_NONE_FREE)
        self.assertNotIn("maybe_lease", out)

    @_fork_case("LostSshLeaseReadsTheHostRecord")
    def test_a_host_that_never_answers_names_the_lease_it_may_hold(self):
        code, out = self.lease([{"error": "no answer"}] * loop.LOST_LEASE_READS)
        self.assertEqual(code, loop.EXIT_NONE_FREE)
        self.assertEqual(out["maybe_lease"], self.lease_ids[-1])
        self.assertIn("may be held there", out["error"])


    @_fork_case("LostSshLeaseReadsTheHostRecord")
    def test_g1_a_lease_is_adopted_only_after_its_own_build_not_the_slots_earlier_one(self):
        # cmux#85836 review F1: an idle slot whose last build was an older commit read as the lease's answer before
        # the lease's own build had even started. The host's lease.built marker (or, from an older host, the
        # slot idle at the lease's commit) is what ends the wait.
        code, out = self.lease([self.row(sha="old999"),                        # taken, not fetched yet
                                self.row(sha="old999", lease_sha="new1111"),   # fetched, build not started
                                self.row(busy=True, sha="old999", lease_sha="new1111"),
                                self.row(sha="new1111", lease_sha="new1111", built=True, last_sha="new1111")],
                               sha=None, branch="b")
        self.assertEqual((code, out["ok"], out["sha"]), (0, True, "new1111"))
        code, out = self.lease([self.row(sha="old999", lease_sha="new1111"),
                                self.row(sha="new1111", lease_sha="new1111")], sha=None, branch="b")
        self.assertEqual((code, out["sha"]), (0, "new1111"))  # a host from before the marker

    @_fork_case("LostSshLeaseReadsTheHostRecord")
    def test_g2_a_short_asked_sha_matches_the_hosts_full_one(self):
        full = "abc1234" + "0" * 33
        code, out = self.lease([self.row(sha=full, lease_sha=full, built=True)], sha="abc1234")
        self.assertEqual((code, out["ok"], out["want_sha"], out["shows_sha"]), (0, True, full, True))
        self.assertTrue(loop.same_sha("ABC1234", full))
        self.assertFalse(loop.same_sha("abc12", full))  # under 7 characters is no commit name

    @_fork_case("LostSshLeaseReadsTheHostRecord")
    def test_g3_an_unanswered_read_breaks_a_run_of_absent_reads(self):
        absent = {"slots": [{"slot": "a", "lease": None}]}
        code, out = self.lease([absent, {"error": "no answer"}, absent, self.row(built=True)])
        self.assertEqual((code, out["ok"]), (0, True))
        self.assertEqual(out["lease"]["id"], self.lease_ids[-1])

    @_fork_case("LostSshLeaseReadsTheHostRecord")
    def test_g4_the_waits_sleep_is_read_at_the_call_so_tests_never_really_sleep(self):
        with mock.patch.object(loop.time, "sleep") as slept:
            loop.remote_json = lambda host, op, timeout=60: {"error": "no answer"}
            self.assertIsNone(loop.host_lease_record("h", "a", "h:a:1", reads=3))
        self.assertEqual(slept.call_count, 2)


class UnreachableHost(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is UnreachableHost:
            _ensure_fork_pool()

    """One slot Mac ssh cannot reach is reported and skipped; it no longer takes `status` down for the whole pool."""

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.real_run = loop.subprocess.run

    def tearDown(self):
        if not hasattr(self, "real_run"):
            return
        loop.subprocess.run = self.real_run

    def fake(self, down):
        def run(argv, *a, **kw):
            host = argv[argv.index("ssh") + 1 + len(loop.SSH_OPTS)] if "ssh" in argv else ""
            if host in down:
                if kw.get("text"):
                    return loop.subprocess.CompletedProcess(argv, 255, "", "ssh: connect to host: Operation timed out")
                return loop.subprocess.CompletedProcess(argv, 255, b"", b"ssh: connect to host: Operation timed out")
            if kw.get("text"):
                return loop.subprocess.CompletedProcess(argv, 0, json.dumps({"slots": [{"slot": "a", "ready": True}],
                                                                             "load": [1.0],
                                                                             "capacity": {"cpu": {"load_ratio": 0.125}},
                                                                             "disk": {"free_gb": 80.0, "low": False}}), "")
            return loop.subprocess.CompletedProcess(argv, 0, b"", b"")
        loop.subprocess.run = run

    @_fork_case("UnreachableHost")
    def test_status_keeps_the_reachable_host(self):
        self.fake({"down"})
        slots = loop.all_slots(["down", "up"])
        self.assertEqual([(s["host"], s.get("slot")) for s in slots], [("down", None), ("up", "a")])
        self.assertIn("timed out", slots[0]["error"])
        self.assertEqual(slots[1]["capacity"]["cpu"]["load_ratio"], 0.125)
        self.assertEqual(slots[1]["disk"]["free_gb"], 80.0)

    @_fork_case("UnreachableHost")
    def test_check_still_raises(self):
        self.fake({"down"})
        with self.assertRaises(loop.subprocess.CalledProcessError):
            loop.remote("down", ["status"], check=True)


class RemotePrebuildPreemption(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is RemotePrebuildPreemption:
            _ensure_fork_pool()

    @_fork_case("RemotePrebuildPreemption")
    def test_only_the_matching_background_process_yields(self):
        invocation = "python3 /Users/cmux/.cache/cmux-loop/loop-0123456789abcdef.py remote prebuild --slot b --pr 80436"
        cases = (
            ("prebuild pr/80436", invocation, 234, True),
            ("lease active", invocation, 234, False),
            ("prebuild pr/111", invocation, 234, False),
            ("prebuild pr/80436", invocation, 499, False),
            ("prebuild pr/80436", f"echo {invocation}", 234, False),
            ("prebuild pr/80436", invocation.replace("remote prebuild", "remote push"), 234, False),
        )
        for owner, command, actual_pgid, should_stop in cases:
            with self.subTest(owner=owner, command=command, pgid=actual_pgid), tempfile.TemporaryDirectory() as tmp:
                state = {"busy": True, "owner": owner, "busy_pid": 123, "busy_pgid": 234}
                fake_os = argparse.Namespace(getpgid=lambda p: 77 if p == 0 else actual_pgid,
                                             kill=mock.Mock(), killpg=mock.Mock())
                with (
                    mock.patch.object(loop, "load_state", return_value=state),
                    mock.patch.object(loop, "run", return_value=argparse.Namespace(stdout=command)),
                    mock.patch.object(loop, "descendants", return_value=[345, 123]),
                    mock.patch.object(loop, "os", fake_os),
                ):
                    result = loop.preempt_keep_warm({"lock": Path(tmp) / "slot.lock"}, wait_s=1)
                if should_stop:
                    self.assertEqual(result, "stopped keep-warm build 123")
                    self.assertEqual(fake_os.kill.call_args_list,
                                     [mock.call(345, signal.SIGTERM), mock.call(123, signal.SIGTERM)])
                    fake_os.killpg.assert_called_once_with(234, signal.SIGTERM)
                else:
                    self.assertIsNone(result)
                    fake_os.kill.assert_not_called()
                    fake_os.killpg.assert_not_called()


_FORK_CLASSES.update({"Classify": Classify, "SideEnv": SideEnv, "LeaseIds": LeaseIds, "BuildTools": BuildTools, "StandaloneCopy": StandaloneCopy, "LeaseFileAndKeepWarm": LeaseFileAndKeepWarm, "ProbeTimeoutIsNotUnset": ProbeTimeoutIsNotUnset, "LostSshLeaseReadsTheHostRecord": LostSshLeaseReadsTheHostRecord, "UnreachableHost": UnreachableHost, "RemotePrebuildPreemption": RemotePrebuildPreemption})


if __name__ == "__main__":
    unittest.main()
