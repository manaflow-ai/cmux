#!/usr/bin/env python3
"""The nightly-next signer pick (scripts/ci/nightly_next_signer_pick.py), and nightly.yml's use of it.

Why: the nightly workflow note for the signer selection design. Two builds in flight, one per
signer Mac: the pin always starts with the literal signer label, an idle signer with no nightly-next-one for it is
picked first, else the host whose holder ends soonest, never a host that already has one waiting; any failure is
primary signer and the label alone (the routing before the pick).
"""
from __future__ import annotations

import base64
import datetime as dt
import gzip
import importlib.util
import io
import contextlib
import json
import os
import re
import sys
import unittest
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly_next_signer_pick.py"
sys.path.insert(0, str(SCRIPT.parent))
# The signer hosts are configuration the script reads (NIGHTLY_NEXT_SIGNER_ORDER), never code: its DEFAULT_HOSTS is
# empty. The tests set that variable to neutral placeholder hosts, so this public copy names no fleet host, and give
# host_order the same placeholders as its fallback list.
PLACEHOLDER_HOSTS = ("first-mac", "second-mac")
with mock.patch.dict(os.environ, {"NIGHTLY_NEXT_SIGNER_ORDER": ",".join(PLACEHOLDER_HOSTS)}):
    os.environ.pop("NIGHTLY_NEXT_SIGNER_EXCLUDE", None)
    import nightly_next_signer_pick as pick_mod  # noqa: E402
assert pick_mod.HOSTS == PLACEHOLDER_HOSTS and pick_mod.DEFAULT_HOSTS == (), (pick_mod.HOSTS, pick_mod.DEFAULT_HOSTS)
pick_mod.DEFAULT_HOSTS = PLACEHOLDER_HOSTS

# Names from the runner config, not spelled here: the runner label prefix (pr_runner_pool.RUNNER_LABEL_PREFIX),
# its pool (the part before "-runner-") and the runner-name mark signing_runner.member parses ("-" + pool).
RUNNER_PREFIX = pick_mod.pool.RUNNER_LABEL_PREFIX
MARK = sys.modules["signing_runner"].RUNNER_NAME_MARK
POOL = MARK[1:]
SIGNER = pick_mod.SIGNER_LABEL
SIGNER_A, SIGNER_B = pick_mod.DEFAULT_HOSTS[:2]
PUBLIC_REPO = "manaflow-ai/" + "cmux"
ROUTE_APP_SECRET = "secrets." + "GL" + "AEDA_ROUTE_APP_KEY"
LABEL_ONLY = json.dumps([SIGNER], separators=(",", ":"))
NOW = dt.datetime(2026, 11, 21, tzinfo=dt.timezone.utc)
_ids = iter(range(1, 10_000))


def runner(name: str, busy: bool = False, status: str = "online", signer: bool = True) -> dict:
    labels = [{"name": "self-hosted"}, {"name": f"{RUNNER_PREFIX}{name}"}]
    if signer:
        labels.append({"name": SIGNER})
    return {"id": next(_ids), "name": name, "os": "macOS", "status": status, "busy": busy, "labels": labels}


def fleet(**overrides) -> list[dict]:
    """Two runners per signer Mac, all online and idle, plus a nightly-only runner on primary signer."""
    base = {name: runner(name) for name in (f"{SIGNER_A}-{POOL}", f"{SIGNER_A}-{POOL}-1", f"{SIGNER_B}-{POOL}", f"{SIGNER_B}-{POOL}-1")}
    base[f"{SIGNER_A}-{POOL}-nightly-only-4"] = runner(f"{SIGNER_A}-{POOL}-nightly-only-4", signer=False)
    for name, value in overrides.items():
        name = name.replace("primary", SIGNER_A).replace("secondary", SIGNER_B).replace("other_mac", "other-mac")
        base[name.replace("_", "-").replace("-pool", MARK)] = value
    return list(base.values())


def one(status: str, runner_name: str = "", labels=(SIGNER,), steps=(), started: str = "") -> dict:
    return {"name": "nightly-next-one", "status": status, "runner_name": runner_name, "labels": list(labels),
            "started_at": started, "steps": [{"name": n, "status": s, "conclusion": c} for n, s, c in steps]}


FINISHING = (("Ask main's nightly-next tick at notarization", "completed", "success"),
             ("Notarize app ticket through final DMG", "in_progress", None))


def census(runners: list[dict], generated: dt.datetime = NOW) -> str:
    doc = {"schema": "runner-state/v1", "repository": PUBLIC_REPO, "complete": True,
           "generated_at": generated.isoformat(), "repository_runners": runners,
           "runner_groups": {f"{POOL}-minis": []}, "scale_sets": {}}
    return base64.b64encode(gzip.compress(json.dumps(doc).encode())).decode()


def loop_run(run_id: int, status: str = "in_progress", event: str = "push", title: str = "x") -> dict:
    return {"id": run_id, "status": status, "event": event, "display_title": title, "head_branch": "nightly-next"}


class Api:
    def __init__(self, runs, jobs):
        self.runs, self.jobs, self.paths = runs, jobs, []

    def __call__(self, path: str):
        self.paths.append(path)
        if path.startswith("actions/workflows/nightly.yml/runs?"):
            return {"workflow_runs": self.runs}
        run_id = int(path.split("/")[2])
        return {"jobs": self.jobs.get(run_id, [])}


def env(runners=None, **extra) -> dict:
    return {"GITHUB_REPOSITORY": PUBLIC_REPO, "GITHUB_RUN_ID": "500",
            "CI_RUNNER_STATE": census(fleet() if runners is None else runners), **extra}


