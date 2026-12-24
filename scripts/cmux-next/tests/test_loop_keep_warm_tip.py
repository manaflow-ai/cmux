#!/usr/bin/env python3
"""keep-warm keeps a slot within a few commits of the feat-cmux-next tip, busy Mac or not.

    python3 -m unittest scripts/cmux-next/tests/test_loop_keep_warm_tip.py

Leo, 2026-12-14: "<1min dev build changes!!!! all warm everywhere!!! all self-cleaning everywhere!!!". The same day a
one-line edit on a warm slot rebuilt 91 files (edit to running 802 s): keep-warm had skipped its ticks as "host busy",
so the slot sat whole tip builds behind. A slot more than KEEP_WARM_STALE_COMMITS behind builds the tip anyway (niced,
capped at its cores), and a tip that moved during a build is built again at once.
"""
import argparse
import importlib.util
import io
import json
import tempfile
import unittest
from contextlib import ExitStack, redirect_stdout
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop_keep_warm_tip", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

NOW = 1_797_000_000
STALE = getattr(loop, "KEEP_WARM_STALE_COMMITS", 2)


class KeepWarmTip(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.home = Path(self.stack.enter_context(tempfile.TemporaryDirectory()))
        self.stack.enter_context(mock.patch.object(loop, "RESERVATION", self.home / "reservation.json"))
        self.stack.enter_context(mock.patch.object(loop.time, "time", return_value=float(NOW)))
        self.stack.enter_context(mock.patch.object(loop.Path, "home", return_value=self.home))
        self.p = loop.slot_paths("a")
        self.p["cache"].mkdir(parents=True)
        self.state(last_ago=7200)
        self.stack.enter_context(mock.patch.object(loop, "trim_disk", return_value={"low": False}))
        self.stack.enter_context(mock.patch.object(loop, "windowserver_check", return_value={"ok": True}))
        self.stack.enter_context(mock.patch.object(loop, "refresh_stable_script", return_value=None))
        self.stack.enter_context(mock.patch.object(loop, "health", return_value={"ok": False}))
        self.stack.enter_context(mock.patch.object(loop.os, "setpgid"))
        self.busy(True)
        self.refresh = self.stack.enter_context(mock.patch.object(loop, "refresh_slot", return_value={"slot": "a", "exit": 0}))

    def state(self, last_ago: int) -> None:
        app = self.home / "cmux warm-a.app"  # there: a missing app forces a rebuild past every gate
        app.mkdir(exist_ok=True)
        loop.save_state(self.p, {"slot": "a", "ready": True, "app": str(app), "built_sha": "old",
                                 "stopped": {"ts": NOW - 7200}, "build": "live",
                                 "last": {"ts": NOW - last_ago, "owner": loop.KEEP_WARM_OWNER, "ok": True}})

    def busy(self, busy: bool, swapped: bool = False) -> None:
        cpu = {"startable": not busy, "load": [9.0 if busy else 0.0, 0.0, 0.0], "cores": 10}
        swap = {"used_gb": 14.5, "total_gb": 15.4, "pressured": True} if swapped else {"pressured": False}
        self.stack.enter_context(mock.patch.object(loop, "host_capacity", return_value={"cpu": cpu, "swap": swap}))

    def keep_warm(self, behind) -> list:
        answers = list(behind) if isinstance(behind, (list, tuple)) else None
        side = (lambda p, s: answers.pop(0) if answers else 0) if answers is not None else (lambda p, s: behind)
        with mock.patch.object(loop, "commits_behind_tip", side_effect=side, create=True):
            buf = io.StringIO()
            with redirect_stdout(buf):
                loop.remote_keep_warm(argparse.Namespace(idle_after=600, idle_release=900, gap=600, json=True))
        return json.loads(buf.getvalue().strip().splitlines()[-1])["slots"]

    def test_a_stale_slot_builds_the_tip_on_a_busy_mac(self):
        self.keep_warm(STALE + 5)
        self.refresh.assert_called()
        self.assertEqual(self.refresh.call_args.kwargs["owner"], loop.KEEP_WARM_OWNER)

    def test_a_slot_near_the_tip_still_yields_to_a_busy_mac(self):
        slots = self.keep_warm(STALE)
        self.refresh.assert_not_called()
        self.assertIn("host busy", slots[-1]["skipped"])

    def test_a_stale_slot_builds_inside_the_gap(self):
        self.busy(False)
        self.state(last_ago=60)  # keep-warm built it a minute ago; the tip has since moved past it
        self.keep_warm(STALE + 3)
        self.refresh.assert_called()

    def test_a_tip_that_moved_during_the_build_is_built_again_at_once(self):
        self.busy(False)
        # After the first build the slot is past the serve limit, after the second at the tip.
        self.keep_warm([loop.CLAIM_NEAR_COMMITS + 1, 0])
        self.assertEqual(self.refresh.call_count, 2)

    def test_a_tip_that_moved_inside_the_serve_limit_is_not_built_again(self):
        # A lease takes a slot this near and builds the small diff itself (#85785).
        self.busy(False)
        self.keep_warm([loop.CLAIM_NEAR_COMMITS, 0])
        self.assertEqual(self.refresh.call_count, 1)

    # 2026-12-16: a stale slot built the tip past "host busy" with swap nearly full, rustc 4-12 GB each. Deep in swap
    # nothing builds, stale, idle or always-on.
    def test_a_stale_slot_builds_nothing_deep_in_swap(self):
        self.busy(True, swapped=True)
        slots = self.keep_warm(STALE + 8)
        self.refresh.assert_not_called()
        self.assertIn("deep in swap", slots[-1]["skipped"])

    def test_always_on_builds_nothing_deep_in_swap(self):
        self.busy(False, swapped=True)
        with mock.patch.object(loop, "always_on", return_value=True):
            self.keep_warm(STALE + 8)
        self.refresh.assert_not_called()

    def test_swap_usage_reads_sysctl(self):
        def run(out, rc=0):
            return lambda *a, **k: mock.Mock(returncode=rc, stdout=out)
        self.assertTrue(loop.swap_usage(run("total = 15360.00M  used = 14500.00M  free = 860.00M  (encrypted)"))["pressured"])
        self.assertFalse(loop.swap_usage(run("total = 15360.00M  used = 2000.00M  free = 13360.00M"))["pressured"])
        self.assertFalse(loop.swap_usage(run("total = 0.00M  used = 0.00M  free = 0.00M"))["pressured"])
        self.assertFalse(loop.swap_usage(run("", rc=1))["pressured"])


if __name__ == "__main__":
    unittest.main()
