#!/usr/bin/env python3
"""loop.py's leases and web rung: the lease file's lifecycle, who may push to a leased slot, keep-warm freeing a lapsed
lease (and leaving a live one alone), and webviews-only changes taking the web-live rung.

    python3 -m unittest scripts/cmux-next/tests/test_loop_lease.py
"""
import argparse
import importlib.util
import io
import json
import os
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop_lease", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


class Classify(unittest.TestCase):
    def test_webviews_src_only_is_web_live(self):
        rows = [("M", "webviews/src/pages/settings/main.tsx"), ("A", "webviews/src/pages/settings/new.tsx")]
        self.assertEqual(loop.classify(rows), "web-live")

    def test_web_package_change_rebuilds(self):
        self.assertEqual(loop.classify([("M", "webviews/src/a.tsx"), ("M", "webviews/package.json")]), "rebuild")

    def test_web_and_swift_rebuild(self):
        rows = [("M", "webviews/src/a.tsx"), ("M", "Packages/macOS/CmuxNext/Sources/CmuxNextHome/Home.swift")]
        self.assertEqual(loop.classify(rows), "rebuild")

    def test_docs_beside_web_stay_web_live(self):
        self.assertEqual(loop.classify([("M", "webviews/src/a.tsx"), ("M", "docs/x.md")]), "web-live")

    def test_existing_rungs_unchanged(self):
        self.assertEqual(loop.classify([("M", "Packages/macOS/CmuxNext/Sources/CmuxNextHome/Home.swift")]), "swift-live")
        self.assertEqual(loop.classify([("M", "cmux-tui/crates/x/src/lib.rs")]), "rust-swap")
        self.assertEqual(loop.classify([("M", "docs/a.md")]), "none")


class SideEnv(unittest.TestCase):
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
    def test_split(self):
        self.assertEqual(loop.split_lease("cmux35:a:1f2e3d4c"), ("cmux35", "a", "1f2e3d4c"))
        self.assertEqual(loop.split_lease("mac.tail:b:00ff"), ("mac.tail", "b", "00ff"))
        with self.assertRaises(SystemExit):
            loop.split_lease("nope")

    def test_host_and_slot_flags(self):
        self.assertEqual(loop.resolve_slot(argparse.Namespace(host="cmux35", slot="b")), ("cmux35", "b"))
        self.assertEqual(loop.resolve_slot(argparse.Namespace(host=None, slot="cmux35/a")), ("cmux35", "a"))
        self.assertEqual(loop.resolve_slot(argparse.Namespace(host="cmux35", slot=None)), ("cmux35", "a"))

    def test_who_may_push(self):
        lease = {"id": "h:a:1", "holder": "lane-x"}
        self.assertTrue(loop.lease_allows(None, None, None))
        self.assertTrue(loop.lease_allows(lease, "h:a:1", None))
        self.assertTrue(loop.lease_allows(lease, None, "lane-x"))
        self.assertFalse(loop.lease_allows(lease, "h:a:2", "lane-y"))
        self.assertFalse(loop.lease_allows(lease, None, None))

    def test_free_for_a_new_lease(self):
        now = time.time()
        self.assertTrue(loop.lease_free({"slot": "a", "ready": True, "lease": None}, now))
        self.assertTrue(loop.lease_free({"slot": "a", "ready": True, "lease": {"expires_at": now - 1}}, now))
        self.assertFalse(loop.lease_free({"slot": "a", "ready": True, "lease": {"expires_at": now + 60}}, now))
        self.assertFalse(loop.lease_free({"slot": "a", "ready": False, "lease": None}, now))


class LeaseFileAndKeepWarm(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.old_home = os.environ.get("HOME")
        os.environ["HOME"] = str(self.home)
        self.p = loop.slot_paths("a")
        self.p["cache"].mkdir(parents=True)
        loop.save_state(self.p, {"slot": "a", "ready": True, "built_sha": "x", "last": {"ts": time.time()}})
        self.saved = {k: getattr(loop, k) for k in ("trim_disk", "refresh_slot", "web_off")}
        self.refreshed = []
        loop.trim_disk = lambda slots: {"low": False}
        loop.refresh_slot = lambda p, state, exact_tip, owner: self.refreshed.append(owner) or {"slot": state["slot"]}
        loop.web_off = lambda p, state: None

    def tearDown(self):
        for k, v in self.saved.items():
            setattr(loop, k, v)
        if self.old_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self.old_home
        self.tmp.cleanup()

    def keep_warm(self) -> dict:
        buf = io.StringIO()
        with redirect_stdout(buf):
            loop.remote_keep_warm(argparse.Namespace(idle_after=600, json=True))
        return json.loads(buf.getvalue().strip().splitlines()[-1])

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

    def test_keep_warm_leaves_a_live_lease_alone(self):
        loop.write_lease(self.p, {"id": "h:a:1", "holder": "x", "expires_at": time.time() + 600})
        out = self.keep_warm()
        self.assertEqual(self.refreshed, [])
        self.assertIn("leased", out["slots"][0]["skipped"])
        self.assertIsNotNone(loop.read_lease(self.p))

    def test_keep_warm_frees_a_lapsed_lease_and_resets_at_once(self):
        # The slot was pushed to a minute ago (not idle), but a lapsed lease resets it anyway.
        loop.write_lease(self.p, {"id": "h:a:1", "holder": "dead", "expires_at": time.time() - 5})
        out = self.keep_warm()
        self.assertIsNone(loop.read_lease(self.p))
        self.assertEqual(self.refreshed, [loop.KEEP_WARM_OWNER])
        self.assertEqual(out["slots"][0]["expired"], "h:a:1")

    def test_push_to_a_leased_slot_needs_the_lease(self):
        loop.write_lease(self.p, {"id": "h:a:1", "holder": "x", "expires_at": time.time() + 600})
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = loop.remote_apply(argparse.Namespace(slot="a", sha="y", fetch=None, want_sha=None, branch="b",
                                                        rebuild=False, background=False, json=True, lease="h:a:2",
                                                        holder="other"))
        self.assertEqual(code, loop.EXIT_LEASED)
        self.assertIn("leased", json.loads(buf.getvalue())["error"])


class UnreachableHost(unittest.TestCase):
    """One slot Mac ssh cannot reach is reported and skipped; it no longer takes `status` down for the whole pool."""

    def setUp(self):
        self.real_run = loop.subprocess.run

    def tearDown(self):
        loop.subprocess.run = self.real_run

    def fake(self, down):
        def run(argv, *a, **kw):
            host = argv[argv.index("ssh") + 1 + len(loop.SSH_OPTS)] if "ssh" in argv else ""
            if host in down:
                return loop.subprocess.CompletedProcess(argv, 255, b"", b"ssh: connect to host: Operation timed out")
            if kw.get("text"):
                return loop.subprocess.CompletedProcess(argv, 0, json.dumps({"slots": [{"slot": "a", "ready": True}],
                                                                             "load": [1.0]}), "")
            return loop.subprocess.CompletedProcess(argv, 0, b"", b"")
        loop.subprocess.run = run

    def test_status_keeps_the_reachable_host(self):
        self.fake({"down"})
        slots = loop.all_slots(["down", "up"])
        self.assertEqual([(s["host"], s.get("slot")) for s in slots], [("down", None), ("up", "a")])
        self.assertIn("timed out", slots[0]["error"])

    def test_check_still_raises(self):
        self.fake({"down"})
        with self.assertRaises(loop.subprocess.CalledProcessError):
            loop.remote("down", ["status"], check=True)


if __name__ == "__main__":
    unittest.main()