class PickTests(unittest.TestCase):
    def assert_pin(self, pin: str, runner_name: str | None = None) -> None:
        labels = json.loads(pin)
        self.assertEqual(labels[0], SIGNER, "the pin always starts with the literal signer label")
        if runner_name is None:
            self.assertEqual(labels, [SIGNER])
        else:
            self.assertEqual(labels, [SIGNER, f"{RUNNER_PREFIX}{runner_name}"])

    def test_a_host_pin_requires_an_online_runner_carrier(self):
        pin = pick_mod.pin_for(f"{SIGNER_A}-{POOL}")
        self.assertTrue(pick_mod.pin_has_live_carrier(pin, fleet()))
        offline = fleet(
            primary_pool=runner(f"{SIGNER_A}-{POOL}", status="offline"),
            primary_pool_1=runner(f"{SIGNER_A}-{POOL}-1", status="offline"),
        )
        self.assertFalse(pick_mod.pin_has_live_carrier(pin, offline))
        wrong_host = json.dumps([SIGNER, f"{RUNNER_PREFIX}other-mac-{POOL}"], separators=(",", ":"))
        self.assertFalse(pick_mod.pin_has_live_carrier(wrong_host, fleet()))
        self.assertFalse(pick_mod.pin_has_live_carrier(LABEL_ONLY, fleet()))

    def test_nothing_running_picks_primary(self):
        host, pin, why = pick_mod.pick(fleet(), [])
        self.assertEqual(host, SIGNER_A, why)
        self.assert_pin(pin, f"{SIGNER_A}-{POOL}")

    def test_primary_building_picks_idle_secondary(self):
        runners = fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True))
        host, pin, why = pick_mod.pick(runners, [one("in_progress", f"{SIGNER_A}-{POOL}")])
        self.assertEqual(host, SIGNER_B, why)
        self.assert_pin(pin, f"{SIGNER_B}-{POOL}")

    def test_a_free_signer_whose_mac_runs_another_job_goes_after_a_wholly_idle_one(self):
        """WHOLLY_IDLE_FIRST: nightly-next-one takes the whole Mac, so a free signer whose Mac runs a trusted-main
        seed waits for it (secondary signer, 2026-12-01: 393 s in Set up runner behind seed job 142465147304)."""
        seeding = runner(f"{SIGNER_A}-{POOL}-trusted-main", busy=True, signer=False)
        host, pin, why = pick_mod.pick(fleet(primary_pool_trusted_main=seeding), [])
        self.assertEqual(host, SIGNER_B, why)
        self.assert_pin(pin, f"{SIGNER_B}-{POOL}")
        seeding = runner(f"{SIGNER_B}-{POOL}-trusted-main", busy=True, signer=False)
        host, _, why = pick_mod.pick(fleet(secondary_pool_trusted_main=seeding), [])
        self.assertEqual(host, SIGNER_A, why)

    def test_a_free_signer_that_must_drain_still_beats_a_building_host(self):
        runners = fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True),
                        secondary_pool_nightly_only_2=runner(f"{SIGNER_B}-{POOL}-nightly-only-2", busy=True, signer=False))
        host, pin, why = pick_mod.pick(runners, [one("in_progress", f"{SIGNER_A}-{POOL}")])
        self.assertEqual(host, SIGNER_B, why)
        self.assert_pin(pin, f"{SIGNER_B}-{POOL}")
        self.assertIn(f"drains {SIGNER_B}-{POOL}-nightly-only-2", why)

    def test_a_free_signer_that_must_drain_loses_to_a_host_whose_build_is_finishing(self):
        """Run 48190382536 (2026-12-08): the pick drained one Mac for 43 min; a finishing build ends in minutes."""
        finishing_host = pick_mod.DEFAULT_HOSTS[0]
        runners = fleet(**{f"{finishing_host}_{POOL}": runner(f"{finishing_host}-{POOL}", busy=True),
                           "other_trusted_main": runner(f"{SIGNER_B}-{POOL}-trusted-main", busy=True, signer=False)})
        host, _, why = pick_mod.pick(runners, [one("in_progress", f"{finishing_host}-{POOL}", steps=FINISHING)])
        self.assertEqual(host, finishing_host, why)
        self.assertIn("notarizing or publishing", why)

    def test_both_macs_busy_beside_their_free_signers_keeps_primary_first(self):
        runners = fleet(primary_pool_trusted_main=runner(f"{SIGNER_A}-{POOL}-trusted-main", busy=True, signer=False),
                        secondary_pool_trusted_main=runner(f"{SIGNER_B}-{POOL}-trusted-main", busy=True, signer=False))
        host, _, why = pick_mod.pick(runners, [])
        self.assertEqual(host, SIGNER_A, why)

    def test_a_sick_wholly_idle_host_still_goes_after_a_healthy_one_that_must_drain(self):
        runners = fleet(primary_pool_nightly_only_2=runner(f"{SIGNER_A}-{POOL}-nightly-only-2", busy=True, signer=False))
        host, _, why = pick_mod.pick(runners, [], {SIGNER_B})
        self.assertEqual(host, SIGNER_A, why)

    def test_another_hosts_busy_runner_never_counts(self):
        runners = fleet(other_mac_pool=runner(f"other-mac-{POOL}", busy=True, signer=False),
                        tally=runner(f"{POOL}-minis-tally-0-1", busy=True, signer=False))
        host, _, why = pick_mod.pick(runners, [])
        self.assertEqual(host, SIGNER_A, why)

    def test_a_host_with_a_waiting_build_is_not_free_even_before_its_runner_is_busy(self):
        """A nightly-next-one queued for primary signer (pinned, or on the label alone) claims it: the census can't see it."""
        for labels in ([SIGNER, f"{RUNNER_PREFIX}{SIGNER_A}-{POOL}-1"], [SIGNER]):
            with self.subTest(labels=labels):
                host, pin, why = pick_mod.pick(fleet(), [one("pending", labels=labels)])
                self.assertEqual(host, SIGNER_B, why)

    def test_an_offline_signer_is_never_picked(self):
        runners = fleet(secondary_pool=runner(f"{SIGNER_B}-{POOL}", status="offline"),
                        secondary_pool_1=runner(f"{SIGNER_B}-{POOL}-1", status="offline"),
                        primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True))
        host, pin, why = pick_mod.pick(runners, [one("in_progress", f"{SIGNER_A}-{POOL}", steps=FINISHING)])
        self.assertEqual(host, SIGNER_A, why)
        self.assert_pin(pin, f"{SIGNER_A}-{POOL}-1")

    def test_both_busy_picks_the_finishing_holder(self):
        runners = fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True), secondary_pool=runner(f"{SIGNER_B}-{POOL}", busy=True))
        holders = [one("in_progress", f"{SIGNER_A}-{POOL}", started="2026-11-21T10:00:00Z"),
                   one("in_progress", f"{SIGNER_B}-{POOL}", steps=FINISHING, started="2026-11-21T10:10:00Z")]
        host, pin, why = pick_mod.pick(runners, holders)
        self.assertEqual(host, SIGNER_B, why)
        self.assertIn("notarizing or publishing", why)
        self.assertEqual(json.loads(pin)[0], SIGNER)

    def test_both_busy_none_finishing_picks_the_first_started(self):
        runners = fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True), secondary_pool=runner(f"{SIGNER_B}-{POOL}", busy=True))
        holders = [one("in_progress", f"{SIGNER_A}-{POOL}", started="2026-11-21T10:20:00Z"),
                   one("in_progress", f"{SIGNER_B}-{POOL}", started="2026-11-21T10:05:00Z")]
        host, _, why = pick_mod.pick(runners, holders)
        self.assertEqual(host, SIGNER_B, why)

    def test_a_host_busy_only_with_a_tail_job_comes_before_a_building_one(self):
        runners = fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True), secondary_pool=runner(f"{SIGNER_B}-{POOL}", busy=True))
        host, _, why = pick_mod.pick(runners, [one("in_progress", f"{SIGNER_A}-{POOL}", steps=FINISHING)])
        self.assertEqual(host, SIGNER_B, why)
        self.assertIn("tail job", why)

    def test_a_signer_runner_held_past_a_tails_length_is_never_pinned(self):
        """BUSY_PIN_REFUSED, run 48818665228 (2026-12-11 16:28Z): signer A had run a non-tail job for over an hour;
        the pick pinned it and nightly-next-one queued 48 min beside 6 idle signer carriers."""
        now = dt.datetime(2026, 12, 11, 16, 28, tzinfo=dt.timezone.utc)
        runners = [runner(f"{SIGNER_A}-{POOL}", busy=True), runner(f"{SIGNER_A}-{POOL}-1", status="offline")]
        held = {"name": "recover", "status": "in_progress", "runner_name": f"{SIGNER_A}-{POOL}",
                "started_at": "2026-12-11T16:16:29Z"}
        held["started_at"] = "2026-12-11T15:16:29Z"
        host, pin, why = pick_mod.pick(runners, [held], now=now)
        self.assertEqual(pin, LABEL_ONLY, why)
        self.assert_pin(pin)

    def test_a_signer_runner_held_for_minutes_is_still_a_tail_pin(self):
        now = dt.datetime(2026, 12, 11, 16, 28, tzinfo=dt.timezone.utc)
        runners = [runner(f"{SIGNER_A}-{POOL}", busy=True)]
        short = {"name": "keep-published-dsyms", "status": "in_progress", "runner_name": f"{SIGNER_A}-{POOL}",
                 "started_at": "2026-12-11T16:20:00Z"}
        host, pin, why = pick_mod.pick(runners, [short], now=now)
        self.assert_pin(pin, f"{SIGNER_A}-{POOL}")

    def test_an_idle_signer_beats_a_held_one(self):
        now = dt.datetime(2026, 12, 11, 16, 28, tzinfo=dt.timezone.utc)
        runners = [runner(f"{SIGNER_A}-{POOL}", busy=True), runner(f"{SIGNER_B}-{POOL}")]
        held = {"name": "x", "status": "in_progress", "runner_name": f"{SIGNER_A}-{POOL}",
                "started_at": "2026-12-11T15:00:00Z"}
        host, pin, why = pick_mod.pick(runners, [held], now=now)
        self.assert_pin(pin, f"{SIGNER_B}-{POOL}")

    def test_a_tie_between_tail_hosts_goes_to_the_signer_order_not_the_name(self):
        """Run 47855180202's pick, 2026-12-07 15:33Z: signer-b and signer-a both busy with a tail, signer-b first in
        NIGHTLY_NEXT_SIGNER_ORDER; the tie went to the name (signer-a)."""
        runners = [runner(f"signer-b-{POOL}", busy=True), runner(f"signer-a-{POOL}", busy=True)]
        with mock.patch.object(pick_mod, "HOSTS", pick_mod.host_order("signer-b,signer-a")):
            host, pin, why = pick_mod.pick(runners, [])
        self.assertEqual(host, "signer-b", why)
        self.assert_pin(pin, f"signer-b-{POOL}")
        self.assertIn("tail job", why)

    def test_a_long_tail_ranks_with_the_builds_not_before_them(self):
        """LONG_TAIL_IS_A_BUILD: sign-live-code-variant holds the whole Mac 22 to 71 min; run 47855180202's
        nightly-next-one waited 58 min on signer-a behind run 47848780823's while signer-b freed up in minutes."""
        runners = [runner(f"signer-b-{POOL}", busy=True), runner(f"signer-a-{POOL}", busy=True),
                   runner(f"signer-a-{POOL}-1", busy=True)]
        live = {"name": "sign-live-code-variant", "status": "in_progress", "runner_name": f"signer-a-{POOL}-1",
                "started_at": "2026-12-07T15:38:00Z"}
        with mock.patch.object(pick_mod, "HOSTS", pick_mod.host_order("signer-a,signer-b")):
            with self.subTest("a short tail on signer-b beats a long one on signer-a, order notwithstanding"):
                host, _, why = pick_mod.pick(runners, [live])
                self.assertEqual(host, "signer-b", why)
            with self.subTest("a finishing build beats the long tail"):
                holders = [live, one("in_progress", f"signer-b-{POOL}", steps=FINISHING, started="2026-12-07T15:10:00Z")]
                host, _, why = pick_mod.pick(runners, holders)
                self.assertEqual(host, "signer-b", why)
                self.assertIn("notarizing or publishing", why)
            with self.subTest("against a build, the one that started first"):
                holders = [live, one("in_progress", f"signer-b-{POOL}", started="2026-12-07T15:40:00Z")]
                host, _, why = pick_mod.pick(runners, holders)
                self.assertEqual(host, "signer-a", why)
                self.assertIn("long tail sign-live-code-variant", why)
            with self.subTest("a finished long tail is no tail"):
                host, _, why = pick_mod.pick(runners, [{**live, "status": "completed"}])
                self.assertEqual(host, "signer-a", why)
                self.assertIn("busy only with a signer tail job", why)

    def test_never_a_second_waiting_build_on_one_host(self):
        runners = fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True), secondary_pool=runner(f"{SIGNER_B}-{POOL}", busy=True))
        holders = [one("in_progress", f"{SIGNER_A}-{POOL}", steps=FINISHING),
                   one("pending", labels=[SIGNER, f"{RUNNER_PREFIX}{SIGNER_A}-{POOL}-1"]),
                   one("in_progress", f"{SIGNER_B}-{POOL}")]
        host, _, why = pick_mod.pick(runners, holders)
        self.assertEqual(host, SIGNER_B, why)
        with self.subTest("both hosts have one waiting: the label alone, as before"):
            host, pin, why = pick_mod.pick(runners, [*holders, one("queued", labels=[SIGNER, f"{RUNNER_PREFIX}{SIGNER_B}-{POOL}-1"])])
            self.assertEqual((host, pin), (SIGNER_A, LABEL_ONLY), why)

    def test_a_non_signer_host_is_never_a_slot(self):
        runners = [runner(f"guest-mac-{POOL}", signer=False),
                   *fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True), secondary_pool=runner(f"{SIGNER_B}-{POOL}", busy=True))]
        host, _, _ = pick_mod.pick(runners, [])
        self.assertIn(host, pick_mod.HOSTS)

    def test_a_third_signer_host_is_picked_with_no_code_change(self):
        """Leo, 2026-11-29: "and why is there a primary signer backend called as such anyways". The signers are whoever the
        census shows with the signer label, not a host list: a third Mac given the label takes a build and the hedge."""
        runners = [runner(f"guest-mac-{POOL}"), *fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True),
                                                            secondary_pool=runner(f"{SIGNER_B}-{POOL}", busy=True))]
        host, pin, why = pick_mod.pick(runners, [])
        self.assertEqual(host, "guest-mac", why)
        self.assertTrue(pin.startswith(f'["{SIGNER}",'), pin)
        runners = [runner(f"guest-mac-{POOL}"), runner(f"{SIGNER_A}-{POOL}"), runner(f"{SIGNER_B}-{POOL}", busy=True)]
        hedge_host, _, why = pick_mod.hedge(runners, [], SIGNER_A)
        self.assertEqual(hedge_host, "guest-mac", why)

    def test_a_runner_without_the_signer_label_is_never_pinned(self):
        runners = [runner(f"{SIGNER_B}-{POOL}", signer=False), runner(f"{SIGNER_A}-{POOL}", busy=True)]
        host, pin, why = pick_mod.pick(runners, [one("pending", labels=[SIGNER, f"{RUNNER_PREFIX}{SIGNER_A}-{POOL}"])])
        self.assertEqual((host, pin), (SIGNER_A, LABEL_ONLY), why)


class LongDrainTests(unittest.TestCase):
    """LONG_DRAIN_REFUSED: run 48365329391 (2026-12-09) picked a free signer whose Mac's trusted-main runner ran the
    main nightly's build-nightly-app (47 min); glaeda's hook refused nightly-next-one after its 600 s drain bound."""

    TRUSTED_MAIN = f"{SIGNER_B}-{POOL}-trusted-main"

    def runners(self):
        return fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True),
                     secondary_pool_trusted_main=runner(self.TRUSTED_MAIN, busy=True, signer=False))

    def test_a_long_build_to_drain_ranks_after_a_building_host(self):
        holders = [one("in_progress", f"{SIGNER_A}-{POOL}", started="2026-11-21T00:00:00Z")]
        host, pin, why = pick_mod.pick(self.runners(), holders,
                                       long_drains={self.TRUSTED_MAIN: "build-nightly-app since 17:22"})
        self.assertEqual(host, SIGNER_A, why)
        self.assertIn("started first", why)

    def test_the_only_host_left_still_takes_it(self):
        runners = fleet(secondary_pool_trusted_main=runner(self.TRUSTED_MAIN, busy=True, signer=False),
                        primary_pool=runner(f"{SIGNER_A}-{POOL}", status="offline"),
                        primary_pool_1=runner(f"{SIGNER_A}-{POOL}-1", status="offline"))
        host, _, why = pick_mod.pick(runners, [], long_drains={self.TRUSTED_MAIN: "build-nightly-app"})
        self.assertEqual(host, SIGNER_B, why)
        self.assertIn("long build", why)

    def test_a_busy_trusted_main_runner_is_a_long_drain_without_a_build_read(self):
        """TRUSTED_MAIN_DRAIN: nightly-next runs 49082448293 and 49108732801 (2026-12-13) went to a signer whose
        trusted-main runner ran a main seed (seed p50 1279 s, build-nightly-app p50 2867 s on that Mac, 12-12..13),
        and glaeda's hook refused nightly-next-one after its 600 s drain bound. A seed is in no nightly.yml run, so
        LIVE_MAIN_BUILDS never names it: the busy trusted-main runner alone makes the drain long."""
        holders = [one("in_progress", f"{SIGNER_A}-{POOL}", started="2026-11-21T00:00:00Z")]
        host, _, why = pick_mod.pick(self.runners(), holders)
        self.assertEqual(host, SIGNER_A, why)  # queue behind the build, never a refused drain
        self.assertIn("started first", why)
        numbered = fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True),
                         secondary_pool_trusted_main_2=runner(f"{SIGNER_B}-{POOL}-trusted-main-2", busy=True,
                                                              signer=False))
        host, _, why = pick_mod.pick(numbered, holders)
        self.assertEqual(host, SIGNER_A, why)

    def test_a_short_holder_to_drain_still_beats_a_building_host(self):
        """WHOLLY_IDLE_FIRST still holds for a holder that is not a long drain."""
        holders = [one("in_progress", f"{SIGNER_A}-{POOL}", started="2026-11-21T00:00:00Z")]
        runners = fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True),
                        secondary_pool_nightly_only_2=runner(f"{SIGNER_B}-{POOL}-nightly-only-2", busy=True,
                                                             signer=False))
        host, _, why = pick_mod.pick(runners, holders)
        self.assertEqual(host, SIGNER_B, why)
        self.assertIn(f"drains {SIGNER_B}-{POOL}-nightly-only-2", why)

    def test_evaluate_reads_the_main_nightly_on_every_pick(self):
        """LIVE_MAIN_BUILDS: the census may predate the main build, so the read no longer waits for a census drain."""
        build = {"name": "build-nightly-app", "status": "in_progress", "runner_name": self.TRUSTED_MAIN,
                 "started_at": "2026-11-20T23:30:00Z"}
        main_run = {"id": 9, "status": "in_progress", "event": "schedule", "display_title": "Nightly",
                    "head_branch": "main"}
        loop = loop_run(1)
        holders = {1: [one("in_progress", f"{SIGNER_A}-{POOL}", started="2026-11-21T00:00:00Z")], 9: [build]}

        class TwoListings(Api):
            def __call__(self, path):
                self.paths.append(path)
                if path.startswith("actions/workflows/nightly.yml/runs?"):
                    return {"workflow_runs": [main_run, loop] if "status=in_progress" in path else [loop]}
                return {"jobs": self.jobs.get(int(path.split("/")[2]), [])}

        api = TwoListings([], holders)
        host, _, why = pick_mod.evaluate(env(self.runners()), api, now=NOW)
        self.assertEqual(host, SIGNER_A, why)
        self.assertTrue(any("status=in_progress" in p for p in api.paths), api.paths)
        api = TwoListings([], {1: holders[1]})
        host, _, why = pick_mod.evaluate(env(fleet()), api, now=NOW)
        self.assertTrue(any("status=in_progress" in p for p in api.paths), api.paths)


