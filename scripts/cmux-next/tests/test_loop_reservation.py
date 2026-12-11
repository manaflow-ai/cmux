#!/usr/bin/env python3
"""A fleet Mac under glaeda's host reservation marker runs no background slot build (keep-warm, prebuild).

    python3 -m unittest scripts/cmux-next/tests/test_loop_reservation.py

2026-12-11 04:27 PST: cmux9s-mac-mini was reserved as a large-session verifier Mac (marker owner
azizalbahar@Azizs-MacBook-Pro, until 2026-12-12) and its timing runs waited for the 1-minute load to drop under 8.
`loop remote prebuild --slot a --pr 80476` started cargo -j 6 and an xcodebuild there anyway and held the load near
23. The controller (`cmux-ci lease take` refused the host) and the GitHub runners honour the marker; loop's
background builds now do too. A lease and a person's push are unchanged.
"""
import argparse
import importlib.util
import io
import json
import os
import tempfile
import time
import unittest
from contextlib import ExitStack, redirect_stdout
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop_reservation", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

NOW = 1_797_000_000


def marker(owner="azizalbahar@Azizs-MacBook-Pro", until=NOW + 3600, **kw) -> dict:
    row = {"schema": "glaeda-reservation/v1", "owner": owner, "purpose": "large-session verifier Mac (Aziz)",
           "since": NOW - 3600, "until": until}
    row.update(kw)
    return row


