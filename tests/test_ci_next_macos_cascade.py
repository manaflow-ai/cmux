#!/usr/bin/env python3
"""cmux-next's macOS cascade: idle minis, Blacksmith 12 vCPU, 6 vCPU, hosted macos-26, then the minis' queue.

The placement decides from live counts (Blacksmith's scale-set runner groups)
and the janitor's queued counts and waits; the workflow's runs-on reads its outputs.
"""
from __future__ import annotations

import copy
import datetime as dt
import functools
import importlib.util
import contextlib
import io
import itertools
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts/ci"
WORKFLOWS = ROOT / ".github/workflows"
WORKFLOW = WORKFLOWS / "cmux-next.yml"
LARGE, SMALL, HOSTED = "blacksmith-12vcpu-macos-26", "blacksmith-6vcpu-macos-26", "macos-26"
# The owned ephemeral Mac label #68244 put where workflows named Blacksmith 6 vCPU (.github/live-runner-labels.txt).
OWNED_MAC = "cmux-mac"
# Where macos-placement sends the GUI jobs when it names no GUI route: cmux#75070 folded the unset
# vars.CI_BLACKSMITH_MACOS out of GUI_LAST_RESORT, so it is the owned GUI pool.
GUI_LAST_RESORT = "mac-gui"


# What a job the placement put in its large slot runs on: fromJSON(vars.RUNNER_POOLS).macos_26_large, which the
# test contexts read from .github/runners.json (its first member). That pool dropped its 12 vCPU member on purpose
# (it starved), so the slot's label is the pool's, not LARGE; LARGE stays the cascade's name for the 12 vCPU queue.
LARGE_SLOT = json.loads((ROOT / ".github/runners.json").read_text(encoding="utf-8"))["pools"]["macos_26_large"][
    "members"][0]


MACOS_15 = "blacksmith-6vcpu-macos-15"
SIDE = "glaeda-side-light-xcode-26.6"
GUI = "glaeda-gui-std-xcode-26.6"
CASCADED = ("fast-tier", "swift-canary", "cmux-scheme-compile", "release-compile")
PROMOTE = "glaeda-promote-side-trusted-std-xcode-26.6"
GUI_JOBS = ("swift-test", "daemon-test", "generated-files")
ALL_JOBS = "fast-tier swift-canary cmux-scheme-compile release-compile swift-test daemon-test generated-files"
NOW = dt.datetime(2026, 10, 19, 22, 0, tzinfo=dt.timezone.utc)
BOT = "github-actions[bot]"

sys.path.insert(0, str(ROOT / "tests"))
from gha_expr_eval import evaluate, github_context as seed_github_context  # noqa: E402


def github_context(event_name, ref="refs/heads/main", **variables):
    """test_seed_derived_data.github_context with vars.CI_BLACKSMITH_MACOS=on, as these tests were written.

    cmux#75070 folded the switch (set nowhere) out of cmux-next.yml's expressions, so the workflow routes as if it
    were unset whatever the context says: a placement's Blacksmith slot, a carried reading and a re-run take the
    owned side lane (vars.CI_SIDE_LANE_RUNNER) whenever it is set. The scripts still read the variable."""
    return seed_github_context(event_name, ref, **{"CI_BLACKSMITH_MACOS": "on", **variables})
import workflow_jobs  # noqa: E402


def load(name: str):
    # Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
    if str(SCRIPTS) not in sys.path:
        sys.path.insert(0, str(SCRIPTS))
    return importlib.import_module(name)


@functools.lru_cache(maxsize=512)
def _parse_workflow(text: str):
    return yaml.safe_load(text)


def workflow_document(text: str):
    """Reuse the exact source parse; give every assertion its own mutable tree."""
    return copy.deepcopy(_parse_workflow(text))


def runs_on_of(job: dict) -> str:
    """A job's runs-on expression, read through workflow_jobs.resolve. These jobs have no matrix, so it is one cell;
    a matrix nothing resolves (None) or one with several cells fails rather than evaluating one raw string."""
    cells = workflow_jobs.resolve(job).runs_on_cells
    if cells is None or len(cells) != 1:
        raise AssertionError(f"runs-on cells {cells!r}: expected one runs-on expression")
    return cells[0]


def env_of(job: dict) -> dict:
    """The env a job's steps start from (workflow_jobs.resolve)."""
    return workflow_jobs.resolve(job).env


cascade = load("next_macos_cascade")
placement = load("side_lane_placement")


def env(**overrides: str) -> dict:
    return {"SIDE_LABEL": SIDE, "JOBS": ALL_JOBS, "GITHUB_RUN_ATTEMPT": "1",
            "CASCADE_RUNS": " fast-tier swift-canary cmux-scheme-compile ", **overrides}


def snapshot(minutes_old: float = 2, oldest: dict | None = None, hosted: tuple[int, int] = (0, 0),
             **queued: int) -> dict:
    """A janitor snapshot; `oldest` maps "large"/"small" to oldest_queued_minutes, `hosted` is
    macos-26's (queued, running)."""
    generated = (NOW - dt.timedelta(minutes=minutes_old)).strftime("%Y-%m-%dT%H:%M:%SZ")
    oldest = oldest or {}
    return {"generated_at": generated,
            "pools": {LARGE: {"queued": queued.get("large", 0), "running": 0,
                              "oldest_queued_minutes": oldest.get("large", 0)},
                      SMALL: {"queued": queued.get("small", 0), "running": 0,
                              "oldest_queued_minutes": oldest.get("small", 0)},
                      HOSTED: {"queued": hosted[0], "running": hosted[1], "oldest_queued_minutes": 0}}}


def none_placed(**jobs: tuple) -> dict:
    return {LARGE: (), SMALL: (), **jobs}



# The DEV daily placement (dev-daily-place) hands cmux-scheme-compile a runs-on that may be a label list
# ([a pool label, glaeda-runner-<name>]); the job's label copy reads that list's first label instead.
DAILY_PICK = ("needs.dev-daily-place.outputs.runs_on != '' && fromJSON(needs.dev-daily-place.outputs.runs_on)",
              "needs.dev-daily-place.outputs.runner_label != '' && needs.dev-daily-place.outputs.runner_label")


def label_copy(runs_on: str) -> str:
    """runs-on as the job's own CMUX_NEXT_RUNNER copy states it."""
    return runs_on.replace(*DAILY_PICK)

class WorkflowDocumentCache(unittest.TestCase):
    def test_exact_text_reuses_parse_and_preserves_aliases_without_leaking_edits(self):
        source = "jobs:\n  a: &job\n    steps: [{run: original}]\n  b: *job\n"
        _parse_workflow.cache_clear()
        try:
            with mock.patch.object(yaml, "safe_load", wraps=yaml.safe_load) as parse:
                first = workflow_document(source)
                self.assertIs(first["jobs"]["a"], first["jobs"]["b"])
                first["jobs"]["a"]["steps"][0]["run"] = "edited"
                second = workflow_document(source)
                self.assertIs(second["jobs"]["a"], second["jobs"]["b"])
                self.assertEqual(second["jobs"]["a"]["steps"][0]["run"], "original")
                self.assertEqual(parse.call_count, 1)
                changed = source.replace("original", "changed")
                self.assertEqual(workflow_document(changed)["jobs"]["a"]["steps"][0]["run"], "changed")
                self.assertEqual(parse.call_count, 2)
                self.assertEqual(workflow_document(source)["jobs"]["a"]["steps"][0]["run"], "original")
                self.assertEqual(parse.call_count, 2)
                with self.assertRaises(yaml.YAMLError):
                    workflow_document("jobs: [broken")
        finally:
            _parse_workflow.cache_clear()


class Counts(unittest.TestCase):
    GROUPS = [{"id": 15, "name": f"Blacksmith scale sets - {LARGE}"},
              {"id": 10, "name": f"Blacksmith scale sets - {SMALL}"},
              {"id": 8, "name": "Blacksmith scale sets - blacksmith-6vcpu-macos-15"}]

    def test_in_flight_counts_each_labels_online_runners(self):
        runners = {15: [{"status": "online", "busy": True}] * 4 + [{"status": "offline", "busy": False}] * 3,
                   10: [{"status": "online", "busy": True}] * 9 + [{"status": "online", "busy": False}],
                   8: [{"status": "online", "busy": True}] * 7}
        # The macOS 15 label draws on the same organization pool, so its runners count too.
        self.assertEqual(cascade.in_flight(self.GROUPS, runners.__getitem__),
                         {LARGE: 4, SMALL: 10, MACOS_15: 7})
        # Its group is optional: without it the snapshot's running jobs stand in (with_running()).
        self.assertEqual(cascade.in_flight(self.GROUPS[:2], runners.__getitem__), {LARGE: 4, SMALL: 10})

    def test_a_missing_scale_set_group_counts_nothing(self):
        self.assertIsNone(cascade.in_flight(self.GROUPS[1:], lambda group: []))

    def test_queued_comes_from_a_fresh_snapshot_only(self):
        self.assertEqual(cascade.queued(snapshot(large=3, small=1), NOW), {LARGE: 3, SMALL: 1})
        self.assertIsNone(cascade.queued(snapshot(minutes_old=cascade.QUEUE_SNAPSHOT_MINUTES + 1), NOW))
        self.assertIsNone(cascade.queued({"generated_at": "not a time", "pools": {}}, NOW))
        self.assertIsNone(cascade.queued(None, NOW))
        # A label the janitor saw nothing on has nothing queued.
        self.assertEqual(cascade.queued({"generated_at": "2026-10-19T21:58:00Z", "pools": {}}, NOW),
                         {LARGE: 0, SMALL: 0})

    def test_legacy_health_record_with_no_queue_keeps_live_route(self):
        shot = snapshot(minutes_old=1)
        shot["pools"][GUI] = {"queued": 0, "running": 1, "oldest_queued_minutes": 0}
        self.assertFalse(cascade.owned_label_full(shot, GUI, NOW))

    def test_authoritative_gates_replace_legacy_pool_queue_counts(self):
        shot = snapshot(minutes_old=1, large=99)
        shot["gates"] = {"version": 1, "as_of": "2026-10-19T21:59:00Z", "labels": {
            GUI: {"listening": 0, "busy": 9, "held_offline": {"total": 9, "units": 9, "cpu": 0, "livelock": 0, "other": 0},
                  "down": 0, "unreported": 0, "queued": 2, "oldest_queued_s": 240,
                  "as_of": "2026-10-19T21:59:00Z"}}}
        self.assertTrue(cascade.owned_label_full(shot, GUI, NOW))
        shot["gates"]["labels"][GUI].update(listening=1, held_offline={"total": 0}, queued=0, oldest_queued_s=0)
        self.assertFalse(cascade.owned_label_full(shot, GUI, NOW))

    def test_fresh_gate_listener_does_not_depend_on_artifact_age(self):
        gates = {"version": 1, "labels": {GUI: {
            "as_of": "2026-10-19T21:59:00Z", "listening": 1,
            "held_offline": {"total": 0}, "queued": 1, "oldest_queued_s": 240}}}
        for shot in ({"gates": gates}, {**snapshot(minutes_old=20), "gates": gates}):
            with self.subTest(shot=shot):
                self.assertFalse(cascade.owned_label_full(shot, GUI, NOW, queued_wait_s=300))
                seen = cascade.seen(shot, NOW)
                self.assertTrue(seen.owned_full_known[GUI])
                self.assertFalse(seen.owned_full[GUI])
                self.assertEqual(seen.owned[GUI], 5)

    def test_gate_reading_preserves_stale_nightly_reservations(self):
        shot = snapshot(minutes_old=20)
        shot["pools"][SMALL]["reserved_queued"] = 1
        shot["gates"] = {"version": 1, "labels": {GUI: {
            "as_of": "2026-10-19T21:59:00Z", "listening": 1, "queued": 0}}}
        seen = cascade.seen(shot, NOW)
        self.assertTrue(seen.stale)
        self.assertEqual(seen.reserved, {SMALL: 1})
        self.assertFalse(seen.owned_full[GUI])

    def test_slow_runner_read_still_evaluates_local_fleet_gates(self):
        gates = {"version": 1, "labels": {GUI: {
            "as_of": "2026-10-19T21:59:00Z", "listening": 0,
            "held_offline": {"total": 1}, "queued": 1, "oldest_queued_s": 240}}}
        clock = iter([0, cascade.READ_BUDGET_SECONDS + 1])
        with mock.patch.object(cascade, "Api") as api:
            api.return_value.in_flight.return_value = {LARGE: 0, SMALL: 0}
            live, waiting, seen = cascade.read(
                env(CI_FLEET_GATES=json.dumps(gates), ROUTE_TOKEN="test", GITHUB_REPOSITORY="manaflow-ai/cmux"),
                mock.Mock(), now=NOW, clock=lambda: next(clock), log=lambda _: None)
        self.assertIsNone(waiting)
        self.assertTrue(seen.owned_full[GUI])

    def test_gate_missing_timestamp_does_not_claim_a_live_listener(self):
        shot = {"gates": {"labels": {GUI: {"listening": 1}}}}
        self.assertTrue(cascade.owned_label_full(shot, GUI, NOW, queued_wait_s=240))

    def test_gate_variable_is_read_when_artifact_is_unavailable(self):
        gates = {"version": 1, "labels": {GUI: {
            "as_of": "2026-10-19T21:59:00Z", "listening": 1, "queued": 0}}}
        live, waiting, seen = cascade.read(env(CI_FLEET_GATES=json.dumps(gates)),
                                           mock.Mock(), now=NOW, log=lambda _: None)
        self.assertIsNone(waiting)
        self.assertTrue(seen.owned_full_known[GUI])
        self.assertFalse(seen.owned_full[GUI])

    def test_gate_queue_does_not_add_age_to_rescues_live_wait(self):
        shot = {"gates": {"labels": {GUI: {
            "as_of": "2026-10-19T21:58:00Z", "listening": 0,
            "held_offline": {"total": 1}, "queued": 1, "oldest_queued_s": 120}}}}
        self.assertFalse(cascade.owned_label_full(shot, GUI, NOW, queued_wait_s=120))
        self.assertTrue(cascade.owned_label_full(shot, GUI, NOW))

    def test_owned_health_full_then_overflows(self):
        shot = snapshot(minutes_old=1)
        shot["pools"][GUI] = {"listening": 0, "busy": 9,
                               "held_offline": {"units": 9, "cpu": 0, "livelock": 0},
                               "queued": 2, "oldest_queued_s": 240,
                               "as_of": "2026-10-19T21:59:00Z"}
        self.assertTrue(cascade.owned_label_full(shot, GUI, NOW))

    def test_owned_health_stale_then_overflows(self):
        shot = snapshot(minutes_old=6)
        shot["pools"][GUI] = {"listening": 0, "busy": 9,
                               "held_offline": {"units": 9}, "queued": 1,
                               "oldest_queued_s": 240,
                               "as_of": "2026-10-19T21:54:00Z"}
        self.assertTrue(cascade.owned_label_full(shot, GUI, NOW))

    def test_stale_health_does_not_invent_a_queue(self):
        for label in (GUI, SIDE):
            shot = {"gates": {"labels": {label: {
                "as_of": "2026-10-19T21:54:00Z", "listening": 1,
                "queued": 0, "oldest_queued_s": 0}}}}
            with self.subTest(label=label):
                self.assertFalse(cascade.owned_label_full(shot, label, NOW))
                self.assertFalse(cascade.owned_label_full(shot, label, NOW, queued_wait_s=120))
                self.assertTrue(cascade.owned_label_full(shot, label, NOW, queued_wait_s=181))

    def test_stale_snapshot_queue_includes_snapshot_age(self):
        shot = {"gates": {"labels": {GUI: {
            "as_of": "2026-10-19T21:54:00Z", "listening": 1,
            "queued": 1, "oldest_queued_s": 120}}}}
        self.assertTrue(cascade.owned_label_full(shot, GUI, NOW))

    def test_stale_artifact_age_overflows_even_when_health_as_of_is_fresh(self):
        shot = snapshot(minutes_old=6)
        shot["pools"][GUI] = {"listening": 0, "busy": 1,
                               "held_offline": {"units": 1, "cpu": 0, "livelock": 0},
                               "queued": 1, "oldest_queued_s": 120,
                               "as_of": "2026-10-19T21:59:00Z"}
        self.assertTrue(cascade.owned_label_full(shot, GUI, NOW))

    def test_owned_health_with_a_listening_runner_waits(self):
        shot = snapshot(minutes_old=1)
        shot["pools"][GUI] = {"listening": 1, "busy": 1,
                               "held_offline": {"units": 0, "cpu": 0, "livelock": 0},
                               "queued": 1, "oldest_queued_s": 240,
                               "as_of": "2026-10-19T21:59:00Z"}
        self.assertFalse(cascade.owned_label_full(shot, GUI, NOW))

    def test_blacksmith_label_outage_over_thirty_minutes_is_dead(self):
        shot = snapshot(minutes_old=1, large=2)
        shot["bs_health"] = {"label_outages": [{"pool": LARGE, "queued": 2,
                                                    "oldest_wait_s": 120,
                                                    "last_start_s": 1900}]}
        self.assertTrue(cascade.label_full_or_dead(LARGE, shot, live=0, queued=2, now=NOW))

    def test_fresh_owned_gates_do_not_extend_expired_blacksmith_outages(self):
        for minutes_old, expected in ((1, True), (20, False)):
            with self.subTest(minutes_old=minutes_old):
                shot = snapshot(minutes_old=minutes_old, large=2)
                shot["bs_health"] = {"label_outages": [
                    {"pool": LARGE, "queued": 2, "last_start_s": 1900}]}
                shot["gates"] = {"version": 1, "labels": {GUI: {
                    "listening": 1, "queued": 0, "as_of": NOW.isoformat()}}}
                reading = cascade.seen(shot, NOW)
                self.assertIsNotNone(reading)
                self.assertEqual(cascade.label_full_or_dead(
                    LARGE, reading.snapshot, now=NOW), expected)
                # Capacity counts from the same expired artifact expire too.
                shot["bs_health"] = {}
                shot["pools"][LARGE].update(cap=5, running=5)
                self.assertEqual(cascade.label_full_or_dead(
                    LARGE, shot, now=NOW), expected)

    def test_blacksmith_label_at_cap_with_backlog_is_full(self):
        shot = snapshot(minutes_old=1, small=1)
        shot["pools"][SMALL]["cap"] = 5
        shot["pools"][SMALL]["running"] = 5
        self.assertTrue(cascade.label_full_or_dead(SMALL, shot, live=0, queued=1, now=NOW))

    def test_blacksmith_recent_start_is_not_dead(self):
        shot = snapshot(minutes_old=1, large=2)
        shot["bs_health"] = {"label_outages": [{"pool": LARGE, "queued": 2,
                                                    "oldest_wait_s": 2400,
                                                    "last_start_s": 120}]}
        self.assertFalse(cascade.label_full_or_dead(LARGE, shot, live=0, queued=2, now=NOW))

    def test_the_pools_other_labels_count_from_the_snapshot(self):
        shot = snapshot(large=1, small=2)
        shot["pools"][MACOS_15] = {"queued": 4, "running": 3}
        shot["pools"]["glaeda-side-std-xcode-26.6"] = {"queued": 121, "running": 10}
        # Queued counts every Blacksmith macOS label, never an owned or hosted one.
        self.assertEqual(cascade.queued(shot, NOW), {LARGE: 1, SMALL: 2, MACOS_15: 4})
        self.assertEqual(cascade.pool_queued(cascade.queued(shot, NOW)), 7)
        # A label no visible scale-set group counted takes the snapshot's running jobs; a live count wins.
        self.assertEqual(cascade.with_running({LARGE: 0, SMALL: 5}, shot, NOW), {LARGE: 0, SMALL: 5, MACOS_15: 3})
        self.assertEqual(cascade.with_running({LARGE: 0, SMALL: 5, MACOS_15: 1}, shot, NOW),
                         {LARGE: 0, SMALL: 5, MACOS_15: 1})
        self.assertEqual(cascade.with_running({LARGE: 0, SMALL: 5}, None, NOW), {LARGE: 0, SMALL: 5})
        self.assertEqual((cascade.vcpus(LARGE), cascade.vcpus(SMALL), cascade.vcpus(MACOS_15)), (12, 6, 6))
        self.assertFalse(cascade.pool_label(HOSTED) or cascade.pool_label("blacksmith-4vcpu-ubuntu-2404"))


class Cascade(unittest.TestCase):
    def test_twelve_vcpu_first_then_six_then_the_queue(self):
        # 30 of the pool's 60 vCPU are free: two 12 vCPU jobs (this run's share), then one 6 vCPU job.
        placed = cascade.cascade(CASCADED, {LARGE: 1, SMALL: 3}, {LARGE: 0, SMALL: 0})
        self.assertEqual(placed, none_placed(**{LARGE: ("fast-tier", "swift-canary"),
                                                SMALL: ("cmux-scheme-compile",)}))

    def test_a_queue_anywhere_sends_the_jobs_to_six_not_twelve(self):
        # A 12 vCPU job needs twelve vCPUs freed at once; while 6 vCPU jobs queue, they take each one first.
        placed = cascade.cascade(CASCADED[:2], {LARGE: 0, SMALL: 2}, {LARGE: 0, SMALL: 1})
        self.assertEqual(placed, none_placed(**{SMALL: CASCADED[:2]}))
        # A queue on the macOS 15 label is the same pool's queue.
        placed = cascade.cascade(CASCADED[:2], {LARGE: 0, SMALL: 2}, {LARGE: 0, SMALL: 0, MACOS_15: 1})
        self.assertEqual(placed, none_placed(**{SMALL: CASCADED[:2]}))

    def test_twelve_vcpu_waits_behind_a_pool_its_own_count_calls_free(self):
        """Runs 40386035282 and 40386506758 (2026-10-26): the placement read 12 vCPU as "0 in flight + 0
        queued of 5" and 6 vCPU as "9 in flight + 3 queued of 10", sent both DEV Release compiles to 12 vCPU,
        and they queued from 19:25Z to 20:42Z and 20:52Z. 6 vCPU's nine are 54 of the pool's 60 vCPU."""
        live, waiting = {LARGE: 0, SMALL: 9}, {LARGE: 0, SMALL: 3}
        self.assertEqual(cascade.cascade(("cmux-scheme-compile",), live, waiting), none_placed())
        self.assertEqual(cascade.retry_label(live, waiting), "")
        result = cascade.place(env(CASCADE_RUNS=" cmux-scheme-compile "), (), live, waiting)
        self.assertEqual(result.jobs, none_placed())
        self.assertIn("pool 72 of 60 vCPU in flight or queued", result.why)
        self.assertIn("cmux-scheme-compile stay queued on the owned label", result.why)
        # The pool's other label holds vCPUs as well: five 6 vCPU jobs on each fill it.
        self.assertEqual(cascade.cascade(("cmux-scheme-compile",), {LARGE: 0, SMALL: 5, MACOS_15: 5},
                                         {LARGE: 0, SMALL: 0}), none_placed())
        # With room for twelve and nothing queued anywhere, 12 vCPU still comes first.
        self.assertEqual(cascade.cascade(("cmux-scheme-compile",), {LARGE: 0, SMALL: 8}, {LARGE: 0, SMALL: 0}),
                         none_placed(**{LARGE: ("cmux-scheme-compile",)}))

    def test_a_stalled_twelve_vcpu_queue_holds_no_six_vcpu_room(self):
        # 2026-10-26 20:38Z to 20:47Z: six jobs queued on 12 vCPU for 78 to 83 minutes while 6 vCPU ran
        # seven and five with no queue, so a 12 vCPU job that waits does not hold the pool's vCPUs.
        self.assertEqual(cascade.pool_room({LARGE: 0, SMALL: 7}, {LARGE: 6, SMALL: 0}), 18)
        placed = cascade.cascade(CASCADED[:2], {LARGE: 0, SMALL: 7}, {LARGE: 6, SMALL: 0})
        self.assertEqual(placed, none_placed(**{SMALL: CASCADED[:2]}))

    def test_one_run_takes_at_most_max_per_run_slots_on_a_label(self):
        # A burst of runs in one snapshot window sees the same free slots; each takes few of them.
        placed = cascade.cascade(CASCADED, {LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0})
        self.assertEqual(cascade.MAX_PER_RUN, 2)
        self.assertEqual(placed, none_placed(**{LARGE: ("fast-tier", "swift-canary"),
                                                SMALL: ("cmux-scheme-compile", "release-compile")}))

    def test_queued_jobs_take_free_slots_first(self):
        # Five free 12 vCPU slots on the runner count, but five jobs already wait for them.
        placed = cascade.cascade(CASCADED, {LARGE: 0, SMALL: 10}, {LARGE: 5, SMALL: 0})
        self.assertEqual(placed, none_placed())

    def test_retry_goes_to_the_least_loaded_label(self):
        self.assertEqual(cascade.retry_label({LARGE: 1, SMALL: 4}, {LARGE: 1, SMALL: 0}), SMALL)
        # No free slot anywhere: no Blacksmith label, so the overflow waits on the owned label.
        self.assertEqual(cascade.retry_label({LARGE: 5, SMALL: 10}, {LARGE: 6, SMALL: 0}), "")
        self.assertEqual(cascade.retry_label({LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0}), LARGE)
        # Ten 6 vCPU jobs fill the pool: 12 vCPU's five idle slots are no room.
        self.assertEqual(cascade.retry_label({LARGE: 0, SMALL: 10}, {LARGE: 0, SMALL: 0}), "")

    def test_a_full_fleet_overflows_to_6_vcpu_whose_slots_turn_over(self):
        # 2026-10-20 01:04-02:35Z: other workflows' long jobs held 12 vCPU's five slots. The
        # overflow sent 25 cmux-next jobs there by load ratio and none started (14 queued over
        # 15 minutes, up to 89, then cancelled) while 6 vCPU started 69 at a median 2.5 minutes.
        # Both full: never a Blacksmith queue (5+ hour waits on 12 vCPU, 2026-10-20); the owned label.
        self.assertEqual(cascade.retry_label({LARGE: 5, SMALL: 10}, {LARGE: 0, SMALL: 0}), "")
        self.assertEqual(cascade.retry_label({LARGE: 0, SMALL: 9}, {LARGE: 0, SMALL: 0}), SMALL)
        # The placement log of run 39358219316: 12 vCPU 5 + 1 of 5, 6 vCPU 10 + 4 of 10.
        self.assertEqual(cascade.retry_label({LARGE: 5, SMALL: 10}, {LARGE: 1, SMALL: 4}), "")
        self.assertEqual(cascade.retry_label({LARGE: 7, SMALL: 30}, {LARGE: 0, SMALL: 9}), "")
        # A stalled label is never the overflow, however free it looks.
        self.assertEqual(cascade.retry_label({LARGE: 0, SMALL: 9}, {LARGE: 0, SMALL: 0}, (LARGE,)), SMALL)
        self.assertEqual(cascade.retry_label({LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0}, (LARGE, SMALL)), "")


class FleetGateway(unittest.TestCase):
    def test_all_full_routes_reserve_only_requested_fleet_jobs(self):
        shot = snapshot(minutes_old=1, large=1, small=1)
        for label in (LARGE, SMALL, SIDE):
            shot["pools"][label] = {"cap": 1, "running": 1, "queued": 1,
                                     "listening": 0, "held_offline": {"units": 1, "cpu": 0, "livelock": 0},
                                     "oldest_queued_s": 240, "as_of": "2026-10-19T21:59:00Z"}
        result = cascade.place(env(FLEET_CLIENT_JOBS="fast-tier"), (),
                               {LARGE: 5, SMALL: 10}, {LARGE: 1, SMALL: 1}, cascade.seen(shot, NOW), saturated=True)
        self.assertEqual(result.fleet_jobs, ("fast-tier",))

    def test_no_tier_runs_on_the_gateway_itself(self):
        """fleet_jobs never sends a whole Mac job (checkout, build) to gateway_runner: a listed tier's
        <tier>-fleet client runs there (the checks-workflow guard GatewayRunsOnlyTheFleetClient)
        and the tier only reports its verdict."""
        jobs = workflow_document(WORKFLOW.read_text())["jobs"]
        self.assertEqual(jobs["macos-placement"]["outputs"]["fleet_jobs"], "${{ steps.place.outputs.fleet_jobs }}")
        wiring = Wiring()
        for tier in (*CASCADED, *GUI_JOBS):
            self.assertNotIn("outputs.fleet_jobs", runs_on_of(jobs[tier]))
            with self.subTest(tier=tier):
                self.assertNotIn("gateway_runner", str(runs_on_of(jobs[tier])))
                context = wiring.context()
                context["needs"]["macos-placement"]["outputs"].update(
                    fleet_jobs=f" {tier} ", gateway_runner="gateway-test", placed_attempt="1")
                self.assertNotEqual(evaluate(runs_on_of(jobs[tier]), context), "gateway-test")

    def test_gateway_reservation_is_empty_without_requested_jobs(self):
        shot = snapshot(minutes_old=1)
        result = cascade.place(env(), (), {LARGE: 5, SMALL: 10}, {LARGE: 1, SMALL: 1}, cascade.seen(shot, NOW), saturated=True)
        self.assertEqual(result.fleet_jobs, ())