class SignerOrderTests(unittest.TestCase):
    """SIGNER_ORDER: the repository variable NIGHTLY_NEXT_SIGNER_ORDER puts the fastest signer first."""

    def test_the_code_names_no_default_host(self):
        """The hosts come from NIGHTLY_NEXT_SIGNER_ORDER; unset, the census's signers by name, and the fallback
        names no host (its pin is the label alone either way)."""
        self.assertIn("DEFAULT_HOSTS: tuple[str, ...] = ()", SCRIPT.read_text())
        with mock.patch.object(pick_mod, "HOSTS", ()), mock.patch.object(pick_mod, "DEFAULT_HOSTS", ()):
            host, pin, why = pick_mod.pick(fleet(), [])
            self.assertEqual(host, SIGNER_A, why)
            self.assertEqual(json.loads(pin)[0], SIGNER)

    def test_the_variable_s_hosts_go_first_then_the_rest(self):
        first, second = pick_mod.DEFAULT_HOSTS
        self.assertEqual(pick_mod.host_order(second), (second, first))
        self.assertEqual(pick_mod.host_order(f" {second} , {first} "), (second, first))
        self.assertEqual(pick_mod.host_order("other-mac"), ("other-mac", first, second))

    def test_unset_or_malformed_keeps_hosts_as_written(self):
        for raw in (None, "", " , ", "Bad Name", "a;b", "-x"):
            with self.subTest(raw=raw):
                self.assertEqual(pick_mod.host_order(raw), pick_mod.DEFAULT_HOSTS)

    def test_the_pick_follows_the_order(self):
        first, second = pick_mod.DEFAULT_HOSTS
        with mock.patch.object(pick_mod, "HOSTS", pick_mod.host_order(second)):
            host, pin, why = pick_mod.pick(fleet(), [])
            self.assertEqual(host, second, why)
            self.assertEqual(json.loads(pin)[0], SIGNER)
            # the order's first host building: the next free signer takes it, as before
            runners = fleet(**{f"{second}_{POOL}": runner(f"{second}-{POOL}", busy=True)})
            host, _, why = pick_mod.pick(runners, [one("in_progress", f"{second}-{POOL}")])
            self.assertEqual(host, first, why)

    def test_the_workflow_passes_the_variable_to_the_pick(self):
        text = (ROOT / ".github/workflows/nightly.yml").read_text()
        self.assertIn("NIGHTLY_NEXT_SIGNER_ORDER: ${{ vars.NIGHTLY_NEXT_SIGNER_ORDER }}", text)


class ReservedHostTests(unittest.TestCase):
    """NIGHTLY_NEXT_SIGNER_EXCLUDE: a reserved host is never picked and never hedges, even with signer runners online."""

    def test_host_set_drops_malformed_names(self):
        self.assertEqual(pick_mod.host_set(f" spare-mac , ,Bad Name,{SIGNER_B}"), frozenset({"spare-mac", SIGNER_B}))
        self.assertEqual(pick_mod.host_set(None), frozenset())

    def test_a_reserved_host_is_never_picked_or_hedged(self):
        runners = fleet(**{f"spare_mac_{POOL}": runner(f"spare-mac-{POOL}")})
        self.assertIn("spare-mac", pick_mod.signers(runners))
        with mock.patch.object(pick_mod, "EXCLUDED", frozenset({"spare-mac"})):
            self.assertNotIn("spare-mac", pick_mod.signers(runners))
            host, pin, _ = pick_mod.pick(runners, [])
            self.assertNotEqual(host, "spare-mac")
            self.assertNotIn("spare-mac", pin)
            other = next(h for h in pick_mod.signers(runners) if h != host)
            self.assertNotEqual(pick_mod.hedge(runners, [], other)[0], "spare-mac")

    def test_workflow_passes_the_variable(self):
        text = (ROOT / ".github/workflows/nightly.yml").read_text()
        self.assertIn("NIGHTLY_NEXT_SIGNER_EXCLUDE: ${{ vars.NIGHTLY_NEXT_SIGNER_EXCLUDE }}", text)