class Base(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.home = Path(self.stack.enter_context(tempfile.TemporaryDirectory()))
        self.file = self.home / "reservation.json"
        self.stack.enter_context(mock.patch.object(loop, "RESERVATION", self.file))
        self.stack.enter_context(mock.patch.object(loop.time, "time", return_value=float(NOW)))

    def write(self, body) -> None:
        self.file.write_text(body if isinstance(body, str) else json.dumps(body))


class ReservationHold(Base):
    def test_no_marker_holds_nothing(self):
        self.assertIsNone(loop.reservation_hold())

    def test_an_active_marker_of_another_owner_holds_the_host(self):
        self.write(marker())
        why = loop.reservation_hold()
        self.assertIsNotNone(why)
        self.assertIn("azizalbahar@Azizs-MacBook-Pro", why)
        self.assertIn("large-session verifier Mac (Aziz)", why)

    def test_an_expired_marker_holds_nothing(self):
        self.write(marker(until=NOW))
        self.assertIsNone(loop.reservation_hold())
        self.write(marker(until=NOW - 60))
        self.assertIsNone(loop.reservation_hold())

    def test_the_slot_s_own_lease_holder_is_not_held_by_its_own_marker(self):
        self.write(marker(owner="lane-x"))
        self.assertIsNone(loop.reservation_hold("lane-x"))
        self.assertIsNotNone(loop.reservation_hold("lane-y"))
        self.assertIsNotNone(loop.reservation_hold(""))

    def test_a_marker_it_cannot_trust_holds_the_host(self):
        # Every reader agrees (build-fleet internal/reservation): a typo must not release a reserved host.
        for body in ("{not json", json.dumps(marker(schema="glaeda-reservation/v2")), json.dumps(marker(until="9")),
                     json.dumps(marker(until=True)), json.dumps(marker(until=1.5)), json.dumps(marker(since=None)),
                     json.dumps(marker(until=10 ** 20)), json.dumps(marker(since=-1)),
                     json.dumps(marker(owner=["x"])), json.dumps(marker(purpose=7)),
                     json.dumps([1, 2]), "x" * (65 << 10)):
            self.write(body)
            why = loop.reservation_hold()
            self.assertIsNotNone(why, body[:80])
            self.assertIn("invalid", why)

    def test_a_link_or_a_directory_is_not_a_marker_it_trusts(self):
        real = self.home / "real.json"
        real.write_text(json.dumps(marker(until=NOW - 60)))
        self.file.symlink_to(real)
        self.assertIn("invalid", loop.reservation_hold() or "")
        self.file.unlink()
        self.file.mkdir()
        self.assertIn("invalid", loop.reservation_hold() or "")


class SlotBase(Base):
    def setUp(self):
        super().setUp()
        self.stack.enter_context(mock.patch.object(loop.Path, "home", return_value=self.home))
        self.p = loop.slot_paths("a")
        self.p["cache"].mkdir(parents=True)
        loop.save_state(self.p, {"slot": "a", "ready": True, "app": "/x/cmux warm-a.app", "built_sha": "old",
                                 "stopped": {"ts": NOW - 7200}, "build": "live",
                                 "last": {"ts": NOW - 7200, "owner": loop.KEEP_WARM_OWNER, "ok": True}})
        self.fetched = self.stack.enter_context(mock.patch.object(loop, "fetch_target", return_value=("new", "pr/1")))
        self.preempt = self.stack.enter_context(mock.patch.object(loop, "preempt_keep_warm", return_value=None))

    def call(self, fn, ns) -> tuple[int, dict]:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = fn(ns)
        lines = buf.getvalue().strip().splitlines()
        return rc, json.loads(lines[-1]) if lines else {}


class Prebuild(SlotBase):
    def prebuild(self):
        with mock.patch.object(loop, "remote_apply", return_value=0) as apply:
            rc, out = self.call(loop.remote_prebuild, argparse.Namespace(slot="a", pr=80476, json=True))
        return rc, out, apply

    def test_a_reserved_host_refuses_a_prebuild_before_any_fetch_or_build(self):
        self.write(marker())
        rc, out, apply = self.prebuild()
        self.assertEqual(rc, loop.EXIT_RESERVED)
        self.assertFalse(out["ok"])
        self.assertIn("azizalbahar@Azizs-MacBook-Pro", out["error"])
        self.assertEqual(out["reservation"]["owner"], "azizalbahar@Azizs-MacBook-Pro")
        apply.assert_not_called()
        self.fetched.assert_not_called()

    def test_an_unreserved_host_prebuilds(self):
        rc, _, apply = self.prebuild()
        self.assertEqual(rc, 0)
        self.assertEqual(apply.call_args.args[0].owner, f"{loop.PREBUILD_OWNER} pr/1")

    def test_an_expired_reservation_prebuilds(self):
        self.write(marker(until=NOW - 1))
        rc, _, apply = self.prebuild()
        self.assertEqual(rc, 0)
        apply.assert_called_once()


class Apply(SlotBase):
    """remote_apply is where every slot build starts: a yielding owner (`loop push --owner prebuild`, keep-warm's
    refresh) is refused on a reserved host; a person's push or a lease is not."""

    def apply(self, owner, lease=None, holder=None):
        ns = argparse.Namespace(slot="a", sha="new", fetch=None, want_sha=None, branch="lane/x", rebuild=True,
                                background=False, json=True, allow_clean=True, owner=owner, lease=lease, holder=holder)
        with mock.patch.object(loop, "Busy", side_effect=RuntimeError("reached the build")):
            try:
                return self.call(loop.remote_apply, ns)
            except RuntimeError as e:
                return None, {"reached": str(e)}

    def test_yielding_owners_are_refused_on_a_reserved_host(self):
        self.write(marker())
        for owner in (loop.KEEP_WARM_OWNER, loop.PREBUILD_OWNER, f"{loop.PREBUILD_OWNER} pr/80476"):
            rc, out = self.apply(owner)
            self.assertEqual(rc, loop.EXIT_RESERVED, owner)
            self.assertIn("reserved", out["error"])

    def test_a_prebuild_push_by_the_slot_s_own_holder_builds_under_that_holder_s_marker(self):
        loop.write_lease(self.p, {"id": "h:a:1", "holder": "lane-x", "expires_at": NOW + 3600})
        self.write(marker(owner="lane-x"))
        rc, out = self.apply(loop.PREBUILD_OWNER, holder="lane-x")
        self.assertIsNone(rc)
        self.assertEqual(out, {"reached": "reached the build"})
        self.write(marker(owner="someone-else"))
        rc, out = self.apply(loop.PREBUILD_OWNER, holder="lane-x")
        self.assertEqual(rc, loop.EXIT_RESERVED)

    def test_a_person_s_push_and_a_lease_still_build_on_a_reserved_host(self):
        self.write(marker())
        for owner in (None, "lane/x", "lease agent-1", "refresh"):
            rc, out = self.apply(owner)
            self.assertIsNone(rc, owner)
            self.assertEqual(out, {"reached": "reached the build"})


class KeepWarm(SlotBase):
    def setUp(self):
        super().setUp()
        self.stack.enter_context(mock.patch.object(loop, "trim_disk", return_value={"low": False}))
        self.stack.enter_context(mock.patch.object(loop, "windowserver_check", return_value={"ok": True}))
        self.stack.enter_context(mock.patch.object(loop.os, "setpgid"))
        self.stack.enter_context(mock.patch.object(loop, "host_capacity", return_value={
            "cpu": {"startable": True, "load": [0.0, 0.0, 0.0], "cores": 8}}))
        self.refresh = self.stack.enter_context(mock.patch.object(loop, "refresh_slot", return_value={"slot": "a"}))

    def keep_warm(self) -> list:
        _, out = self.call(loop.remote_keep_warm, argparse.Namespace(idle_after=600, idle_release=900, gap=600,
                                                                    json=True))
        return out["slots"]

    def test_keep_warm_builds_nothing_on_a_reserved_host(self):
        self.write(marker())
        slots = self.keep_warm()
        self.refresh.assert_not_called()
        self.assertIn("reserved", slots[0]["skipped"])
        self.assertIn("azizalbahar@Azizs-MacBook-Pro", slots[0]["skipped"])

    def test_an_always_on_slot_builds_nothing_on_a_reserved_host(self):
        self.write(marker())
        with mock.patch.dict(os.environ, {"LOOP_ALWAYS_ON": "1"}):
            slots = self.keep_warm()
        self.refresh.assert_not_called()
        self.assertIn("reserved", slots[0]["skipped"])

    def test_keep_warm_still_frees_a_lapsed_lease_on_a_reserved_host(self):
        self.write(marker())
        loop.write_lease(self.p, {"id": "h:a:1", "holder": "dead", "expires_at": NOW - 5})
        with mock.patch.object(loop, "end_lease"):
            slots = self.keep_warm()
        self.assertIsNone(loop.read_lease(self.p))
        self.refresh.assert_not_called()
        self.assertEqual(slots[0]["expired"], "h:a:1")
        self.assertIn("reserved", slots[-1]["skipped"])

    def test_keep_warm_builds_on_an_unreserved_host(self):
        self.keep_warm()
        self.refresh.assert_called_once()


class AfterRelease(SlotBase):
    def refresh(self) -> tuple[int, dict]:
        ns = argparse.Namespace(slot="a", after_release=True, ended_lease=None, why=None, exact_tip=False, owner=None)
        with mock.patch.object(loop, "web_off"), \
                mock.patch.object(loop, "host_capacity", return_value={
                    "cpu": {"startable": True, "load": [0.0, 0.0, 0.0], "cores": 8}}), \
                mock.patch.object(loop, "refresh_slot", return_value={"slot": "a", "exit": 0}) as refresh:
            rc, out = self.call(loop.remote_refresh, ns)
        return rc, out, refresh

    def test_back_to_the_base_waits_for_the_reservation(self):
        self.write(marker())
        rc, out, refresh = self.refresh()
        self.assertEqual(rc, 0)
        self.assertIn("reserved", out["skipped"])
        refresh.assert_not_called()

    def test_back_to_the_base_on_an_unreserved_host(self):
        rc, _, refresh = self.refresh()
        self.assertEqual(rc, 0)
        refresh.assert_called_once()


if __name__ == "__main__":
    unittest.main()