class Place(unittest.TestCase):
    def test_bot_rerun_can_place_after_a_refusal_but_a_person_rerun_stays_owned(self):
        result = cascade.place(env(GITHUB_RUN_ATTEMPT="2", GITHUB_TRIGGERING_ACTOR=BOT), (),
                               {LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0})
        self.assertTrue(result.jobs[LARGE] or result.jobs[SMALL])
        person = cascade.place(env(GITHUB_RUN_ATTEMPT="2", GITHUB_TRIGGERING_ACTOR="teamleaderleo"), (),
                               {LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0})
        self.assertEqual(person.why, "a person re-run keeps its own route")

    def test_jobs_an_idle_mini_took_and_gui_jobs_stay_off_blacksmith(self):
        result = cascade.place(env(), ("fast-tier",), {LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0})
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("swift-canary", "cmux-scheme-compile")}))
        # 12 vCPU is now 2 of 5 with this run's jobs, 6 vCPU 0 of 10.
        self.assertEqual(result.retry_runner, SMALL)

    def test_an_idle_mini_given_a_job_that_does_not_run_still_takes_one_that_does(self):
        # fast-tier is on its fast-lane runner (not in CASCADE_RUNS), yet idle_placement named it for
        # the one idle mini: that mini still takes swift-canary, and only the scheme compile pays Blacksmith.
        result = cascade.place(env(CASCADE_RUNS=" swift-canary cmux-scheme-compile "), ("fast-tier",),
                               {LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0})
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("cmux-scheme-compile",)}))

    def test_only_jobs_that_run_on_this_route_take_a_slot(self):
        # fast-tier on its own fast-lane runner, or a canary the pull request's labels skip, spends no slot.
        result = cascade.place(env(CASCADE_RUNS=" cmux-scheme-compile "), (), {LARGE: 4, SMALL: 0},
                               {LARGE: 0, SMALL: 0})
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("cmux-scheme-compile",)}))
        self.assertEqual(cascade.place(env(CASCADE_RUNS=""), (), {LARGE: 0, SMALL: 0},
                                       {LARGE: 0, SMALL: 0}).jobs, none_placed())
        # A Release compile that does not run (a same-repository PR without full-ci) takes no slot either.
        result = cascade.place(env(CASCADE_RUNS=" cmux-scheme-compile "), (), {LARGE: 0, SMALL: 0},
                               {LARGE: 0, SMALL: 0})
        self.assertNotIn("release-compile", result.jobs[LARGE] + result.jobs[SMALL])

    def test_a_release_compile_no_idle_mini_took_overflows_to_blacksmith(self):
        """2026-10-21 ~20:10Z: 76 Release compiles queued on the minis. The CEF shim check it skips off a
        mini is advisory (a Blacksmith re-run already skips it)."""
        self.assertIn("release-compile", cascade.CASCADE_JOBS)
        runs = " swift-canary cmux-scheme-compile release-compile "
        result = cascade.place(env(CASCADE_RUNS=runs), (), {LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0})
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("swift-canary", "cmux-scheme-compile"),
                                                     SMALL: ("release-compile",)}))
        # Two idle minis take the canary and the scheme compile; the Release compile gets 12 vCPU.
        result = cascade.place(env(CASCADE_RUNS=runs), ("fast-tier", "swift-canary"), {LARGE: 0, SMALL: 0},
                               {LARGE: 0, SMALL: 0})
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("release-compile",)}))

    def test_a_feat_push_release_compile_keeps_an_idle_promotion_mini(self):
        # Attempt 1 of a feat-cmux-next push compiles on vars.CI_NEXT_PROMOTE_POOL; while one of its
        # runners is idle the Release compile stays there and takes no side mini's share or Blacksmith slot.
        runs = " cmux-scheme-compile release-compile "
        free = {LARGE: 0, SMALL: 0}
        idle = cascade.place(env(CASCADE_RUNS=runs, PROMOTE_LABEL=PROMOTE), (), free, free, promote_busy=False)
        self.assertEqual(idle.jobs, none_placed(**{LARGE: ("cmux-scheme-compile",)}))
        # One idle side mini takes the scheme compile, not the promoted Release compile's turn.
        self.assertEqual(cascade.place(env(CASCADE_RUNS=runs, PROMOTE_LABEL=PROMOTE), ("fast-tier",), free, free,
                                       promote_busy=False).jobs, none_placed())

    def test_a_feat_push_release_compile_takes_the_runs_first_slot(self):
        # Run 40298786351 (2026-10-26 09:21Z): 6 vCPU had room, but MAX_PER_RUN went to fast-tier and the
        # scheme compile ahead of it in JOBS, and the Release compile queued on the owned label.
        runs = " fast-tier cmux-scheme-compile release-compile "
        live, waiting = {LARGE: 0, SMALL: 5}, {LARGE: 7, SMALL: 0}
        stalled = cascade.Seen(waits={LARGE: 227.0}, age=1.0)
        before = cascade.place(env(CASCADE_RUNS=runs), (), live, waiting, stalled)
        self.assertEqual(before.jobs[SMALL], ("fast-tier", "cmux-scheme-compile"))
        first = env(CASCADE_RUNS=runs, FIRST_JOBS="release-compile")
        self.assertEqual(cascade.place(first, (), live, waiting, stalled).jobs[SMALL], ("release-compile", "fast-tier"))
        # The idle minis are spent on the run's other jobs first: one idle mini, and the Release compile still
        # has its slot (fast-tier races for the mini); as many idle minis as side jobs, and nothing cascades.
        one = cascade.place(first, ("fast-tier",), live, waiting, stalled)
        self.assertEqual(one.jobs[SMALL], ("release-compile", "cmux-scheme-compile"))
        three = cascade.place(first, ("fast-tier", "swift-canary", "cmux-scheme-compile"), live, waiting, stalled)
        self.assertEqual(three.jobs, none_placed())
        two = cascade.place(first, ("fast-tier", "swift-canary"), live, waiting, stalled)
        self.assertEqual(two.jobs[SMALL], ("release-compile",))

    def test_the_placement_names_the_first_jobs_only_on_a_feat_push_attempt_1(self):
        jobs = workflow_document(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        place = next(step for step in jobs["macos-placement"]["steps"] if step.get("id") == "place")
        expression = place["env"]["FIRST_JOBS"]
        for event, ref, attempt, expected in (("push", "refs/heads/feat-cmux-next", "1", "release-compile"),
                                              ("push", "refs/heads/feat-cmux-next", "2", ""),
                                              ("push", "refs/heads/next-batch/abc", "1", ""),
                                              ("pull_request", "refs/pull/1/merge", "1", "")):
            with self.subTest(event=event, ref=ref, attempt=attempt):
                context = {"github": {"event_name": event, "ref": ref, "run_attempt": attempt}}
                self.assertEqual(evaluate(expression, context), expected)

    def test_a_busy_promotion_mini_sends_the_feat_push_release_compile_to_blacksmith_first(self):
        runs = " swift-canary cmux-scheme-compile release-compile "
        free = {LARGE: 0, SMALL: 0}
        busy = cascade.place(env(CASCADE_RUNS=runs, PROMOTE_LABEL=PROMOTE), (), free, free, promote_busy=True)
        # It gates the nightly-next request, so it goes first; it never counts against an idle side mini.
        self.assertEqual(busy.jobs, none_placed(**{LARGE: ("release-compile", "swift-canary"),
                                                   SMALL: ("cmux-scheme-compile",)}))
        busy = cascade.place(env(CASCADE_RUNS=runs, PROMOTE_LABEL=PROMOTE), ("fast-tier", "swift-canary", "x"),
                             free, free, promote_busy=True)
        self.assertEqual(busy.jobs, none_placed(**{LARGE: ("release-compile",)}))

    def test_a_partly_free_fleet_splits_and_leaves_the_rest_queued(self):
        result = cascade.place(env(), (), {LARGE: 1, SMALL: 5}, {LARGE: 0, SMALL: 0})
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("fast-tier",), SMALL: ("swift-canary",)}))
        self.assertIn("cmux-scheme-compile stay queued on the owned label", result.why)

    def test_the_overflow_counts_the_slots_this_run_just_took(self):
        # The pool had one 6 vCPU job's room and this run's fast-tier took it: the overflow has none left.
        result = cascade.place(env(), (), {LARGE: 0, SMALL: 9}, {LARGE: 0, SMALL: 0})
        self.assertEqual(result.jobs, none_placed(**{SMALL: ("fast-tier",)}))
        self.assertEqual(result.retry_runner, "")

    def test_a_feeds_run_never_takes_hosted(self):
        """Leo, 2026-10-27: "THE GITHUB HOSTED MACS / ARE THE SLOWEST THINGS". #25798 sent a DEV daily's compile
        to hosted macos-26 while Blacksmith was full; with hosted free it now keeps the owned label."""
        full = {LARGE: 5, SMALL: 10}
        seen = cascade.Seen(waits={LARGE: 0.0, SMALL: 0.0})
        dev = env(CASCADE_RUNS=" cmux-scheme-compile ", FRESH_JOBS="cmux-scheme-compile")
        self.assertEqual(cascade.place(dev, (), full, {LARGE: 0, SMALL: 0}, seen).jobs, none_placed())
        # A PR's scheme compile keeps the owned label too.
        self.assertEqual(cascade.place(env(CASCADE_RUNS=" cmux-scheme-compile "), (), full, {LARGE: 0, SMALL: 0},
                                       seen).jobs, none_placed())
        # Neither a feed's run nor a PR's run sends a job to hosted macos-26: the cascade has no hosted route.
        both = " fast-tier swift-canary cmux-scheme-compile "
        self.assertEqual(cascade.place(env(CASCADE_RUNS=both, FRESH_JOBS="cmux-scheme-compile"), (), full,
                                       {LARGE: 0, SMALL: 0}, seen).jobs, none_placed())
        self.assertEqual(cascade.place(env(CASCADE_RUNS=both), (), full, {LARGE: 0, SMALL: 0}, seen).jobs,
                         none_placed())
        # A free Blacksmith slot still comes first.
        self.assertEqual(cascade.place(dev, (), {LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0}, seen).jobs,
                         none_placed(**{LARGE: ("cmux-scheme-compile",)}))
        # A push's Release compile, whose runs-on reads no hosted route, still takes 6 vCPU unread.
        push = env(CASCADE_RUNS=" release-compile ", FRESH_JOBS="release-compile")
        self.assertEqual(cascade.place(push, (), None, None).jobs, none_placed(**{SMALL: ("release-compile",)}))

    def test_unread_counts_place_nothing(self):
        self.assertEqual(cascade.place(env(), (), None, None).jobs, none_placed())
        result = cascade.place(env(), (), {LARGE: 0, SMALL: 0}, None)
        self.assertEqual(result.jobs, none_placed())
        # Without the queue count no slot is known free: the overflow keeps the owned label.
        self.assertEqual(result.retry_runner, "")

    def test_unread_counts_send_a_feeds_compile_to_the_last_resort(self):
        """2026-10-26: the route token read 403 and the snapshot was stale, so DEV daily 40415036753's Release
        compile (cmux-scheme-compile) queued on the owned label behind ~260 jobs and the DEV feed fell 100
        minutes behind. A feed's compile (FRESH_JOBS) takes 6 vCPU when the counts cannot be read."""
        dev = env(CASCADE_RUNS=" cmux-scheme-compile ", FRESH_JOBS="cmux-scheme-compile")
        for live, waiting in ((None, None), ({LARGE: 0, SMALL: 0}, None)):
            with self.subTest(live=live, waiting=waiting):
                # A DEV compile takes 6 vCPU too, never hosted macos-26 (Leo, 2026-10-27: hosted Macs are the
                # slowest); a stalled 6 vCPU queue keeps it on the owned label (below).
                result = cascade.place(dev, (), live, waiting)
                self.assertEqual(result.jobs, none_placed(**{SMALL: ("cmux-scheme-compile",)}))
                self.assertEqual(result.retry_runner, "")
                self.assertIn(f"take `{SMALL}`", result.why)
        push = env(CASCADE_RUNS=" fast-tier cmux-scheme-compile release-compile ", FRESH_JOBS="release-compile")
        self.assertEqual(cascade.place(push, (), None, None).jobs, none_placed(**{SMALL: ("release-compile",)}))
        # An idle mini is spent on the run's other jobs first; as many idle minis as jobs, and nothing moves.
        self.assertEqual(cascade.place(push, ("fast-tier",), None, None).jobs,
                         none_placed(**{SMALL: ("release-compile",)}))
        self.assertEqual(cascade.place(push, ("a", "b", "c"), None, None).jobs, none_placed())
        # A job that does not run here, or a run with no FRESH_JOBS, still places nothing.
        self.assertEqual(cascade.place(env(FRESH_JOBS="release-compile"), (), None, None).jobs, none_placed())
        self.assertEqual(cascade.place(env(), (), None, None).jobs, none_placed())
        # A person's re-run reads nothing and keeps its own route, as before.
        self.assertEqual(cascade.place(env(GITHUB_RUN_ATTEMPT="2", GITHUB_TRIGGERING_ACTOR="teamleaderleo",
                                           FRESH_JOBS="cmux-scheme-compile",
                                           CASCADE_RUNS=" cmux-scheme-compile "), (), None, None).jobs,
                         none_placed())

    def test_a_feeds_compile_counts_a_label_stalled_fifteen_minutes_as_full(self):
        """2026-10-27 01:11Z: 92 jobs queued on 6 vCPU (oldest 148 min) and 27 on 12 vCPU (oldest 165 min, no
        runner online). A feed's compile treats a label whose oldest job waited FRESH_STALL_MINUTES as full."""
        minutes = float(cascade.FRESH_STALL_MINUTES)
        stuck = cascade.Seen(waits={LARGE: 0.0, SMALL: minutes})
        moving = cascade.Seen(waits={LARGE: 0.0, SMALL: minutes - 1})
        self.assertEqual(cascade.fresh_stalled(stuck.waits), (SMALL,))
        self.assertEqual(cascade.fresh_stalled(moving.waits), ())
        # One rule (simple_pool_picker.blacksmith_stalled): the same wait stalls the label for every job.
        self.assertEqual(cascade.FRESH_STALL_MINUTES, cascade.STALL_MINUTES)
        live, waiting = {LARGE: 0, SMALL: 4}, {LARGE: 0, SMALL: 1}
        self.assertEqual(cascade.stalled(live, waiting, stuck.waits), (SMALL,))
        self.assertEqual(cascade.stalled(live, waiting, moving.waits), ())
        self.assertEqual(cascade.place(env(CASCADE_RUNS=" fast-tier "), (), live, waiting, moving).jobs,
                         none_placed(**{SMALL: ("fast-tier",)}))
        # A DEV daily's compile and a push's Release compile both stay on the owned label, never hosted.
        dev = env(CASCADE_RUNS=" cmux-scheme-compile ", FRESH_JOBS="cmux-scheme-compile")
        self.assertEqual(cascade.place(dev, (), live, waiting, stuck).jobs, none_placed())
        self.assertEqual(cascade.place(dev, (), live, waiting, moving).jobs,
                         none_placed(**{SMALL: ("cmux-scheme-compile",)}))
        push = env(CASCADE_RUNS=" release-compile ", FRESH_JOBS="release-compile")
        self.assertEqual(cascade.place(push, (), live, waiting, stuck).jobs, none_placed())
        self.assertEqual(cascade.place(push, (), live, waiting, moving).jobs,
                         none_placed(**{SMALL: ("release-compile",)}))
        # Runner groups unread: the last resort skips a stalled 6 vCPU queue the snapshot saw.
        result = cascade.place(push, (), None, None, stuck)
        self.assertEqual(result.jobs, none_placed())
        self.assertIn("no job leaves the minis' queue", result.why)
        self.assertEqual(cascade.place(push, (), None, None, moving).jobs, none_placed(**{SMALL: ("release-compile",)}))
        self.assertEqual(cascade.place(dev, (), None, None, stuck).jobs, none_placed())
        # The overflow skips the stalled label, a feed's compile and every other run's alike (one rule).
        free = {LARGE: 0, SMALL: 2}, {LARGE: 0, SMALL: 1}
        self.assertEqual(cascade.place(push, ("release-compile",), *free, stuck).retry_runner, "")
        self.assertEqual(cascade.place(env(CASCADE_RUNS=" fast-tier "), ("fast-tier",), *free, stuck).retry_runner, "")
        self.assertEqual(cascade.place(env(CASCADE_RUNS=" fast-tier "), ("fast-tier",), *free, moving).retry_runner,
                         SMALL)
        self.assertEqual(cascade.place(push, (), live, waiting, stuck).fresh_stall, (SMALL,))
        self.assertEqual(cascade.place(push, (), None, None, stuck).fresh_stall, (SMALL,))
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            cascade.write(cascade.place(push, (), live, waiting, stuck), {"GITHUB_OUTPUT": str(output)})
            self.assertIn(f"fresh_stalled= {SMALL} \n", output.read_text(encoding="utf-8"))

    def test_queued_freshness_work_keeps_a_blacksmith_label_for_feed_compiles(self):
        """2026-10-26: nightly-next's build-sign-notarize-nightly queued on blacksmith-6vcpu-macos-26 from 19:38Z
        behind 68 PR compiles. While the snapshot shows release or nightly work queued for a label
        (`reserved_queued`), a PR's jobs take no slot there, nor its overflow, and a feed's compile still does."""
        snap = snapshot(large=1, small=1)
        snap["pools"][LARGE]["reserved_queued"] = snap["pools"][SMALL]["reserved_queued"] = 1
        found = cascade.seen(snap, NOW)
        self.assertEqual(found.reserved, {LARGE: 1, SMALL: 1})
        free, waiting = {LARGE: 0, SMALL: 0}, {LARGE: 1, SMALL: 1}
        pr = cascade.place(env(CASCADE_RUNS=" cmux-scheme-compile release-compile "), (), free, waiting, found)
        self.assertEqual(pr.jobs, none_placed())
        self.assertEqual(pr.retry_runner, "")
        self.assertIn("freshness work is queued", pr.why)
        dev = cascade.place(env(CASCADE_RUNS=" cmux-scheme-compile ", FRESH_JOBS="cmux-scheme-compile"), (), free,
                            waiting, found)
        self.assertEqual(sum(len(jobs) for jobs in dev.jobs.values()), 1)
        self.assertIn("cmux-scheme-compile", dev.jobs[LARGE] + dev.jobs[SMALL])
        # A label with no freshness work queued is open to PR jobs as before.
        clear = cascade.seen(snapshot(large=1, small=1), NOW)
        self.assertEqual(clear.reserved, {})
        self.assertNotEqual(cascade.place(env(CASCADE_RUNS=" release-compile "), (), free, waiting, clear).jobs,
                            none_placed())

    def test_a_feeds_compile_leads_the_runs_other_jobs(self):
        dev = env(CASCADE_RUNS=" fast-tier swift-canary cmux-scheme-compile ", FRESH_JOBS="cmux-scheme-compile")
        result = cascade.place(dev, (), {LARGE: 4, SMALL: 0}, {LARGE: 0, SMALL: 0})
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("cmux-scheme-compile",)}))

    def test_the_placement_names_the_fresh_jobs_on_attempt_1_of_a_feed_run_only(self):
        jobs = workflow_document(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        place = next(step for step in jobs["macos-placement"]["steps"] if step.get("id") == "place")
        expression = place["env"]["FRESH_JOBS"]
        for event, ref, attempt, dev_daily, expected in (
                ("push", "refs/heads/feat-cmux-next", "1", False, "release-compile"),
                ("push", "refs/heads/feat-cmux-next", "2", False, ""),
                ("push", "refs/heads/next-batch/abc", "1", False, ""),
                ("workflow_dispatch", "refs/heads/feat-cmux-next", "1", True, "cmux-scheme-compile"),
                ("workflow_dispatch", "refs/heads/feat-cmux-next", "2", True, ""),
                ("workflow_dispatch", "refs/heads/feat-cmux-next", "1", False, ""),
                ("pull_request", "refs/pull/1/merge", "1", False, "")):
            with self.subTest(event=event, ref=ref, attempt=attempt, dev_daily=dev_daily):
                context = {"github": {"event_name": event, "ref": ref, "run_attempt": attempt},
                           "inputs": {"dev_daily": dev_daily}}
                self.assertEqual(evaluate(expression, context), expected)

    def test_only_attempt_1_of_an_owned_side_label_cascades(self):
        free = {LARGE: 0, SMALL: 0}
        for overrides in ({"GITHUB_RUN_ATTEMPT": "2"}, {"SIDE_LABEL": "blacksmith-6vcpu-macos-26"}, {"SIDE_LABEL": ""}):
            with self.subTest(**overrides):
                self.assertEqual(cascade.place(env(**overrides), (), free, free).jobs, none_placed())

    def test_a_skipped_run_reads_nothing(self):
        pool = mock.Mock()
        with mock.patch.object(cascade, "Api") as api:
            self.assertEqual(cascade.read(env(GITHUB_RUN_ATTEMPT="2", ROUTE_TOKEN="t", SNAPSHOT_TOKEN="s",
                                              GITHUB_REPOSITORY="manaflow-ai/cmux"), pool, now=NOW), (None, None, None))
        api.assert_not_called()
        pool.GitHub.assert_not_called()

    def test_reads_fail_closed(self):
        pool = mock.Mock()
        pool.GitHub.return_value.snapshot.return_value = snapshot(large=1, oldest={"large": 3})
        live_env = env(ROUTE_TOKEN="t", SNAPSHOT_TOKEN="s", GITHUB_REPOSITORY="manaflow-ai/cmux")
        with mock.patch.object(cascade.Api, "in_flight", return_value={LARGE: 2, SMALL: 3}):
            self.assertEqual(cascade.read(live_env, pool, now=NOW, log=lambda _: None),
                             ({LARGE: 2, SMALL: 3}, {LARGE: 1, SMALL: 0},
                              cascade.Seen(waits={LARGE: 5.0, SMALL: 0.0}, age=2.0)))
        # A refused runner read (the route token's 403s, 2026-10-26 22:47Z) is not replaced by the snapshot,
        # which counts only this repository's share of the organization's pool.
        # Its waits are still read, so a feed's compile can skip a stalled queue (fresh_stalled()).
        with mock.patch.object(cascade.Api, "in_flight", side_effect=OSError("HTTP Error 403: Forbidden")):
            self.assertEqual(cascade.read(live_env, pool, now=NOW, log=lambda _: None),
                             (None, None, cascade.Seen(waits={LARGE: 5.0, SMALL: 0.0}, age=2.0)))
        # cmux-bot's token (ROUTE_TOKEN_FALLBACK) reads again when the routing App's read is refused.
        tokens = []

        def in_flight(api):
            tokens.append(api.route_token)
            if api.route_token == "t":
                raise OSError("HTTP Error 403: Forbidden")
            return {LARGE: 2, SMALL: 3}

        with mock.patch.object(cascade.Api, "in_flight", autospec=True, side_effect=in_flight):
            live, waiting, _ = cascade.read({**live_env, "ROUTE_TOKEN_FALLBACK": "bot"}, pool, now=NOW,
                                            log=lambda _: None)
        self.assertEqual((tokens, live, waiting), (["t", "bot"], {LARGE: 2, SMALL: 3}, {LARGE: 1, SMALL: 0}))
        tokens.clear()
        with mock.patch.object(cascade.Api, "in_flight", autospec=True, side_effect=in_flight):
            cascade.read({**live_env, "ROUTE_TOKEN": "ok", "ROUTE_TOKEN_FALLBACK": "bot"}, pool, now=NOW,
                         log=lambda _: None)
        self.assertEqual(tokens, ["ok"])
        pool.GitHub.return_value.snapshot.side_effect = OSError("boom")
        with mock.patch.object(cascade.Api, "in_flight", return_value={LARGE: 2, SMALL: 3}):
            self.assertEqual(cascade.read(live_env, pool, now=NOW, log=lambda _: None),
                             ({LARGE: 2, SMALL: 3}, None, None))

    def test_the_reads_hit_the_scale_set_groups_and_the_snapshot(self):
        calls = []
        groups = {"runner_groups": [{"id": 15, "name": f"Blacksmith scale sets - {LARGE}"},
                                    {"id": 10, "name": f"Blacksmith scale sets - {SMALL}"}]}
        runners = {15: [{"status": "online"}] * 3, 10: [{"status": "online"}, {"status": "offline"}]}

        def get(_self, path):
            calls.append(path)
            if "/runner-groups?" in path:
                return groups
            return {"runners": runners[int(path.split("/runner-groups/")[1].split("/")[0])]}

        class Snapshots:
            def __init__(self, token, repository):
                self.token, self.repository = token, repository

            def snapshot(self, *, now, branch="main"):  # pr_runner_pool.GitHub.snapshot's signature
                calls.append(("snapshot", self.token, self.repository))
                return snapshot(large=2)

        pool = mock.Mock(GitHub=Snapshots)
        with mock.patch.object(cascade.Api, "_get", get):
            live, waiting, seen = cascade.read(env(ROUTE_TOKEN="route", SNAPSHOT_TOKEN="gh",
                                                   GITHUB_REPOSITORY="manaflow-ai/cmux"), pool, now=NOW)
        self.assertEqual((live, waiting), ({LARGE: 3, SMALL: 1}, {LARGE: 2, SMALL: 0}))
        self.assertEqual(seen, cascade.Seen(waits={LARGE: 2.0, SMALL: 0.0}, age=2.0))
        self.assertEqual(calls, ["/orgs/manaflow-ai/actions/runner-groups?per_page=100&visible_to_repository=cmux",
                                 "/orgs/manaflow-ai/actions/runner-groups/15/runners?per_page=100",
                                 "/orgs/manaflow-ai/actions/runner-groups/10/runners?per_page=100",
                                 ("snapshot", "gh", "manaflow-ai/cmux")])

    def test_slow_group_reads_skip_the_snapshot(self):
        pool = mock.Mock()
        ticks = iter([0.0, cascade.READ_BUDGET_SECONDS + 1])
        with mock.patch.object(cascade.Api, "in_flight", return_value={LARGE: 0, SMALL: 0}):
            result = cascade.read(env(ROUTE_TOKEN="t", SNAPSHOT_TOKEN="s", GITHUB_REPOSITORY="manaflow-ai/cmux"),
                                  pool, now=NOW, log=lambda _: None, clock=lambda: next(ticks))
        self.assertEqual(result, ({LARGE: 0, SMALL: 0}, None, None))
        pool.GitHub.assert_not_called()

    def test_side_lane_placement_writes_the_cascade_outputs(self):
        runners = [{"name": "mini", "status": "online", "busy": False,
                    "labels": [{"name": label} for label in ("self-hosted", "glaeda-light-xcode-26.6", SIDE)]}]
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            fake = mock.Mock()
            fake.return_value.runners.return_value = runners
            with mock.patch.object(placement.pool, "GitHub", fake), \
                    mock.patch.object(placement.cascade, "read",
                                      return_value=({LARGE: 0, SMALL: 7}, {LARGE: 0, SMALL: 0}, None)):
                placement.main(env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output)))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
        # The idle mini takes the first job; the pool's 18 free vCPU take one 12 vCPU job, then one 6 vCPU job.
        self.assertEqual(lines["owned_jobs"], " fast-tier ")
        self.assertEqual(lines["blacksmith_12_jobs"], " swift-canary ")
        self.assertEqual(lines["blacksmith_6_jobs"], " cmux-scheme-compile ")
        self.assertEqual(lines["retry_runner"], "")
        self.assertEqual(lines["retry_jobs"], "")
        self.assertNotIn("hosted_jobs", lines)

    def test_side_lane_placement_reads_the_promotion_minis_load(self):
        side = {"name": "side-mini", "status": "online", "busy": True,
                "labels": [{"name": label} for label in ("self-hosted", "glaeda-light-xcode-26.6", SIDE)]}

        def outputs(promote_busy: bool | None, **extra: str) -> dict:
            runners = [side]
            if promote_busy is not None:
                runners.append({"name": "cmux74-glaeda", "status": "online", "busy": promote_busy,
                                "labels": [{"name": label} for label in
                                           ("self-hosted", "glaeda-promote-trusted-std-xcode-26.6", PROMOTE)]})
            with tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                fake = mock.Mock()
                fake.return_value.runners.return_value = runners
                with mock.patch.object(placement.pool, "GitHub", fake), \
                        mock.patch.object(placement.cascade, "read",
                                          return_value=({LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0}, None)):
                    placement.main(env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output),
                                       CASCADE_RUNS=" release-compile ", **extra))
                return dict(line.split("=", 1) for line in output.read_text().splitlines())

        # A feat-cmux-next push (PROMOTE_LABEL set) with the promotion mini busy: Blacksmith 12 vCPU.
        self.assertEqual(outputs(True, PROMOTE_LABEL=PROMOTE)["blacksmith_12_jobs"], " release-compile ")
        # No online promotion runner at all (the mini is down) overflows the same way.
        self.assertEqual(outputs(None, PROMOTE_LABEL=PROMOTE)["blacksmith_12_jobs"], " release-compile ")
        # An idle promotion mini keeps it.
        self.assertEqual(outputs(False, PROMOTE_LABEL=PROMOTE)["blacksmith_12_jobs"], "")
        # Any other run (no promotion label) cascades it as a side job: the side mini is busy.
        self.assertEqual(outputs(False)["blacksmith_12_jobs"], " release-compile ")

    def test_dedicated_nightly_builder_gets_release_compile_before_blacksmith(self):
        side = {"name": "side-mini", "status": "online", "busy": True,
                "labels": [{"name": label} for label in ("self-hosted", "glaeda-light-xcode-26.6", SIDE)]}
        dedicated = {"name": "cmux82", "status": "online", "busy": False,
                     "labels": [{"name": label} for label in
                                ("self-hosted", "glaeda-trusted-light-xcode-26.6",
                                 "glaeda-runner-cmux82-nightly-next", "glaeda-trusted-next-nightly")]}

        def run(busy: bool):
            dedicated_copy = {**dedicated, "busy": busy}
            with tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                fake = mock.Mock()
                fake.return_value.runners.return_value = [side, dedicated_copy]
                with mock.patch.object(placement.pool, "GitHub", fake), \
                        mock.patch.object(placement.cascade, "read",
                                          return_value=({LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0}, None)):
                    placement.main(env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux",
                                       GITHUB_OUTPUT=str(output), CASCADE_RUNS=" release-compile ",
                                       PROMOTE_LABEL=PROMOTE,
                                       NIGHTLY_POOL="glaeda-trusted-light-xcode-26.6",
                                       NIGHTLY_RUNNER="glaeda-runner-cmux82-nightly-next"))
                return dict(line.split("=", 1) for line in output.read_text().splitlines())

        ready = run(False)
        self.assertEqual(ready["nightly_runner_ready"], "true")
        self.assertEqual(ready["blacksmith_12_jobs"], "")
        overflow = run(True)
        self.assertEqual(overflow["nightly_runner_ready"], "")
        self.assertEqual(overflow["blacksmith_12_jobs"], " release-compile ")