class EvaluateTests(unittest.TestCase):
    def test_reads_one_listing_and_each_open_loop_run_s_jobs(self):
        runs = [loop_run(1), loop_run(2, event="workflow_dispatch", title="Retry nightly-next (1 of 2)"),
                loop_run(3, status="completed"), loop_run(4, event="workflow_dispatch", title="Nightly"),
                loop_run(500)]
        api = Api(runs, {1: [one("in_progress", f"{SIGNER_A}-{POOL}")]})
        host, pin, why = pick_mod.evaluate(env(), api, now=NOW)
        self.assertEqual(host, SIGNER_B, why)
        # the listing, the two open loop runs, the one finished loop run (its last outcome), and the open runs off
        # nightly-next (LIVE_MAIN_BUILDS; none here)
        self.assertEqual(len(api.paths), 5, api.paths)
        self.assertFalse(any("/runs/500/" in p or "/runs/4/" in p for p in api.paths), api.paths)

    def test_a_build_pinned_to_a_runner_that_left_holds_no_mac(self):
        """DEAD_PIN: a queued build pinned to a runner no online census runner carries never starts, so it is no
        claim; the same build pinned to an online runner still is one."""
        gone = one("queued", labels=(SIGNER, f"{RUNNER_PREFIX}signer-x-{POOL}-1"))
        self.assertTrue(pick_mod.dead_pin(gone, fleet()))
        live_runner = f"{SIGNER_A}-{POOL}"
        live = one("queued", labels=(SIGNER, f"{RUNNER_PREFIX}{live_runner}"))
        self.assertFalse(pick_mod.dead_pin(live, fleet()))
        self.assertFalse(pick_mod.dead_pin(one("in_progress", runner_name=live_runner), fleet()))
        self.assertFalse(pick_mod.dead_pin(one("queued"), fleet()))
        offline = fleet(primary_pool=runner(live_runner, status="offline"))
        self.assertTrue(pick_mod.dead_pin(live, offline))

    def test_main_nightly_build_started_after_the_census_is_a_long_drain(self):
        """LIVE_MAIN_BUILDS: runs 49061041681 and 49061506926 (2026-12-13) took a signer as wholly idle while main's
        scheduled nightly built on its trusted-main runner, which the census (older than the build) showed idle."""
        trusted = f"{SIGNER_A}-{POOL}-trusted-main"
        runners = [*fleet(), runner(trusted, signer=False)]
        runners = [runner(r["name"], busy=True) if r["name"] == f"{SIGNER_B}-{POOL}" else r for r in runners]
        main_run = {"id": 77, "status": "in_progress", "event": "schedule", "display_title": "Nightly",
                    "head_branch": "main"}
        build = {"name": "build-nightly-app", "status": "in_progress", "runner_name": trusted,
                 "started_at": "2026-12-13T03:30:56Z"}
        building_b = {1: [one("in_progress", f"{SIGNER_B}-{POOL}")]}
        api = Api([loop_run(1), main_run], {**building_b, 77: [build]})
        (host, _, why), _ = pick_mod.evaluate_all(env(runners), api, now=NOW)
        self.assertNotIn("an idle signer with no nightly-next-one", why)
        self.assertIn("actions/runs/77/jobs?filter=latest&per_page=100", api.paths)
        # the same fleet without the main build: the signer is the wholly idle pick
        (host, _, why), _ = pick_mod.evaluate_all(env(runners), Api([loop_run(1), main_run], building_b), now=NOW)
        self.assertEqual(host, SIGNER_A, why)
        self.assertIn("an idle signer with no nightly-next-one", why)

    def test_an_rc_delta_job_on_the_pinned_runner_holds_it(self):
        """SIGNER_CONTENTION: run 49472809056 (2026-12-15 05:54Z) pinned nightly-next-one to one signer runner as "an
        idle signer with no nightly-next-one for it" while rc/v2.0.0 run 49401538246's generate-nightly-deltas
        (universal) had held that runner since 05:45Z, and the Mac's second signer runner sat idle. Any live job
        of an open nightly.yml run holds its runner, and the pick says so in one loud line."""
        held = f"{SIGNER_A}-{POOL}"
        rc_run = {"id": 88, "status": "in_progress", "event": "workflow_dispatch", "display_title": "Nightly",
                  "head_branch": "rc/v2.0.0"}
        delta = {"name": "generate-nightly-deltas (universal)", "status": "in_progress", "runner_name": held,
                 "run_id": 88, "started_at": "2026-11-20T23:51:00Z"}
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            (host, pin, why), _ = pick_mod.evaluate_all(env(), Api([rc_run], {88: [delta]}), now=NOW)
        self.assertNotEqual(pin, pick_mod.pin_for(held), why)
        self.assertIn(f"nightly signer-contention: {SIGNER_A} held by run 88/generate-nightly-deltas (universal)",
                      out.getvalue())
        # the census alone (the read lists no such job): the runner is free again
        (host, pin, why), _ = pick_mod.evaluate_all(env(), Api([rc_run], {88: []}), now=NOW)
        self.assertEqual(pin, pick_mod.pin_for(held), why)

    def test_a_failed_main_build_read_keeps_the_pick(self):
        def get(path):
            if "status=in_progress" in path:
                raise TimeoutError("read timed out")
            return Api([], {})(path)
        (host, _, why), _ = pick_mod.evaluate_all(env(), get=get, now=NOW)
        self.assertEqual(host, SIGNER_A, why)

    def test_live_sibling_job_overrides_an_idle_census(self):
        """cmux#77194: a sign variant that started after the census on a sibling runner holds the Mac."""
        runners = [runner(f"signer-a-{POOL}"), runner(f"signer-a-{POOL}-1"), runner(f"signer-b-{POOL}")]
        retry = loop_run(1, event="workflow_dispatch", title="Retry nightly-next (2 of 2)")
        variant = {"name": "sign-live-code-variant", "runner_name": f"signer-a-{POOL}-1"}
        with mock.patch.object(pick_mod, "HOSTS", ("signer-a", "signer-b")):
            for status, primary, hedge_host in (("in_progress", "signer-b", ""),
                                                ("completed", "signer-a", "signer-b"),
                                                ("queued", "signer-a", "signer-b")):
                with self.subTest(status=status):
                    api = Api([retry], {1: [dict(variant, status=status)]})
                    chosen, hedge = pick_mod.evaluate_all(env(runners), api, now=NOW)
                    self.assertEqual(chosen[0], primary, chosen[2])
                    self.assertEqual(hedge[0], hedge_host, hedge[2])
                    self.assertEqual(len(api.paths), 3, api.paths)  # and LIVE_MAIN_BUILDS' listing

    def test_active_unlisted_sibling_is_not_a_free_hedge(self):
        job = {"name": "sign-live-code-variant", "status": "in_progress",
               "runner_name": f"{SIGNER_B}-{POOL}-new"}
        host, pin, why = pick_mod.hedge(fleet(), [job], pick_mod.HOSTS[0])
        self.assertEqual((host, pin), ("", ""), why)

    def test_a_pick_whose_build_job_is_not_listed_yet_claims_its_host(self):
        """2026-11-29: the picks of runs 46240410133 and 46240936075 ran 6 s apart; both saw no nightly-next-one,
        both took primary signer, and the second build waited 32 min in nightly-next-one-push-primary signer while secondary signer was
        free. The earlier pick takes primary signer and the later one, seeing it, takes secondary signer."""
        def picker(started, job_id, status="completed"):
            return {"id": job_id, "name": pick_mod.PICK_JOB, "status": status, "conclusion": "success"
                    if status == "completed" else None, "started_at": started}
        earlier, later = picker("2026-11-29T08:08:48Z", 11), picker("2026-11-29T08:09:01Z", 12, "in_progress")
        runs = [loop_run(1), loop_run(500)]
        # the earlier run: it has not seen the later one, so it picks as before
        api = Api(runs, {1: [later], 500: [earlier]})
        host, _, why = pick_mod.evaluate(env(), api, now=NOW)
        self.assertEqual(host, SIGNER_A, why)
        self.assertNotIn("earlier pick", why)
        # the later run: the earlier pick's claim on primary signer is not listed yet, so it takes secondary signer
        api = Api(runs, {1: [earlier], 500: [later]})
        host, pin, why = pick_mod.evaluate(env(), api, now=NOW)
        self.assertEqual(host, SIGNER_B, why)
        self.assertIn("after 1 earlier pick", why)
        self.assertIn(f"{SIGNER_B}-{POOL}", pin)
        # once the earlier run's nightly-next-one exists it is a claim of its own, counted once
        api = Api(runs, {1: [earlier, one("queued", labels=json.loads(pick_mod.pin_for(f"{SIGNER_A}-{POOL}")))],
                         500: [later]})
        host, _, why = pick_mod.evaluate(env(), api, now=NOW)
        self.assertEqual(host, SIGNER_B, why)
        self.assertNotIn("earlier pick", why)
        self.assertFalse(any("/runs/500/" in p for p in api.paths), api.paths)

    def test_a_finished_earlier_pick_claims_the_host_its_log_names_not_a_replay(self):
        """2026-12-13 (EARLIER_VERDICT): run 49109905917's pick replayed run 49109245743's earlier pick on a newer
        census, gave it the host that had come free (signer B), and took signer A itself; the earlier pick had really
        taken signer A, so the second build waited 28 min behind it with signer B free. The earlier pick's printed
        verdict is its claim: here it took primary signer (busy), so this pick takes the free secondary signer, not primary again."""
        earlier = {"id": 11, "name": pick_mod.PICK_JOB, "status": "completed", "conclusion": "success",
                   "started_at": "2026-11-29T08:08:48Z"}
        mine = {"id": 12, "name": pick_mod.PICK_JOB, "status": "in_progress", "started_at": "2026-11-29T08:09:01Z"}
        a_pin = pick_mod.pin_for(f"{SIGNER_A}-{POOL}")
        verdict = (f"2026-11-29T08:08:59Z nightly-next signer: host={SIGNER_A} pin={a_pin} "
                   f"(`{SIGNER_A}-{POOL}` on {SIGNER_A}, no signer is free: busy only with a signer tail job); hedge: none (x)\n")
        runners = fleet(**{f"{SIGNER_A}-{POOL}": runner(f"{SIGNER_A}-{POOL}", busy=True)})
        api = Api([loop_run(1)], {1: [earlier], 500: [mine]})
        # the replay alone (no log reader): the earlier pick is given secondary signer, the free host, and this one queues on primary
        host, _, why = pick_mod.evaluate(env(runners), api, now=NOW)
        self.assertEqual(host, SIGNER_A, why)
        reads = []
        def log(job_id):
            reads.append(job_id)
            return "noise\n" + verdict
        chosen, hedge = pick_mod.evaluate_all(env(runners), api, now=NOW, log=log)
        self.assertEqual(chosen[0], SIGNER_B, chosen[2])
        self.assertNotIn("earlier pick", chosen[2])
        self.assertEqual(reads, [11])
        self.assertEqual(hedge[0], "", hedge[2])
        # an earlier pick that printed the label alone claims no slot; an unreadable or verdict-less log is replayed
        for text in (f"nightly-next signer: host={SIGNER_B} pin={LABEL_ONLY} (pick failed); hedge: none (x)",):
            chosen, _ = pick_mod.evaluate_all(env(), api, now=NOW, log=lambda _id, t=text: t)
            self.assertEqual(chosen[0], SIGNER_A, chosen[2])  # an idle fleet, nothing claimed: the first host
            self.assertNotIn("earlier pick", chosen[2])
        def broken(_id):
            raise OSError("boom")
        for reader in (broken, lambda _id: "no verdict here"):
            chosen, _ = pick_mod.evaluate_all(env(runners), api, now=NOW, log=reader)
            self.assertEqual(chosen[0], SIGNER_A, chosen[2])
            self.assertIn("after 1 earlier pick", chosen[2])

    def test_log_read_retries_transient_failure_without_forwarding_or_logging_secrets(self):
        import io
        seen = []

        def transport(request, timeout, **kwargs):
            self.assertTrue(kwargs["follow_redirects"])
            self.assertNotIn("Authorization", request.headers)
            self.assertEqual(kwargs["max_bytes"], pick_mod.LOG_MAX_BYTES)
            self.assertLessEqual(timeout, pick_mod.READ_TIMEOUT)
            seen.append(request.get_header("Authorization"))
            if len(seen) == 1:
                raise OSError("redirect with signed-query")
            return (403, b"forbidden", {}) if len(seen) == 2 else (200, b"verdict", {})

        with mock.patch.object(pick_mod.deadline_http, "request", side_effect=transport), \
                mock.patch.object(pick_mod.gh_http, "BACKOFF_S", (0.0,)), \
                mock.patch("sys.stderr", new_callable=io.StringIO) as errors:
            self.assertEqual(pick_mod.api_log("owner/repo", ["spare", "second"])(11), "verdict")
        self.assertNotIn("signed-query", errors.getvalue())
        self.assertEqual(seen, ["Bearer spare", "Bearer spare", "Bearer second"])

    def test_earlier_verdict_refuses_a_pin_without_the_signer_label(self):
        self.assertIsNone(pick_mod.earlier_verdict('nightly-next signer: host=x pin=["self-hosted"] (y)'))
        self.assertIsNone(pick_mod.earlier_verdict("nothing"))
        self.assertEqual(pick_mod.earlier_verdict(
            'a nightly-next signer: host=a pin=["%s","glaeda-runner-a"] (1)\n'
            'b nightly-next signer: host=b pin=["%s","glaeda-runner-b"] (2)' % (SIGNER, SIGNER)),
            json.dumps([SIGNER, "glaeda-runner-b"], separators=(",", ":")))

    def test_a_tied_pick_start_goes_to_the_lower_job_id(self):
        same = "2026-11-29T08:08:48Z"
        mine = {"id": 20, "name": pick_mod.PICK_JOB, "status": "in_progress", "started_at": same}
        theirs = {"id": 19, "name": pick_mod.PICK_JOB, "status": "in_progress", "started_at": same}
        self.assertEqual(pick_mod.pending_picks({1: [theirs]}, (same, 20)), [(same, 19)])
        self.assertEqual(pick_mod.pending_picks({1: [mine]}, (same, 19)), [])
        host, _, why = pick_mod.evaluate(env(), Api([loop_run(1)], {1: [theirs], 500: [mine]}), now=NOW)
        self.assertEqual(host, SIGNER_B, why)
        host, _, why = pick_mod.evaluate(env(), Api([loop_run(1)], {1: [mine], 500: [theirs]}), now=NOW)
        self.assertEqual(host, SIGNER_A, why)

    def test_a_failed_or_skipped_pick_claims_nothing(self):
        dead = {"id": 11, "name": pick_mod.PICK_JOB, "status": "completed", "conclusion": "failure",
                "started_at": "2026-11-29T08:08:48Z"}
        mine = {"id": 12, "name": pick_mod.PICK_JOB, "status": "in_progress", "started_at": "2026-11-29T08:09:01Z"}
        host, _, why = pick_mod.evaluate(env(), Api([loop_run(1)], {1: [dead], 500: [mine]}), now=NOW)
        self.assertEqual(host, SIGNER_A, why)

    def test_a_pick_that_started_after_this_one_is_not_counted(self):
        mine = {"id": 11, "name": pick_mod.PICK_JOB, "status": "in_progress", "started_at": "2026-11-29T08:08:48Z"}
        theirs = {"id": 12, "name": pick_mod.PICK_JOB, "status": "completed", "conclusion": "success",
                  "started_at": "2026-11-29T08:09:01Z"}
        host, _, why = pick_mod.evaluate(env(), Api([loop_run(1)], {1: [theirs], 500: [mine]}), now=NOW)
        self.assertEqual(host, SIGNER_A, why)
        self.assertNotIn("earlier pick", why)

    def test_a_failed_own_run_read_keeps_the_pick(self):
        class Flaky(Api):
            def __call__(self, path):
                if "/runs/500/" in path:
                    raise OSError("boom")
                return super().__call__(path)
        theirs = {"id": 11, "name": pick_mod.PICK_JOB, "status": "completed", "conclusion": "success",
                  "started_at": "2026-11-29T08:08:48Z"}
        host, _, why = pick_mod.evaluate(env(), Flaky([loop_run(1)], {1: [theirs]}), now=NOW)
        self.assertEqual(host, SIGNER_A, why)
        self.assertNotIn("pick failed", why)

    def test_two_earlier_picks_fill_both_hosts_and_this_one_waits_behind_the_first(self):
        a = {"id": 1, "name": pick_mod.PICK_JOB, "status": "completed", "conclusion": "success",
             "started_at": "2026-11-29T08:08:40Z"}
        b = dict(a, id=2, started_at="2026-11-29T08:08:45Z")
        mine = dict(a, id=3, status="in_progress", conclusion=None, started_at="2026-11-29T08:08:50Z")
        host, pin, why = pick_mod.evaluate(env(), Api([loop_run(1), loop_run(2)], {1: [a], 2: [b], 500: [mine]}),
                                           now=NOW)
        self.assertEqual(pin, pick_mod.FALLBACK_PIN, why)

    def test_a_host_whose_last_build_failed_goes_after_a_free_healthy_one(self):
        """2026-11-27: four picks in a row sent nightly-next-one to secondary signer while each crashed Xcode there
        (runs 46074261734, 46076637784, 46079235693). primary signer normally goes first; a failed last build on it sends
        the next build to secondary signer, and a failed secondary signer keeps primary signer."""
        def failed(runner_name):
            return dict(one("completed", runner_name), conclusion="failure")
        def passed(runner_name):
            return dict(one("completed", runner_name), conclusion="success")
        runs = [loop_run(7, status="completed"), loop_run(6, status="completed"), loop_run(5, status="completed")]
        host, _, why = pick_mod.evaluate(env(), Api(runs, {7: [failed(f"{SIGNER_A}-{POOL}")]}), now=NOW)
        self.assertEqual(host, SIGNER_B, why)
        host, _, why = pick_mod.evaluate(env(), Api(runs, {7: [failed(f"{SIGNER_B}-{POOL}")]}), now=NOW)
        self.assertEqual(host, SIGNER_A, why)
        # the newest outcome per host wins: primary signer failed earlier, then built green
        api = Api(runs, {7: [passed(f"{SIGNER_A}-{POOL}")], 6: [failed(f"{SIGNER_A}-{POOL}")]})
        host, _, why = pick_mod.evaluate(env(), api, now=NOW)
        self.assertEqual(host, SIGNER_A, why)
        self.assertFalse(any("/runs/5/" in p for p in api.paths), "reads at most RECENT_DONE finished runs")

    def test_a_failure_in_a_still_open_run_sends_the_retry_elsewhere(self):
        """OPEN_RUN_FAILURES: a nightly-next-one refused in Set up runner on one signer; the loop's retry dispatched the
        next run while the failed run was still open (its reporting jobs ran on), so a pick that read only finished
        runs called that signer idle and sent the retry back to it, where it was refused again."""
        def failed(runner_name, at):
            return dict(one("completed", runner_name), conclusion="failure", completed_at=at)
        def passed(runner_name, at):
            return dict(one("completed", runner_name), conclusion="success", completed_at=at)
        first = fleet()[0]["name"]  # the first signer runner of the preferred host
        preferred, other = pick_mod.HOSTS[:2]
        runs = [loop_run(8), loop_run(7, status="completed")]
        api = Api(runs, {8: [failed(first, "2026-11-21T00:10:00Z")],
                         7: [passed(first, "2026-11-21T00:01:00Z")]})
        host, _, why = pick_mod.evaluate(env(), api, now=NOW)
        self.assertEqual(host, other, why)
        # the newest outcome still wins: a later green build in a finished run clears the open run's older failure
        api = Api(runs, {8: [failed(first, "2026-11-21T00:01:00Z")],
                         7: [passed(first, "2026-11-21T00:10:00Z")]})
        host, _, why = pick_mod.evaluate(env(), api, now=NOW)
        self.assertEqual(host, preferred, why)

    def test_a_host_whose_workspace_was_corrupt_is_quarantined(self):
        """2026-12-10: ten nightly-next-one runs on one signer Mac failed at scripts/ci on a workspace with only .git.
        A failure at the corrupt-workspace step leaves the host out (not just last) for the quarantine window."""
        corrupt_step = ((pick_mod.CORRUPT_WORKSPACE_STEP, "completed", "failure"),)
        a, b = f"{SIGNER_A}-{POOL}", f"{SIGNER_B}-{POOL}"
        def corrupt(runner_name, minutes_ago=5):
            done = (NOW - dt.timedelta(minutes=minutes_ago)).isoformat().replace("+00:00", "Z")
            return dict(one("completed", runner_name, steps=corrupt_step), conclusion="failure", completed_at=done)
        runs = [loop_run(7, status="completed"), loop_run(6, status="completed")]
        # The primary signer goes first normally; quarantined, the pick takes the secondary.
        host, _, why = pick_mod.evaluate(env(), Api(runs, {7: [corrupt(a)]}), now=NOW)
        self.assertEqual(host, SIGNER_B, why)
        # Past the window the host comes back (as a sick host, after the healthy ones).
        old = corrupt(a, minutes_ago=pick_mod.CORRUPT_WORKSPACE_QUARANTINE_SECONDS // 60 + 5)
        self.assertEqual(pick_mod.corrupt_workspace_hosts([old], [a], NOW), {})
        self.assertEqual(pick_mod.corrupt_workspace_hosts([corrupt(a)], [a], NOW), {SIGNER_A: a})
        # A later green build on the host clears it.
        green = dict(one("completed", a), conclusion="success")
        self.assertEqual(pick_mod.corrupt_workspace_hosts([green, corrupt(a)], [a], NOW), {})
        # Every signer quarantined: the pick keeps them all rather than no signer.
        host, pin, why = pick_mod.evaluate(env(), Api(runs, {7: [corrupt(a), corrupt(b)]}), now=NOW)
        self.assertIn(host, (SIGNER_A, SIGNER_B), why)
        self.assertNotIn("pick failed", why)

    def test_corrupt_workspace_quarantine_sticks_past_two_finished_runs_and_across_jobs(self):
        """A corrupt-workspace failure on any lane (including nightly-next-hedge) sticks even after 2+ other runs finish."""
        corrupt_step = ((pick_mod.CORRUPT_WORKSPACE_STEP, "completed", "failure"),)
        a, b = f"{SIGNER_A}-{POOL}", f"{SIGNER_B}-{POOL}"
        done_5m = (NOW - dt.timedelta(minutes=5)).isoformat().replace("+00:00", "Z")
        done_10m = (NOW - dt.timedelta(minutes=10)).isoformat().replace("+00:00", "Z")
        corrupt_a = dict(one("completed", a, steps=corrupt_step), conclusion="failure", completed_at=done_10m)
        ok_b = dict(one("completed", b), conclusion="success", completed_at=done_5m)
        runs = [
            {**loop_run(10, status="completed"), "updated_at": done_5m},
            {**loop_run(9, status="completed"), "updated_at": done_5m},
            {**loop_run(8, status="completed"), "updated_at": done_10m},
        ]
        host, _, why = pick_mod.evaluate(env(), Api(runs, {10: [ok_b], 9: [ok_b], 8: [corrupt_a]}), now=NOW)
        self.assertEqual(host, SIGNER_B, why)
        hedge_corrupt = {**corrupt_a, "name": "nightly-next-hedge"}
        self.assertEqual(pick_mod.corrupt_workspace_hosts([hedge_corrupt], [a], NOW), {SIGNER_A: a})

    def test_the_only_free_signer_is_picked_even_when_its_last_build_failed(self):
        runners = fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", status="offline"),
                        primary_pool_1=runner(f"{SIGNER_A}-{POOL}-1", status="offline"))
        host, pin, why = pick_mod.pick(runners, [], {SIGNER_B})
        self.assertEqual(host, SIGNER_B, why)
        self.assertIn("no healthy signer is free", why)

    def test_a_failed_last_outcome_read_keeps_the_pick(self):
        class Flaky(Api):
            def __call__(self, path):
                if "/runs/9/" in path:
                    raise OSError("boom")
                return super().__call__(path)
        host, _, why = pick_mod.evaluate(env(), Flaky([loop_run(9, status="completed")], {}), now=NOW)
        self.assertEqual(host, SIGNER_A, why)
        self.assertNotIn("pick failed", why)

    def test_a_census_as_old_as_the_run_reads_it_still_picks(self):
        """vars are read when the run starts and the pick runs after resolve (~13 min); runs 44990363506,
        44992267457 and 44993740115 (2026-11-22) read censuses 30, 36 and 23 min old, fell back every time and
        queued in one group: the second Mac never built. Busy comes from the live jobs listing, not the census.
        Which runners are online comes from a live runner read (LIVE_RUNNERS_FOR_A_PIN)."""
        building = {1: [one("in_progress", f"{SIGNER_A}-{POOL}")]}
        for minutes in (23, 36, 45):
            with self.subTest(minutes=minutes), mock.patch.object(pick_mod.pool.GitHub, "runners", return_value=fleet()):
                environment = env() | {"CI_RUNNER_STATE": census(fleet(), NOW - dt.timedelta(minutes=minutes)),
                                       "LIVE_RUNNERS_TOKEN": "live"}
                host, pin, why = pick_mod.evaluate(environment, Api([loop_run(1)], building), now=NOW)
                self.assertEqual(host, SIGNER_B, why)

    def test_any_failure_is_primary_and_the_label_alone(self):
        def boom(path):
            raise OSError("HTTP 403: API rate limit exceeded")
        cases = {
            "a failed read": (env(), boom),
            "no census": (env() | {"CI_RUNNER_STATE": ""}, Api([], {})),
            "a stale census": (env() | {"CI_RUNNER_STATE": census(fleet(), NOW - dt.timedelta(hours=1))}, Api([], {})),
            "a malformed listing": (env(), lambda path: {"nope": 1}),
            "no token and no reader": (env(), None),
            "too many open runs": (env(), Api([loop_run(i) for i in range(1, pick_mod.MAX_RUNS + 3)], {})),
        }
        for name, (environment, api) in cases.items():
            with self.subTest(name):
                host, pin, why = pick_mod.evaluate(environment, api, now=NOW)
                self.assertEqual((host, pin), (SIGNER_A, LABEL_ONLY), why)

    def test_eight_open_loop_runs_still_pick_idle_signer(self):
        """Run 49694894161 had 8 open nightly-next loop runs (off-signer builds + post-feed tail jobs);
        the picker must inspect them and pin an idle signer instead of falling back to LABEL_ONLY."""
        runs = [loop_run(i) for i in range(1, 9)]
        jobs = {i: [] for i in range(1, 9)}
        jobs[1] = [one("in_progress", f"{SIGNER_A}-{POOL}")]
        (host, pin, why), _ = pick_mod.evaluate_all(env(), Api(runs, jobs), now=NOW)
        self.assertEqual(host, SIGNER_B, why)
        self.assertEqual(pin, pick_mod.pin_for(f"{SIGNER_B}-{POOL}"), why)

    def test_the_spare_token_reads_first_and_a_403_moves_to_github_token(self):
        import io
        import urllib.error
        from unittest import mock
        seen = []

        def fake(request, timeout, follow_redirects=False, raise_errors=False):
            token = request.headers["Authorization"].split()[-1]
            seen.append(token)
            if token == "spare":
                raise urllib.error.HTTPError(request.full_url, 403, "Forbidden", {}, io.BytesIO(b""))
            return 200, json.dumps({"workflow_runs": []}).encode(), {}
        with mock.patch.object(pick_mod.deadline_http, "request", side_effect=fake):
            host, pin, why = pick_mod.evaluate(env(SPARE_READ_TOKEN="spare", GITHUB_TOKEN="gh"), now=NOW)
        self.assertEqual(seen, ["spare", "gh", "gh"])  # the loop listing, then LIVE_MAIN_BUILDS' listing
        self.assertEqual(host, SIGNER_A)
        self.assertNotIn("pick failed", why)

    def test_a_timeout_on_the_last_token_retries_once_before_the_fallback(self):
        from unittest import mock
        seen = []

        def fake(request, timeout, follow_redirects=False, raise_errors=False):
            seen.append(request.full_url)
            if len(seen) == 1:
                raise pick_mod.deadline_http.RequestTimeout("reading the answer: past the 10 s deadline")
            return 200, json.dumps({"workflow_runs": []}).encode(), {}
        with mock.patch.object(pick_mod.deadline_http, "request", side_effect=fake):
            _, _, why = pick_mod.evaluate(env(GITHUB_TOKEN="gh"), now=NOW)
        self.assertEqual(len(seen), 3)  # the timed-out read, its retry, and LIVE_MAIN_BUILDS' listing
        self.assertEqual(seen[0], seen[1])
        self.assertNotIn("pick failed", why)

    def test_two_timeouts_on_the_last_token_fall_back(self):
        from unittest import mock
        seen = []

        def fake(request, timeout, follow_redirects=False, raise_errors=False):
            seen.append(request.full_url)
            raise pick_mod.deadline_http.RequestTimeout("reading the answer: past the 10 s deadline")
        with mock.patch.object(pick_mod.deadline_http, "request", side_effect=fake):
            _, pin, why = pick_mod.evaluate(env(GITHUB_TOKEN="gh"), now=NOW)
        self.assertEqual(len(seen), 2)
        self.assertEqual(pin, LABEL_ONLY)
        self.assertIn("RequestTimeout", why)

    def test_main_writes_host_and_pin(self):
        import os
        import tempfile
        from unittest import mock
        with tempfile.TemporaryDirectory() as scratch:
            out = Path(scratch) / "out"
            environment = {"GITHUB_OUTPUT": str(out), "GITHUB_REPOSITORY": PUBLIC_REPO, "GITHUB_TOKEN": "test-token"}
            ultra = f'["{POOL}-trusted-next-signing","{RUNNER_PREFIX}{SIGNER_B}-{POOL}"]'
            cmux = f'["{POOL}-trusted-next-signing","{RUNNER_PREFIX}{SIGNER_A}-{POOL}"]'
            with mock.patch.object(pick_mod, "evaluate_all", return_value=((SIGNER_B, ultra, "ok"), (SIGNER_A, cmux, "free"))), \
                 mock.patch.object(pick_mod, "api_get", return_value=lambda path: {"runners": fleet()}):
                pick_mod.main(environment)
            text = out.read_text()
            self.assertIn(f"host={SIGNER_B}\n", text)
            self.assertIn(f"pin={ultra}\n", text)
            self.assertIn(f"hedge_host={SIGNER_A}\nhedge_pin={cmux}\n", text)
            out.unlink()
            environment["GITHUB_OUTPUT"] = str(out)
            with mock.patch.object(pick_mod, "evaluate_all", return_value=(("evil", '["macos-26"]', "x"), (SIGNER_A, cmux, "free"))), \
                 mock.patch.object(pick_mod, "api_get", return_value=lambda path: {"runners": fleet()}):
                pick_mod.main(environment)
            # The label alone names no Mac, so it names no slot: host is empty and nightly-next-one's group is its run's.
            self.assertIn(f"host=\npin={LABEL_ONLY}\n", out.read_text())
            self.assertIn("hedge_host=\nhedge_pin=\n", out.read_text(), "a refused pick has no hedge")
            out.unlink()
            environment["GITHUB_OUTPUT"] = str(out)
            with mock.patch.object(pick_mod, "evaluate_all", return_value=((pick_mod.FALLBACK_HOST, LABEL_ONLY, "pick failed"), ("", "", "none"))):
                pick_mod.main(environment)
            self.assertIn(f"host=\npin={LABEL_ONLY}\n", out.read_text(), "a fallback pick never claims a shared host slot")
            out.unlink()
            # A hedge on the primary's host, or one that is not a signer pin, is refused.
            for bad in ((SIGNER_B, ultra, "same"), (SIGNER_A, '["macos-26"]', "wide")):
                environment["GITHUB_OUTPUT"] = str(out)
                with mock.patch.object(pick_mod, "evaluate_all", return_value=((SIGNER_B, ultra, "ok"), bad)), \
                     mock.patch.object(pick_mod, "api_get", return_value=lambda path: {"runners": fleet()}):
                    pick_mod.main(environment)
                self.assertIn("hedge_host=\nhedge_pin=\n", out.read_text(), bad)
                out.unlink()
            del os


