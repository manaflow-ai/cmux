#!/usr/bin/env python3
"""Idle leases go back to the pool and DEV apps nobody uses quit (Leo, 2026-12-11: "go pls clean up after yourselves
so youu're not sunning extraneous dev builds that dont need to be on."). Real lease, state and copies files in a temp
home; side-instance.sh, health, builds and time are simulated."""
import argparse
from contextlib import ExitStack, redirect_stdout
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/cmux-next/loop.py"
spec = importlib.util.spec_from_file_location("idle_release_loop", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

NOW = 1_800_000_000.0


class IdleRelease(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.home = Path(self.stack.enter_context(tempfile.TemporaryDirectory()))
        self.stack.enter_context(mock.patch.object(loop.Path, "home", return_value=self.home))
        self.stack.enter_context(mock.patch.object(loop, "SIDE_ROOT", self.home / "cmux-side"))
        self.clock = NOW
        self.stack.enter_context(mock.patch.object(loop.time, "time", side_effect=lambda: self.clock))
        self.p = loop.slot_paths("a")
        self.p["cache"].mkdir(parents=True)
        (self.p["checkout"] / "scripts/cmux-next").mkdir(parents=True)
        (self.p["checkout"] / "scripts/cmux-next/side-instance.sh").write_text("")
        loop.save_state(self.p, {"slot": "a", "ready": True, "app": "/x/cmux warm-a.app",
                                 "last": {"ts": NOW - 7200, "owner": "lane/x", "ok": True}})
        self.side_calls = []
        self.running = {"warm-a": True}
        self.stack.enter_context(mock.patch.object(loop, "side", side_effect=self.fake_side))
        self.stack.enter_context(mock.patch.object(loop, "health",
                                                   side_effect=lambda p, s: {"ok": self.running.get("warm-a", False)}))
        self.stack.enter_context(mock.patch.object(loop, "web_off", side_effect=lambda p, st: st.update(web=None)))
        self.stack.enter_context(mock.patch.object(loop, "trim_disk", return_value={"low": False}))
        self.stack.enter_context(mock.patch.object(loop, "windowserver_check", return_value={"ok": True}))
        self.refresh = self.stack.enter_context(mock.patch.object(loop, "refresh_slot", return_value={"slot": "a"}))
        self.stack.enter_context(mock.patch.object(loop.os, "setpgid"))
        self.stack.enter_context(mock.patch.object(loop, "host_capacity", return_value={
            "cpu": {"startable": True, "load": [0.0, 0.0, 0.0], "cores": 8}}))

    def fake_side(self, p, *args, check=True, timeout=600, touch=True):
        self.side_calls.append(args)
        if args[0] == "stop":
            was = self.running.pop(args[1], False)
            return subprocess.CompletedProcess(args, 0, f"{args[1]} {'stopped' if was else 'is not running'}\n", "")
        return subprocess.CompletedProcess(args, 0, "", "")

    def lease(self, **kw):
        row = {"id": "h:a:1", "holder": "agent@h/pid-1", "ttl": 7200, "taken_at": NOW - 3600,
               "expires_at": NOW + 3600, "used_at": NOW - 3600, "idle_s": 900}
        row.update(kw)
        loop.write_lease(self.p, row)
        return row

    def keep_warm(self, idle_release=900):
        buf = io.StringIO()
        with redirect_stdout(buf):
            loop.remote_keep_warm(argparse.Namespace(idle_after=600, idle_release=idle_release, gap=3600, json=True))
        return json.loads(buf.getvalue().strip().splitlines()[-1])["slots"]

    def test_lease_idle_past_bound_is_released_and_its_app_quits(self):
        self.lease()
        report = self.keep_warm()
        self.assertIsNone(loop.read_lease(self.p))
        self.assertEqual(report[0]["idle_released"], "h:a:1")
        self.assertIn(("stop", "warm-a"), self.side_calls)
        state = loop.load_state(self.p)
        self.assertEqual(state["stopped"]["lease"], "h:a:1")
        rows = [json.loads(l) for l in (self.p["cache"] / "leases.jsonl").read_text().splitlines()]
        self.assertEqual(rows[-1]["stopped"], ["warm-a"])

    def test_heartbeat_renew_is_not_use_but_touch_is(self):
        self.lease()
        loop.remote_renew(argparse.Namespace(slot="a", lease="h:a:1", ttl=1200, touch=False, json=True))
        self.assertEqual(loop.read_lease(self.p)["used_at"], NOW - 3600)
        self.keep_warm()
        self.assertIsNone(loop.read_lease(self.p), "a beat alone keeps no slot")
        self.running["warm-a"] = True
        self.lease()
        with redirect_stdout(io.StringIO()):
            loop.remote_renew(argparse.Namespace(slot="a", lease="h:a:1", ttl=1200, touch=True, json=True))
        report = self.keep_warm()
        self.assertIsNotNone(loop.read_lease(self.p))
        self.assertIn("leased to", report[0]["skipped"])

    def test_cli_call_and_push_count_as_use(self):
        self.lease()
        d = self.home / "cmux-side/warm-a"
        d.mkdir(parents=True)
        (d / "cli-used").write_text("")
        import os
        os.utime(d / "cli-used", (NOW - 60, NOW - 60))
        self.keep_warm()
        self.assertIsNotNone(loop.read_lease(self.p))
        os.utime(d / "cli-used", (NOW - 3600, NOW - 3600))
        state = loop.load_state(self.p)
        state["last"] = {"ts": NOW - 120, "owner": "lease agent", "ok": True}
        loop.save_state(self.p, state)
        self.keep_warm()
        self.assertIsNotNone(loop.read_lease(self.p))

    def test_keep_warm_own_build_is_not_use(self):
        state = loop.load_state(self.p)
        state["last"] = {"ts": NOW - 60, "owner": loop.KEEP_WARM_OWNER, "ok": True}
        loop.save_state(self.p, state)
        report = self.keep_warm()
        self.assertEqual(report[0]["app_stopped"], ["warm-a"])

    def test_unleased_app_recently_pushed_stays(self):
        state = loop.load_state(self.p)
        state["last"] = {"ts": NOW - 60, "owner": "lane/x", "ok": True}
        loop.save_state(self.p, state)
        self.keep_warm()
        self.assertNotIn(("stop", "warm-a"), self.side_calls)

    def test_lease_end_quits_only_the_copies_it_launched(self):
        lease = self.lease()
        loop.record_copy(self.p, "mine", lease)
        loop.record_copy(self.p, "other", {"id": "h:a:other"})
        self.running.update(mine=True, other=True)
        loop.write_lease(self.p, None)
        loop.end_lease(self.p, lease, "released")
        self.assertIn(("stop", "mine"), self.side_calls)
        self.assertNotIn(("stop", "other"), self.side_calls)
        self.assertEqual([r["name"] for r in loop.read_copies(self.p)], ["other"])

    def test_stopped_slot_reads_free(self):
        phase, detail = loop.slot_phase({"slot": "a", "ready": True, "running": False,
                                          "stopped": {"ts": NOW}}, NOW)
        self.assertEqual(phase, "free")
        self.assertIn("lease starts it", detail)

    def test_dev_apps_lists_dev_builds_with_their_lease(self):
        lease = self.lease(used_at=NOW - 120)
        slot = {"slot": "a", "lease": {**lease, "lapsed": False}, "idle_for_s": 120, "idle_bound_s": 900}
        app = str(self.home / "cmux-side/warm-a/cmux warm-a.app")
        ps = "\n".join([
            f"  101 Fri Dec 11 06:00:00 2026 {app}/Contents/MacOS/cmux DEV",
            f"  102 Fri Dec 11 06:00:01 2026 {app}/Contents/Resources/bin/cmux-tui",
            f"  105 Fri Dec 11 06:00:02 2026 {app}/Contents/Frameworks/cmux DEV Helper.app/Contents/MacOS/cmux DEV Helper",
            "  103 Fri Dec 11 05:00:00 2026 /Applications/cmux NIGHTLY.app/Contents/MacOS/cmux",
            "  104 Fri Dec 11 04:00:00 2026 /Users/u/Applications/cmux DEV try.app/Contents/MacOS/cmux DEV",
        ])
        with mock.patch.object(loop, "side", return_value=subprocess.CompletedProcess([], 0, app + "\n", "")):
            rows = loop.dev_apps([slot], ps)
        self.assertEqual([(r["pid"], r["kind"]) for r in rows], [(101, "slot"), (104, "dev-build-try")])
        self.assertEqual(rows[0]["holder"], "agent@h/pid-1")
        self.assertEqual(rows[0]["idle_s"], 120)
        self.assertIsNone(rows[1]["holder"])

    def test_dev_apps_reads_an_ios_live_pairs_own_lease(self):
        pair = self.home / "ios-live/pairs/1"
        (pair / "lease").mkdir(parents=True)
        (pair / "lease/owner.json").write_text(json.dumps({"owner": "dev@phone", "since": NOW - 600,
                                                           "until": NOW + 600}))
        leased = pair / "mac-dd/Build/Products/Debug/cmux DEV livepair-h-1.app"
        unleased = self.home / "ios-live/pairs/2/mac-dd/Build/Products/Debug/cmux DEV livepair-h-2.app"
        ps = "\n".join([f"  201 Fri Dec 11 06:00:00 2026 {leased}/Contents/MacOS/cmux DEV",
                        f"  202 Fri Dec 11 06:00:00 2026 {unleased}/Contents/MacOS/cmux DEV"])
        rows = loop.dev_apps([], ps)
        self.assertEqual([(r["pid"], r["kind"], r["holder"]) for r in rows],
                         [(201, "ios-live", "dev@phone"), (202, "ios-live", None)])
        self.assertEqual(rows[0]["lease_id"], "ios-live:pairs/1")
        self.assertIsNone(rows[1]["lease_id"])
        (pair / "lease/owner.json").write_text(json.dumps({"owner": "dev@phone", "until": NOW - 1}))
        self.assertIsNone(loop.dev_apps([], ps)[0]["lease_id"])  # an expired lease holds nothing


if __name__ == "__main__":
    unittest.main()