class Stall(unittest.TestCase):
    """A Blacksmith label whose queue is not moving gets no job; the overflow stays on the owned label."""

    # Run 39409184395's placement, 2026-10-20 10:38Z, during Blacksmith's macOS start delay:
    # neither label had a runner online, 12 vCPU's oldest queued job had waited 41 min,
    # and the cascade still sent fast-tier to 12 vCPU, where it never started.
    INCIDENT_LIVE = {LARGE: 0, SMALL: 0}
    INCIDENT_QUEUED = {LARGE: 4, SMALL: 6}

    def incident_seen(self):
        return cascade.Seen(waits={LARGE: 46.0, SMALL: 13.0})

    def test_seen_reads_each_labels_wait_by_now(self):
        shot = snapshot(5, oldest={"large": 41, "small": 8}, hosted=(1, 2), large=3, small=6)
        shot["pools"]["macos-15"] = {"queued": 0, "running": 1}
        shot["pools"]["blacksmith-6vcpu-macos-15"] = {"queued": 4, "running": 3}
        seen = cascade.seen(shot, NOW)
        # The oldest job has waited the snapshot's age longer by now; a hosted macOS pool counts for nothing.
        self.assertEqual(seen, cascade.Seen(waits={LARGE: 46.0, SMALL: 13.0}, age=5.0))
        # An empty queue has no wait, whatever a stale oldest field says.
        self.assertEqual(cascade.seen(snapshot(5, oldest={"large": 41}), NOW).waits, {LARGE: 0.0, SMALL: 0.0})
        self.assertIsNone(cascade.seen(snapshot(minutes_old=cascade.QUEUE_SNAPSHOT_MINUTES + 1), NOW))
        self.assertIsNone(cascade.seen(None, NOW))

    def test_the_stall_figure_is_the_pickers_one_rule(self):
        """pick-nightly-sign-runner, cmux-next's placement and ci.yml's pick read one stall figure."""
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
        import simple_pool_picker

        self.assertEqual(cascade.STALL_MINUTES, simple_pool_picker.BLACKSMITH_STALL_MINUTES)
        self.assertEqual(cascade.STALL_MINUTES, 10)
        # 2026-10-27 06:13Z: both macOS 26 labels queued for hours with 3 running.
        self.assertEqual(cascade.stalled({LARGE: 0, SMALL: 3}, {LARGE: 44, SMALL: 38},
                                         {LARGE: 396.0, SMALL: 359.0}), (LARGE, SMALL))

    def test_a_long_wait_or_an_unserved_queue_is_a_stall(self):
        self.assertEqual(cascade.stalled(self.INCIDENT_LIVE, self.INCIDENT_QUEUED, self.incident_seen().waits),
                         (LARGE, SMALL))
        # Busy but moving: jobs start within minutes.
        self.assertEqual(cascade.stalled({LARGE: 5, SMALL: 3}, {LARGE: 1, SMALL: 1}, {LARGE: cascade.STALL_MINUTES - 1.0, SMALL: 3.0}), ())
        # A queue nobody serves for IDLE_STALL_MINUTES is a stall even before STALL_MINUTES.
        idle = cascade.IDLE_STALL_MINUTES
        self.assertEqual(cascade.stalled({LARGE: 0, SMALL: 2}, {LARGE: 1, SMALL: 1},
                                         {LARGE: float(idle), SMALL: float(idle)}), (LARGE,))
        self.assertEqual(cascade.stalled({LARGE: 0, SMALL: 0}, {LARGE: 1, SMALL: 0},
                                         {LARGE: idle - 1.0, SMALL: 0.0}), ())
        # An idle scale set has no runner online: a job the snapshot saw queued only briefly
        # is not a stall however old the snapshot is (it may have run since).
        self.assertEqual(cascade.stalled({LARGE: 0, SMALL: 0}, {LARGE: 1, SMALL: 0},
                                         {LARGE: cascade.STALL_MINUTES - 1.0, SMALL: 0.0}, age=7.0), ())
        # A runner online does not excuse a queue that has waited STALL_MINUTES.
        self.assertEqual(cascade.stalled({LARGE: 3, SMALL: 0}, {LARGE: 1, SMALL: 0},
                                         {LARGE: float(cascade.STALL_MINUTES), SMALL: 0.0}), (LARGE,))
        # Nothing queued is never a stall.
        self.assertEqual(cascade.stalled({LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0}, {LARGE: 90.0, SMALL: 90.0}), ())

    def test_unread_blacksmith_counts_still_honor_declared_outage(self):
        shot = snapshot(minutes_old=1)
        shot["bs_health"] = {"label_outages": [{"pool": SMALL, "queued": 3,
                                                    "last_start_s": 1900}]}
        seen = cascade.Seen(waits={LARGE: 0.0, SMALL: 0.0}, snapshot=shot, observed_at=NOW)
        result = cascade.place(env(), (), None, {LARGE: 0, SMALL: 3}, seen)
        self.assertEqual(result.jobs, none_placed())
        self.assertIn("could not be read", result.why)

    def test_the_incident_sends_nothing_to_blacksmith_or_hosted(self):
        result = cascade.place(env(), (), self.INCIDENT_LIVE, self.INCIDENT_QUEUED, self.incident_seen())
        self.assertEqual(result.jobs, none_placed())
        self.assertIn("fast-tier, swift-canary, cmux-scheme-compile stay queued on the owned label", result.why)
        self.assertIn("stalled", result.why)
        self.assertNotIn(f"`{HOSTED}`", result.why)

    def test_a_full_blacksmith_keeps_the_owned_label(self):
        # Free, moving Blacksmith slots come first.
        result = cascade.place(env(), (), {LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0},
                               cascade.Seen(waits={LARGE: 0.0, SMALL: 0.0}))
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("fast-tier", "swift-canary"),
                                                     SMALL: ("cmux-scheme-compile",)}))
        # A full but moving fleet places nothing: the jobs wait behind the fleet on the owned label, never on
        # GitHub-hosted macos-26 (Leo, 2026-10-27: "THE GITHUB HOSTED MACS / ARE THE SLOWEST THINGS").
        result = cascade.place(env(), (), {LARGE: 5, SMALL: 10}, {LARGE: 0, SMALL: 0},
                               cascade.Seen(waits={LARGE: 0.0, SMALL: 0.0}))
        self.assertEqual(result.jobs, none_placed())

    def test_the_cascade_has_no_hosted_route(self):
        for name in ("HOSTED", "HOSTED_CAPACITY", "HOSTED_JOBS"):
            self.assertFalse(hasattr(cascade, name), name)
        self.assertEqual(cascade.LABELS, (LARGE, SMALL))
        self.assertTrue(all(label.startswith("blacksmith-") for label in cascade.LABELS))

    def test_without_the_snapshots_waits_nothing_changes(self):
        # Fail toward the current behavior: no stall known, no hosted spill.
        result = cascade.place(env(), (), {LARGE: 4, SMALL: 0}, {LARGE: 0, SMALL: 0}, None)
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("fast-tier",)}))

    def test_the_bots_overflow_avoids_a_stalled_label(self):
        live, waiting = {LARGE: 0, SMALL: 9}, {LARGE: 1, SMALL: 0}
        # A job already waits on 12 vCPU, so the overflow takes the pool's last 6 vCPU job instead.
        self.assertEqual(cascade.retry_label(live, waiting), SMALL)
        seen = cascade.Seen(waits={LARGE: 30.0, SMALL: 0.0})
        self.assertEqual(cascade.place(env(), (), {LARGE: 0, SMALL: 5}, waiting, seen).retry_runner, SMALL)
        # The one free 6 vCPU slot goes to this run's fast-tier, so no label is left for the overflow.
        self.assertEqual(cascade.place(env(), (), live, waiting, seen).retry_runner, "")
        # Both stalled: no Blacksmith label; the overflow waits on the owned label.
        both = cascade.Seen(waits={LARGE: 30.0, SMALL: 30.0})
        self.assertEqual(cascade.place(env(), (), live, {LARGE: 1, SMALL: 1}, both).retry_runner, "")

    def test_no_job_reads_a_hosted_route(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        for key in ("hosted_jobs", "hosted_runner"):
            self.assertNotIn(f"outputs.{key}", text)
        jobs = workflow_document(text)["jobs"]
        # The fast tier and the canary keep their own budget. The fast tier's is 120: a cold owned-mini
        # CmuxNext build-tests build at 3 cores ran 51.5 min of a 58-min job, and its time scales with the
        # core grant (docs/ci/cmux-next-workflow-notes.md#note-39).
        # (Five while it only reports its build-fleet client's verdict: GatewayRunsOnlyTheFleetClient.)
        fast = jobs["fast-tier"]["timeout-minutes"]
        self.assertEqual(evaluate(fast, {"needs": {"fast-tier-fleet": {"result": "skipped"}}}), 120)
        canary = jobs["swift-canary"]["timeout-minutes"]
        self.assertEqual(evaluate(canary, {"needs": {"swift-canary-fleet": {"outputs": {"verdict": ""}}}}), 20)
        self.assertEqual(jobs["cmux-scheme-compile"]["timeout-minutes"], 60)

    def test_the_placement_writes_no_hosted_route(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            placed = cascade.place(env(), (), self.INCIDENT_LIVE, self.INCIDENT_QUEUED, self.incident_seen())
            cascade.write(placed, {"GITHUB_OUTPUT": str(output)})
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
        self.assertNotIn("hosted_jobs", lines)
        self.assertNotIn("hosted_runner", lines)
        self.assertNotIn(HOSTED, lines.values())
        self.assertEqual((lines["blacksmith_12_jobs"], lines["blacksmith_6_jobs"]), ("", ""))


class FeedNeverHosted(unittest.TestCase):
    """Leo, 2026-10-27: "THE GITHUB HOSTED MACS / ARE THE SLOWEST THINGS". No DEV, nightly or promote path
    resolves to hosted macos-26: a run with FRESH_JOBS places nothing there, whatever Blacksmith's state."""

    def test_no_feed_run_places_a_job_on_hosted(self):
        runs = " fast-tier swift-canary cmux-scheme-compile release-compile swift-test daemon-test generated-files "
        waits = (0.0, float(cascade.FRESH_STALL_MINUTES), float(cascade.STALL_MINUTES) + 60)
        counts = (None, ({LARGE: 0, SMALL: 0}, None), ({LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0}),
                  ({LARGE: 5, SMALL: 10}, {LARGE: 0, SMALL: 0}), ({LARGE: 0, SMALL: 0}, {LARGE: 9, SMALL: 40}))
        for fresh in ("cmux-scheme-compile", "release-compile"):
            for count in counts:
                live, waiting = count if count is not None else (None, None)
                for large, small in ((a, b) for a in waits for b in waits):
                    for owned in ((), ("fast-tier",)):
                        seen = cascade.Seen(waits={LARGE: large, SMALL: small})
                        with self.subTest(fresh=fresh, live=live, waiting=waiting, waits=(large, small), owned=owned):
                            placed = cascade.place(env(CASCADE_RUNS=runs, FRESH_JOBS=fresh), owned, live, waiting,
                                                   seen)
                            self.assertEqual(placed.jobs.get(HOSTED, ()), ())
                            self.assertFalse(set(placed.jobs.get(HOSTED, ())) & set(cascade.CASCADE_JOBS))

    def test_no_feed_compile_reads_the_hosted_route(self):
        jobs = workflow_document(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        for name in ("cmux-scheme-compile", "release-compile"):
            with self.subTest(job=name):
                self.assertNotIn("hosted_runner", str(runs_on_of(jobs[name])))
                self.assertNotIn("hosted_jobs", str(runs_on_of(jobs[name])))
                self.assertNotIn("hosted", str(env_of(jobs[name]).get("CMUX_NEXT_RUNNER", "")))
                self.assertNotIn("hosted_jobs", str(jobs[name].get("timeout-minutes", "")))


class Rerun(unittest.TestCase):
    """The rescue's full re-run (attempt 2 by github-actions[bot]) is placed afresh.

    Until 2026-10-26 every attempt after 1 skipped the placement's steps, so the re-run's outputs were
    empty and its cascade jobs rejoined the end of the side queue they had waited in. Run 40287033454's
    DEV Release compile (DEV daily 7cf3398a) waited on glaeda-side-std-xcode-26.6 from 07:39Z and a
    mini refused it at 08:02Z; a re-run would have queued there again.
    """

    RUNS = " cmux-scheme-compile "

    def rerun(self, **overrides: str) -> dict:
        return env(**{"CASCADE_RUNS": self.RUNS, "GITHUB_RUN_ATTEMPT": "2", "GITHUB_TRIGGERING_ACTOR": BOT,
                      **overrides})

    def test_the_rescues_attempt_2_reads_what_is_free_now(self):
        live, waiting = {LARGE: 0, SMALL: 5}, {LARGE: 0, SMALL: 0}
        self.assertTrue(cascade.bot_rerun(self.rerun()))
        self.assertEqual(cascade.skipped(self.rerun()), "")
        result = cascade.place(self.rerun(), (), live, waiting)
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("cmux-scheme-compile",)}))
        self.assertIn("the rescue's re-run (attempt 2) is placed afresh", result.why)
        # The same pool rule as attempt 1: with a queue, 6 vCPU; with no room, the owned label.
        self.assertEqual(cascade.place(self.rerun(), (), live, {LARGE: 0, SMALL: 1}).jobs,
                         none_placed(**{SMALL: ("cmux-scheme-compile",)}))
        self.assertEqual(cascade.place(self.rerun(), (), {LARGE: 0, SMALL: 10}, waiting).jobs, none_placed())

    def test_the_rescues_attempt_3_is_placed_afresh_too(self):
        # cmux#40330's run 42858473381: attempt 2 was placed at 17:32Z while Blacksmith 6 vCPU was stalled, so its
        # fast tier stayed on the owned side label and waited hours. The rescue's attempt 3 (owned_pool_rescue's
        # re-placement after OWNED_REPLACE_MINUTES) reads what is free when it starts, as attempt 2 does.
        live, waiting = {LARGE: 0, SMALL: 5}, {LARGE: 0, SMALL: 0}
        values = self.rerun(GITHUB_RUN_ATTEMPT="3")
        self.assertTrue(cascade.bot_rerun(values))
        self.assertTrue(cascade.bot_rerun(self.rerun(GITHUB_RUN_ATTEMPT="3", GITHUB_TRIGGERING_ACTOR="cmux-bot[bot]")))
        self.assertEqual(cascade.skipped(values), "")
        result = cascade.place(values, (), live, waiting)
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("cmux-scheme-compile",)}))
        self.assertIn("the rescue's re-run (attempt 3) is placed afresh", result.why)
        # Every later bot attempt is placed afresh too: run 43716323834's attempt 5 (#43733, 2026-11-15) took the
        # side label again while the gui label had nothing queued.
        for attempt in ("4", "5", "9"):
            with self.subTest(attempt=attempt):
                self.assertTrue(cascade.bot_rerun(self.rerun(GITHUB_RUN_ATTEMPT=attempt)))
                self.assertEqual(cascade.skipped(self.rerun(GITHUB_RUN_ATTEMPT=attempt)), "")

    def test_a_persons_rerun_keeps_its_route(self):
        free = {LARGE: 0, SMALL: 0}
        for attempt, actor in (("2", "teamleaderleo"), ("5", "teamleaderleo"), ("3", "teamleaderleo"), ("2", "")):
            with self.subTest(attempt=attempt, actor=actor):
                overrides = self.rerun(GITHUB_RUN_ATTEMPT=attempt, GITHUB_TRIGGERING_ACTOR=actor)
                self.assertFalse(cascade.bot_rerun(overrides))
                self.assertEqual(cascade.skipped(overrides), "a person re-run keeps its own route")
                self.assertEqual(cascade.place(overrides, (), free, free).jobs, none_placed())

    def test_an_idle_mini_still_comes_first_on_the_rerun(self):
        # A re-run job no Blacksmith label lists takes the overflow label before the side label, so while
        # an idle mini would take one the overflow is empty and that job takes the side label.
        runs = " fast-tier cmux-scheme-compile "
        free = {LARGE: 0, SMALL: 0}
        result = cascade.place(self.rerun(CASCADE_RUNS=runs), ("fast-tier",), free, free)
        self.assertEqual(result.jobs, none_placed(**{LARGE: ("cmux-scheme-compile",)}))
        self.assertEqual(result.retry_runner, "")
        self.assertIn("an idle mini takes the re-run", result.why)
        # With no idle mini the overflow is the free label, as on attempt 1.
        self.assertEqual(cascade.place(self.rerun(CASCADE_RUNS=runs), (), free, free).retry_runner, SMALL)

    @staticmethod
    def step_run(step: dict) -> str:
        """The step's shell: its `run`, or the script it names (`bash -e scripts/ci/cmux-next-steps/X.sh`), inline."""
        run = step["run"]
        named = re.fullmatch(r"bash -e (scripts/ci/cmux-next-steps/\S+\.sh)\s*", run)
        return (ROOT / named.group(1)).read_text(encoding="utf-8") if named else run

    def placement_job(self) -> dict:
        return workflow_document(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["macos-placement"]

    def route_context(self, attempt: str, actor: str) -> dict:
        context = github_context("workflow_dispatch", CI_PR_POOL_OWNED="1", CI_SIDE_LANE_RUNNER=SIDE,
                                 MACOS_RUNNER_26=SMALL)
        context["github"].update(repository="manaflow-ai/cmux", run_attempt=attempt, triggering_actor=actor)
        return context

    def test_the_placement_steps_run_on_the_rescues_rerun_only(self):
        workflow = workflow_document(WORKFLOW.read_text(encoding="utf-8"))
        job = workflow["jobs"]["macos-placement"]
        own, shared = env_of(job)["CMUX_NEXT_SIDE_ROUTE"], workflow["env"]["CMUX_NEXT_SIDE_ROUTE"]
        for attempt, actor, expected in (("1", "teamleaderleo", SIDE), ("2", BOT, SIDE), ("3", BOT, SIDE),
                                         ("2", "teamleaderleo", SIDE), ("4", BOT, SIDE), ("5", BOT, SIDE)):
            with self.subTest(attempt=attempt, actor=actor):
                context = self.route_context(attempt, actor)
                self.assertEqual(evaluate(own, context), expected)
                # Every other case is the workflow's route, which the Mac jobs restate.
                if actor != BOT:
                    self.assertEqual(evaluate(own, context), evaluate(shared, context))
                # The job itself runs on attempt 1 and on every bot attempt; the rescue on main reads this text.
                self.assertIn("(github.run_attempt == 1 || contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), github.triggering_actor))",
                              job["if"])
                self.assertNotIn("run_attempt <= 3", job["if"])
        place = next(step for step in job["steps"] if step.get("id") == "place")
        self.assertEqual(place["env"]["SIDE_LABEL"], "${{ env.CMUX_NEXT_SIDE_ROUTE }}")

    def test_the_rerun_writes_the_cascade_and_only_its_allocated_side_route(self):
        place = next(step for step in self.placement_job()["steps"] if step.get("id") == "place")
        call = "python3 scripts/ci/side_lane_placement.py\n"
        self.assertEqual(self.step_run(place).count(call), 1)
        shell = self.step_run(place).replace(call, ":\n")
        idle = {"name": "mini", "status": "online", "busy": False,
                "labels": [{"name": label} for label in ("self-hosted", "glaeda-light-xcode-26.6", SIDE)]}
        for attempt, actor in (("2", BOT), ("1", "teamleaderleo")):
            with self.subTest(attempt=attempt), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                values = env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output),
                             GITHUB_RUN_ATTEMPT=attempt, GITHUB_TRIGGERING_ACTOR=actor,
                             CASCADE_RUNS=" swift-canary cmux-scheme-compile ")
                fake = mock.Mock()
                fake.return_value.runners.return_value = [idle]
                with mock.patch.object(placement.pool, "GitHub", fake), \
                        mock.patch.object(placement.cascade, "read",
                                          return_value=({LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0}, None)), \
                        contextlib.redirect_stdout(io.StringIO()):
                    placement.main(values)
                subprocess.run(["bash", "-e", "-c", shell], check=True,
                               env={"PATH": os.environ.get("PATH", "/usr/bin:/bin"), **values}, stdin=subprocess.DEVNULL)
                lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
                # The idle mini races for the canary; the scheme compile gets 12 vCPU either way.
                self.assertEqual(lines["owned_jobs"], " fast-tier ")
                self.assertEqual(lines["blacksmith_12_jobs"], " cmux-scheme-compile ")
                routes = ("fast_runner", "gateway_runner", "gateway_attempt", "nightly_runner_ready")
                if attempt == "2":
                    # The fast and gateway jobs keep the routes a re-run always had.
                    self.assertEqual({key: lines[key] for key in routes if key in lines}, {})
                    # No GUI or session runner is idle (the mini carries none), so the GUI jobs take Blacksmith.
                    self.assertEqual({key: lines[key] for key in ("gui_runner", "session_runner", "free_gui_runner",
                                                                    "free_session_runner")},
                                     dict.fromkeys(("gui_runner", "session_runner", "free_gui_runner",
                                                    "free_session_runner"), ""))
                    self.assertEqual(lines["gui_overflow"], SMALL)
                    self.assertEqual(lines["retry_runner"], "")
                    self.assertEqual(lines["runner"], SIDE)
                else:
                    self.assertEqual(lines["runner"], SIDE)

    def test_bot_fast_tier_uses_actual_fresh_owned_placement(self):
        idle = {"name": "side-mini", "status": "online", "busy": False,
                "labels": [{"name": label} for label in ("self-hosted", "glaeda-light-xcode-26.6", SIDE)]}
        runs_on = runs_on_of(workflow_document(WORKFLOW.read_text())["jobs"]["fast-tier"])
        for runners, expected in (([idle], SIDE), ([], SIDE)):
            with self.subTest(idle=bool(runners)):
                outputs = self.rerun_outputs(runners, {LARGE: 5, SMALL: 10}, {LARGE: 10, SMALL: 10},
                                             CASCADE_RUNS=" fast-tier ")
                context = self.route_context("2", BOT)
                outputs["placed_attempt"] = evaluate(self.placement_job()["outputs"]["placed_attempt"], context)
                context["needs"] = {"macos-placement": {"outputs": outputs}}
                self.assertEqual(evaluate(runs_on, context), expected)
                # A carried reading (a re-run of failed jobs) never keeps the owned label (CarriedPlacement).
                outputs["placed_attempt"] = "1"
                self.assertEqual(evaluate(runs_on, context), SIDE)

    def rerun_outputs(self, runners: list, live: dict, waiting: dict, **extra: str) -> dict:
        """placement.main() on the bot's attempt 2, then the step's shell, as the runner runs them."""
        place = next(step for step in self.placement_job()["steps"] if step.get("id") == "place")
        call = "python3 scripts/ci/side_lane_placement.py\n"
        shell = self.step_run(place).replace(call, ":\n")
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            values = env(**{"ROUTE_TOKEN": "t", "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                            "GITHUB_OUTPUT": str(output), "GITHUB_RUN_ATTEMPT": "2",
                            "GITHUB_TRIGGERING_ACTOR": BOT, **extra})
            fake = mock.Mock()
            fake.return_value.runners.return_value = runners
            with mock.patch.object(placement.pool, "GitHub", fake), \
                    mock.patch.object(placement.cascade, "read", return_value=(live, waiting, None)), \
                    contextlib.redirect_stdout(io.StringIO()):
                placement.main(values)
            subprocess.run(["bash", "-e", "-c", shell], check=True, cwd=ROOT,
                           env={"PATH": os.environ.get("PATH", "/usr/bin:/bin"), **values}, stdin=subprocess.DEVNULL)
            return dict(line.split("=", 1) for line in output.read_text().splitlines())

    def test_the_rerun_counts_idle_minis_only_on_the_label_it_asks_for(self):
        # Review of #25707: attempt 1 counts a wider class's idle runners (side_route()), but a re-run's
        # cascade jobs fall back to SIDE_LABEL itself, so an idle std mini is no room for a light re-run.
        std = SIDE.replace("-light-", "-std-")
        idle_std = {"name": "std-mini", "status": "online", "busy": False,
                    "labels": [{"name": label} for label in ("self-hosted", "glaeda-std-xcode-26.6", std)]}
        busy_light = {"name": "light-mini", "status": "online", "busy": True,
                      "labels": [{"name": label} for label in ("self-hosted", "glaeda-light-xcode-26.6", SIDE)]}
        free = {LARGE: 0, SMALL: 0}
        lines = self.rerun_outputs([idle_std, busy_light], free, dict(free), CASCADE_RUNS=" cmux-scheme-compile ")
        self.assertEqual(lines["owned_jobs"], "")
        self.assertEqual(lines["blacksmith_12_jobs"], " cmux-scheme-compile ")
        self.assertEqual(lines["runner"], "")

    def test_a_feat_push_rerun_places_no_release_compile(self):
        # Its runs-on reads the placement on attempt 1 only and takes 6 vCPU on a re-run, so a slot
        # placed for it would be spent on nothing.
        free = {LARGE: 0, SMALL: 0}
        runs = " cmux-scheme-compile release-compile "
        push = self.rerun_outputs([], free, dict(free), CASCADE_RUNS=runs, GITHUB_EVENT_NAME="push",
                                  GITHUB_REF="refs/heads/feat-cmux-next")
        self.assertEqual(push["blacksmith_12_jobs"], " cmux-scheme-compile ")
        self.assertEqual(push["blacksmith_6_jobs"], "")
        dispatch = self.rerun_outputs([], free, dict(free), CASCADE_RUNS=runs, GITHUB_EVENT_NAME="workflow_dispatch",
                                      GITHUB_REF="refs/heads/feat-cmux-next")
        self.assertEqual(dispatch["blacksmith_12_jobs"], " cmux-scheme-compile release-compile ")
        jobs = workflow_document(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        context = Wiring().context("2", BOT, large=" release-compile ", runner="")
        context["github"].update(event_name="push", ref="refs/heads/feat-cmux-next", event={})
        context["needs"]["release-compile-fast"] = {"result": "skipped", "outputs": {"verdict": ""}}
        self.assertEqual(evaluate(runs_on_of(jobs["release-compile"]), context), SIDE)
        # 6 vCPU fresh-stalled (next_macos_cascade.fresh_stalled()): the re-run takes the owned label instead.
        # (A feat-cmux-next push's re-run lists no release-compile on a Blacksmith label, as above.)
        context["needs"]["macos-placement"]["outputs"].update(fresh_stalled=f" {SMALL} ", blacksmith_12_jobs="")
        for key in ("runs-on", "CMUX_NEXT_RUNNER"):
            expression = runs_on_of(jobs["release-compile"]) if key == "runs-on" else env_of(jobs["release-compile"])[key]
            self.assertEqual(evaluate(expression, context), SIDE, key)
        # The same with the fleet fast check failed with no verdict, and a carried (older) placement keeps 6 vCPU.
        context["needs"]["release-compile-fast"] = {"result": "failure", "outputs": {"verdict": ""}}
        self.assertEqual(evaluate(runs_on_of(jobs["release-compile"]), context), SIDE)
        context["needs"]["macos-placement"]["outputs"]["placed_attempt"] = "1"
        self.assertEqual(evaluate(runs_on_of(jobs["release-compile"]), context), SIDE)

    def test_a_feat_push_rerun_counts_no_idle_mini_for_release_compile(self):
        # Review of #25707: JOBS lists release-compile first, so an idle mini counted for it left the
        # scheme compile on the owned label with no mini to take it.
        idle = {"name": "light-mini", "status": "online", "busy": False,
                "labels": [{"name": label} for label in ("self-hosted", "glaeda-light-xcode-26.6", SIDE)]}
        free = {LARGE: 0, SMALL: 0}
        push = self.rerun_outputs([idle], free, dict(free), JOBS="release-compile cmux-scheme-compile",
                                  CASCADE_RUNS=" cmux-scheme-compile release-compile ", GITHUB_EVENT_NAME="push",
                                  GITHUB_REF="refs/heads/feat-cmux-next")
        self.assertEqual(push["owned_jobs"], " cmux-scheme-compile ")
        self.assertEqual(push["blacksmith_12_jobs"], "")
        self.assertEqual(push["blacksmith_6_jobs"], "")

    def test_the_rescues_dev_compile_leaves_the_queue_when_counts_are_unread(self):
        # #25739 sends a DEV daily's compile to the last resort (6 vCPU, never hosted) when attempt 1 cannot read the
        # counts; the rescue's attempt 2 is placed afresh, so it reads FRESH_JOBS too, and a person's re-run does not.
        place = next(step for step in self.placement_job()["steps"] if step.get("id") == "place")
        fresh = place["env"]["FRESH_JOBS"]
        context = github_context("workflow_dispatch", ref="refs/heads/feat-cmux-next")
        context["inputs"] = {"dev_daily": True}
        for attempt, actor, expected in (("1", "teamleaderleo", "cmux-scheme-compile"),
                                         ("2", BOT, "cmux-scheme-compile"), ("2", "teamleaderleo", ""),
                                         ("3", BOT, "cmux-scheme-compile"), ("5", BOT, "cmux-scheme-compile"),
                                         ("4", "teamleaderleo", "")):
            with self.subTest(attempt=attempt, actor=actor):
                context["github"].update(run_attempt=attempt, triggering_actor=actor)
                self.assertEqual(evaluate(fresh, context), expected)
        values = self.rerun(JOBS="cmux-scheme-compile", FRESH_JOBS="cmux-scheme-compile")
        placed = cascade.place(values, (), None, None)
        self.assertEqual(placed.jobs[SMALL], ("cmux-scheme-compile",))
        self.assertNotIn(HOSTED, placed.jobs)
        # The workflow's own JOBS, through main(): idle_placement() names the first JOBS (here skipped ones)
        # once per idle mini, so `owned` is the idle-mini count. With no idle mini the compile takes the last
        # resort (6 vCPU); with one, it stays on the side label, where that mini takes it.
        jobs = self.placement_job()["steps"]
        jobs = next(step for step in jobs if step.get("id") == "place")["env"]["JOBS"]
        self.assertTrue(jobs.startswith("fast-tier swift-canary cmux-scheme-compile"))
        idle = {"name": "side-mini", "status": "online", "busy": False,
                "labels": [{"name": label} for label in ("self-hosted", "glaeda-light-xcode-26.6", SIDE)]}
        for runners, small, owned in (([], " cmux-scheme-compile ", ""),
                                     ([idle], "", " fast-tier "),
                                     ([idle, dict(idle, name="side-mini-2")], "", " fast-tier swift-canary ")):
            with self.subTest(idle=len(runners)):
                lines = self.rerun_outputs(runners, None, None, JOBS=jobs, CASCADE_RUNS=" cmux-scheme-compile ",
                                           FRESH_JOBS="cmux-scheme-compile", GITHUB_EVENT_NAME="workflow_dispatch",
                                           GITHUB_REF="refs/heads/feat-cmux-next")
                self.assertEqual(lines["owned_jobs"], owned)
                self.assertNotIn("hosted_jobs", lines)
                self.assertEqual(lines["blacksmith_6_jobs"], small)

    def test_an_older_trusted_placement_writes_nothing_on_the_rerun(self):
        # Review of #25707: the steps check out the base's script. One that predates rerun_main() would
        # write owned, GUI, session and gateway routes on attempt 2; the step's shell runs none of it.
        place = next(step for step in self.placement_job()["steps"] if step.get("id") == "place")
        with tempfile.TemporaryDirectory() as tmp:
            scripts = Path(tmp) / "scripts/ci"
            scripts.mkdir(parents=True)
            (scripts / "side_lane_placement.py").write_text(
                "import os\nopen(os.environ['GITHUB_OUTPUT'], 'a').write('runner=x\\ngui_runner=y\\n')\n")
            output = Path(tmp) / "out"
            output.write_text("")
            for attempt, written in (("2", ""), ("1", "runner=x\ngui_runner=y\n")):
                with self.subTest(attempt=attempt):
                    output.write_text("")
                    subprocess.run(["bash", "-e", "-c", self.step_run(place)], check=True, cwd=tmp, capture_output=True,
                                   env={"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "GITHUB_OUTPUT": str(output),
                                        "GITHUB_RUN_ATTEMPT": attempt, "SIDE_LABEL": SIDE}, stdin=subprocess.DEVNULL)
                    self.assertEqual(output.read_text(), written)

    def test_a_placement_with_no_gui_decision_sends_the_gui_jobs_to_the_last_resort(self):
        """Review of #28605 at 69c89e2c982: removing the `runner != ''` leg let a placement that names no GUI route
        and no GUI overflow (a trusted base predating the sized gui_overflow, or a runner read that failed closed)
        send attempt 1's GUI jobs to the owned GUI queue. The step's shell names Blacksmith 6 vCPU for them then."""
        workflow = workflow_document(WORKFLOW.read_text(encoding="utf-8"))
        place = next(step for step in workflow["jobs"]["macos-placement"]["steps"] if step.get("id") == "place")
        outputs = workflow["jobs"]["macos-placement"]["outputs"]
        cases = (("runner=\ngui_runner=\ngui_overflow=\n", GUI_LAST_RESORT), ("", GUI_LAST_RESORT),
                 (f"gui_runner={GUI}\n", GUI), (f"gui_overflow={LARGE}\n", LARGE))
        with tempfile.TemporaryDirectory() as tmp:
            scripts = Path(tmp) / "scripts/ci"
            scripts.mkdir(parents=True)
            output = Path(tmp) / "out"
            for written, expected in cases:
                with self.subTest(written=written):
                    (scripts / "side_lane_placement.py").write_text(
                        f"import os\nopen(os.environ['GITHUB_OUTPUT'], 'a').write({written!r})\n")
                    output.write_text("")
                    subprocess.run(["bash", "-e", "-c", self.step_run(place)], check=True, cwd=tmp, capture_output=True,
                                   env={"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "GITHUB_OUTPUT": str(output),
                                        "GITHUB_RUN_ATTEMPT": "1", "SIDE_LABEL": SIDE,
                                        "GUI_LAST_RESORT": evaluate(place["env"]["GUI_LAST_RESORT"],
                                                                    self.route_context("1", "teamleaderleo"))}, stdin=subprocess.DEVNULL)
                    # GitHub keeps an output's last value.
                    step = dict(line.split("=", 1) for line in output.read_text().splitlines())
                    context = self.route_context("1", "teamleaderleo")
                    # Display placement remains in use on pushes; PR jobs use the side cascade.
                    context["github"]["event_name"] = "push"
                    context["needs"] = {"macos-placement": {"outputs": {
                        key: step.get(key, "") for key in ("runner", "gui_runner", "session_runner", "gui_overflow",
                                                           "free_gui_runner", "free_session_runner",
                                                           "session_lane_runner")}}}
                    context["needs"]["macos-placement"]["outputs"]["placed_attempt"] = evaluate(
                        outputs["placed_attempt"], context)
                    for name in ("swift-test", "daemon-test", "generated-files"):
                        self.assertEqual(evaluate(runs_on_of(workflow["jobs"][name]), context), expected, name)

    def test_a_failed_placement_sends_the_heavy_jobs_to_mac_std_not_the_gui_pool(self):
        """note-123, run 48652172796 (12-10): the placement step failed and set only placed_attempt, so every job fell
        to its runs-on last resort; daemon tests on mac-gui took a mini's only GUI listener and were refused for disk
        (cmux#79844). swift-test and daemon-test now fall to mac-std; generated-files keeps the GUI last resort."""
        workflow = workflow_document(WORKFLOW.read_text(encoding="utf-8"))
        context = self.route_context("1", "teamleaderleo")
        context["github"]["event_name"] = "workflow_dispatch"
        context["needs"] = {"macos-placement": {"outputs": {"placed_attempt": "1"}}}
        for name, want in (("swift-test", "mac-std"), ("daemon-test", "mac-std"), ("generated-files", GUI_LAST_RESORT)):
            self.assertEqual(evaluate(runs_on_of(workflow["jobs"][name]), context), want, name)

    def test_a_rerun_of_failed_jobs_never_takes_a_carried_blacksmith_reading(self):
        """Run 40398277457 (2026-10-26, #25446): the rescue re-ran the failed jobs as attempt 2 by
        github-actions[bot], so macos-placement was carried from attempt 1 (started 20:44:52) with its
        outputs. The Release compile read that 39-minute-old blacksmith_6_jobs, took
        blacksmith-6vcpu-macos-26, sat 55 minutes with no runner and was cancelled by the queue janitor.
        placed_attempt names the attempt a reading belongs to; a carried one routes to the owned label."""
        workflow = workflow_document(WORKFLOW.read_text(encoding="utf-8"))
        self.assertEqual(workflow["jobs"]["macos-placement"]["outputs"]["placed_attempt"], "${{ github.run_attempt }}")
        gate = "needs.macos-placement.outputs.placed_attempt == format('{0}', github.run_attempt)"
        text = WORKFLOW.read_text(encoding="utf-8")
        # Every read of a placement-time Blacksmith or retry reading carries the gate.
        for key in ("blacksmith_12_jobs", "blacksmith_6_jobs", "retry_runner"):
            for match in re.finditer(r"[^|\n]*needs\.macos-placement\.outputs\." + key + r"\b[^|\n]*", text):
                line = text[:match.start()].count("\n") + 1
                with self.subTest(key=key, line=line):
                    self.assertIn(gate, match.group(0))
        wiring = Wiring()
        jobs = workflow["jobs"]
        for name in CASCADED:
            for attempt in ("2", "3", "4"):
                for actor in (BOT, "teamleaderleo"):
                    for key in ("large", "small", "retry", "hosted"):
                        value = {"large": f" {name} ", "small": f" {name} ", "hosted": f" {name} ",
                                 "retry": SMALL}[key]
                        with self.subTest(job=name, attempt=attempt, actor=actor, reading=key):
                            context = wiring.context(attempt, actor, runner="", placed="1", **{key: value})
                            for expression in (runs_on_of(jobs[name]), env_of(jobs[name]).get("CMUX_NEXT_RUNNER")):
                                if expression is None:
                                    continue
                                # Exactly the label it takes with no reading at all: the owned side label
                                # (attempts 2 and 3), or attempt 4's configured fallback.
                                self.assertEqual(evaluate(expression, context),
                                                 evaluate(expression, wiring.context(attempt, actor, runner="",
                                                                                     placed="1")))
                    # The same reading, fresh (the bot's attempt 2 placed afresh), is taken.
                    if actor == BOT:
                        fresh = wiring.context("2", BOT, runner="", small=f" {name} ")
                        self.assertEqual(evaluate(runs_on_of(jobs[name]), fresh), SIDE, name)

    def test_the_rerun_scheme_compile_takes_the_fresh_slot(self):
        jobs = workflow_document(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        runs_on = runs_on_of(jobs["cmux-scheme-compile"])
        wiring = Wiring()
        self.assertEqual(evaluate(runs_on, wiring.context("2", BOT, small=" cmux-scheme-compile ", runner="")), SIDE)
        large = wiring.context("2", BOT, large=" cmux-scheme-compile ", runner="")
        self.assertEqual(evaluate(runs_on, large), SIDE)
        # No slot and no overflow: the owned side label, where an idle mini (or the queue) takes it.
        self.assertEqual(evaluate(runs_on, wiring.context("2", BOT, runner="")), SIDE)


class Wiring(unittest.TestCase):
    def setUp(self):
        self.jobs = _parse_workflow(WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    def context(self, attempt: str = "1", actor: str = "teamleaderleo", large: str = "", small: str = "",
                retry: str = "", runner: str = SIDE, fork: bool = False, hosted: str = "",
                placed: str | None = None) -> dict:
        context = github_context("pull_request", ref="refs/pull/1/merge", CI_PR_POOL_OWNED="1",
                                 CI_SIDE_LANE_RUNNER=SIDE, MACOS_RUNNER_26=LARGE)
        context["vars"].pop("MACOS_RUNNER_PR", None)
        head = "someone/cmux" if fork else "manaflow-ai/cmux"
        context["github"].update(repository="manaflow-ai/cmux", run_attempt=attempt, triggering_actor=actor,
                                 event={"pull_request": {"head": {"repo": {"full_name": head}},
                                                         "labels": [{"name": "full-ci"}]}})
        context["needs"] = {"macos-placement": {"outputs": {
            "runner": runner, "gui_runner": GUI if runner else "", "fallback_jobs": "", "owned_jobs": " fast-tier ",
            "blacksmith_12_jobs": large, "blacksmith_6_jobs": small, "retry_runner": retry,
            "retry_jobs": " fast-tier swift-canary cmux-scheme-compile release-compile swift-test daemon-test generated-files " if retry else "",
            "hosted_jobs": hosted, "hosted_runner": HOSTED if hosted else "",
            # The attempt the placement ran in: by default where it really runs (attempt 1, the bot's
            # attempt 2); any other attempt carries attempt 1's job and outputs.
            "placed_attempt": placed if placed is not None else (
                attempt if attempt == "1" or attempt in ("2", "3") and actor == BOT else "1")}}}
        return context

    def test_same_tree_pr_bot_rerun_uses_its_selected_blacksmith_pool(self):
        if "inputs.same_tree_origin == 'pull_request'" not in runs_on_of(self.jobs[GUI_JOBS[0]]):
            self.skipTest("same-tree PR rescue routing is not in this cmux workflow copy yet")
        for name in GUI_JOBS:
            for actor in ("github-actions[bot]", "cmux-bot[bot]"):
                for key, label in (("small", SMALL), ("large", LARGE)):
                    context = self.context("2", actor, placed="2", **{key: f" {name} "})
                    context["github"].update(event_name="workflow_dispatch", event={})
                    context["inputs"] = {"same_tree_origin": "pull_request"}
                    context["vars"]["CI_BLACKSMITH_MACOS"] = "pr-rescue"
                    context["needs"]["macos-placement"]["outputs"].update(
                        rescue_runner_12=LARGE, rescue_runner_6=SMALL)
                    job = self.jobs[name]
                    expressions = {"runs-on": runs_on_of(job)}
                    expressions.update({key: value for key, value in env_of(job).items()
                                        if key in ("CMUX_NEXT_RUNNER", "CMUX_NEXT_SIDE_ROUTE")})
                    for where, expression in expressions.items():
                        with self.subTest(job=name, actor=actor, pool=key, where=where):
                            self.assertEqual(evaluate(expression, context), label)

    def test_a_later_bot_attempt_takes_the_blacksmith_slot_its_own_placement_found(self):
        # macos-placement runs on every rescue bot attempt (run 43716323834's attempt 5, #43733), so each placed
        # output of that attempt is honored: a job its cascade put on Blacksmith takes Blacksmith, never the deeper
        # side label through deferred_runner.
        for name in (*CASCADED, "swift-test", "daemon-test", "generated-files"):
            for attempt in ("4", "5"):
                for key, label in (("small", SIDE), ("large", SIDE)):
                    context = self.context(attempt, BOT, runner="", placed=attempt, **{key: f" {name} "})
                    context["needs"]["macos-placement"]["outputs"]["deferred_runner"] = SIDE
                    for expression in (runs_on_of(self.jobs[name]), env_of(self.jobs[name]).get("CMUX_NEXT_RUNNER")):
                        if expression is None:
                            continue
                        with self.subTest(job=name, attempt=attempt, reading=key):
                            self.assertEqual(evaluate(expression, context), label)

    def test_attempt_1_takes_the_blacksmith_slot_the_placement_found(self):
        for name in CASCADED:
            runs_on = runs_on_of(self.jobs[name])
            with self.subTest(job=name):
                # Every cascade job, the PR's Release compile included, takes the slot the placement found, which
                # is the side lane while vars.CI_SIDE_LANE_RUNNER is set (cmux#75070; SaturatedOwnedPool reads it unset):
                # the placement gives one only when no idle mini took the job, and the side label (`runner`)
                # is set whether or not a mini is free, so reading it first is a queue with no way off it.
                self.assertEqual(evaluate(runs_on, self.context(large=f" x {name} ")), SIDE)
                self.assertEqual(evaluate(runs_on, self.context(small=f" {name} y ")), SIDE)
                self.assertEqual(evaluate(runs_on, self.context(runner="", large=f" x {name} ")), SIDE)
                self.assertEqual(evaluate(runs_on, self.context(runner="", small=f" {name} y ")), SIDE)
                # Whole keys only: another job's slot is not this job's.
                self.assertEqual(evaluate(runs_on, self.context(large=f" {name}-x ", small=f" x{name} ")), SIDE)
                self.assertEqual(evaluate(runs_on, self.context()), SIDE)
                # The bot's attempt 2 (the rescue moved a stuck sibling) keeps the slot.
                self.assertEqual(evaluate(runs_on, self.context("2", BOT, large=f" {name} ")), SIDE)
                # A person's later retry reuses neither attempt 1's slot nor its reading: it takes the side lane,
                # the way a carried placement does (CarriedPlacement; Blacksmith until cmux#75070).
                self.assertEqual(evaluate(runs_on, self.context("2", large=f" {name} ")), SIDE)
                self.assertEqual(evaluate(runs_on, self.context("3", large=f" {name} ")), SIDE)
                self.assertEqual(evaluate(runs_on, self.context(fork=True, large=f" {name} ")), HOSTED)  # #68244: a fork takes hosted

    def test_release_compile_pr_takes_an_idle_mini_else_the_placements_blacksmith_slot(self):
        """#25514 read the side label first for a same-repository PR's Release compile, calling it the free
        owned-Mac route. It is the side label busy or not, so on a saturated fleet the compile queued there
        with nothing to move it. An idle mini still comes first: the placement lists the compile for a
        Blacksmith label only when no idle mini took it."""
        runs_on = runs_on_of(self.jobs["release-compile"])
        self.assertEqual(env_of(self.jobs["release-compile"])["CMUX_NEXT_RUNNER"], runs_on)
        side = "glaeda-side-std-xcode-26.6"
        self.assertEqual(evaluate(runs_on, self.context(runner=side)), side)
        self.assertEqual(evaluate(runs_on, self.context(runner=side, large=" release-compile ")), SIDE)
        self.assertEqual(evaluate(runs_on, self.context(runner=side, small=" release-compile ")), SIDE)
        self.assertEqual(evaluate(runs_on, self.context(runner="", large=" release-compile ")), SIDE)

    def test_no_attempt_takes_a_hosted_spill(self):
        """An old placement's hosted_jobs/hosted_runner (a PR on an older base) is never read: the Mac jobs
        route as if it were empty (Leo, 2026-10-27: "THE GITHUB HOSTED MACS / ARE THE SLOWEST THINGS")."""
        for name in CASCADED:
            for expression in (runs_on_of(self.jobs[name]), env_of(self.jobs[name]).get("CMUX_NEXT_RUNNER")):
                if expression is None:
                    continue
                with self.subTest(job=name):
                    self.assertEqual(evaluate(expression, self.context(hosted=f" x {name} ")),
                                     evaluate(expression, self.context()))
                    self.assertEqual(evaluate(expression, self.context("2", BOT, hosted=f" {name} ")),
                                     evaluate(expression, self.context("2", BOT)))
                    self.assertEqual(evaluate(expression, self.context(fork=True, hosted=f" {name} ")), HOSTED)  # #68244

    def test_a_feat_push_release_compile_uses_a_free_fleet_mac_then_the_side_lane(self):
        runs_on = runs_on_of(self.jobs["release-compile"])

        def push(**outputs: str) -> dict:
            context = self.context(**outputs)
            context["github"].update(event_name="push", ref="refs/heads/feat-cmux-next")
            context["github"]["event"] = {}
            context["vars"]["CI_NEXT_PROMOTE_POOL"] = PROMOTE
            return context

        # An idle owned Mac wins: the cascade then gives the compile no Blacksmith slot and it takes the
        # owned label. The cascade places it on Blacksmith only when no idle mini took it, so its slot comes
        # before the owned label, which is then a queue (2026-10-26: 10-40 min on the std side label).
        self.assertEqual(evaluate(runs_on, push(runner="free-owned-mac")), "free-owned-mac")
        self.assertEqual(evaluate(runs_on, push()), SIDE)
        self.assertEqual(evaluate(runs_on, push(runner="")), SIDE)
        self.assertEqual(evaluate(runs_on, push(large=" release-compile ")), SIDE)
        self.assertEqual(evaluate(runs_on, push(small=" release-compile ")), SIDE)
        self.assertEqual(evaluate(runs_on, push(runner="", large=" release-compile ")), SIDE)
        self.assertEqual(evaluate(runs_on, push(runner="", small=" release-compile ")), SIDE)
        # Another job's slot is not the Release compile's.
        self.assertEqual(evaluate(runs_on, push(large=" cmux-scheme-compile ")), SIDE)
        # A re-run of the push reuses neither attempt 1's slot nor its owned label: 6 vCPU's moving queue.
        rerun = push(large=" release-compile ")
        rerun["github"]["run_attempt"] = "2"
        self.assertEqual(evaluate(runs_on, rerun), SIDE)
        # The job's own label variable agrees with its runs-on.
        runner_env = env_of(self.jobs["release-compile"])["CMUX_NEXT_RUNNER"]
        for outputs in ({}, {"large": " release-compile "}, {"small": " release-compile "}, {"runner": ""}):
            self.assertEqual(evaluate(runner_env, push(**outputs)), evaluate(runs_on, push(**outputs)))
        self.assertEqual(evaluate(runs_on, self.context("2", BOT, retry=SMALL, runner="")), SMALL)
        # The bot's attempt 3 carrying attempt 2's reading takes Blacksmith, not the owned label.
        self.assertEqual(evaluate(runs_on, self.context("3", BOT, retry=SMALL, placed="2")), SIDE)
        # Release compile never targets the dedicated nightly runner.
        self.assertNotIn("CI_NIGHTLY_NEXT_TRUSTED_RUNNER", runs_on_of(self.jobs["release-compile"]))
        self.assertNotIn("CI_NIGHTLY_NEXT_TRUSTED_RUNNER", env_of(self.jobs["release-compile"])["CMUX_NEXT_RUNNER"])

    NIGHTLY_POOL = "glaeda-trusted-light-xcode-26.6"
    NIGHTLY_RUNNER = "glaeda-runner-cmux82-nightly-next"

    # The events release-compile runs on: a push to either branch, a dispatch, and a same-repo or fork pull request.
    EVENTS = (("push", "refs/heads/feat-cmux-next", False), ("push", "refs/heads/main", False),
              ("workflow_dispatch", "refs/heads/feat-cmux-next", False), ("pull_request", "refs/pull/1/merge", False),
              ("pull_request", "refs/pull/1/merge", True))

    def nightly_push(self, ready: str, attempt: str = "1", fast: tuple[str, str] = ("skipped", ""),
                     event: tuple[str, str, bool] = EVENTS[0], actor: str = "teamleaderleo", config: str = "owned",
                     **outputs: str) -> dict:
        name, ref, fork = event
        context = self.context(attempt, actor, fork=fork, **outputs)
        if config == "another owner":
            context["github"]["repository_owner"] = "someone"
        elif config == "pool not owned":
            context["vars"].pop("CI_PR_POOL_OWNED")
        elif config == "no side route":
            context["vars"].update(CI_SIDE_LANE_RUNNER="", MACOS_RUNNER_26="")
        # The fleet fast check: skipped (no idle gateway), no verdict, or an unavailable fleet.
        context["needs"]["release-compile-fast"] = {"result": fast[0], "outputs": {"verdict": fast[1]}}
        context["github"].update(event_name=name, ref=ref)
        if name != "pull_request":
            context["github"]["event"] = {}
        context["vars"].update(CI_NIGHTLY_NEXT_TRUSTED_POOL=self.NIGHTLY_POOL,
                               CI_NIGHTLY_NEXT_TRUSTED_RUNNER=self.NIGHTLY_RUNNER, CI_NEXT_PROMOTE_POOL=PROMOTE)
        # The job sees placement's step outputs through the workflow's own `outputs:` mapping, evaluated here,
        # so a mapping that names a nightly variable reaches the runs-on.
        placed = dict(context["needs"]["macos-placement"]["outputs"], nightly_runner_ready=ready)
        mapping = self.jobs["macos-placement"]["outputs"]
        step = {}
        for key, expression in mapping.items():
            match = re.fullmatch(r"\$\{\{ steps\.place\.outputs\.(\w+) \}\}", expression)
            if match:
                step[match.group(1)] = placed.get(key, "")
        scope = dict(context, steps={"place": {"outputs": step}})
        context["needs"]["macos-placement"]["outputs"] = {key: evaluate(expression, scope)
                                                          for key, expression in mapping.items()}
        if config == "placement skipped":
            context["needs"]["macos-placement"] = {"result": "skipped", "outputs": {}}
        return context

    def off_the_nightly_runner(self, label) -> bool:
        """`label` (a runs-on value: one label, or a list every runner must carry) is set and names no nightly label."""
        labels = label if isinstance(label, list) else [label]
        return bool(labels) and all(isinstance(name, str) and name and name not in (self.NIGHTLY_POOL, self.NIGHTLY_RUNNER)
                                    and "nightly" not in name for name in labels)

    CONFIGS = ("owned", "another owner", "pool not owned", "no side route", "placement skipped")

    def test_a_feeds_compile_takes_the_freshness_slot_first(self):
        """The DEV compile slot (glaeda-dev-std-xcode-<v>), then the owned side label, then Blacksmith: the slot
        is taken only on attempt 1 and only when placement named the job and the label."""
        fresh = "glaeda-dev-std-xcode-26.6"
        feat = "refs/heads/" + "feat-cmux-next"
        # The slot's hook (glaeda#1636) admits cmux-scheme-compile and a push's Release compile, the
        # nightly-next promote gate.
        for name, event in (("cmux-scheme-compile", "workflow_dispatch"), ("release-compile", "push")):
            job = self.jobs[name]
            for attempt, outputs, expected in (
                    ("1", {"fresh_runner": fresh, "fresh_jobs": f" {name} "}, fresh),
                    ("1", {"fresh_runner": fresh, "fresh_jobs": " other "}, SIDE),
                    ("1", {"fresh_runner": "", "fresh_jobs": f" {name} "}, SIDE),
                    # A re-run carries attempt 1's reading, so it never takes the slot: the side lane (cmux#75070).
                    ("2", {"fresh_runner": fresh, "fresh_jobs": f" {name} "}, SIDE)):
                with self.subTest(job=name, attempt=attempt, outputs=outputs):
                    context = self.context(attempt)
                    context["github"].update(event_name=event, ref=feat, event={})
                    context["needs"]["macos-placement"]["outputs"].update(outputs)
                    context["needs"]["release-compile-fast"] = {"result": "skipped", "outputs": {"verdict": ""}}
                    context["inputs"] = {"dev_daily": event == "workflow_dispatch"}
                    self.assertEqual(evaluate(runs_on_of(job), context), expected)
                    self.assertEqual(evaluate(env_of(job)["CMUX_NEXT_RUNNER"], context), expected)
                    if name == "release-compile":
                        # A fleet fast check that failed without a verdict sends the compile to the side lane
                        # (Blacksmith until cmux#75070), but an idle slot placement named comes first (review of #25817).
                        context["needs"]["release-compile-fast"] = {"result": "failure", "outputs": {"verdict": ""}}
                        failed = expected if expected == fresh else SIDE
                        self.assertEqual(evaluate(runs_on_of(job), context), failed)
                        self.assertEqual(evaluate(env_of(job)["CMUX_NEXT_RUNNER"], context), failed)

    def test_release_compile_never_targets_the_dedicated_nightly_runner(self):
        """The nightly runner builds and signs nightly-next; the Release compile that gates it never takes it,
        whatever placement read about it. The runs-on and the job's own label variable are evaluated, as a
        single label or a label list, on every event the workflow runs on, for every attempt, owner and pool
        configuration, fast-check state and placement output it can see."""
        job = self.jobs["release-compile"]
        seen = {event: set() for event in self.EVENTS}
        failures = []
        attempts = (("1", "teamleaderleo"), ("2", "teamleaderleo"), ("2", BOT), ("3", "teamleaderleo"), ("3", BOT),
                    ("4", BOT))
        # Every fast-check state release-compile runs after: skipped, no verdict (failed, or the
        # continue-on-error step left success with none), or an unavailable fleet.
        fasts = (("skipped", ""), ("failure", ""), ("success", ""), ("success", "unavailable"),
                 ("failure", "unavailable"))
        placed = ({}, {"runner": ""}, {"large": " release-compile "}, {"small": " release-compile "}, {"retry": SMALL})
        # Read once: runs_on_of and env_of re-resolve the job's expressions (20-100 ms), and the sweep below makes
        # 7,500 cases; read per case it ran past 30 minutes.
        runs_on, runner_env = runs_on_of(job), env_of(job)["CMUX_NEXT_RUNNER"]
        for event, config, ready, (attempt, actor), fast, outputs in itertools.product(
                self.EVENTS, self.CONFIGS, ("true", ""), attempts, fasts, placed):
            context = self.nightly_push(ready, attempt, fast, event, actor, config, **outputs)
            label = evaluate(runs_on, context)
            if config == "owned" and attempt in ("1", "2"):
                seen[event].add(tuple(label) if isinstance(label, list) else label)
            for name, value in (("runs-on", label), ("CMUX_NEXT_RUNNER", evaluate(runner_env, context))):
                if not self.off_the_nightly_runner(value):
                    failures.append(f"{name}={value!r}: {event} {config} ready={ready!r} attempt={attempt} {actor} "
                                    f"fast={fast} outputs={outputs}")
        self.assertEqual(failures[:10], [], f"{len(failures)} cases name the nightly runner")
        # Every route each event can take was evaluated: the owned side label (the cascade's two slots too, since
        # cmux#75070) and, but on a feat push (whose re-run reads no placement), the bot's fresh retry label
        # (6 vCPU here); a fork pull request takes hosted only. side_lane_placement never writes a nightly label
        # into the runner outputs (test_ci_side_lane_placement.NightlyRunnerStaysOffTheRoutes).
        for event in self.EVENTS:
            self.assertEqual(seen[event], {HOSTED} if event[2] else {SIDE} if event == self.EVENTS[0] else {SIDE, SMALL},
                             event)  # #68244: forks hosted
        self.assertEqual(evaluate(runs_on_of(job), self.nightly_push("", fast=("failure", ""))), SIDE)

    def test_a_configured_but_unavailable_dedicated_runner_takes_the_side_lane(self):
        # Dedicated runner configured but not ready: the owned side lane, whatever slot placement gave (cmux#75070).
        runs_on = runs_on_of(self.jobs["release-compile"])
        self.assertEqual(evaluate(runs_on, self.nightly_push("", large=" release-compile ")), SIDE)
        self.assertEqual(evaluate(runs_on, self.nightly_push("", small=" release-compile ")), SIDE)
        self.assertEqual(evaluate(runs_on, self.nightly_push("")), SIDE)
        self.assertEqual(evaluate(runs_on, self.nightly_push("", runner="")), SIDE)

    def test_the_placement_is_given_no_promotion_label(self):
        # cmux#75070 folded vars.CI_NEXT_PROMOTE_POOL (set nowhere) out: no event or attempt hands the placement one.
        place = next(step for step in self.jobs["macos-placement"]["steps"] if step.get("id") == "place")
        self.assertEqual(place["env"]["PROMOTE_LABEL"], "${{ '' }}")

    def test_cascade_runs_names_only_jobs_that_run_on_this_route(self):
        place = next(step for step in self.jobs["macos-placement"]["steps"] if step.get("id") == "place")
        expression = place["env"]["CASCADE_RUNS"]

        def runs(event="pull_request", labels=("full-ci",), fast_lane="", canary="true", scheme="true",
                 association="MEMBER", inputs=None, native="true"):
            context = self.context()
            context["inputs"] = inputs or {"same_tree_sha": ""}
            context["github"]["event"]["pull_request"]["author_association"] = association
            context["github"].update(event_name=event, base_ref="feat-cmux-next",
                                     ref="refs/heads/feat-cmux-next" if event == "push" else "refs/pull/1/merge")
            context["github"]["event"]["pull_request"]["labels"] = [{"name": label} for label in labels]
            context["vars"]["CI_FAST_LANE_RUNNER"] = fast_lane
            # The tiers read the PR's live labels from path_route (#57329), not the event's.
            context["needs"]["path_route"] = {"outputs": {"swift_canary": canary, "scheme": scheme, "native": native,
                                                          "labels": "," + ",".join(labels) + ","}}
            return set(evaluate(expression, context).split())

        # A pull request's fast tier and Swift canary are pr-pipeline.yml's `mac` job (ci/steps.toml, note-556):
        # the placement names them only off the pull request path. The two heavy compiles need full-ci,
        # except a member's dev-build scheme compile (its dogfood app).
        heavy = set(CASCADED) - {"fast-tier", "swift-canary"}
        self.assertEqual(runs(), heavy)
        self.assertEqual(runs(native="false"), heavy - {"release-compile"})
        self.assertEqual(runs(labels=()), set())
        self.assertEqual(runs(labels=(), canary="false", scheme="false"), set())
        self.assertEqual(runs(fast_lane="glaeda-fast-std-xcode-26.6"), heavy)
        # The fast lane's label is a preference the placement takes only while it is idle
        # (side_lane_placement.fast_route()), so on a push the fast tier is always a cascade candidate.
        self.assertEqual(runs("push", labels=(), canary="false"), {"fast-tier", "cmux-scheme-compile", "release-compile"})
        self.assertEqual(runs("push", labels=(), fast_lane="glaeda-fast-std-xcode-26.6", canary="false"),
                         {"fast-tier", "cmux-scheme-compile", "release-compile"})
        self.assertEqual(runs(labels=("dev-build",), association="CONTRIBUTOR"), set())
        self.assertEqual(runs(labels=("dev-build",)), {"cmux-scheme-compile"})
        # A same-tree dispatch asking for the scheme tier has no path routing output.
        self.assertEqual(runs("workflow_dispatch", labels=(), canary="", scheme="", native="",
                              inputs={"same_tree_sha": "a" * 40, "same_tree_state": "ready",
                                      "same_tree_tiers": "scheme,swift"}), {"cmux-scheme-compile"})

    def test_the_bots_overflow_takes_the_placements_retry_label(self):
        for name in CASCADED:
            runs_on = runs_on_of(self.jobs[name])
            with self.subTest(job=name):
                # A carried placement takes the side lane, never its stale reading (Blacksmith until cmux#75070).
                expected_without_retry = SIDE
                # The bot's attempt 2, placed afresh, takes its retry label; an earlier reading never.
                self.assertEqual(evaluate(runs_on, self.context("2", BOT, retry=SMALL, runner="")), SMALL)
                # The bot's attempt 3 (the rescue's re-placement of a long wait) is placed afresh like attempt 2.
                self.assertEqual(evaluate(runs_on, self.context("3", BOT, retry=SMALL, runner="")), SMALL)
                # The bot's attempt 3 that re-runs failed jobs (a refusal) carries attempt 2's placement.
                self.assertEqual(evaluate(runs_on, self.context("3", BOT, retry=SMALL, placed="2")),
                                 expected_without_retry)
                self.assertEqual(evaluate(runs_on, self.context("2", BOT, retry=SMALL, runner="", placed="1")),
                                 expected_without_retry)
                # A carried placement's retry label is as stale as its slots: Blacksmith's moving label, not the
                # owned queue (cmux#38484's run 42728317341 waited hours there on every re-run).
                self.assertEqual(evaluate(runs_on, self.context("3", BOT, placed="2")), expected_without_retry)
                self.assertEqual(evaluate(runs_on, self.context("3", BOT, retry="", placed="2")),
                                 expected_without_retry)

    def test_retry_runner_is_limited_to_the_placement_retry_set(self):
        runs_on = runs_on_of(self.jobs["release-compile"])
        capped = self.context("2", BOT, retry=SMALL, runner="")
        capped["needs"]["macos-placement"]["outputs"]["retry_jobs"] = " fast-tier swift-canary "
        self.assertEqual(evaluate(runs_on, capped), SIDE)
        capped["needs"]["macos-placement"]["outputs"]["retry_jobs"] = " release-compile "
        self.assertEqual(evaluate(runs_on, capped), SMALL)

    def test_retry_jobs_are_capped_by_the_placement_limit(self):
        runs = " fast-tier swift-canary cmux-scheme-compile release-compile swift-test daemon-test generated-files "
        result = cascade.place(env(CASCADE_RUNS=runs,
                                   CASCADE_JOBS="swift-test daemon-test generated-files",
                                   JOBS="fast-tier swift-canary cmux-scheme-compile release-compile swift-test daemon-test generated-files"), (),
                               {LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0})
        self.assertEqual(result.retry_runner, SMALL)
        self.assertEqual(result.retry_jobs, ())
        self.assertLessEqual(len(result.jobs[SMALL]) + len(result.retry_jobs), cascade.MAX_PER_RUN)

    def test_fast_tier_keeps_fork_and_disabled_pool_routes(self):
        runs_on = runs_on_of(self.jobs["fast-tier"])
        self.assertEqual(evaluate(runs_on, self.context(fork=True, runner="", placed="1")), HOSTED)  # #68244
        disabled = self.context(runner="", placed="1")
        disabled["vars"]["CI_PR_POOL_OWNED"] = "0"
        self.assertEqual(evaluate(runs_on, disabled), SIDE)

    def test_fast_tier_bot_retry_with_carried_placement_leaves_the_owned_queue(self):
        runs_on = runs_on_of(self.jobs["fast-tier"])
        self.assertEqual(evaluate(runs_on, self.context("2", BOT, runner="", placed="1")), SIDE)

    def test_all_excluded_without_fleet_client_preserves_base_queue_and_coverage(self):
        busy = {"name": "side-mini", "status": "online", "busy": True,
                "labels": [{"name": label} for label in ("self-hosted", "glaeda-light-xcode-26.6", SIDE)]}
        for reason in ("outage", "nightly"):
            with self.subTest(reason=reason), tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
                shot = snapshot(large=1, small=1)
                if reason == "outage":
                    shot["bs_health"] = {"label_outages": [
                        {"pool": label, "queued": 1, "last_start_s": 1900} for label in (LARGE, SMALL)]}
                else:
                    for label in (LARGE, SMALL):
                        shot["pools"][label]["reserved_queued"] = 1
                output = Path(tmp) / "out"
                with mock.patch.object(placement.pool, "GitHub") as api, \
                        mock.patch.object(placement.cascade, "read", return_value=(
                            {LARGE: 5, SMALL: 10}, {LARGE: 1, SMALL: 1},
                            cascade.seen(shot, NOW))):
                    api.return_value.runners.return_value = [busy]
                    placement.main(env(ROUTE_TOKEN="test", GITHUB_REPOSITORY="manaflow-ai/cmux",
                                       GITHUB_OUTPUT=str(output), CASCADE_RUNS=" fast-tier "))
                outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual(outputs["fleet_jobs"], "")
                self.assertEqual(outputs["free_retry_runner"], "")
                self.assertEqual(outputs["blacksmith_12_jobs"] + outputs["blacksmith_6_jobs"], "")
                self.assertEqual(outputs["deferred_runner"], SIDE)
                context = self.context()
                context["needs"]["macos-placement"]["outputs"].update(outputs, placed_attempt="1")
                self.assertEqual(evaluate(runs_on_of(self.jobs["fast-tier"]), context), SIDE)
                context["inputs"] = {"same_tree_sha": "", "dev_daily": False}
                context["github"].update(base_ref="feat-cmux-next")
                context["needs"].update(path_route={"outputs": {"macos": "true", "fast_tier": "true"}},
                                         **{"push-head-preflight": {"outputs": {"current": "true"}}})
                condition = self.jobs["fast-tier"]["if"].replace("!cancelled()", "true")
                # A pull request's fast tier is pr-pipeline.yml's `mac` job (note-556); the push keeps this one.
                self.assertFalse(evaluate(condition, context))
                context["github"].update(event_name="push", ref="refs/heads/feat-cmux-next")
                self.assertTrue(evaluate(condition, context))

    def test_display_jobs_keep_push_routes_and_take_allocated_pr_overflow(self):
        for name in GUI_JOBS:
            runs_on = runs_on_of(self.jobs[name])
            with self.subTest(job=name):
                context = self.context(large=f" {name} ", small=f" {name} ")
                self.assertEqual(evaluate(runs_on, context), SIDE)
                context["github"]["event_name"] = "push"
                self.assertEqual(evaluate(runs_on, context), GUI)

    def test_each_jobs_own_label_copy_matches_runs_on(self):
        for name in CASCADED:
            job_env = env_of(self.jobs[name])
            if "CMUX_NEXT_RUNNER" in job_env and name != "release-compile":
                self.assertEqual(job_env["CMUX_NEXT_RUNNER"], label_copy(runs_on_of(self.jobs[name])), name)

    def test_the_placement_job_reads_the_snapshot_and_exports_the_cascade(self):
        job = self.jobs["macos-placement"]
        self.assertEqual(job["permissions"].get("actions"), "read")
        place = next(step for step in job["steps"] if step.get("id") == "place")
        # The pool snapshot reads with the glaeda read token (its own budget), else GITHUB_TOKEN.
        # Even run ids mint on cmux-bot's installation first (#56395), so per-PR reads split two budgets.
        self.assertEqual(place["env"]["SNAPSHOT_TOKEN"],
                         "${{ (steps.snapshot-read-token-bot.outputs.token || steps.snapshot-read-token.outputs.token)"
                         " || github.token }}")
        for output in ("blacksmith_12_jobs", "blacksmith_6_jobs", "nightly_runner_ready"):
            self.assertEqual(job["outputs"][output], f"${{{{ steps.place.outputs.{output} }}}}")
        self.assertFalse({"hosted_jobs", "hosted_runner"} & set(job["outputs"]))
        # A placement script that predates the free-slot rule (a pull request's old base) writes only
        # retry_runner, which may name a full label; the job reads the key only the new rule writes.
        self.assertEqual(job["outputs"]["retry_runner"], "${{ steps.place.outputs.free_retry_runner }}")
        self.assertEqual(set(cascade.CASCADE_JOBS), set(CASCADED))
        self.assertTrue(set(cascade.CASCADE_JOBS) <= set(place["env"]["JOBS"].split()))


class CarriedPlacement(unittest.TestCase):
    """A re-run whose macOS placement is carried from an earlier attempt never reads that placement.

    GitHub's re-run of failed jobs re-runs the failed jobs and the jobs that need them, never a job they
    need: macos-placement, and any re-run placement job skipped on attempt 1, keep the earlier attempt's
    result and outputs. Such a reading may be hours old, so a Mac job that took the owned label from it had
    no way off: cmux#38484's run 42728317341 (a same-tree dispatch) kept `cmux app scheme compile (Debug)`
    on glaeda-side-std-xcode-26.6 through cmux-bot's attempt 2 (03:06Z to 05:17Z) and teamleaderleo's attempts
    3 (05:45Z to 20:48Z) and 4 (21:27Z to 23:16Z). Only an attempt the placement read itself takes an owned
    label; a carried one took the moving Blacksmith label until cmux#75070 folded vars.CI_BLACKSMITH_MACOS (set
    nowhere) out of the routes. Now it takes the route it would with no reading at all, the side lane, never
    the GUI, session or DEV compile label the carried reading named.
    """

    OWNED = (SIDE, GUI, "glaeda-session-std-xcode-26.6", "glaeda-dev-std-xcode-26.6")

    def setUp(self):
        self.jobs = _parse_workflow(WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    def context(self, event: str, attempt: str, actor: str, placed: str) -> dict:
        side, gui, session, fresh = self.OWNED
        context = github_context(event, ref="refs/pull/1/merge" if event == "pull_request" else
                                 "refs/heads/feat-cmux-next", CI_PR_POOL_OWNED="1", CI_SIDE_LANE_RUNNER=side,
                                 CI_SESSION_LANE_RUNNER=session, CI_DEV_COMPILE_RUNNER=fresh, MACOS_RUNNER_26=SMALL)
        context["vars"].pop("MACOS_RUNNER_PR", None)
        context["github"].update(repository="manaflow-ai/cmux", run_attempt=attempt, triggering_actor=actor,
                                 base_ref="feat-cmux-next" if event == "pull_request" else "")
        if event == "pull_request":
            context["github"]["event"] = {"pull_request": {
                "head": {"repo": {"full_name": "manaflow-ai/cmux"}}, "labels": [{"name": "full-ci"}],
                "author_association": "MEMBER"}}
        # Attempt 1's placement as it left every Mac job: all of them on the owned pool, no Blacksmith slot.
        context["needs"] = {"macos-placement": {"result": "success", "outputs": {
            "runner": side, "deferred_runner": side, "gui_runner": gui, "session_runner": session,
            "free_gui_runner": gui, "free_session_runner": session, "session_lane_runner": session,
            "owned_jobs": f" {ALL_JOBS} ", "placed_attempt": placed}}}
        return context

    @staticmethod
    def unread(context: dict) -> dict:
        """The context with the placement's reading dropped: only its attempt and result are left."""
        placement = context["needs"]["macos-placement"]
        context["needs"]["macos-placement"] = {"result": placement["result"],
                                               "outputs": {"placed_attempt": placement["outputs"]["placed_attempt"]}}
        return context

    def test_a_rerun_with_a_carried_placement_never_reads_it(self):
        mac_jobs = [name for name, job in self.jobs.items()
                    if "needs.macos-placement" in workflow_jobs.runs_on(job)]
        self.assertTrue(set(CASCADED) | set(GUI_JOBS) <= set(mac_jobs))
        for name in mac_jobs:
            runs_on = runs_on_of(self.jobs[name])
            runner_env = env_of(self.jobs[name]).get("CMUX_NEXT_RUNNER")
            for event, attempt, actor in itertools.product(
                    ("pull_request", "push", "workflow_dispatch"), ("2", "3", "4", "6"),
                    ("teamleaderleo", BOT, "cmux-bot[bot]")):
                # Carried from attempt 1 or the attempt before, or skipped (a person's re-run of all jobs).
                for placed in sorted({"1", str(int(attempt) - 1), ""}):
                    with self.subTest(job=name, event=event, attempt=attempt, actor=actor, placed=placed):
                        context = self.context(event, attempt, actor, placed)
                        label = evaluate(runs_on, context)
                        self.assertNotIn(label, self.OWNED[1:])
                        self.assertEqual(label, evaluate(runs_on, self.unread(self.context(event, attempt, actor,
                                                                                         placed))))
                        if runner_env is not None:
                            self.assertEqual(evaluate(runner_env, context), label)

    def test_a_fast_tier_hand_back_asks_for_this_attempts_grant(self):
        # No hand-back picker (2026-12-05-fast-tier-grant-label.md): the fast tier names its own run's grant label,
        # which the controller places, so a re-run never carries another attempt's pick.
        runs_on = runs_on_of(self.jobs["fast-tier"])
        granted = set()
        for attempt, actor in (("1", "teamleaderleo"), ("2", "teamleaderleo"), ("3", BOT), ("4", "cmux-bot[bot]")):
            for placed in ("1", str(max(int(attempt) - 1, 1)), ""):
                with self.subTest(attempt=attempt, actor=actor, placed=placed):
                    context = self.context("pull_request", attempt, actor, placed)
                    context["github"]["run_id"] = "7"
                    context["needs"]["fast-tier-fleet"] = {"result": "success", "outputs": {"verdict": "queued"}}
                    label = str(evaluate(runs_on, context))
                    self.assertFalse(label.startswith("glaeda-"), label)
                    if label.startswith("cmux-7-"):
                        self.assertEqual(label, f"cmux-7-{attempt}-mac")
                        granted.add(attempt)
        self.assertTrue(granted, "a queued fleet step hands the tier its own run's grant label")

    def test_attempt_1_and_a_placed_rerun_keep_the_owned_label_the_placement_read(self):
        for name in ("cmux-scheme-compile", "release-compile", "swift-canary"):
            runs_on = runs_on_of(self.jobs[name])
            for event in ("pull_request", "workflow_dispatch"):
                with self.subTest(job=name, event=event):
                    self.assertEqual(evaluate(runs_on, self.context(event, "1", "teamleaderleo", "1")), SIDE)
                    # The rescue's attempt 2 and 3, placed afresh, read their own placement.
                    self.assertEqual(evaluate(runs_on, self.context(event, "2", BOT, "2")), SIDE)
                    self.assertEqual(evaluate(runs_on, self.context(event, "3", BOT, "3")), SIDE)


class SaturatedOwnedPool(unittest.TestCase):
    """No placement path leaves a job on the owned side label with no way off it once the owned pool is full.

    Leo (rulebook, routing order): "No job waits on one reserved machine: every reservation (a label one
    host serves) has a fallback within minutes ... The target is zero queue (Leo, 2026-10-24: 'THERE SHOULD
    BE 0 QUEUE EVER HERE')." GitHub never moves a queued job, and a run with no free Blacksmith slot takes
    the refusals-only marker, so the rescue leaves its queue alone: the placement is the only lever.
    cmux#26723's fast tier (run 40810932618, 2026-10-29) queued on glaeda-side-std-xcode-26.6 from 03:14Z
    for hours: no idle side runner, a stale pool snapshot, and so "no job leaves the minis' queue".
    """

    RUNS = " fast-tier swift-canary cmux-scheme-compile release-compile "
    BOT_RERUN = {"GITHUB_RUN_ATTEMPT": "2", "GITHUB_TRIGGERING_ACTOR": BOT}

    def left(self, result: "cascade.Placement", jobs) -> list[str]:
        return [job for job in jobs if not any(job in names for names in result.jobs.values())]

    def test_the_incidents_fast_tier_takes_6_vcpu_when_the_counts_are_unread(self):
        for live in (None, {LARGE: 0, SMALL: 0}):
            with self.subTest(live=live):
                result = cascade.place(env(CASCADE_RUNS=" fast-tier "), (), live, None, None, saturated=True)
                self.assertEqual(result.jobs, none_placed(**{SMALL: ("fast-tier",)}))
                self.assertIn("no idle mini can take them", result.why)
                # Runners that could not be read are no evidence the minis are full: the old route.
                self.assertEqual(cascade.place(env(CASCADE_RUNS=" fast-tier "), (), live, None).jobs, none_placed())
        # Unread, the last resort is blind, so one run sends at most MAX_PER_RUN there, in priority order.
        result = cascade.place(env(CASCADE_RUNS=self.RUNS), (), None, None, saturated=True)
        self.assertEqual(result.jobs[SMALL], ("fast-tier", "swift-canary")[:cascade.MAX_PER_RUN])
        # Freshness work queued for 6 vCPU, seen in a snapshot read while the runner groups were refused,
        # keeps it for a feed's compile: the PR jobs stay on the owned label.
        held = cascade.Seen(waits={LARGE: 0.0, SMALL: 1.0}, reserved={SMALL: 1})
        self.assertEqual(cascade.place(env(CASCADE_RUNS=self.RUNS), (), None, {LARGE: 0, SMALL: 1}, held,
                                       saturated=True).jobs, none_placed())
        feed = env(CASCADE_RUNS=self.RUNS, FRESH_JOBS="cmux-scheme-compile")
        self.assertEqual(cascade.place(feed, (), None, {LARGE: 0, SMALL: 1}, held, saturated=True).jobs[SMALL],
                         ("cmux-scheme-compile",))
        # A snapshot that still shows 6 vCPU's queue stalled keeps the owned label.
        stalled = cascade.Seen(waits={LARGE: 0.0, SMALL: float(cascade.STALL_MINUTES)})
        self.assertEqual(cascade.place(env(CASCADE_RUNS=" fast-tier "), (), None, {LARGE: 0, SMALL: 1}, stalled,
                                       saturated=True).jobs, none_placed())

    def test_a_full_but_moving_6_vcpu_queue_takes_the_overflow(self):
        moving = cascade.Seen(waits={LARGE: 0.0, SMALL: 3.0})
        result = cascade.place(env(), (), {LARGE: 5, SMALL: 10}, {LARGE: 0, SMALL: 3}, moving, saturated=True)
        self.assertEqual(result.jobs, none_placed(**{SMALL: ("fast-tier", "swift-canary")}))
        self.assertIn("queue on `blacksmith-6vcpu-macos-26`, which is moving (3 queued ahead", result.why)
        self.assertIn("cmux-scheme-compile stay queued on the owned label", result.why)
        # The overflow is no free slot: the bot's overflow label stays owned, and so does the marker.
        self.assertEqual(result.retry_runner, "")
        # An idle mini still comes first: it takes the run's first job, the overflow the next.
        result = cascade.place(env(), ("a",), {LARGE: 5, SMALL: 10}, {LARGE: 0, SMALL: 3}, moving, saturated=True)
        self.assertEqual(result.jobs[SMALL], ("swift-canary", "cmux-scheme-compile"))
        # Free 6 vCPU slots this run took count against the same MAX_PER_RUN.
        result = cascade.place(env(CASCADE_RUNS=self.RUNS), (), {LARGE: 0, SMALL: 7}, {LARGE: 1, SMALL: 1},
                               cascade.Seen(waits={LARGE: 2.0, SMALL: 2.0}), saturated=True)
        self.assertEqual(len(result.jobs[SMALL]), cascade.MAX_PER_RUN)
        # Never 12 vCPU: a 12 vCPU job waits behind every queued 6 vCPU job.
        result = cascade.place(env(), (), {LARGE: 0, SMALL: 10}, {LARGE: 0, SMALL: 3}, moving, saturated=True)
        self.assertEqual(result.jobs[LARGE], ())

    def test_a_stalled_backed_up_or_reserved_6_vcpu_keeps_the_owned_label(self):
        full = {LARGE: 5, SMALL: 10}
        cases = {
            "stalled": ({LARGE: 0, SMALL: 2}, cascade.Seen(waits={LARGE: 0.0, SMALL: 30.0}), "its queue is stalled"),
            "backed up": ({LARGE: 0, SMALL: cascade.OVERFLOW_BACKLOG}, cascade.Seen(waits={LARGE: 0.0, SMALL: 4.0}),
                          f"{cascade.OVERFLOW_BACKLOG} jobs already queue ahead"),
            "reserved": ({LARGE: 0, SMALL: 1}, cascade.Seen(waits={LARGE: 0.0, SMALL: 1.0}, reserved={SMALL: 1}),
                         "freshness work is queued for it"),
        }
        for name, (waiting, seen, why) in cases.items():
            with self.subTest(name):
                result = cascade.place(env(), (), full, waiting, seen, saturated=True)
                self.assertEqual(result.jobs, none_placed())
                self.assertIn(why, result.why)
        # The other macOS 26 6 vCPU-sized labels' queues take 6 vCPU's freed slots too: they count ahead.
        self.assertEqual(cascade.overflow(["fast-tier"], {LARGE: 0, SMALL: 5, MACOS_15: 5}), ())
        self.assertEqual(cascade.overflow(["fast-tier"], {LARGE: 121, SMALL: 0}), ("fast-tier",))
        # A reserved label still takes a feed's compile; a fresh-stalled one takes none.
        self.assertEqual(cascade.overflow(["cmux-scheme-compile"], {SMALL: 1}, reserved=(SMALL,),
                                          fresh=("cmux-scheme-compile",)), ("cmux-scheme-compile",))
        self.assertEqual(cascade.overflow(["cmux-scheme-compile"], {SMALL: 1}, fresh=("cmux-scheme-compile",),
                                          fresh_stall=(SMALL,)), ())

    def test_no_placement_leaves_a_job_owned_while_6_vcpu_is_a_live_overflow(self):
        """The invariant, over every state: with the owned pool read saturated, a cascade job stays on the
        owned label only when 6 vCPU is no live overflow for it (stalled by the pickers' rule, OVERFLOW_BACKLOG
        queued ahead, or reserved for a feed's compile) or the run already sent MAX_PER_RUN there; and the
        run's first job (the fast tier, which every PR waits on) is never left while 6 vCPU is live."""
        lives = ({LARGE: 0, SMALL: 0}, {LARGE: 5, SMALL: 10}, {LARGE: 2, SMALL: 7}, {LARGE: 0, SMALL: 0, MACOS_15: 3})
        waitings = ({LARGE: 0, SMALL: 0}, {LARGE: 121, SMALL: 0}, {LARGE: 0, SMALL: 4}, {LARGE: 3, SMALL: 9},
                    {LARGE: 0, SMALL: 11}, {LARGE: 0, SMALL: 2, MACOS_15: 8})
        waits = (0.0, 3.0, 6.0, 30.0)
        runs = (" fast-tier ", " fast-tier swift-canary ", " swift-canary cmux-scheme-compile ", self.RUNS)
        extras = ({}, {"FRESH_JOBS": "cmux-scheme-compile"}, self.BOT_RERUN)
        checked = 0
        for live, waiting, wait, run, extra, reserved in itertools.product(lives, waitings, waits, runs, extras,
                                                                           (0, 1)):
            seen = cascade.Seen(waits={LARGE: wait if waiting.get(LARGE) else 0.0,
                                       SMALL: wait if waiting.get(SMALL) else 0.0},
                                reserved={SMALL: reserved} if reserved else {})
            run_env = env(CASCADE_RUNS=run, **extra)
            result = cascade.place(run_env, (), live, waiting, seen, saturated=True)
            jobs = cascade.candidates(run_env, ())
            # One run never holds more than MAX_PER_RUN of 6 vCPU, free slots and overflow together.
            self.assertLessEqual(len(result.jobs[SMALL]), cascade.MAX_PER_RUN, (live, waiting, run, result.why))
            left = self.left(result, jobs)
            if not left:
                continue
            checked += 1
            fresh = set(extra.get("FRESH_JOBS", "").split())
            stalled = SMALL in cascade.stalled(live, waiting, seen.waits)
            backed_up = cascade._pool_backlog(waiting) + len(result.jobs[SMALL]) >= cascade.OVERFLOW_BACKLOG
            with self.subTest(live=live, waiting=waiting, wait=wait, run=run, extra=extra, reserved=reserved):
                self.assertIn("stay queued on the owned label", result.why)
                for job in left:
                    live_for_job = not stalled and not backed_up and not (reserved and job not in fresh)
                    if live_for_job:
                        # Only the per-run cap may leave it: MAX_PER_RUN of this run's jobs already took 6 vCPU.
                        self.assertGreaterEqual(len(result.jobs[SMALL]), cascade.MAX_PER_RUN, (job, result.why))
                        self.assertNotEqual(job, jobs[0], result.why)
        self.assertGreater(checked, 50)

    def test_every_mac_job_that_can_take_the_side_label_reads_the_placements_blacksmith_slot(self):
        """A runs-on that resolves to the placement's side label on attempt 1 must take the Blacksmith label
        the placement lists the job for: otherwise the placement's overflow is never read and the job has
        no way off a saturated side label (the PR Release compile's owned-first branch, #25514)."""
        jobs = workflow_document(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        wiring = Wiring()
        wiring.jobs = jobs
        found = []
        for name, job in jobs.items():
            # Each matrix cell (`${{ matrix.runner }}` read as its values) is a route of its own.
            cells = workflow_jobs.runs_on_cells(job)
            self.assertIsNotNone(cells, f"{name}: runs-on has a matrix value nothing resolves")
            for runs_on in cells:
                if "macos-placement.outputs.runner" not in runs_on:
                    continue
                for attempt, actor in (("1", "teamleaderleo"), ("2", BOT)):
                    context = wiring.context(attempt, actor)
                    context["needs"].setdefault("path_route", {"outputs": {}})
                    if evaluate(runs_on, context) != SIDE:
                        continue
                    found.append(name)
                    with self.subTest(job=name, attempt=attempt):
                        place = next(step for step in jobs["macos-placement"]["steps"] if step.get("id") == "place")
                        declared = cascade.cascade_jobs({"CASCADE_JOBS": evaluate(place["env"]["CASCADE_JOBS"], context)})
                        self.assertIn(name, declared,
                                      f"{name} can take the side label but the cascade never places it off it")
                        # With vars.CI_SIDE_LANE_RUNNER set the slot is the side lane itself (cmux#75070); unset,
                        # the job reads the slot's pool.
                        small = wiring.context(attempt, actor, small=f" {name} ")
                        large = wiring.context(attempt, actor, large=f" {name} ")
                        self.assertEqual(evaluate(runs_on, small), SIDE)
                        self.assertEqual(evaluate(runs_on, large), SIDE)
                        for context in (small, large):
                            context["vars"].pop("CI_SIDE_LANE_RUNNER")
                        self.assertEqual(evaluate(runs_on, small), SMALL)
                        self.assertEqual(evaluate(runs_on, large), LARGE_SLOT)
        self.assertTrue(set(cascade.CASCADE_JOBS) <= set(found), found)

    def side_outputs(self, runners, counts, **extra: str) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            fake = mock.Mock()
            fake.return_value.runners.return_value = runners
            with mock.patch.object(placement.pool, "GitHub", fake), \
                    mock.patch.object(placement.cascade, "read", return_value=counts), \
                    contextlib.redirect_stdout(io.StringIO()):
                placement.main(env(GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output), **extra))
            return dict(line.split("=", 1) for line in output.read_text().splitlines())

    def test_the_placement_marks_the_owned_pool_saturated_only_when_it_read_the_runners(self):
        busy = [{"name": "mini", "status": "online", "busy": True,
                 "labels": [{"name": label} for label in ("self-hosted", "glaeda-light-xcode-26.6", SIDE)]}]
        moving = ({LARGE: 5, SMALL: 10}, {LARGE: 0, SMALL: 2}, cascade.Seen(waits={LARGE: 0.0, SMALL: 2.0}))
        for extra in ({}, self.BOT_RERUN):
            with self.subTest(extra=extra):
                self.assertEqual(self.side_outputs(busy, moving, ROUTE_TOKEN="t", **extra)["blacksmith_6_jobs"],
                                 " fast-tier swift-canary ")
                self.assertEqual(self.side_outputs(busy, (None, None, None), ROUTE_TOKEN="t",
                                                   **extra)["blacksmith_6_jobs"], " fast-tier swift-canary ")
                # No runner read (no token): nothing is known about the minis, so the jobs keep the old route.
                self.assertEqual(self.side_outputs(busy, moving, **extra)["blacksmith_6_jobs"], "")


class NightlyFirstOnAStaleSnapshot(unittest.TestCase):
    """Rulebook: "a waiting nightly, promote or nightly sign/verify job is admitted ... ahead of every PR, DEV
    and side job". On 2026-10-30 from 12:20Z the janitor's snapshot landed 22 to 25 minutes apart, so every
    cmux-next placement read none under 15 minutes ("no pool snapshot under 15 min old to count Blacksmith's
    queue") and sent its fast tier to blacksmith-6vcpu-macos-26 blind (runs 41053956129, 41054963820,
    41056535837, 41056990103). nightly-next's sign-nightly-identity-legacy and generate-nightly-deltas
    queued there behind them. A snapshot up to RESERVED_SNAPSHOT_MINUTES old still holds the label for the
    freshness work it shows queued."""

    RUNS = " fast-tier swift-canary cmux-scheme-compile release-compile "

    def shot(self, minutes_old: float, reserved_small: int = 1) -> dict:
        # A moving 6 vCPU queue (oldest 2 min when the snapshot was made): only the reservation holds it.
        shot = snapshot(minutes_old=minutes_old, small=3, oldest={"small": 2})
        shot["pools"][SMALL]["reserved_queued"] = reserved_small
        return shot

    def test_a_late_snapshot_still_reads_its_reservation(self):
        late = cascade.QUEUE_SNAPSHOT_MINUTES + 10
        self.assertIsNone(cascade.seen(self.shot(late), NOW), "too old for counts")
        held = cascade.reserved_from(self.shot(late), NOW)
        self.assertEqual(held, cascade.Seen(waits={SMALL: 2.0}, age=float(late), reserved={SMALL: 1}, stale=True))
        self.assertIsNone(cascade.reserved_from(self.shot(late, reserved_small=0), NOW), "nothing reserved")
        self.assertIsNone(cascade.reserved_from(self.shot(cascade.RESERVED_SNAPSHOT_MINUTES + 1), NOW))
        self.assertIsNone(cascade.reserved_from({"generated_at": "not a time", "pools": {}}, NOW))
        self.assertIsNone(cascade.reserved_from(None, NOW))

    def test_the_read_returns_it_when_the_counts_are_stale(self):
        late = self.shot(cascade.QUEUE_SNAPSHOT_MINUTES + 10)
        pool = mock.Mock()
        pool.GitHub.return_value.snapshot.return_value = late
        with mock.patch.object(cascade.Api, "in_flight", return_value={LARGE: 0, SMALL: 10}):
            live, waiting, seen = cascade.read(env(ROUTE_TOKEN="t", SNAPSHOT_TOKEN="s",
                                                   GITHUB_REPOSITORY="manaflow-ai/cmux"),
                                               pool, now=NOW, log=lambda _: None)
        self.assertIsNone(waiting)
        self.assertTrue(seen.stale)
        self.assertEqual(seen.reserved, {SMALL: 1})
        # A fresh snapshot is read as before, never as stale.
        pool.GitHub.return_value.snapshot.return_value = self.shot(2)
        with mock.patch.object(cascade.Api, "in_flight", return_value={LARGE: 0, SMALL: 10}):
            _, waiting, seen = cascade.read(env(ROUTE_TOKEN="t", SNAPSHOT_TOKEN="s",
                                                GITHUB_REPOSITORY="manaflow-ai/cmux"), pool, now=NOW, log=lambda _: None)
        self.assertEqual(waiting, {LARGE: 0, SMALL: 3})
        self.assertFalse(seen.stale)

    def test_pr_jobs_keep_the_owned_label_while_nightly_waits_on_6_vcpu(self):
        held = cascade.reserved_from(self.shot(cascade.QUEUE_SNAPSHOT_MINUTES + 10), NOW)
        for live in (None, {LARGE: 0, SMALL: 10}):
            with self.subTest(live=live):
                result = cascade.place(env(CASCADE_RUNS=" fast-tier "), (), live, None, held, saturated=True)
                self.assertEqual(result.jobs, none_placed())
                self.assertIn("snapshot shows freshness work queued", result.why)
                # Without the reservation the incident's route stands: the fast tier takes the last resort.
                self.assertEqual(cascade.place(env(CASCADE_RUNS=" fast-tier "), (), live, None, None,
                                               saturated=True).jobs, none_placed(**{SMALL: ("fast-tier",)}))
        # A feed's compile is freshness work itself and still takes it.
        feed = env(CASCADE_RUNS=self.RUNS, FRESH_JOBS="cmux-scheme-compile")
        self.assertEqual(cascade.place(feed, (), None, None, held, saturated=True).jobs[SMALL],
                         ("cmux-scheme-compile",))

    def test_a_stale_reading_is_no_owned_queue_reading(self):
        """The side placement reads `seen` for the owned route's wait: a stale Seen says nothing there."""
        held = cascade.reserved_from(self.shot(cascade.QUEUE_SNAPSHOT_MINUTES + 10), NOW)
        runners = [{"name": f"cmux{n}-glaeda", "status": "online", "busy": True,
                    "labels": [{"name": label} for label in ("self-hosted", SIDE)]} for n in (1, 2)]
        self.assertIsNone(placement.route_wait(SIDE, runners, held))
        fresh = cascade.Seen(waits={}, owned={SIDE: 12.0})
        self.assertEqual(placement.route_wait(SIDE, runners, fresh), 12.0)


class LateSnapshotStall(unittest.TestCase):
    """Blacksmith is a stall-aware overflow only (rulebook, routing order: Linux, owned Macs, Blacksmith last).
    On 2026-10-31 from about 04:00Z every cmux-next placement found no snapshot under 15 minutes ("no pool
    snapshot under 15 min old to count Blacksmith's queue") and sent swift test, daemon tests, the fast tier
    and the Release compile to blacksmith-6vcpu-macos-26 blind (run 41175923956), while the 06:17Z snapshot
    showed it with 166 queued and its oldest job waiting 179 min. A snapshot up to RESERVED_SNAPSHOT_MINUTES
    old still shows a queue that was already stalled when it was made (late_waits())."""

    def read(self, shot: dict):
        pool = mock.Mock()
        pool.GitHub.return_value.snapshot.return_value = shot
        with mock.patch.object(cascade.Api, "in_flight", return_value={LARGE: 0, SMALL: 12}):
            return cascade.read(env(ROUTE_TOKEN="t", SNAPSHOT_TOKEN="s", GITHUB_REPOSITORY="manaflow-ai/cmux"),
                                pool, now=NOW, log=lambda _: None)

    def test_a_late_snapshot_keeps_jobs_off_a_stalled_6_vcpu(self):
        live, waiting, seen = self.read(snapshot(cascade.QUEUE_SNAPSHOT_MINUTES + 10, oldest={"small": 179},
                                                 small=166))
        self.assertIsNone(waiting, "too old for the counts")
        self.assertTrue(seen.stale)
        self.assertEqual(seen.waits, {SMALL: 179.0})
        result = cascade.place(env(CASCADE_RUNS=" fast-tier "), (), live, waiting, seen, saturated=True)
        self.assertEqual(result.jobs, none_placed(), result.why)
        self.assertIn(SMALL, result.fresh_stall)
        self.assertIn("has waited 179 min", result.why)
        self.assertIn("queued at its 10 slots or more", result.why)  # 166 queued: both reasons named
        # A feed's compile stays off it too, as with a fresh reading (fresh_stalled()).
        feed = env(CASCADE_RUNS=" cmux-scheme-compile ", FRESH_JOBS="cmux-scheme-compile")
        self.assertEqual(cascade.place(feed, (), live, None, seen).jobs, none_placed())

    def test_a_late_snapshot_of_a_moving_queue_keeps_the_last_resort(self):
        live, waiting, seen = self.read(snapshot(cascade.QUEUE_SNAPSHOT_MINUTES + 10, oldest={"small": 2}, small=3))
        self.assertEqual(seen.waits, {SMALL: 2.0}, "the snapshot's own figure, without its 25-min age")
        result = cascade.place(env(CASCADE_RUNS=" fast-tier "), (), live, waiting, seen, saturated=True)
        self.assertEqual(result.jobs, none_placed(**{SMALL: ("fast-tier",)}), result.why)

    def test_the_late_window(self):
        stalled = {"oldest": {"small": 179}, "small": 1}
        self.assertEqual(cascade.late_waits(snapshot(2, **stalled), NOW), {}, "fresh: seen() reads it, age added")
        self.assertEqual(cascade.late_waits(snapshot(cascade.RESERVED_SNAPSHOT_MINUTES + 1, **stalled), NOW), {})
        self.assertEqual(cascade.late_waits(snapshot(20, oldest={"small": 179}), NOW), {}, "no queue, no wait")
        self.assertEqual(cascade.late_waits(None, NOW), {})
        self.assertEqual(cascade.late_waits({"generated_at": "not a time", "pools": {}}, NOW), {})
        self.assertIsNone(cascade.stale_seen(snapshot(cascade.RESERVED_SNAPSHOT_MINUTES + 1, **stalled), NOW))


class DeadEndRoute(unittest.TestCase):
    """A job never stays on an owned route that is a longer queue than Blacksmith 6 vCPU's, or that one host
    alone serves.

    Leo (rulebook, routing order): "No job waits on one reserved machine: every reservation (a label one host
    serves) has a fallback within minutes ... a CI test fails on a runs-on that can resolve to a single-host
    label with no fallback." On 2026-10-29 cmux#26723's fast tier (run 40841809952, job 123340021719) queued on
    glaeda-side-std-xcode-26.6 from 08:24Z behind 96 jobs, the oldest 443 minutes old, while
    blacksmith-6vcpu-macos-26 ran 4 with its oldest queued 27 minutes: overflow() called that queue stalled and
    kept the job on the longer one.
    """

    FULL = {LARGE: 5, SMALL: 4}
    BUSY_SMALL = {LARGE: 42, SMALL: 36}
    INCIDENT = cascade.Seen(waits={LARGE: 1223.0, SMALL: 27.0})

    def test_the_incident_takes_6_vcpu_the_shorter_queue(self):
        result = cascade.place(env(), (), self.FULL, self.BUSY_SMALL, self.INCIDENT, saturated=True,
                               route_wait=443.0)
        self.assertEqual(result.jobs, none_placed(**{SMALL: ("fast-tier", "swift-canary")}))
        self.assertIn("the shorter queue", result.why)
        # Before: the same reads with no dead end kept every job on the owned label.
        self.assertEqual(cascade.place(env(), (), self.FULL, self.BUSY_SMALL, self.INCIDENT, saturated=True).jobs,
                         none_placed())

    def test_a_single_host_route_is_always_a_dead_end(self):
        self.assertTrue(cascade.dead_end(float("inf"), self.FULL, self.BUSY_SMALL, self.INCIDENT))
        result = cascade.place(env(CASCADE_RUNS=" fast-tier "), (), self.FULL, self.BUSY_SMALL, self.INCIDENT,
                               saturated=True, route_wait=float("inf"))
        self.assertEqual(result.jobs[SMALL], ("fast-tier",))
        self.assertIn("one host serves it", result.why)

    def test_a_moving_owned_queue_or_a_longer_6_vcpu_queue_keeps_the_owned_label(self):
        cases = {
            "the owned queue moves": (5.0, self.FULL, self.INCIDENT),
            "6 vCPU waited longer": (20.0, self.FULL, cascade.Seen(waits={LARGE: 0.0, SMALL: 30.0})),
            # No 6 vCPU runner in flight and a queue: a Blacksmith outage, not a shorter queue.
            "6 vCPU starts nothing": (443.0, {LARGE: 0, SMALL: 0}, self.INCIDENT),
            "unknown": (None, self.FULL, self.INCIDENT),
        }
        for name, (wait, live, seen) in cases.items():
            with self.subTest(name):
                self.assertFalse(cascade.dead_end(wait, live, self.BUSY_SMALL, seen))
                result = cascade.place(env(), (), live, self.BUSY_SMALL, seen, saturated=True, route_wait=wait)
                self.assertEqual(result.jobs, none_placed())
        # Runners unread: nothing is known saturated, so nothing moves.
        self.assertEqual(cascade.place(env(), (), self.FULL, self.BUSY_SMALL, self.INCIDENT,
                                       route_wait=443.0).jobs, none_placed())

    def test_a_dead_end_still_keeps_the_per_run_cap_and_freshness_work(self):
        result = cascade.place(env(CASCADE_RUNS=" fast-tier swift-canary cmux-scheme-compile release-compile "),
                               (), self.FULL, self.BUSY_SMALL, self.INCIDENT, saturated=True, route_wait=443.0)
        self.assertEqual(len(result.jobs[SMALL]), cascade.MAX_PER_RUN)
        held = cascade.Seen(waits={LARGE: 0.0, SMALL: 27.0}, reserved={SMALL: 9})
        self.assertEqual(cascade.place(env(), (), self.FULL, self.BUSY_SMALL, held, saturated=True,
                                       route_wait=443.0).jobs, none_placed())

    def test_seen_reads_the_owned_labels_waits(self):
        snap = snapshot(minutes_old=5)
        snap["pools"]["glaeda-side-std-xcode-26.6"] = {"queued": 96, "running": 0, "oldest_queued_minutes": 438}
        snap["pools"]["glaeda-gui-std-xcode-26.6"] = {"queued": 0, "running": 10, "oldest_queued_minutes": 0}
        seen = cascade.seen(snap, NOW)
        self.assertEqual(seen.owned, {"glaeda-side-std-xcode-26.6": 443.0})
        self.assertEqual(seen.owned_queued, {"glaeda-side-std-xcode-26.6": 96})
        self.assertEqual(seen.unserved, frozenset())

    def test_seen_reads_unified_owned_role_labels(self):
        # RFD 0185 routes current GUI/session jobs through mac-* labels. Their
        # queue and starved readings must reach side_lane_placement as they do
        # for the legacy glaeda-* names.
        snap = snapshot(minutes_old=5)
        snap["pools"]["mac-gui"] = {"queued": 7, "running": 9, "oldest_queued_minutes": 4}
        snap["unserved"] = ["mac-gui"]
        seen = cascade.seen(snap, NOW)
        self.assertEqual(seen.owned["mac-gui"], 9.0)
        self.assertEqual(seen.owned_queued["mac-gui"], 7)
        self.assertEqual(seen.unserved, frozenset({"mac-gui"}))

    def test_seen_reads_the_janitors_unserved_owned_labels(self):
        # queue_janitor.py writes starved_labels.unserved(): fleet label keys, joined with "+" for a job asking
        # for several. Only a single owned label says that label starts nothing.
        snap = snapshot(minutes_old=5)
        snap["unserved"] = ["glaeda-session-std-xcode-26.6", "glaeda-ios-sim+glaeda-std-xcode-26.6",
                            "blacksmith-6vcpu-macos-26", 7]
        self.assertEqual(cascade.seen(snap, NOW).unserved, frozenset({"glaeda-session-std-xcode-26.6"}))


def observed_dead(minutes_old: float = 2, *, dead: str = LARGE, **overrides: dict) -> dict:
    """The queue janitor's 2026-10-30 snapshot, `minutes_old` old: `dead` runs nothing and started no job (absent
    from label_started), its queue cleared; the other label runs 5 and started one a minute before."""
    generated = NOW - dt.timedelta(minutes=minutes_old)
    alive = SMALL if dead == LARGE else LARGE
    pools = {dead: {"queued": 0, "running": 0, "oldest_queued_minutes": 0},
             alive: {"queued": 0, "running": 5, "oldest_queued_minutes": 0}}
    for label, entry in overrides.items():
        pools[label] = {**pools[label], **entry}
    return {"generated_at": generated.strftime("%Y-%m-%dT%H:%M:%SZ"), "pools": pools,
            "label_started": {alive: (generated - dt.timedelta(minutes=1)).strftime("%Y-%m-%dT%H:%M:%SZ")}}


class DeadLabel(unittest.TestCase):
    """A label that started nothing for an hour is dead, not busy (simple_pool_picker.blacksmith_dead()). On
    2026-10-30 blacksmith-12vcpu-macos-26 had started nothing for about a day while the cascade, reading only the
    oldest-wait stall rule, still counted its five slots free once its queue was cleared."""

    RUNS = " fast-tier swift-canary cmux-scheme-compile "

    def placed(self, snap: dict, live: dict, **kwargs):
        return cascade.place(env(CASCADE_RUNS=self.RUNS), (), live, cascade.queued(snap, NOW),
                             cascade.seen(snap, NOW), **kwargs)

    def test_a_dead_label_with_its_queue_cleared_takes_no_job_and_is_no_retry_runner(self):
        snap = observed_dead()
        result = self.placed(snap, {LARGE: 0, SMALL: 0})
        self.assertEqual(result.jobs[LARGE], (), result.why)
        self.assertNotEqual(result.retry_runner, LARGE)
        self.assertIn("dead", result.why)
        # The same counts without the start evidence (an older janitor): 12 vCPU takes the first job, as before.
        older = dict(snap)
        del older["label_started"]
        self.assertEqual(self.placed(older, {LARGE: 0, SMALL: 0}).jobs[LARGE], ("fast-tier", "swift-canary"))

    def test_a_dead_6_vcpu_takes_no_overflow_even_beside_a_dead_end_owned_route(self):
        snap = observed_dead(dead=SMALL)
        result = self.placed(snap, {LARGE: 2, SMALL: 0}, saturated=True, route_wait=float("inf"))
        self.assertEqual(result.jobs[SMALL], (), result.why)
        self.assertIn(SMALL, result.fresh_stall)

    def test_a_stale_snapshot_still_keeps_a_feed_compile_off_a_dead_6_vcpu(self):
        """No count under 15 minutes: a feed's compile used to take 6 vCPU blind."""
        late = observed_dead(38, dead=SMALL)
        pool = mock.Mock()
        pool.GitHub.return_value.snapshot.return_value = late
        feed = env(CASCADE_RUNS=" cmux-scheme-compile ", FRESH_JOBS="cmux-scheme-compile",
                   SNAPSHOT_TOKEN="s", GITHUB_REPOSITORY="manaflow-ai/cmux")
        live, waiting, seen = cascade.read(feed, pool, now=NOW, log=lambda _: None)
        self.assertIsNone(waiting)
        self.assertEqual(seen.dead, frozenset({SMALL}))
        result = cascade.place(feed, (), live, waiting, seen)
        self.assertEqual(result.jobs, none_placed(), result.why)
        self.assertIn(SMALL, result.fresh_stall)
        # A dead 12 vCPU leaves the feed's last resort as it was.
        _, _, seen = cascade.read(feed, mock.Mock(GitHub=mock.Mock(return_value=mock.Mock(
            snapshot=mock.Mock(return_value=observed_dead(38))))), now=NOW, log=lambda _: None)
        self.assertEqual(cascade.place(feed, (), None, None, seen).jobs[SMALL], ("cmux-scheme-compile",))

    def test_a_stale_snapshot_keeps_a_feed_compile_off_a_6_vcpu_queued_at_its_slot_count(self):
        """2026-11-17 (cmux#44204's DEV Release compile, run 44018999063): no count under 15 minutes sent a
        compile to 6 vCPU blind while it ran 10 with 56 queued. Its queue is judged against its slots."""
        feed = env(CASCADE_RUNS=" cmux-scheme-compile ", FRESH_JOBS="cmux-scheme-compile",
                   SNAPSHOT_TOKEN="s", GITHUB_REPOSITORY="manaflow-ai/cmux")

        def placed(queued: int, minutes_old: float):
            late = observed_dead(minutes_old, dead=LARGE, **{SMALL: {"queued": queued, "running": 10,
                                                                     "oldest_queued_minutes": 4}})
            _, _, seen = cascade.read(feed, mock.Mock(GitHub=mock.Mock(return_value=mock.Mock(
                snapshot=mock.Mock(return_value=late)))), now=NOW, log=lambda _: None)
            return cascade.place(feed, (), None, None, seen)
        result = placed(56, 38)
        self.assertEqual(result.jobs, none_placed(), result.why)
        self.assertIn("slots or more", result.why)
        self.assertEqual(cascade.queued_full(observed_dead(38, **{SMALL: {"queued": 10}}), NOW), frozenset({SMALL}))
        # Under its slot count it stays the feed's last resort; a snapshot past 45 minutes counts nothing.
        self.assertEqual(placed(9, 38).jobs[SMALL], ("cmux-scheme-compile",))
        self.assertEqual(cascade.queued_full(observed_dead(50, **{SMALL: {"queued": 56}}), NOW), frozenset())

    def test_no_evidence_changes_nothing(self):
        """A truncated listing, a snapshot past the six-hour evidence window, or every label dead with no job left
        waiting proves nothing."""
        truncated = dict(observed_dead(), truncated=True)
        expired = observed_dead(7 * 60)
        both = observed_dead(**{SMALL: {"running": 0}})
        both["label_started"] = {}
        for snap in (truncated, expired, both):
            with self.subTest(snap=snap):
                self.assertEqual(cascade.dead(snap, NOW), frozenset())
        self.assertEqual(self.placed(truncated, {LARGE: 0, SMALL: 0}).jobs[LARGE], ("fast-tier", "swift-canary"))
        self.assertEqual(self.placed(both, {LARGE: 0, SMALL: 0}).jobs[LARGE], ("fast-tier", "swift-canary"))
        self.assertIsNone(cascade.stale_seen(expired, NOW))

    def test_both_labels_dead_with_jobs_left_waiting_take_no_job_and_no_retry_runner(self):
        """Both macOS 26 labels run nothing, started nothing for an hour, and hold jobs queued past the stall
        wait: neither is idle, so both are dead and every job stays on the owned route. Until this, every label
        dead read as no label dead, and a dead label's free-looking slots took jobs."""
        both = observed_dead(**{LARGE: {"queued": 180, "oldest_queued_minutes": 1399},
                                SMALL: {"queued": 77, "running": 0, "oldest_queued_minutes": 552}})
        both["label_started"] = {}
        self.assertEqual(cascade.dead(both, NOW), frozenset({LARGE, SMALL}))
        for live in ({LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0, "glaeda-side-std-xcode-26.6": 4}):
            with self.subTest(live=live):
                result = self.placed(both, live)
                self.assertEqual((result.jobs[LARGE], result.jobs[SMALL]), ((), ()), result.why)
                self.assertEqual(result.retry_runner, "", result.why)
                result = self.placed(both, live, saturated=True, route_wait=float("inf"))
                self.assertEqual((result.jobs[LARGE], result.jobs[SMALL]), ((), ()), result.why)
                self.assertEqual(result.retry_runner, "", result.why)
        self.assertEqual(cascade.retry_label({LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0},
                                             stall=tuple(cascade.dead(both, NOW))), "")
        # A snapshot too old for counts or waits (90 min): only the dead labels keep a feed's compile, or a
        # saturated run's overflow, off 6 vCPU, the last resort it otherwise takes blind.
        late = dict(both, generated_at=(NOW - dt.timedelta(minutes=90)).strftime("%Y-%m-%dT%H:%M:%SZ"))
        feed = env(CASCADE_RUNS=" cmux-scheme-compile ", FRESH_JOBS="cmux-scheme-compile",
                   SNAPSHOT_TOKEN="s", GITHUB_REPOSITORY="manaflow-ai/cmux")
        _, waiting, seen = cascade.read(feed, mock.Mock(GitHub=mock.Mock(return_value=mock.Mock(
            snapshot=mock.Mock(return_value=late)))), now=NOW, log=lambda _: None)
        self.assertIsNone(waiting)
        self.assertEqual(seen.dead if seen else frozenset(), frozenset({LARGE, SMALL}))
        self.assertEqual(cascade.place(feed, (), None, None, seen).jobs, none_placed())
        self.assertEqual(cascade.place(env(CASCADE_RUNS=self.RUNS), (), None, None, seen, saturated=True).jobs,
                         none_placed())
        # Only the label holding a job left waiting is proven dead; the other may just be idle.
        one = observed_dead(**{LARGE: {"queued": 3, "oldest_queued_minutes": 90}, SMALL: {"running": 0}})
        one["label_started"] = {}
        self.assertEqual(cascade.dead(one, NOW), frozenset({LARGE}))

    def test_both_labels_idle_in_a_quiet_hour_are_not_dead(self):
        """An idle healthy label looks dead too (blacksmith_dead()): with nothing queued, or only a job queued
        too recently for any runner to have started it, both labels showing nothing proves nothing."""
        for queued, oldest in ((0, 0), (1, 2)):
            with self.subTest(queued=queued, oldest=oldest):
                quiet = observed_dead(**{LARGE: {"queued": queued, "oldest_queued_minutes": oldest},
                                         SMALL: {"running": 0}})
                quiet["label_started"] = {}
                self.assertEqual(cascade.dead(quiet, NOW), frozenset())

    def test_the_sign_runner_reads_the_same_rule(self):
        # The one module object other tests import (their patches are scoped to their own tests).
        if str(SCRIPTS) not in sys.path:
            sys.path.insert(0, str(SCRIPTS))
        import nightly_sign_runner as sign
        snap = observed_dead(38)
        self.assertEqual(sign.dead(snap, NOW), set(cascade.dead(snap, NOW)))


class SwiftTestSkipsWhenPlacementFails(unittest.TestCase):
    def test_swift_test_if_names_the_placement_failure(self):
        # run 49857419664: placement crashed, so swift-test ran with no console user and 35 N-Z suites failed
        # window.screen != nil. A failed macos-placement skips swift-test instead.
        job = yaml.safe_load(WORKFLOW.read_text())["jobs"]["swift-test"]
        cond = "".join(str(job["if"]).split())
        self.assertIn("needs.macos-placement.result!='failure'", cond)


class FleetClientJobs(unittest.TestCase):
    """With every owned and Blacksmith macOS label full or dead, only the jobs that have a build-fleet client
    (FLEET_CLIENT_JOBS: cmux-next.yml's <job>-fleet) are listed in fleet_jobs; nothing is while any label
    can take the job, and the workflow lists only jobs that have their client."""

    LIVE, WAITING = {LARGE: 5, SMALL: 10}, {LARGE: 1, SMALL: 1}

    def shot(self, **side: object) -> dict:
        shot = snapshot(minutes_old=1, large=1, small=1)
        for label in (LARGE, SMALL, SIDE):
            shot["pools"][label] = {"cap": 1, "running": 1, "queued": 1,
                                    "listening": 0, "held_offline": {"units": 1, "cpu": 0, "livelock": 0},
                                    "oldest_queued_s": 240, "as_of": "2026-10-19T21:59:00Z"}
        shot["pools"][SIDE].update(side)
        return shot

    def place(self, owned=(), shot=None, live=None, **overrides):
        return cascade.place(env(**overrides), owned, live or self.LIVE, self.WAITING,
                             cascade.seen(shot or self.shot(), NOW), saturated=True)

    def test_only_listed_jobs_take_the_fleet(self):
        self.assertEqual(self.place(FLEET_CLIENT_JOBS="fast-tier").fleet_jobs, ("fast-tier",))
        self.assertEqual(self.place(FLEET_CLIENT_JOBS="fast-tier swift-canary").fleet_jobs,
                         ("fast-tier", "swift-canary"))
        self.assertEqual(self.place().fleet_jobs, ())
        self.assertEqual(self.place(FLEET_CLIENT_JOBS="").fleet_jobs, ())

    def listening(self) -> dict:
        """The side label has a listener, by a fresh health record (a stale record or snapshot reads full)."""
        fresh = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        shot = self.shot(listening=1, held_offline={"units": 0, "cpu": 0, "livelock": 0}, as_of=fresh)
        shot["generated_at"] = fresh
        return shot

    def test_a_job_a_blacksmith_label_takes_is_listed_for_the_warm_fleet(self):
        # cmux#38130 (run 42434830670): no idle mini, so fast-tier queued on Blacksmith 6 vCPU's moving queue,
        # a cold build, and ran out its 20 minutes compiling on two attempts while the gateway had idle
        # runners. The label still takes the job, and the job is listed too: side_lane_placement.fleet_gateway()
        # moves it to the fleet only with an idle gateway runner for its client.
        placed = self.place(shot=self.listening(), FLEET_CLIENT_JOBS="fast-tier")
        self.assertIn("fast-tier", placed.jobs[SMALL])
        self.assertEqual(placed.fleet_jobs, ("fast-tier",))
        self.assertIn("a warm owned build before a cold Blacksmith macOS one", placed.why)
        # A job without a fleet client keeps only its Blacksmith slot.
        placed = self.place(shot=self.listening(), FLEET_CLIENT_JOBS="")
        self.assertIn("fast-tier", placed.jobs[SMALL])
        self.assertEqual(placed.fleet_jobs, ())

    def test_nothing_is_listed_while_the_job_waits_on_an_owned_label(self):
        # A Blacksmith label under its declared cap, but 6 vCPU stalled: the tier waits on the owned label.
        shot = self.shot()
        shot["pools"][LARGE].update(cap=5, running=1)
        placed = self.place(shot=shot, live={LARGE: 1, SMALL: 10}, FLEET_CLIENT_JOBS="fast-tier")
        self.assertEqual((placed.jobs[LARGE], placed.jobs[SMALL], placed.fleet_jobs), ((), (), ()))
        # No snapshot: nothing is known full, so the tier is listed only because 6 vCPU's queue took it.
        placed = cascade.place(env(FLEET_CLIENT_JOBS="fast-tier"), (), self.LIVE, self.WAITING, None, saturated=True)
        self.assertEqual((placed.jobs[SMALL], placed.fleet_jobs), (("fast-tier", "swift-canary"), ("fast-tier",)))

    def test_the_output_is_space_delimited_like_the_blacksmith_lists(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            cascade.write(self.place(FLEET_CLIENT_JOBS="fast-tier"), {"GITHUB_OUTPUT": str(out)})
            self.assertIn("fleet_jobs= fast-tier \n", out.read_text())

    def test_the_workflow_lists_only_jobs_with_a_client(self):
        jobs = workflow_document(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        place = next(step for step in jobs["macos-placement"]["steps"] if step.get("id") == "place")
        listed = str(place["env"]["FLEET_CLIENT_JOBS"]).split()
        self.assertEqual(listed, ["fast-tier"])
        for job in listed:
            with self.subTest(job=job):
                self.assertIn(job, cascade.CASCADE_JOBS, "only a cascade job is ever left unplaced")
                self.assertIn(f"{job}-fleet", jobs, "a listed job needs its <job>-fleet client")


class GuiOverflow(unittest.TestCase):
    """The GUI jobs' Blacksmith leg (swift-test, daemon-test, generated-files): the largest size that starts them now.

    Run 41123927916 (cmux#28497, 2026-10-30) sent swift-test to 6 vCPU on both attempts, where tests that take
    under a second idle took 78-227 s and the 300 s stall watchdog cut them. 12 vCPU was stalled that day, so
    6 vCPU was the right pick then; the leg was 6 vCPU whatever 12 vCPU's state, though.
    """

    MOVING = cascade.Seen(waits={LARGE: 0.0, SMALL: 0.0})

    def free(self) -> dict:
        return {LARGE: 0, SMALL: 0}

    def test_the_large_size_while_it_moves_and_starts_every_gui_job(self):
        self.assertEqual(cascade.gui_overflow_label(self.free(), self.free(), self.MOVING), LARGE)
        self.assertEqual(cascade.gui_overflow_label({LARGE: 1, SMALL: 2}, self.free(), self.MOVING, jobs=3), LARGE)

    def test_the_small_size_when_the_large_one_cannot_start_them_now(self):
        cases = {
            # Run 41123927916's attempt 1 placement: 0 in flight + 158 queued, oldest queued 1431 min.
            "stalled": ({LARGE: 0, SMALL: 4}, {LARGE: 158, SMALL: 0},
                        cascade.Seen(waits={LARGE: 1431.0, SMALL: 0.0})),
            # A cleared queue on a label that started nothing for an hour reads as free slots.
            "dead": (self.free(), self.free(), cascade.Seen(waits={LARGE: 0.0, SMALL: 0.0}, dead=frozenset({LARGE}))),
            "full": ({LARGE: 5, SMALL: 0}, self.free(), self.MOVING),
            "no slot for each job": ({LARGE: 3, SMALL: 0}, self.free(), self.MOVING),
            # Ten 6 vCPU jobs hold the 60 vCPU pool: twelve are not free at once.
            "pool full": ({LARGE: 0, SMALL: 10}, self.free(), self.MOVING),
            # A queued Blacksmith job takes each freed slot first (fits()).
            "pool queue": ({LARGE: 0, SMALL: 2}, {LARGE: 0, SMALL: 1}, self.MOVING),
            "freshness work queued for it": (self.free(), self.free(),
                                             cascade.Seen(waits={LARGE: 0.0, SMALL: 0.0}, reserved={LARGE: 1})),
            "runner groups unread": (None, self.free(), self.MOVING),
            "snapshot unread": (self.free(), None, None),
            "no snapshot waits": (self.free(), self.free(), None),
            "stale snapshot": (self.free(), self.free(), cascade.Seen(waits={}, stale=True)),
        }
        for name, (live, waiting, seen) in cases.items():
            with self.subTest(name):
                self.assertEqual(cascade.gui_overflow_label(live, waiting, seen, jobs=3), SMALL)


class SharedRunnerStateCascadeTests(unittest.TestCase):
    def document(self, **updates):
        return {"schema": "runner-state/v1", "repository": "manaflow-ai/cmux", "complete": True,
                "generated_at": dt.datetime.now(dt.timezone.utc).isoformat(), "repository_runners": [],
                "runner_groups": {"glaeda-minis": []},
                "scale_sets": {LARGE: 2, SMALL: 5, MACOS_15: 1}, **updates}

    @staticmethod
    def encoded(doc):
        import base64
        import gzip
        return base64.b64encode(gzip.compress(json.dumps(doc).encode())).decode()

    def test_complete_document_supplies_scale_set_counts_without_api_requests(self):
        import os
        from unittest import mock
        with mock.patch.dict(os.environ, {"CI_RUNNER_STATE": self.encoded(self.document())}), \
                mock.patch.object(cascade.Api, "_get", side_effect=AssertionError("live read")):
            counts = cascade.Api("synthetic-token", "manaflow-ai/cmux").in_flight()
        self.assertEqual(counts, {LARGE: 2, SMALL: 5, MACOS_15: 1})

    def test_partial_scale_sets_retain_live_group_fallback(self):
        import os
        from unittest import mock
        def get(path):
            if "visible_to_repository" in path:
                return {"runner_groups": [{"name": f"Blacksmith scale sets - {LARGE}", "id": 20},
                                          {"name": f"Blacksmith scale sets - {SMALL}", "id": 21}]}
            return {"runners": [{"status": "online"}]}
        with mock.patch.dict(os.environ, {"CI_RUNNER_STATE": self.encoded(self.document(scale_sets={LARGE: 0}))}), \
                mock.patch.object(cascade.Api, "_get", side_effect=get) as live:
            counts = cascade.Api("synthetic-token", "manaflow-ai/cmux").in_flight()
        self.assertEqual(counts, {LARGE: 1, SMALL: 1})
        self.assertEqual(live.call_count, 3)

    def test_missing_optional_pool_count_rechecks_its_visible_group_live(self):
        import os
        from unittest import mock
        def get(path):
            if "visible_to_repository" in path:
                return {"runner_groups": [{"name": f"Blacksmith scale sets - {label}", "id": 20 + index}
                                          for index, label in enumerate(cascade.POOL_LABELS)]}
            return {"runners": [{"status": "online"}] * 3}
        document = self.document(scale_sets={LARGE: 2, SMALL: 5})
        with mock.patch.dict(os.environ, {"CI_RUNNER_STATE": self.encoded(document)}), \
                mock.patch.object(cascade.Api, "_get", side_effect=get) as live:
            counts = cascade.Api("synthetic-token", "manaflow-ai/cmux").in_flight()
        self.assertEqual(counts, {LARGE: 3, SMALL: 3, MACOS_15: 3})
        self.assertEqual(live.call_count, 4)


class BlacksmithMacosOffSwitch(unittest.TestCase):
    """Blacksmith macOS is off unless vars.CI_BLACKSMITH_MACOS is `on` (docs/ci/cmux-next-workflow-notes.md#note-350).

    2026-11-14: cmux#42922's daemon tests (run 43590543702, job 132454414807) sat queued on blacksmith-6vcpu-macos-26
    with 0 of its 39 runners online; the rescue's attempt 3 carried attempt 1's placement, so runs-on fell through to
    fromJSON(vars.RUNNER_POOLS).macos_26.
    """

    # A fork's pull request keeps its Blacksmith literal: it gets no repository variables and never runs on an owned Mac.
    FORK = ("github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository"
            " && 'blacksmith-6vcpu-macos-26'")
    # This switch is the macOS 26 cascade's off switch.  macOS 15 remains a
    # separate, explicitly selected compatibility lane and is not changed by
    # cmux#43103.
    BLACKSMITH_MACOS = re.compile(r"blacksmith-\d+vcpu-macos-26(?:['\"]|$)")
    # The repository variables that name a macOS 26 Blacksmith label. MACOS_RUNNER_15, _DISPLAY, _DUAL_XCODE and
    # _BACKGROUND name the macOS 15 lane, which this switch leaves alone. MACOS_RUNNER_PR holds a macOS 26 label too,
    # but the macOS 15 lane's jobs read it beside fromJSON(vars.RUNNER_POOLS).macos_15 as their pull-request runner,
    # so it is left out here; a macOS 26 job that reads only it would pass (a known gap).
    MACOS_26_RUNNER_VARIABLE = re.compile(r"\bvars\.MACOS_RUNNER_(?:26_LARGE|26|IOS|TESTS)\b")
    # Jobs no pull request runs, with why they still name Blacksmith macOS while the switch is off.
    NOT_A_PR_JOB = {
        "dev-landing-compile": "the DEV landing compile (dispatch only) takes dev_landing_place.py's own Blacksmith pick",
    }
    # Credentialed or signing jobs intentionally stay on an ephemeral
    # Blacksmith Mac. Moving them to a persistent mini requires the
    # disposable per-job keychain/claim picker recorded in .github/runners.json.
    BLACKSMITH_ONLY = frozenset({
        "auto-resume-nightly-notarization.yml wait-and-staple: runs-on[0]",
        "auto-resume-nightly-notarization.yml staple-outer: runs-on[0]",
        "auto-resume-nightly-notarization.yml staple-stapled: runs-on[0]",
        "auto-resume-nightly-notarization.yml verify-stapled: runs-on[0]",
        "auto-resume-nightly-notarization.yml generate-deltas: runs-on[0]",
        "cloud-chat-proof.yml proof-staging: runs-on[0]",
        "cloud-chat-proof.yml proof-prod: runs-on[0]",
        # The staging agent account signs in on an ephemeral VM (#49943), as cloud-rd-link-readback.
        "cmux-next-pair-e2e-vm.yml pair-e2e: runs-on[0]",
        # Counts the decisions a fresh Mac's first launch shows (#70435): a clean VM with no Claude Code, no Codex and
        # no cmux state. An owned side-lane Mac has all three, and the walk reads one as "not judged", never a count.
        "first-run-decisions-check.yml walk: runs-on[0]",
        # smoke-26 is the Stable DMG's UI test on macOS 26 and refuses any other OS. The owned side lane is the
        # macOS 27 Xcode 27.2 pool, so Blacksmith macOS 26 is the only macOS 26 there is (run 48235870162).
        "stable-next.yml smoke-26: runs-on[0]",
        # The AX driver's Accessibility grant takes root, which the owned mac-gui hosts lack (#68684, run 46308821592).
        "screen-share-remote-commands-timing.yml viewer: runs-on[0]",
        "cmux-next-dev-daily.yml sign: runs-on[0]",
        "cmux-next-dev-daily.yml sign-blacksmith: runs-on[0]",
        "cmux-next-dev-daily.yml verify: runs-on[0]",
        "cmux-tui-team-signed.yml sign: runs-on[0]",
        # #47936: build-helper runs the commit's code where no signing identity is in reach; sign-helper signs it.
        "cmux-tui-team-signed.yml build-helper: runs-on[0]",
        "cmux-tui-team-signed.yml sign-helper: runs-on[0]",
        "ios-appstore-upload.yml upload: runs-on[0]",
        # cmux β's RC signer: the release environment's App Store Connect key and distribution certificate.
        "ios-beta-testflight.yml upload: runs-on[0]",
        "ios-e2e.yml mac-ios-e2e: runs-on[0]",
        "ios-internal-nightly.yml archive: runs-on[0]",
        "ios-internal-nightly.yml upload: runs-on[0]",
        "ios-review-gate.yml reviewer-path: runs-on[0]",
        "ios-testflight.yml upload: runs-on[0]",
        "ios-streamed-validate.yml validate: runs-on[0]",
        "machine-vault-e2e.yml e2e: runs-on[0]",
        "release.yml build-sign-notarize: runs-on[0]",
        "release.yml build-sign-notarize-blacksmith: runs-on[0]",
        "resume-nightly-notarization.yml resume: runs-on[0]",
        "resume-nightly-notarization.yml verify-stapled: runs-on[0]",
        "cmux-next-perf-budgets.yml blacksmith-mac: runs-on[0]",
        # Installs the published NIGHTLY into /Applications and has Sparkle replace and relaunch it: a disposable Mac.
        "nightly-next-update-e2e.yml update: runs-on[0]",
        # The Stable channel's twin of nightly-next-update-e2e (#64600, schedule and dispatch only): it installs a
        # Stable into /Applications and has Sparkle replace and relaunch it, so it needs a disposable Mac.
        "stable-next-update-e2e.yml update: runs-on[0]",
        # Push and dispatch only (#64547): the seed runs on the pool pr-pipeline.yml's ios-fast-runner falls back to,
        # so the DerivedData it writes has the workspace path that fallback reads.
        "ios-link-ffi-cache-seed.yml seed: runs-on[0]",
        # The hosted first-connect TTI legs: the probe's samples are defined on a hosted runner, not an owned Mac.
        "ios-launch-tti-hosted.yml measure: runs-on[0]",
        "stable-next.yml sign: runs-on[0]",
        # cmux TestFlight's signer, INTERNAL's twin (#74931): an ephemeral signer keeps the signing key off owned Macs.
        "ios-cmux-testflight.yml upload: runs-on[0]",
        # Mints the cmux-bot token and opens the selector table pull request (#73797) on the ephemeral macOS 26 pool.
        "cmux-next-objc-probe-heal.yml probe: runs-on[0]",
        # Its one Blacksmith branch is a rescued run's (inputs.rescue == 'blacksmith', dispatched only while the
        # switch allows it, scripts/ci/app_ffi_rescue.py), and it reads only the slot its placement found live
        # (blacksmith_12_jobs / blacksmith_6_jobs; none for a dead or stalled label), which this resolver cannot see.
        # tests/test_app_ffi_release_workflow.py BuildRescueNeverToAnOffOrDeadBlacksmith holds the rest.
        "app-ffi-release.yml build: runs-on[0]",
    })

    def blacksmith_labels(self, expression: str, switch: tuple[str, ...]) -> set[str]:
        from runs_on_labels import resolve_labels  # noqa: PLC0415 - the over-approximating label resolver
        # The repository sets the side lane variable (.github/single-host-fallbacks.json): the switch's owned route.
        # The fork clause ends at its own literal: `.*?` used to run on past a Linux fork clause's `||` to the next
        # macOS literal, cutting a parenthesis, and the expression fell to the literal scan below (swift-canary).
        text = re.sub(
            r"github\.event_name == 'pull_request' && github\.event\.pull_request\.head\.repo\.full_name != "
            r"github\.repository[^|]*?&& (?:'(?:blacksmith-6|blacksmith-12)vcpu-macos-26'|'macos-26')",
            "false", expression,
        ).replace("vars.CI_SIDE_LANE_RUNNER", f"'{SIDE}'")
        # reload-build's explicit-ref path keeps an untrusted revision on the
        # ephemeral macOS pool even when the Blacksmith switch is off. That
        # branch is intentionally safe; do not mistake its pool read for an
        # owned fallback while checking the off-switch class.
        text = re.sub(
            r"needs\.resolve-ref\.outputs\.trusted_ref != 'true' && fromJSON\(vars\.RUNNER_POOLS\)\.macos_26",
            "false", text,
        )
        # A runner variable that holds a macOS 26 Blacksmith label (each does on 2026-11-17) is that label
        # whenever it is set: read ahead of the gate it wins, as `vars.MACOS_RUNNER_26 || (<gate> || <pool>)` did on
        # stable-next's re-runs. Unknown to the resolver, it used to pass.
        text = self.MACOS_26_RUNNER_VARIABLE.sub("'blacksmith-6vcpu-macos-26'", text)
        # The macOS 15 lane's pools are that lane, which this switch leaves alone. Their macOS 26 members are the
        # lane's failover (#64925 routes macos_15 readers to macOS 26 when 15 is out), not a cascade read.
        text = re.sub(r"fromJSON\(vars\.RUNNER_POOLS\)\.macos_(15|latest)\b",
                      lambda match: f"'blacksmith-6vcpu-macos-{match.group(1)}'", text)
        try:
            labels = resolve_labels(text, variables={"CI_BLACKSMITH_MACOS": switch})
            return {label for label in labels if isinstance(label, str) and self.BLACKSMITH_MACOS.match(label)}
        except ValueError:
            # A workflow expression can use syntax the test evaluator does not
            # model yet (for example a JSON array index). Keep the detector
            # conservative: an unsupported expression with a Blacksmith
            # literal is still an offender and must be allowlisted explicitly.
            return set(self.BLACKSMITH_MACOS.findall(text))

    def routes(self, path: Path = WORKFLOW) -> dict[str, str]:
        jobs = _parse_workflow(path.read_text(encoding="utf-8"))["jobs"]
        out = {}
        for name, job in jobs.items():
            resolved = workflow_jobs.resolve(job)
            for index, cell in enumerate(resolved.runs_on_cells or ()):
                out[f"{path.name} {name}: runs-on[{index}]"] = cell
            runner = resolved.env.get("CMUX_NEXT_RUNNER")
            if runner:
                out[f"{path.name} {name}: CMUX_NEXT_RUNNER"] = runner
        if "macos-placement" in jobs:
            place = next(step for step in jobs["macos-placement"]["steps"] if step.get("id") == "place")
            if "GUI_LAST_RESORT" in (place.get("env") or {}):
                out[f"{path.name} macos-placement: GUI_LAST_RESORT"] = place["env"]["GUI_LAST_RESORT"]
        return out

    def test_every_blacksmith_macos_job_is_behind_the_off_switch(self):
        routes = {}
        for path in sorted(WORKFLOWS.glob("*.yml")):
            raw = path.read_text(encoding="utf-8")
            if (path.name != WORKFLOW.name and "\\" not in raw and "blacksmith" not in raw
                    and "RUNNER_POOLS" not in raw and "MACOS_RUNNER_" not in raw
                    and "macos-placement" not in raw):
                continue
            try:
                routes.update(self.routes(path))
            except (KeyError, TypeError, ValueError) as error:
                self.fail(f"could not inspect {path.name}: {error}")
        offenders = {where: sorted(found) for where, expression in routes.items()
                     if where.split(" ", 2)[1].rstrip(":") not in self.NOT_A_PR_JOB
                     and where not in self.BLACKSMITH_ONLY
                     and (found := self.blacksmith_labels(expression, ())) }
        self.assertEqual(offenders, {}, "with vars.CI_BLACKSMITH_MACOS unset these routes can still name a "
                         "Blacksmith macOS label: wrap the read as (vars.CI_BLACKSMITH_MACOS != 'on' && vars.CI_SIDE_LANE_RUNNER || "
                         "<read>) (docs/ci/cmux-next-workflow-notes.md#note-350)")
        # cmux#75070 folded the switch out of cmux-next.yml: `on` no longer resumes Blacksmith there either.
        for where in ("cmux-next.yml daemon-test: runs-on[0]", "cmux-next.yml swift-test: runs-on[0]",
                      "cmux-next.yml fast-tier: runs-on[0]", "cmux-next.yml release-compile: runs-on[0]"):
            with self.subTest(where=where):
                self.assertEqual(self.blacksmith_labels(routes[where], ("on",)), set(), where)

    def test_reload_dispatch_requires_trusted_source_for_owned_fallback(self):
        job = workflow_document((WORKFLOWS / "reload-build.yml").read_text())["jobs"]["build"]
        for requested in ("", "auto", OWNED_MAC, "depot-legacy"):
            for trusted in ("true", "false", ""):
                for attempt in (1, 2, 3):
                    with self.subTest(requested=requested, trusted=trusted, attempt=attempt):
                        context = github_context("workflow_dispatch", CI_BLACKSMITH_MACOS="",
                                                 CI_PR_POOL_OWNED="1", CI_SIDE_LANE_RUNNER=SIDE,
                                                 RUNNER_POOLS=json.dumps({"macos_26": SMALL}))
                        context["github"]["run_attempt"] = str(attempt)
                        context["inputs"].update(runner=requested, platform="macos")
                        context["needs"] = {"resolve-ref": {"outputs": {"trusted_ref": trusted}}}
                        self.assertEqual(evaluate(runs_on_of(job), context),
                                         OWNED_MAC if trusted == "true" else SMALL)

    def test_the_incident_rerun_takes_the_owned_label(self):
        """Run 43590543702's attempt 3: a bot re-run with attempt 1's placement carried, CI_PR_POOL_OWNED on."""
        jobs = _parse_workflow(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        # cmux#75070 folded the switch out of the workflow: `on` keeps the owned label too.
        for switch, side, expected in (("", SIDE, SIDE), ("on", SIDE, SIDE)):
            context = github_context("pull_request", CI_PR_POOL_OWNED="1", CI_SIDE_LANE_RUNNER=side,
                                     CI_BLACKSMITH_MACOS=switch)
            context["github"].update(run_attempt="3", triggering_actor="cmux-bot[bot]", repository="manaflow-ai/cmux",
                                     event={"pull_request": {"head": {"repo": {"full_name": "manaflow-ai/cmux"}}}})
            context["needs"] = {"macos-placement": {"outputs": {"placed_attempt": "1"}}}
            with self.subTest(switch=switch, side=side):
                self.assertEqual(evaluate(runs_on_of(jobs["daemon-test"]), context), expected)

    def test_the_placement_takes_no_blacksmith_label_while_off(self):
        live, waiting = {LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0}
        off = cascade.place(env(CI_BLACKSMITH_MACOS=""), (), live, waiting, saturated=True)
        self.assertEqual({label: jobs for label, jobs in off.jobs.items() if jobs}, {})
        self.assertEqual((off.retry_runner, off.retry_jobs), ("", ()))
        self.assertTrue(set(cascade.LABELS) <= set(off.fresh_stall))
        self.assertIn("Blacksmith macOS is off", off.why)
        on = cascade.place(env(CI_BLACKSMITH_MACOS="on"), (), live, waiting, saturated=True)
        self.assertTrue(any(on.jobs.values()))
        self.assertEqual(placement.gui_overflow(env(CI_BLACKSMITH_MACOS=""), live, waiting, None), "")
        self.assertEqual(placement.gui_overflow(env(CI_BLACKSMITH_MACOS="on"), live, waiting, None), SMALL)

    def test_a_fleet_client_job_no_idle_mini_took_spills_to_the_fleet_while_off(self):
        # 2026-11-23 09-11Z: with Blacksmith macOS off the fast tier queued 46 to 65 min on the side label (all
        # its slots busy) while the gateway had idle runners: place() never listed it for its fleet client.
        live, waiting = {LARGE: 0, SMALL: 0}, {LARGE: 0, SMALL: 0}
        values = {"CI_BLACKSMITH_MACOS": "", "FLEET_CLIENT_JOBS": "fast-tier"}
        spilled = cascade.place(env(**values), (), live, waiting, saturated=True)
        self.assertEqual(spilled.fleet_jobs, ("fast-tier",))
        self.assertEqual({label: jobs for label, jobs in spilled.jobs.items() if jobs}, {})
        self.assertIn("reserved for the fleet gateway", spilled.why)
        self.assertIn(cascade.FLEET_SPILL_SWITCH, spilled.why)
        # An idle mini took it, the runners were unread, or the off switch is `0`: it stays on its owned label.
        self.assertEqual(cascade.place(env(**values), ("fast-tier",), live, waiting, saturated=True).fleet_jobs, ())
        self.assertEqual(cascade.place(env(**values), (), live, waiting, saturated=False).fleet_jobs, ())
        off = cascade.place(env(**values, CI_FAST_TIER_FLEET_SPILL="0"), (), live, waiting, saturated=True)
        self.assertEqual(off.fleet_jobs, ())
        # Only FLEET_CLIENT_JOBS spill, and with Blacksmith on the cascade places as before.
        self.assertEqual(cascade.place(env(CI_BLACKSMITH_MACOS=""), (), live, waiting, saturated=True).fleet_jobs, ())
        on = cascade.place(env(**{**values, "CI_BLACKSMITH_MACOS": "on"}), (), live, waiting, saturated=True)
        self.assertNotIn("fleet gateway (vars.", on.why)

    def test_the_spill_switch_reaches_macos_placement(self):
        workflow = workflow_document((ROOT / ".github/workflows/cmux-next.yml").read_text())
        steps = workflow["jobs"]["macos-placement"]["steps"]
        envs = [step.get("env") or {} for step in steps if "FLEET_CLIENT_JOBS" in (step.get("env") or {})]
        self.assertTrue(envs)
        for step_env in envs:
            self.assertEqual(step_env.get(cascade.FLEET_SPILL_SWITCH), "${{ vars.CI_FAST_TIER_FLEET_SPILL }}")

    def test_the_read_deadline_route_is_owned_while_off(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "output"
            placement._timeout_fallback(env(CI_BLACKSMITH_MACOS="", GITHUB_OUTPUT=str(out)))
            written = dict(line.split("=", 1) for line in out.read_text().splitlines())
        self.assertEqual(written["runner"], SIDE)
        self.assertFalse([key for key, value in written.items()
                          if key != "fresh_stalled" and self.BLACKSMITH_MACOS.search(value)], written)


# A bot re-run past a workflow's attempt cap keeps a runner that serves it (cmuxterm-hq#10952).
# cmux#42880's fast tier, run 43600399789 attempt 5 (triggered by cmux-bot), sat queued on blacksmith-6vcpu-macos-26
# with no runner: past `run_attempt <= 3` (#22565) the cmux-next Mac routes fell through to vars.MACOS_RUNNER_26, a
# Blacksmith macOS label, ahead of the off switch. Every route of a workflow with an attempt cap (runs-on, and
# CMUX_NEXT_RUNNER where a job sets it) is evaluated with Blacksmith macOS off: a route attempt 1 serves with an owned
# label never gives a bot re-run (attempts 2 to 6, placement run again or carried from attempt 1) a Blacksmith macOS
# label. With the switch `on` the designed overflow past the cap still holds.
RERUN_BLACKSMITH_MACOS = re.compile(r"blacksmith-\d+vcpu-macos-")
RERUN_ATTEMPT_CAP = re.compile(r"github\.run_attempt\s*<=\s*\d")
RERUN_BOT = "cmux-bot[bot]"


def rerun_capped_workflows() -> list[Path]:
    """The workflows whose routes cap re-run attempts (`github.run_attempt <= N`), and cmux-next.yml, whose bot
    re-runs are placed afresh at every attempt (macos-placement's `if`) instead of capped."""
    return sorted(p for p in WORKFLOW.parent.glob("*.yml") if p == WORKFLOW or RERUN_ATTEMPT_CAP.search(p.read_text()))


def rerun_routes(path: Path) -> dict[str, str]:
    jobs = (_parse_workflow(path.read_text(encoding="utf-8")) or {}).get("jobs") or {}
    out = {}
    for name, job in jobs.items():
        if not isinstance(job, dict):
            continue
        resolved = workflow_jobs.resolve(job)
        for index, cell in enumerate(resolved.runs_on_cells or ()):
            if isinstance(cell, str) and "${{" in cell:
                out[f"{path.name} {name}: runs-on[{index}]"] = cell
        runner = resolved.env.get("CMUX_NEXT_RUNNER")
        if isinstance(runner, str) and "${{" in runner:
            out[f"{path.name} {name}: CMUX_NEXT_RUNNER"] = runner
    return out


def rerun_route_at(expression: str, attempt: int, switch: str, placed: int = 1) -> object:
    """The label a bot re-run's attempt takes on a member's pull request, owned pools on, the side lane set, the
    repository's generic macOS variable naming the small Blacksmith label (what run 43600399789's attempt 5 got), and
    placement last run at attempt `placed` (1: carried into the re-run; the attempt itself: placement ran again)."""
    context = github_context("pull_request", CI_PR_POOL_OWNED="1", CI_SIDE_LANE_RUNNER=SIDE,
                             CI_BLACKSMITH_MACOS=switch, MACOS_RUNNER_26=SMALL)
    context["github"].update(run_attempt=str(attempt), triggering_actor=RERUN_BOT, repository="manaflow-ai/cmux",
                             event={"pull_request": {"head": {"repo": {"full_name": "manaflow-ai/cmux"}},
                                                     "author_association": "MEMBER", "labels": []}})
    context["needs"] = _RerunPlacedNeeds(placed)
    return evaluate(expression, context)


class _RerunPlacedNeeds(dict):
    """needs.<any job>.outputs.placed_attempt is the attempt placement last ran at; every other output and result is
    empty, as a skipped or carried job reads."""

    def __init__(self, placed):
        super().__init__()
        self.placed = placed

    def get(self, key, default=None):
        return {"outputs": {"placed_attempt": str(self.placed)}, "result": "skipped"}

    def __getitem__(self, key):
        return self.get(key)

    def __contains__(self, key):
        return True


class RerunPastTheAttemptCap(unittest.TestCase):
    maxDiff = None

    def test_the_workflows_with_an_attempt_cap_are_read(self):
        names = {p.name for p in rerun_capped_workflows()}
        self.assertIn("cmux-next.yml", names)
        self.assertGreater(sum(len(rerun_routes(p)) for p in rerun_capped_workflows()), 20)

    def test_a_bot_rerun_past_the_cap_keeps_an_owned_runner_while_blacksmith_macos_is_off(self):
        stranded = {}
        for path in rerun_capped_workflows():
            for where, expression in rerun_routes(path).items():
                try:
                    first = rerun_route_at(expression, 1, "")
                except Exception:  # noqa: BLE001 - an expression this evaluator cannot read is not judged here
                    continue
                if not isinstance(first, str) or not first or RERUN_BLACKSMITH_MACOS.match(first):
                    continue  # a route that is not owned at attempt 1 is not this check's (forks, Blacksmith jobs)
                for attempt in range(2, 7):
                    found = [(placed, label) for placed in sorted({1, attempt})
                             if isinstance(label := rerun_route_at(expression, attempt, "", placed), str)
                             and RERUN_BLACKSMITH_MACOS.match(label)]
                    if found:
                        stranded[where] = f"attempt 1 {first}, attempt {attempt} (placed at {found[0][0]}) {found[0][1]}"
                        break
        self.assertEqual(stranded, {}, "with vars.CI_BLACKSMITH_MACOS off these routes send a bot re-run past the "
                         "attempt cap to a Blacksmith macOS label nothing serves (cmuxterm-hq#10952): put the read "
                         "behind the switch, (vars.CI_BLACKSMITH_MACOS != 'on' && vars.CI_SIDE_LANE_RUNNER || ...)")

    def test_the_incident_fast_tier_attempt_5_takes_the_side_lane(self):
        """Run 43600399789 attempt 5: the fast tier of cmux#42880."""
        jobs = workflow_document(WORKFLOW.read_text())["jobs"]
        fast_tier = workflow_jobs.resolve(jobs["fast-tier"]).runs_on_cells[0]
        self.assertEqual(jobs["fast-tier"]["name"], "cmux-next fast tier")
        # cmux#75070 folded the switch out: `on` no longer sends the bot's attempt 4 to Blacksmith either.
        for switch in ("", "on"):
            self.assertEqual(rerun_route_at(fast_tier, 5, switch), SIDE)


# vars.CI_BLACKSMITH_MACOS=pr-rescue (hq#11523): Blacksmith macOS for cmux-next.yml's pull-request jobs only.
# 2026-11-15 17:32Z glaeda-side-std-xcode-26.6 had 76 jobs queued, the oldest 150 min, and `on` would also have
# moved the nightly, promote, signing and release jobs, which stay off Blacksmith.
RESCUE = cascade.PR_RESCUE
CMUX_NEXT_REF = "manaflow-ai/cmux/.github/workflows/cmux-next.yml@refs/pull/43039/merge"
# The workflows that must read pr-rescue as off: nightly, promote, signing and release.
RESCUE_IGNORED = ("nightly.yml", "nightly-sign.yml", "nightly-next-train.yml", "nightly-next-canary.yml",
                  "nightly-next-launch-smoke.yml", "stable-next.yml",
                  "signing-keychain-macos.yml", "app-ffi-release.yml", "release.yml")
SWITCH_READ = re.compile(r"vars\.CI_BLACKSMITH_MACOS(?!\s*\}\})")
SWITCH_COMPARED = re.compile(r"vars\.CI_BLACKSMITH_MACOS\s*(?:==|!=)\s*'on'")


# The dispatch inputs that name a cmux-next.yml run other than `cmux-next · <sha>`, or a push's same-tree run: under
# pr-rescue a bot's re-run of any of them keeps the side lane (DEV daily is a delivery build).
NOT_A_PULL_DISPATCH = ({"dev_daily": True}, {"tip_swift_suite": True}, {"tip_daemon_suite": True},
                       {"base_tier": True}, {"no_reuse": True}, {"same_tree_origin": "push"},
                       {"same_tree_origin": "dispatch"}, {"same_tree_origin": "pull_request", "dev_daily": True})
# A same-tree run of a pull request (scripts/ci/cmux_next_tree_notify.py), and a plain dispatch on its branch.
PULL_DISPATCH = ({"same_tree_origin": "pull_request", "same_tree_sha": "a" * 40, "same_tree_tiers": "daemon,scheme"},
                 {"same_tree_origin": ""})


def route_at(expression: str, event: str, attempt: int, switch: str, placed: int = 1,
             actor: str = RERUN_BOT, inputs: dict | None = None, retry: tuple = ()) -> object:
    """rerun_route_at() for any event, triggering actor and dispatch inputs; with retry (jobs), the placement at
    attempt `placed` also wrote the small Blacksmith label as their retry label."""
    context = github_context(event, CI_PR_POOL_OWNED="1", CI_SIDE_LANE_RUNNER=SIDE,
                             CI_BLACKSMITH_MACOS=switch, MACOS_RUNNER_26=SMALL)
    if inputs is not None:
        context["inputs"] = {"same_tree_origin": "", "dev_daily": False, "tip_swift_suite": False,
                             "tip_daemon_suite": False, "base_tier": False, "no_reuse": False, **inputs}
    pull = {"pull_request": {"head": {"repo": {"full_name": "manaflow-ai/cmux"}},
                             "author_association": "MEMBER", "labels": []}}
    context["github"].update(run_attempt=str(attempt), triggering_actor=actor, repository="manaflow-ai/cmux",
                             event=pull if event == "pull_request" else {})
    context["needs"] = _RetryPlacedNeeds(placed, SMALL, retry) if retry else _RerunPlacedNeeds(placed)
    return evaluate(expression, context)


# The jobs whose route reads the placement's retry label (retry_jobs, retry_runner).
RETRY_JOBS = ("fast-tier", "swift-canary", "cmux-scheme-compile", "release-compile", "swift-test", "daemon-test",
              "generated-files")


def rescue_env(**overrides: str) -> dict:
    return env(**{"CI_BLACKSMITH_MACOS": RESCUE, "GITHUB_EVENT_NAME": "pull_request",
                  "GITHUB_WORKFLOW_REF": CMUX_NEXT_REF, **overrides})


class BlacksmithPrRescue(unittest.TestCase):
    maxDiff = None

    def test_only_a_cmux_next_pull_request_run_honors_it(self):
        self.assertTrue(cascade.pr_rescue(rescue_env()))
        for event in ("push", "schedule", "workflow_dispatch", "workflow_run", "merge_group"):
            with self.subTest(event=event):
                self.assertFalse(cascade.pr_rescue(rescue_env(GITHUB_EVENT_NAME=event)))
        # A dispatch gating a pull request (PULL_DISPATCH) is read as its pull request's run; no other event is.
        self.assertTrue(cascade.pr_rescue(rescue_env(GITHUB_EVENT_NAME="workflow_dispatch",
                                                     **{cascade.PULL_DISPATCH: "true"})))
        for event in ("push", "schedule", "workflow_run"):
            with self.subTest(event=event, pull_dispatch=True):
                self.assertFalse(cascade.pr_rescue(rescue_env(GITHUB_EVENT_NAME=event,
                                                              **{cascade.PULL_DISPATCH: "true"})))
        for name in RESCUE_IGNORED:
            with self.subTest(workflow=name):
                ref = f"manaflow-ai/cmux/.github/workflows/{name}@refs/heads/feat-cmux-next"
                self.assertFalse(cascade.pr_rescue(rescue_env(GITHUB_WORKFLOW_REF=ref)))
                self.assertFalse(cascade.blacksmith_on(rescue_env(GITHUB_WORKFLOW_REF=ref)))
        # pr-rescue never turns the repository-wide switch on.
        self.assertFalse(cascade.blacksmith_on(rescue_env()))

    def test_placement_overflows_only_past_the_owned_route_threshold_under_the_cap(self):
        full, busy = DeadEndRoute.FULL, DeadEndRoute.BUSY_SMALL
        seen = DeadEndRoute.INCIDENT
        jobs = " fast-tier swift-canary cmux-scheme-compile release-compile "
        starved = cascade.place(rescue_env(CASCADE_RUNS=jobs), (), full, busy, seen, saturated=True,
                                route_wait=150.0)
        self.assertEqual(len(starved.jobs[SMALL]), cascade.MAX_PER_RUN)
        self.assertFalse(starved.jobs[LARGE])
        under = cascade.place(rescue_env(CASCADE_RUNS=jobs), (), full, busy, seen, saturated=True,
                              route_wait=cascade.RESCUE_ROUTE_MINUTES - 1)
        self.assertEqual(under.jobs, none_placed())
        self.assertIn(RESCUE, under.why)
        for name, overrides in (("push", {"GITHUB_EVENT_NAME": "push"}),
                                ("app-ffi-release", {"GITHUB_WORKFLOW_REF": "manaflow-ai/cmux/.github/workflows/"
                                                                            "app-ffi-release.yml@refs/heads/main"})):
            with self.subTest(name):
                result = cascade.place(rescue_env(CASCADE_RUNS=jobs, **overrides), (), full, busy, seen,
                                       saturated=True, route_wait=150.0)
                self.assertEqual(result.jobs, none_placed())
                self.assertEqual((result.retry_runner, result.retry_jobs), ("", ()))

    def test_a_pull_requests_same_tree_dispatch_is_placed_like_its_pull_request(self):
        """cmux#44529's scheme compile (run 43879624016) queued on glaeda-side-std-xcode-26.6 from 13:50Z on 2026-11-16.
        cmux#44673 sent such a dispatch's bot re-run off the side lane; cmux#45176 moved every re-run to the
        placement's retry label, and placement honored pull_request runs only, so the dispatch was stuck again."""
        jobs = " fast-tier swift-canary cmux-scheme-compile release-compile "
        full, busy, seen = DeadEndRoute.FULL, DeadEndRoute.BUSY_SMALL, DeadEndRoute.INCIDENT
        dispatch = rescue_env(CASCADE_RUNS=jobs, GITHUB_EVENT_NAME="workflow_dispatch", **{cascade.PULL_DISPATCH: "true"})
        starved = cascade.place(dispatch, (), full, busy, seen, saturated=True, route_wait=150.0)
        self.assertEqual(len(starved.jobs[SMALL]), cascade.MAX_PER_RUN)
        plain = rescue_env(CASCADE_RUNS=jobs, GITHUB_EVENT_NAME="workflow_dispatch")
        self.assertEqual(cascade.place(plain, (), full, busy, seen, saturated=True, route_wait=150.0).jobs,
                         none_placed())
        step = next(step for step in workflow_document(WORKFLOW.read_text())["jobs"]["macos-placement"]["steps"]
                    if step.get("id") == "place")
        expression = step["env"][cascade.PULL_DISPATCH]
        for clause in ("github.event_name == 'workflow_dispatch'", "inputs.same_tree_origin == ''",
                       "inputs.same_tree_origin == 'pull_request'", "inputs.dev_daily != true",
                       "inputs.tip_swift_suite != true", "inputs.tip_daemon_suite != true",
                       "inputs.base_tier != true", "inputs.no_reuse != true"):
            with self.subTest(clause=clause):
                self.assertIn(clause, expression)

    def test_nightly_promote_signing_and_release_workflows_read_it_as_off(self):
        for name in RESCUE_IGNORED:
            path = WORKFLOWS / name
            with self.subTest(workflow=name):
                text = path.read_text()
                self.assertNotIn(RESCUE, text)
                code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
                reads = SWITCH_READ.findall(code)
                self.assertEqual(len(reads), len(SWITCH_COMPARED.findall(code)),
                                 f"{name} reads vars.CI_BLACKSMITH_MACOS other than as == / != 'on'")
                for where, expression in rerun_routes(path).items():
                    for event, attempt in itertools.product(("push", "schedule", "workflow_dispatch",
                                                             "pull_request"), (1, 2, 4)):
                        try:
                            off = route_at(expression, event, attempt, "")
                        except Exception:  # noqa: BLE001 - an expression this evaluator cannot read
                            break
                        self.assertEqual(route_at(expression, event, attempt, RESCUE), off,
                                         f"{where} {event} attempt {attempt}")

    def test_cmux_next_only_pull_request_reruns_take_blacksmith(self):
        routes = rerun_routes(WORKFLOW)
        moved = set()
        for where, expression in routes.items():
            try:
                first = route_at(expression, "pull_request", 1, "")
            except Exception:  # noqa: BLE001 - an expression this evaluator cannot read
                continue
            with self.subTest(where=where):
                # Attempt 1 without a placement that opened the rescue is unchanged.
                self.assertEqual(route_at(expression, "pull_request", 1, RESCUE), first)
                for event in ("push", "schedule"):
                    for attempt in (1, 2, 4):
                        self.assertEqual(route_at(expression, event, attempt, RESCUE),
                                         route_at(expression, event, attempt, ""), f"{event} attempt {attempt}")
                # A dispatch that gates no pull request, and a person's re-run of one that does, keep their route
                # (a bot's re-run of one that does: test_a_bot_rerun_of_a_pull_requests_dispatch_takes_blacksmith).
                for inputs, actor, attempt in itertools.product(NOT_A_PULL_DISPATCH + PULL_DISPATCH,
                                                                (RERUN_BOT, "a-person"), (1, 2, 4)):
                    if inputs in PULL_DISPATCH and actor == RERUN_BOT and attempt > 1:
                        continue
                    self.assertEqual(route_at(expression, "workflow_dispatch", attempt, RESCUE, actor=actor,
                                              inputs=inputs),
                                     route_at(expression, "workflow_dispatch", attempt, "", actor=actor,
                                              inputs=inputs), f"dispatch {inputs} by {actor} attempt {attempt}")
                # A re-run the placement wrote no retry label for keeps its route (cmux#44966); one it did takes it.
                for placed in (1, 2):
                    self.assertEqual(route_at(expression, "pull_request", 2, RESCUE, placed=placed),
                                     route_at(expression, "pull_request", 2, "", placed=placed), f"placed {placed}")
                rerun = route_at(expression, "pull_request", 2, RESCUE, placed=2, retry=RETRY_JOBS)
                if isinstance(rerun, str) and RERUN_BLACKSMITH_MACOS.match(rerun):
                    moved.add(where.split(" ", 2)[1].rstrip(":"))
        for job in ("fast-tier", "swift-test", "daemon-test", "cmux-scheme-compile"):
            self.assertIn(job, moved)

    def test_the_target_scheme_compile_rerun_takes_blacksmith(self):
        """cmux#43039's cmux app scheme compile (Debug), job 132871933209, 84 min on the side lane at 17:32Z."""
        job = workflow_document(WORKFLOW.read_text())["jobs"]["cmux-scheme-compile"]
        expression = runs_on_of(job)
        self.assertEqual(route_at(expression, "pull_request", 1, RESCUE), SIDE)
        self.assertEqual(route_at(expression, "pull_request", 2, RESCUE, placed=2, retry=RETRY_JOBS), SMALL)
        self.assertEqual(route_at(expression, "pull_request", 2, RESCUE, placed=2), SIDE)
        self.assertEqual(route_at(expression, "pull_request", 2, ""), SIDE)
        self.assertEqual(route_at(expression, "push", 2, RESCUE), route_at(expression, "push", 2, ""))

    def test_a_bot_rerun_of_a_pull_requests_dispatch_takes_only_the_placements_label(self):
        """cmux#44529's scheme compile (job 133341854319) in same-tree run 43879624016, `cmux-next · <head>`, queued
        on glaeda-side-std-xcode-26.6 from 13:50Z on 2026-11-16 (cmuxterm-hq#12109). Its re-run took the plain
        fallback, vars.MACOS_RUNNER_26, until cmux#44966 showed that label can have no runner online: a re-run now
        takes Blacksmith macOS only through the placement's retry label, as the pull_request run's does."""
        job = workflow_document(WORKFLOW.read_text())["jobs"]["cmux-scheme-compile"]
        expression = runs_on_of(job)
        for inputs in PULL_DISPATCH + NOT_A_PULL_DISPATCH:
            with self.subTest(inputs=inputs):
                self.assertEqual(route_at(expression, "workflow_dispatch", 1, RESCUE, inputs=inputs), SIDE)
                for actor, placed in itertools.product((RERUN_BOT, "a-person"), (1, 2)):
                    self.assertEqual(route_at(expression, "workflow_dispatch", 2, RESCUE, placed=placed, actor=actor,
                                              inputs=inputs), SIDE)
                self.assertEqual(route_at(expression, "workflow_dispatch", 2, RESCUE, placed=2, inputs=inputs,
                                          retry=RETRY_JOBS), SMALL)
        moved = set()
        for where, route in rerun_routes(WORKFLOW).items():
            try:
                rerun = route_at(route, "workflow_dispatch", 2, RESCUE, placed=2, inputs=PULL_DISPATCH[0],
                                 retry=RETRY_JOBS)
            except Exception:  # noqa: BLE001 - an expression this evaluator cannot read
                continue
            if isinstance(rerun, str) and RERUN_BLACKSMITH_MACOS.match(rerun):
                moved.add(where.split(" ", 2)[1].rstrip(":"))
        for name in ("fast-tier", "swift-canary", "cmux-scheme-compile", "release-compile"):
            self.assertIn(name, moved)

class _RetryPlacedNeeds(_RerunPlacedNeeds):
    """_RerunPlacedNeeds whose placement also wrote a retry label for `jobs` (retry_runner, retry_jobs)."""

    def __init__(self, placed, runner, jobs):
        super().__init__(placed)
        self.runner, self.jobs = runner, f" {' '.join(jobs)} " if jobs else ""

    def get(self, key, default=None):
        out = super().get(key, default)
        out["outputs"].update(retry_runner=self.runner, retry_jobs=self.jobs)
        return out


def rescue_rerun_routes() -> dict[str, str]:
    """Every cmux-next.yml route a pull request's re-run reads: runs-on, CMUX_NEXT_RUNNER and CMUX_NEXT_SIDE_ROUTE
    (the workflow's and each job's)."""
    workflow = workflow_document(WORKFLOW.read_text())
    routes = dict(rerun_routes(WORKFLOW))
    routes["cmux-next.yml env: CMUX_NEXT_SIDE_ROUTE"] = workflow["env"]["CMUX_NEXT_SIDE_ROUTE"]
    for name, job in workflow["jobs"].items():
        side = workflow_jobs.effective_env(None, job).get("CMUX_NEXT_SIDE_ROUTE") if isinstance(job, dict) else None
        if isinstance(side, str) and "${{" in side:
            routes[f"cmux-next.yml {name}: CMUX_NEXT_SIDE_ROUTE"] = side
    return routes


class PrRescueRerunTakesBlacksmithOnlyThroughPlacement(unittest.TestCase):
    """cmux#44966, run 43995551911 attempts 2 and 3: with vars.CI_BLACKSMITH_MACOS=pr-rescue a pull request's re-run
    fell through to vars.MACOS_RUNNER_26 (blacksmith-6vcpu-macos-26, 0 of 267 runners online) and queued forever.
    Under pr-rescue a re-run reaches Blacksmith macOS only through the placement's dead-aware retry label
    (next_macos_cascade writes retry_runner empty for a dead or stalled label); otherwise the side lane."""
    maxDiff = None

    def test_a_rerun_with_no_retry_label_keeps_the_side_lane(self):
        stranded = {}
        for where, expression in rescue_rerun_routes().items():
            for attempt, placed, actor in itertools.product((2, 3), (1, 2, 3), (RERUN_BOT, "a-person")):
                if placed > attempt:
                    continue
                try:
                    off = route_at(expression, "pull_request", attempt, "", placed=placed, actor=actor)
                    rescue = route_at(expression, "pull_request", attempt, RESCUE, placed=placed, actor=actor)
                except Exception:  # noqa: BLE001 - an expression this evaluator cannot read
                    break
                if rescue != off and isinstance(rescue, str) and RERUN_BLACKSMITH_MACOS.match(rescue):
                    stranded[where] = f"attempt {attempt} placed at {placed} by {actor}: {rescue}, off {off}"
                    break
        self.assertEqual(stranded, {}, "under pr-rescue these routes send a re-run to a Blacksmith macOS label the "
                         "placement did not choose: read it only through retry_runner")

    def test_the_incident_routes_take_the_side_lane(self):
        workflow = workflow_document(WORKFLOW.read_text())
        jobs = workflow["jobs"]
        routes = {"fast-tier": runs_on_of(jobs["fast-tier"]), "swift-canary": runs_on_of(jobs["swift-canary"]),
                  "CMUX_NEXT_SIDE_ROUTE": workflow["env"]["CMUX_NEXT_SIDE_ROUTE"]}
        for name, expression in routes.items():
            for attempt in (2, 3):
                with self.subTest(route=name, attempt=attempt):
                    route = route_at(expression, "pull_request", attempt, RESCUE, placed=attempt)
                    self.assertEqual(route, SIDE)
                    self.assertNotEqual(route, SMALL)

    def test_a_retry_label_the_placement_wrote_still_takes_blacksmith(self):
        jobs = workflow_document(WORKFLOW.read_text())["jobs"]
        for name in ("fast-tier", "swift-canary", "cmux-scheme-compile"):
            expression = runs_on_of(jobs[name])
            context = github_context("pull_request", CI_PR_POOL_OWNED="1", CI_SIDE_LANE_RUNNER=SIDE,
                                     CI_BLACKSMITH_MACOS=RESCUE, MACOS_RUNNER_26=SMALL)
            context["github"].update(run_attempt="2", triggering_actor=RERUN_BOT, repository="manaflow-ai/cmux",
                                     event={"pull_request": {"head": {"repo": {"full_name": "manaflow-ai/cmux"}},
                                                             "author_association": "MEMBER", "labels": []}})
            with self.subTest(job=name):
                context["needs"] = _RetryPlacedNeeds(2, SMALL, (name,))
                self.assertEqual(evaluate(expression, context), SMALL)
                context["needs"] = _RetryPlacedNeeds(2, "", (name,))
                self.assertEqual(evaluate(expression, context), SIDE)




def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_CI_NEXT_MACOS_CASCADE_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    classes = []
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            methods = loader.getTestCaseNames(obj)
            if methods:
                classes.append(obj)
                for method in methods:
                    work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    setup_mod = globals().get("setUpModule")
    teardown_mod = globals().get("tearDownModule")
    mod_set_up = False
    classes_set_up = []
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        if callable(setup_mod):
            setup_mod()
            mod_set_up = True
        for cls in classes:
            cls.setUpClass()
            classes_set_up.append(cls)
        ctx = _mp.get_context("fork")
        with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        for cls in reversed(classes_set_up):
            try:
                cls.tearDownClass()
            finally:
                cls.doClassCleanups()
        if mod_set_up and callable(teardown_mod):
            teardown_mod()
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