class PrebuiltRoutingTests(unittest.TestCase):
    def handoff(self, host, seconds, minutes=25, install="success"):
        finished = NOW - dt.timedelta(minutes=minutes)
        job = one("completed", f"{host}-{POOL}-1", steps=[
            ("Take the prebuilt app", "completed", "success"),
            ("Install the prebuilt app", "completed", install)])
        job["steps"][0].update(started_at=(finished - dt.timedelta(seconds=seconds)).isoformat(),
                               completed_at=finished.isoformat())
        job.update(conclusion="success", completed_at=(finished + dt.timedelta(minutes=10)).isoformat())
        return job

    def test_long_build_uses_live_signers_and_recent_installed_handoff(self):
        # Run 49665319698 reached its picker 3027 s after creation. Replay observed 412 s vs 17 s takes.
        runs = [loop_run(1), loop_run(2, status="completed")]
        api = Api(runs, {1: [self.handoff(SIGNER_B, 17)], 2: [self.handoff(SIGNER_A, 412)]})
        old = census(fleet()[:2], generated=NOW - dt.timedelta(seconds=3027))
        with mock.patch.object(pick_mod.pool.GitHub, "runners", return_value=fleet()) as read:
            chosen = pick_mod.evaluate(env(CI_RUNNER_STATE=old, LIVE_RUNNERS_TOKEN="live"), api, now=NOW)
        self.assertEqual(chosen[:2], (SIGNER_B, pick_mod.pin_for(f"{SIGNER_B}-{POOL}")), chosen)
        self.assertIn("prebuilt", chosen[2])
        read.assert_called_once_with(use_state=False)
        self.assertEqual(len(api.paths), 4)  # existing two listings and two job reads

    def test_final_online_check_uses_the_last_live_listing_including_group_runners(self):
        import tempfile

        api = Api([], {})
        online = [r for r in fleet() if r["name"].startswith(SIGNER_B)]
        def last_read(*, use_state):
            self.assertFalse(use_state)
            self.assertEqual(len(api.paths), 2)
            return online

        with tempfile.TemporaryDirectory() as scratch, \
                mock.patch.object(pick_mod, "api_get", return_value=api), \
                mock.patch.object(pick_mod.pool.GitHub, "runners", side_effect=last_read) as read, \
                mock.patch.object(pick_mod, "pin_has_live_carrier", wraps=pick_mod.pin_has_live_carrier) as check:
            out = Path(scratch) / "out"
            pick_mod.main(env(CI_RUNNER_STATE="", LIVE_RUNNERS_TOKEN="live", GITHUB_TOKEN="read",
                              GITHUB_OUTPUT=str(out)))
            self.assertIn(f"host={SIGNER_B}\npin={pick_mod.pin_for(f'{SIGNER_B}-{POOL}')}\n", out.read_text())
        read.assert_called_once_with(use_state=False)
        check.assert_called_once_with(pick_mod.pin_for(f"{SIGNER_B}-{POOL}"), online)
        self.assertEqual(len(api.paths), 2)

    def test_newer_or_unverified_take_cannot_reuse_an_old_fast_result(self):
        fast = self.handoff(SIGNER_B, 21, minutes=40)
        invalid = self.handoff(SIGNER_B, 17)
        invalid["steps"][0]["started_at"] = "bad"
        for job in (self.handoff(SIGNER_B, 162), self.handoff(SIGNER_B, 0),
                    self.handoff(SIGNER_B, 17, install="skipped"), invalid,
                    dict(self.handoff(SIGNER_B, 17), conclusion="failure")):
            chosen = pick_mod.evaluate(env(), Api([loop_run(1)], {1: [fast, job]}), now=NOW)
            self.assertEqual(chosen[0], SIGNER_A, chosen)
        for minutes in (121, -1):
            api = Api([loop_run(1)], {1: [self.handoff(SIGNER_B, 17, minutes=minutes)]})
            self.assertEqual(pick_mod.evaluate(env(), api, now=NOW)[0], SIGNER_A)

    def test_transfer_speed_cannot_override_busy_or_unhealthy_hosts(self):
        fast = self.handoff(SIGNER_B, 20)
        busy = fleet(secondary_pool=runner(f"{SIGNER_B}-{POOL}", busy=True))
        load = json.dumps({"generated_at": NOW.isoformat(), "hosts": {SIGNER_B: {"free_gb": 5}}})
        for options in (env(busy), env(NIGHTLY_NEXT_SIGNER_LOAD=load)):
            chosen = pick_mod.evaluate(options, Api([loop_run(1)], {1: [fast]}), now=NOW)
            self.assertEqual(chosen[0], SIGNER_A, chosen)

    def test_expired_census_and_no_live_read_preserves_label_only(self):
        old = census(fleet(), generated=NOW - dt.timedelta(seconds=3027))
        with mock.patch.object(pick_mod.pool.GitHub, "runners", side_effect=RuntimeError("unavailable")):
            chosen, hedge = pick_mod.evaluate_all(env(CI_RUNNER_STATE=old, LIVE_RUNNERS_TOKEN="live"),
                                                  Api([], {}), now=NOW)
        self.assertEqual((chosen[1], hedge[1]), (LABEL_ONLY, ""))


class RecentReleaseRoutingTests(unittest.TestCase):
    def recent_job(self, runner_name=f"{SIGNER_B}-{POOL}", step_changes=None, **job_changes):
        step = {"name": "Build nightly app (Release)", "status": "completed", "conclusion": "success",
                "completed_at": (NOW - dt.timedelta(minutes=15)).isoformat().replace("+00:00", "Z")}
        step.update(step_changes or {})
        job = one("completed", runner_name)
        job.update(conclusion="success", steps=[step])
        job.update(job_changes)
        return job

    def test_recent_release_wins_among_equal_idle_signers_with_the_same_api_reads(self):
        runs = [loop_run(8, status="completed")]
        cold_api = Api(runs, {8: []})
        warm_api = Api(runs, {8: [self.recent_job(f"{SIGNER_B}-{POOL}-1")]})
        cold = pick_mod.evaluate(env(), cold_api, now=NOW)
        warm = pick_mod.evaluate(env(), warm_api, now=NOW)
        self.assertEqual(cold[:2], (pick_mod.DEFAULT_HOSTS[0], pick_mod.pin_for(f"{pick_mod.DEFAULT_HOSTS[0]}-{POOL}")), cold)
        self.assertEqual(warm[:2], (SIGNER_B, pick_mod.pin_for(f"{SIGNER_B}-{POOL}")), warm)
        self.assertIn("recent successful Release build", warm[2])
        self.assertEqual(warm_api.paths, cold_api.paths)
        self.assertEqual(len(warm_api.paths), 3)  # with LIVE_MAIN_BUILDS' listing

    def test_overlapping_picks_reserve_the_warm_host_then_the_cold_host(self):
        earlier = {"id": 11, "name": pick_mod.PICK_JOB, "status": "completed",
                   "conclusion": "success", "started_at": "2026-11-20T23:56:00Z"}
        later = {"id": 12, "name": pick_mod.PICK_JOB, "status": "in_progress", "started_at": "2026-11-20T23:56:01Z"}
        runs = [loop_run(1), loop_run(8, status="completed")]
        done = [self.recent_job()]
        earlier_pick = pick_mod.evaluate(env(), Api(runs, {1: [later], 500: [earlier], 8: done}), now=NOW)
        later_pick = pick_mod.evaluate(env(), Api(runs, {1: [earlier], 500: [later], 8: done}), now=NOW)
        self.assertEqual((earlier_pick[0], later_pick[0]), (SIGNER_B, pick_mod.DEFAULT_HOSTS[0]))
        self.assertIn("after 1 earlier pick", later_pick[2])

    def test_the_cold_signer_is_used_when_the_recent_host_is_unavailable(self):
        runs = [loop_run(8, status="completed")]
        for options in ({"status": "offline"}, {"signer": False}, {"busy": True}):
            with self.subTest(options=options):
                runners = fleet(secondary_pool=runner(f"{SIGNER_B}-{POOL}", **options),
                                secondary_pool_1=runner(f"{SIGNER_B}-{POOL}-1", **options))
                selection = pick_mod.evaluate(env(runners), Api(runs, {8: [self.recent_job()]}), now=NOW)
                self.assertEqual(selection[:2], (pick_mod.FALLBACK_HOST, pick_mod.pin_for(f"{pick_mod.FALLBACK_HOST}-{POOL}")), selection)

    def test_recent_release_does_not_override_health_or_drain_order(self):
        runs = [loop_run(8, status="completed")]
        overloaded = json.dumps({"generated_at": NOW.isoformat(), "hosts": {SIGNER_B: {"load1": 100, "cores": 12}}})
        low_disk = json.dumps({"generated_at": NOW.isoformat(), "hosts": {SIGNER_B: {"free_gb": 18}}})
        draining = fleet(secondary_pool_trusted_main=runner(f"{SIGNER_B}-{POOL}-trusted-main", busy=True, signer=False))
        for pick_env in (env(NIGHTLY_NEXT_SIGNER_LOAD=overloaded), env(NIGHTLY_NEXT_SIGNER_LOAD=low_disk), env(draining)):
            with self.subTest(pick_env=pick_env.keys()):
                selection = pick_mod.evaluate(pick_env, Api(runs, {8: [self.recent_job()]}), now=NOW)
                self.assertEqual(selection[0], pick_mod.FALLBACK_HOST, selection)

    def test_only_a_fresh_successful_local_release_is_used(self):
        skipped = self.recent_job(step_changes={"conclusion": "skipped"})
        cases = (
            self.recent_job("", labels=json.loads(pick_mod.pin_for(f"{SIGNER_B}-{POOL}"))),
            skipped,
            self.recent_job(step_changes={"name": "Restore prebuilt Release product"}),
            self.recent_job(step_changes={"conclusion": "failure"}),
            self.recent_job(step_changes={"completed_at": "malformed"}),
            self.recent_job(step_changes={"completed_at": "2026-11-20T23:58:00"}),
            self.recent_job(step_changes={"completed_at": "2026-11-20T21:59:00Z"}),
            self.recent_job(step_changes={"completed_at": "2026-11-21T00:01:00Z"}),
            self.recent_job(steps=None),
            self.recent_job(steps=42),
            self.recent_job(conclusion="failure"),
        )
        runs = [loop_run(8, status="completed"), loop_run(7, status="completed")]
        for job in cases:
            with self.subTest(job=job):
                selection = pick_mod.evaluate(env(), Api(runs, {8: [job]}), now=NOW)
                self.assertEqual(selection[:2], (pick_mod.FALLBACK_HOST, pick_mod.pin_for(f"{pick_mod.FALLBACK_HOST}-{POOL}")), selection)
        selection = pick_mod.evaluate(env(), Api(runs, {8: [skipped], 7: [self.recent_job()]}), now=NOW)
        self.assertEqual(selection[0], pick_mod.FALLBACK_HOST, selection)


class GuestPinTests(unittest.TestCase):
    def test_guest_pin_names_the_picked_mac(self):
        pin = f'["{POOL}-trusted-next-signing","{RUNNER_PREFIX}{SIGNER_B}-{POOL}"]'
        self.assertEqual(pick_mod.guest_pin_for(SIGNER_B, pin),
                         f'["{POOL}-trusted-next-compile-guest","{POOL}-host-{SIGNER_B}-compile-guest"]')

    def test_no_guest_pin_when_no_runner_carries_the_guest_label(self):
        pin = pick_mod.pin_for(f"{SIGNER_B}-{POOL}") if False else f'["{POOL}-trusted-next-signing","{RUNNER_PREFIX}{SIGNER_B}-{POOL}"]'
        have = {f"{POOL}-host-{SIGNER_B}-compile-guest"}
        self.assertEqual(pick_mod.guest_pin_for(SIGNER_B, pin, have),
                         f'["{POOL}-trusted-next-compile-guest","{POOL}-host-{SIGNER_B}-compile-guest"]')
        self.assertEqual(pick_mod.guest_pin_for(SIGNER_B, pin, set()), "")
        self.assertEqual(pick_mod.guest_pin_for(SIGNER_B, pin, {f"{POOL}-host-other-compile-guest"}), "")

    def test_no_guest_for_the_label_alone_fallback_or_an_unknown_host(self):
        self.assertEqual(pick_mod.guest_pin_for(SIGNER_A, LABEL_ONLY), "")
        self.assertEqual(pick_mod.guest_pin_for("evil", f'["{POOL}-trusted-next-signing","x"]'), "")

    def test_guest_never_carries_the_signer_label(self):
        pin = pick_mod.guest_pin_for(SIGNER_A, f'["{POOL}-trusted-next-signing","{RUNNER_PREFIX}{SIGNER_A}-{POOL}"]')
        self.assertNotIn(pick_mod.SIGNER_LABEL, pin)


class HedgeTests(unittest.TestCase):
    """The hedge compile names the other signer only when it is wholly free; it never takes a Mac from a tail job."""

    def test_a_free_other_signer_is_the_hedge(self):
        host, pin, why = pick_mod.hedge(fleet(), [], SIGNER_A)
        self.assertEqual(host, SIGNER_B, why)
        self.assertEqual(json.loads(pin), [SIGNER, f"{RUNNER_PREFIX}{SIGNER_B}-{POOL}"])
        self.assertEqual(pick_mod.hedge(fleet(), [], SIGNER_B)[0], SIGNER_A)

    def test_a_tail_job_on_the_other_signer_means_no_hedge(self):
        busy = fleet(secondary_pool_1=runner(f"{SIGNER_B}-{POOL}-1", busy=True))
        host, pin, why = pick_mod.hedge(busy, [], SIGNER_A)
        self.assertEqual((host, pin), ("", ""))
        self.assertIn("busy", why)

    def test_a_build_waiting_for_the_other_signer_means_no_hedge(self):
        waiting = one("queued", labels=(SIGNER, f"{RUNNER_PREFIX}{SIGNER_B}-{POOL}"))
        self.assertEqual(pick_mod.hedge(fleet(), [waiting], SIGNER_A)[:2], ("", ""))

    def test_an_offline_other_signer_means_no_hedge(self):
        down = fleet(secondary_pool=runner(f"{SIGNER_B}-{POOL}", status="offline"),
                     secondary_pool_1=runner(f"{SIGNER_B}-{POOL}-1", status="offline"))
        self.assertEqual(pick_mod.hedge(down, [], SIGNER_A)[:2], ("", ""))

    def test_a_signer_that_just_failed_a_build_never_hedges(self):
        """The hedge skips a signer whose newest nightly-next-one failed, as the retry does (OPEN_RUN_FAILURES)."""
        preferred, other = pick_mod.HOSTS[:2]
        host, pin, why = pick_mod.hedge(fleet(), [], preferred, {other})
        self.assertEqual((host, pin), ("", ""))
        self.assertIn("just failed", why)
        # through evaluate_all: the other signer just failed in a loop run that is still open
        theirs = next(r["name"] for r in fleet() if pick_mod.member(r["name"]) == other)
        failed = dict(one("completed", theirs), conclusion="failure", completed_at="2026-11-21T00:10:00Z")
        api = Api([loop_run(8)], {8: [failed]})
        (host, _, _), (hedge_host, hedge_pin, why) = pick_mod.evaluate_all(env(), get=api, now=NOW)
        self.assertEqual((host, hedge_host, hedge_pin), (preferred, "", ""), why)

    def test_evaluate_all_hedges_on_the_signer_the_pick_did_not_take(self):
        (host, _, _), (hedge_host, hedge_pin, why) = pick_mod.evaluate_all(env(), get=Api([], {}), now=NOW)
        self.assertEqual((host, hedge_host), (SIGNER_A, SIGNER_B), why)
        self.assertTrue(hedge_pin.startswith(f'["{SIGNER}",'))

    def test_a_fallback_pick_has_no_hedge(self):
        both = fleet(primary_pool=runner(f"{SIGNER_A}-{POOL}", busy=True), secondary_pool=runner(f"{SIGNER_B}-{POOL}", busy=True))
        holders = {1: [one("queued", labels=(SIGNER, f"{RUNNER_PREFIX}{SIGNER_A}-{POOL}")), one("in_progress", f"{SIGNER_A}-{POOL}")],
                   2: [one("queued", labels=(SIGNER, f"{RUNNER_PREFIX}{SIGNER_B}-{POOL}")), one("in_progress", f"{SIGNER_B}-{POOL}")]}
        (_, pin, _), (_, hedge_pin, why) = pick_mod.evaluate_all(
            env(both), get=Api([loop_run(1), loop_run(2)], holders), now=NOW)
        self.assertEqual((pin, hedge_pin), (LABEL_ONLY, ""), why)
        _, (_, hedge_pin, _) = pick_mod.evaluate_all({}, get=Api([], {}), now=NOW)
        self.assertEqual(hedge_pin, "")


class WorkflowTests(unittest.TestCase):
    """nightly.yml: the pick job before nightly-next-one, and nightly-next-one's runs-on and group read it."""

    @classmethod
    def setUpClass(cls):
        import yaml
        cls.jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
        cls.one = cls.jobs["nightly-next-one"]
        cls.pick = cls.jobs["pick-nightly-next-signer"]

    def test_the_pick_uses_only_the_protected_routing_key_before_the_build(self):
        import yaml
        text = yaml.safe_dump(self.pick)
        # One secret: the route App key for a read-only (contents, actions) token, as decide mints on the same
        # runner, so the pick has its own API budget (run 45575194160's pick 403d on github.token's). Since #69728 a
        # CI pool token with budget left comes first (pick-spare-token) and the App key's read token is the fallback.
        # cmux#79085: the cmux-infra overlay reads public ci-infra/stable with no secret, so CI_INFRA_READ_TOKEN left.
        self.assertEqual(set(re.findall(r"secrets\.\w+", text)),
                         {ROUTE_APP_SECRET, "secrets.CI_POOL_TOKEN_1", "secrets.CI_POOL_TOKEN_2"})
        self.assertEqual(self.pick["environment"], {"name": "ci-routing-agent", "deployment": False})
        self.assertIn("github.ref == 'refs/heads/nightly-next'", self.pick["if"])
        self.assertEqual(self.pick.get("permissions"), {"actions": "read", "contents": "read"})
        self.assertIn("pick-nightly-next-signer", self.one["needs"])
        # The pick's `if` no longer reads vars.CI_NIGHTLY_MINI (nightly.yml replaced it with `true`): the pick runs
        # whether or not the mini variable is set.
        self.assertNotIn("vars.CI_NIGHTLY_MINI", self.pick["if"])
        self.assertTrue(self.pick.get("continue-on-error"))
        # The pick itself stays within 5 minutes; cmux#79766 adds the 3-minute cmux-infra overlay bound on top, so
        # GitHub never records a cut pick as cancelled (tests/test_nightly_job_budget_covers_overlay.py).
        self.assertLessEqual(int(self.pick.get("timeout-minutes", 99)), 5 + 3)
        self.assertIn("nightly_next_signer_pick.py", text)
        self.assertIn("vars.CI_RUNNER_STATE", text)

    def test_the_finish_steps_are_nightly_next_one_s(self):
        names = {step.get("name") for step in self.one["steps"]}
        for step in pick_mod.FINISH_STEPS:
            self.assertIn(step, names)
        # The signer no longer compiles in its job (RFD 0217, cmux#82009): the Release build step may be gone,
        # and the warm-host read falls back to the configured order when it is.



class OverloadedHostTests(unittest.TestCase):
    """NIGHTLY_NEXT_SIGNER_LOAD: a signer whose load is over its cores goes after every other one."""

    def load(self, minutes_ago=5, **hosts):
        generated = (NOW - dt.timedelta(minutes=minutes_ago)).isoformat().replace("+00:00", "Z")
        names = {"primary": SIGNER_A, "secondary": SIGNER_B}
        return json.dumps({"generated_at": generated,
                           "hosts": {names.get(name, name): value for name, value in hosts.items()}})

    def test_load_over_cores_is_overloaded(self):
        raw = self.load(primary={"load1": 105, "cores": 30}, secondary={"load1": 3, "cores": 30})
        self.assertEqual(pick_mod.overloaded_hosts(raw, NOW), {SIGNER_A})

    def test_a_stale_or_malformed_reading_demotes_nothing(self):
        for raw in (self.load(minutes_ago=31, primary={"load1": 105, "cores": 30}), "", "{", "[]",
                    json.dumps({"hosts": {SIGNER_A: {"load1": 105, "cores": 30}}})):
            with self.subTest(raw=raw):
                self.assertEqual(pick_mod.overloaded_hosts(raw, NOW), frozenset())

    def test_the_pick_takes_the_quiet_host_over_the_overloaded_one(self):
        first, second = pick_mod.DEFAULT_HOSTS
        host, _, why = pick_mod.pick(fleet(), [], {first})
        self.assertEqual(host, second, why)

    def test_the_workflow_passes_the_variable_to_the_pick(self):
        text = (ROOT / ".github/workflows/nightly.yml").read_text()
        self.assertIn("NIGHTLY_NEXT_SIGNER_LOAD: ${{ vars.NIGHTLY_NEXT_SIGNER_LOAD }}", text)

    def test_a_host_without_a_load_reading_does_not_hide_the_others(self):
        raw = self.load(busy_mac={"load1": 105, "cores": 30}, roomy_mac={"free_gb": 145.0})
        self.assertEqual(pick_mod.overloaded_hosts(raw, NOW), {"busy_mac"})


class LowDiskHostTests(unittest.TestCase):
    """NIGHTLY_NEXT_SIGNER_LOAD free_gb: a signer under DISK_FLOOR_GB free goes after every other one (run 47935585158:
    a signer started a Release nightly build at 18.2 GB free and ran out of disk mid-compile)."""

    load = OverloadedHostTests.load

    def test_free_disk_under_the_floor_is_low(self):
        raw = self.load(full_mac={"load1": 3, "cores": 30, "free_gb": 11.8}, roomy_mac={"load1": 3, "cores": 30, "free_gb": 145.0},
                        edge_mac={"free_gb": 46.2}, no_disk_mac={"load1": 3, "cores": 30})
        self.assertEqual(pick_mod.low_disk_hosts(raw, NOW), {"full_mac"})

    def test_the_floor_is_over_the_failed_build_s_free_space(self):
        self.assertGreater(pick_mod.DISK_FLOOR_GB, 18.2)

    def test_a_stale_missing_or_malformed_reading_demotes_nothing(self):
        for raw in (self.load(minutes_ago=31, full_mac={"free_gb": 1.0}), "", "{", "[]", None,
                    self.load(full_mac={"free_gb": "lots"}), self.load(full_mac={"free_gb": None}),
                    self.load(full_mac={"load1": 3, "cores": 30}),
                    json.dumps({"hosts": {"full_mac": {"free_gb": 1.0}}})):
            with self.subTest(raw=raw):
                self.assertEqual(pick_mod.low_disk_hosts(raw, NOW), frozenset())

    def test_evaluate_all_passes_a_low_disk_host_over_for_a_free_one(self):
        (first, _, why), _ = pick_mod.evaluate_all(env(), get=Api([], {}), now=NOW)  # both free: the order's first
        (_, (second, _, _)) = pick_mod.evaluate_all(env(), get=Api([], {}), now=NOW)  # and the hedge is the other
        self.assertTrue(first and second and first != second, why)
        raw = self.load(**{first: {"load1": 3, "cores": 30, "free_gb": 11.8}, second: {"load1": 3, "cores": 30, "free_gb": 145.0}})
        (host, _, why), _ = pick_mod.evaluate_all(env(NIGHTLY_NEXT_SIGNER_LOAD=raw), get=Api([], {}), now=NOW)
        self.assertEqual(host, second, why)
        stale = self.load(minutes_ago=31, **{first: {"free_gb": 11.8}})
        (host, _, why), _ = pick_mod.evaluate_all(env(NIGHTLY_NEXT_SIGNER_LOAD=stale), get=Api([], {}), now=NOW)
        self.assertEqual(host, first, why)


class LiveRunnersForAPinTests(unittest.TestCase):
    """LIVE_RUNNERS_FOR_A_PIN (run 49306324606, 2026-12-14): the census vars held at run start said a signer Mac's
    runner was online and idle; it had gone offline since, the pick pinned nightly-next-one to it, and the build sat
    queued with nothing to re-pick it. A pin is made only on runner state that is fresh."""

    STALE = NOW - dt.timedelta(minutes=18)

    def stale_env(self, token: str) -> dict:
        return {**env(), "CI_RUNNER_STATE": census(fleet(), generated=self.STALE), "LIVE_RUNNERS_TOKEN": token}

    def test_a_stale_census_never_pins_a_runner_that_went_offline(self):
        online_now = [r for r in fleet() if not r["name"].startswith(SIGNER_A)]
        with mock.patch.object(pick_mod.pool.GitHub, "runners", return_value=online_now):
            (host, pin, why), _ = pick_mod.evaluate_all(self.stale_env("live"), get=Api([], {}), now=NOW)
        self.assertNotEqual(host, SIGNER_A, why)
        self.assertNotIn(f"{RUNNER_PREFIX}{SIGNER_A}", pin, why)

    def test_a_stale_census_without_a_live_read_is_the_label_alone(self):
        for answer in ({"side_effect": RuntimeError("HTTP 403")}, {"return_value": []}):
            for token in ("live", ""):
                with self.subTest(answer=answer, token=token), \
                        mock.patch.object(pick_mod.pool.GitHub, "runners", **answer):
                    (host, pin, why), hedge = pick_mod.evaluate_all(self.stale_env(token), get=Api([], {}), now=NOW)
                    self.assertEqual(pin, LABEL_ONLY, why)
                    self.assertEqual(hedge[1], "", "no hedge on a census this old")

    def test_live_runner_pages_share_one_read_budget_and_respect_the_job_deadline(self):
        # A populated repository page has a signer, but the group read that follows must finish too.
        for left, budget in ((None, pick_mod.READ_TIMEOUT), (4.0, 4.0), (0.0, 0.0)):
            clock = mock.Mock(return_value=100.0)
            timeouts = []

            def request(request, timeout, **kwargs):
                timeouts.append(timeout)
                if len(timeouts) == 1:
                    clock.return_value += 3.0
                    return 200, json.dumps({"runners": fleet()}).encode(), {}
                raise pick_mod.deadline_http.RequestTimeout("group listing timed out")

            with self.subTest(left=left), mock.patch.object(pick_mod.gh_http, "deadline_left", return_value=left), \
                    mock.patch("time.monotonic", clock), mock.patch.object(pick_mod.deadline_http, "request", request):
                (host, pin, why), hedge = pick_mod.evaluate_all(self.stale_env("live"), get=Api([], {}), now=NOW)
                self.assertEqual(timeouts, [budget, budget - 3.0] if budget else [])
                self.assertEqual(pin, LABEL_ONLY, why)
                self.assertEqual(hedge[1], "", why)

    def test_a_fresh_census_needs_no_live_read(self):
        with mock.patch.object(pick_mod.pool.GitHub, "runners", side_effect=AssertionError("no live read")):
            (host, pin, why), _ = pick_mod.evaluate_all(env(), get=Api([], {}), now=NOW)
        self.assertEqual(host, SIGNER_A, why)
        self.assertNotEqual(pin, LABEL_ONLY)

    def test_the_workflow_gives_the_pick_a_live_runner_token(self):
        text = (ROOT / ".github/workflows/nightly.yml").read_text()
        self.assertIn("LIVE_RUNNERS_TOKEN: ${{ steps.pick-live-runners-token.outputs." + "token }}", text)
        step = text[text.index("id: pick-live-runners-token"):text.index("LIVE_RUNNERS_TOKEN:")]
        self.assertIn("permission-organization-self-hosted-runners: read", step)


class SwappingHostTests(unittest.TestCase):
    """NIGHTLY_NEXT_SIGNER_LOAD swap_pct: a signer at 91% swap is not pinned and not the hedge (run 49706277659: a
    signer's gate held its listener off at swap 91% and nightly-next-one waited 9 min for it)."""

    load = OverloadedHostTests.load

    def test_swap_over_the_ceiling_is_swapping(self):
        raw = self.load(a={"swap_pct": 91.6}, b={"swap_pct": 12.0}, c={"free_gb": 100.0}, d={"swap_pct": "lots"})
        self.assertEqual(pick_mod.swapping_hosts(raw, NOW), {"a"})
        for stale in (self.load(minutes_ago=31, a={"swap_pct": 99.0}), "", "{", None):
            self.assertEqual(pick_mod.swapping_hosts(stale, NOW), frozenset())
        self.assertLess(pick_mod.SWAP_CEILING_PCT, 90.0)  # under the runner gate's own 90% ceiling

    def test_the_pick_and_the_hedge_leave_a_swapping_host_for_the_next_idle_signer(self):
        first, second = pick_mod.DEFAULT_HOSTS
        swap = self.load(**{first: {"load1": 3, "cores": 30, "swap_pct": 91.0}})
        (host, _, why), (hedge_host, _, hedge_why) = pick_mod.evaluate_all(
            env(NIGHTLY_NEXT_SIGNER_LOAD=swap), get=Api([], {}), now=NOW)
        self.assertEqual(host, second, why)  # the swapping host is not pinned, though it is first in the order
        self.assertNotEqual(hedge_host, first, hedge_why)  # and never the hedge
        (host, _, why), _ = pick_mod.evaluate_all(env(), get=Api([], {}), now=NOW)  # no reading: unchanged
        self.assertEqual(host, first, why)

    def test_a_swapping_host_is_not_the_hedge_when_the_other_is_the_pick(self):
        first, second = pick_mod.DEFAULT_HOSTS
        runners = [runner(f"{first}-{POOL}", busy=True), runner(f"{second}-{POOL}")]
        swap = self.load(**{first: {"swap_pct": 91.0}})
        _, hedge = pick_mod.evaluate_all(env(runners, NIGHTLY_NEXT_SIGNER_LOAD=swap), get=Api([], {}), now=NOW)
        self.assertNotEqual(hedge[0], first, hedge[2])


class SignerPickConcurrencyTests(unittest.TestCase):
    def test_open_runs_and_main_long_builds_fetch_jobs_concurrently(self):
        import threading
        open_runs = [loop_run(11), loop_run(12), loop_run(13)]
        main_runs = [
            {"id": 21, "head_branch": "main", "status": "in_progress"},
            {"id": 22, "head_branch": "main", "status": "in_progress"},
        ]
        open_barrier = threading.Barrier(3, timeout=5.0)
        main_barrier = threading.Barrier(2, timeout=5.0)

        def fake_get(path):
            if "branch=nightly-next" in path:
                return {"workflow_runs": open_runs}
            if "status=in_progress" in path:
                return {"workflow_runs": main_runs}
            run_id = int(path.split("actions/runs/")[1].split("/")[0])
            if run_id in (11, 12, 13):
                open_barrier.wait()
                return {"jobs": [one("in_progress", f"{SIGNER_A}-{POOL}")] if run_id == 11 else []}
            if run_id in (21, 22):
                main_barrier.wait()
                return {"jobs": []}
            raise AssertionError(f"unexpected path: {path}")

        (host, pin, why), _ = pick_mod.evaluate_all(env(), get=fake_get, now=NOW)
        self.assertEqual(host, SIGNER_B, why)
        self.assertEqual(pin, pick_mod.pin_for(f"{SIGNER_B}-{POOL}"), why)

    def test_take_verdicts_reads_earlier_logs_concurrently(self):
        import threading
        jobs_by_run = {
            1: [{"id": 501, "name": pick_mod.PICK_JOB, "status": "completed"}],
            2: [{"id": 502, "name": pick_mod.PICK_JOB, "status": "completed"}],
        }
        earlier = [("2026-12-01T00:00:00Z", 501), ("2026-12-01T00:00:05Z", 502)]
        barrier = threading.Barrier(2, timeout=5.0)
        pin_a = pick_mod.pin_for(f"{SIGNER_A}-{POOL}")

        def fake_log(job_id):
            barrier.wait()
            if job_id == 501:
                return f"nightly-next signer: host={SIGNER_A} pin={pin_a}"
            raise RuntimeError("transient log failure")

        holders, pending = pick_mod.take_verdicts([], jobs_by_run, earlier, fake_log, 2)
        self.assertEqual(len(holders), 1)
        self.assertEqual(pending, 1)

    def test_api_get_rotates_token_once_under_concurrent_403(self):
        import concurrent.futures
        import io
        import threading
        import urllib.error
        barrier = threading.Barrier(2, timeout=5.0)
        tokens_seen = []
        lock = threading.Lock()

        def fake_req(request, timeout, follow_redirects=False, raise_errors=False):
            tok = request.headers["Authorization"].split()[-1]
            with lock:
                tokens_seen.append(tok)
            if tok == "spare":
                barrier.wait()
                raise urllib.error.HTTPError(request.full_url, 403, "Forbidden", {}, io.BytesIO(b""))
            return 200, b'{"ok": true}', {}

        with mock.patch.object(pick_mod.deadline_http, "request", side_effect=fake_req):
            get = pick_mod.api_get("o/r", ["spare", "fallback"])
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as ex:
                res = list(ex.map(get, ["a", "b"]))
        self.assertEqual(res, [{"ok": True}, {"ok": True}])
        self.assertEqual(tokens_seen.count("spare"), 2)
        self.assertEqual(tokens_seen.count("fallback"), 2)


if __name__ == "__main__":
    unittest.main()
