#!/usr/bin/env python3
"""Side-lane placement: trusted jobs use a live side label or the std pool.

Side-lane workflows have no picker. Their macOS jobs use the live side label
when it exists, and fall back to the owned std pool label when no online runner
carries the side label. A busy side label remains queued for the rescue budget.
"""
from __future__ import annotations

import datetime as dt
import contextlib
import importlib.util
import io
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
SCRIPT = ROOT / "scripts/ci/side_lane_placement.py"
WORKFLOWS = ROOT / ".github/workflows"
SIDE = "glaeda-side-std-xcode-26.6"
STD = "glaeda-std-xcode-26.6"
FALLBACK = "blacksmith-6vcpu-macos-26"
CMUX_MAC = "cmux-mac"  # the one own-branch Mac label, behind vars.CI_OVERFLOW_MAC
# #68244 retired the blacksmith-* labels: a fork PR takes a hosted one-job Mac.
FORK_MAC = "macos-26"
NIGHTLY_POOL = "glaeda-trusted-light-xcode-26.6"
NIGHTLY_RUNNER = "glaeda-runner-cmux22-nightly-next"
# The GUI suites take the owned pool's gui label, never the generic side label.
GUI = "glaeda-gui-std-xcode-26.6"
# #61222 (RFD 0185): the workflow routes read the unified mac-* labels; the runners above keep the old ones too.
SIDE_ROUTE = "mac-std"
GUI_ROUTE = "mac-gui"
GUI_JOBS = ("swift-test", "daemon-test", "generated-files")
# What fromJSON(vars.RUNNER_POOLS).macos_26_large reads (github_context takes each pool's first member).
LARGE_POOL = json.loads((Path(__file__).resolve().parents[1] / ".github/runners.json").read_text())["pools"]["macos_26_large"]["members"][0]
# glaeda#1530: jobs that need a logged-in session but not the console gui token. They take the
# session label while an online runner carries it, else the gui label exactly as before.
SESSION = "glaeda-session-std-xcode-26.6"
SESSION_JOBS = ("daemon-test", "generated-files")


def on(name: str, label: str) -> str:
    """The label a job takes where the compile jobs take an owned side or std label."""
    return GUI if name in GUI_JOBS and label in (SIDE, STD) else label
JOBS = ("cmux-scheme-compile", "release-compile", "swift-test", "daemon-test", "generated-files", "swift-canary")
# The fast tier reads the placement runner too, but runs only on feat-cmux-next PRs and pushes
# and has its own fast-lane route, so the side-lane runs-on cases below cover JOBS only.
PLACED_JOBS = (*JOBS, "fast-tier")
# The jobs whose bot overflow (attempt 2+) reads the placement's free retry label. With no free
# Blacksmith slot (an empty label) they take the owned side label: waiting behind the fleet is
# acceptable, a Blacksmith queue is not (2026-10-20: 5+ hour waits on 12 vCPU). The GUI jobs keep
# the Blacksmith fallback; the fleet's gui label is what they overflow from.
RETRY_JOBS = ("cmux-scheme-compile", "release-compile", "swift-canary")


def overflow(name: str, placed: bool = True) -> str:
    """The label a bot attempt 2+ takes with no free Blacksmith slot.

    Only an attempt the placement read itself (`placed`) keeps a RETRY_JOBS job on the owned side label; a carried
    reading never does (test_ci_next_macos_cascade.CarriedPlacement, cmux#38484's run 42728317341).

    A GUI job takes the 6 vCPU escape from its gui label, whether or not its placement ran: a rescue bot's
    attempt never queues on the fixed gui label it was moved from (#27201: attempt 3 is not watched again, so
    a bot attempt 3 on the gui label could wait unrescued), and never on vars.MACOS_RUNNER_26 (12 vCPU, 5+ hour
    waits on 2026-10-20). `placed` is kept for the callers that spell out both cases.
    """
    if name in RETRY_JOBS and placed:
        return SIDE
    return FALLBACK

sys.path.insert(0, str(ROOT / "tests"))
from test_seed_derived_data import evaluate, github_context as seed_github_context  # noqa: E402


def github_context(event_name, ref="refs/heads/main", **variables):
    """test_seed_derived_data.github_context with Blacksmith macOS on (vars.CI_BLACKSMITH_MACOS): these tests
    model the Blacksmith routes; BlacksmithMacosOffSwitch reads the switch off."""
    return seed_github_context(event_name, ref, **{"CI_BLACKSMITH_MACOS": "on", **variables})
import workflow_jobs  # noqa: E402
from test_ci_edit_events_start_no_runner import _spans  # noqa: E402


def runs_on_route(job: dict, name: str) -> str:
    """The job's runs-on expression, as workflow_jobs reads it. These jobs evaluate one route: a matrix nothing
    resolves, or one that gives several runs-on, fails here rather than evaluating the raw field."""
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None or len(cells) != 1:
        raise AssertionError(f"{name}: runs-on is {cells!r}, not one route")
    return cells[0]


def job_env(job: dict) -> dict:
    """The env the job's steps start from (workflow_jobs.resolve)."""
    return workflow_jobs.resolve(job).env


def load():
    # Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
    if str(SCRIPT.parent) not in sys.path:
        sys.path.insert(0, str(SCRIPT.parent))
    return importlib.import_module("side_lane_placement")


placement = load() if SCRIPT.exists() else None


def runner(name: str, *, busy: bool = False, status: str = "online", labels=(STD, SIDE)) -> dict:
    return {"name": name, "status": status, "busy": busy,
            "labels": [{"name": label} for label in ("self-hosted", *labels)]}


def env(**overrides: str) -> dict:
    return {"SIDE_LABEL": SIDE, "JOBS": " ".join(JOBS), "GITHUB_RUN_ATTEMPT": "1", **overrides}


# The rescue's re-runs come from GITHUB_TOKEN's actor or the cmux-bot App (pr_runner_pool.RESCUE_ACTORS).
RESCUE_BOTS = ("github-actions[bot]", "cmux-bot[bot]")


def placed_in(attempt: str, actor: str) -> str:
    """The attempt macos-placement last ran in: it runs on attempt 1 and on the rescue's attempt 2
    (RESCUE_BOTS); any other attempt carries an earlier attempt's job, outputs and all."""
    return attempt if attempt == "1" or attempt == "2" and actor in RESCUE_BOTS else "1"



# The DEV daily placement (dev-daily-place) hands cmux-scheme-compile a runs-on that may be a label list
# ([a pool label, glaeda-runner-<name>]); the job's label copy reads that list's first label instead.
DAILY_PICK = ("needs.dev-daily-place.outputs.runs_on != '' && fromJSON(needs.dev-daily-place.outputs.runs_on)",
              "needs.dev-daily-place.outputs.runner_label != '' && needs.dev-daily-place.outputs.runner_label")


# A scheduler grant (scripts/ci/mac_grants.py) is a label array in runs-on; the env copy names its first label.
GRANT_PICK = ("fromJSON(needs.macos-placement.outputs.grant_runner)",
              "fromJSON(needs.macos-placement.outputs.grant_runner)[0]")


def label_copy(runs_on: str) -> str:
    """runs-on as the job's own CMUX_NEXT_RUNNER copy states it."""
    return runs_on.replace(*DAILY_PICK).replace(*GRANT_PICK)

class Decide(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(placement, "scripts/ci/side_lane_placement.py is missing")

    def test_a_busy_pool_stays_on_the_owned_label(self):
        # No idle owned runner: every job remains queued for the long rescue budget.
        busy = [runner("mini-a-glaeda-3", busy=True), runner("mini-b-glaeda-3", busy=True),
                runner("mini-c-glaeda-3", status="offline")]
        owned, fallback, why = placement.decide(env(), busy)
        self.assertEqual((owned, fallback), ((), ()))
        self.assertIn("no idle", why)

    def test_an_idle_owned_runner_takes_a_job(self):
        runners = [runner("mini-a-glaeda-3"), runner("mini-b-glaeda-3", busy=True)]
        self.assertEqual(placement.decide(env(), runners)[:2], (JOBS[:1], ()))
        idle = [runner(f"mini-{host}-glaeda-3") for host in "abcd"]
        self.assertEqual(placement.decide(env(), idle)[:2], (JOBS[:4], ()))

    def test_only_runners_carrying_the_side_label_count(self):
        # A root runner of the same mini (std label, no side label) is not a side runner.
        runners = [runner("mini-a-glaeda", labels=(STD, "glaeda-root-std-xcode-26.6")), runner("mini-a-glaeda-3")]
        self.assertEqual(placement.decide(env(), runners)[:2], (JOBS[:1], ()))

    def test_route_falls_back_to_the_owned_pool_when_side_label_is_absent(self):
        runners = [runner("mini-a-glaeda", labels=(STD,)),
                   runner("mini-b-glaeda", labels=(STD,), busy=True)]
        self.assertEqual(placement.route_label(SIDE, runners), STD)

    def test_route_keeps_side_label_when_any_online_runner_carries_it(self):
        self.assertEqual(placement.route_label(SIDE, [runner("mini-a-glaeda")]), SIDE)

    def test_gui_route_requires_an_online_runner_with_the_gui_label(self):
        self.assertEqual(placement.gui_route_label(SIDE, []), "")
        self.assertEqual(placement.gui_route_label(SIDE, None), "")
        self.assertEqual(placement.gui_route_label(SIDE, [runner("mini-a-glaeda")]), "")
        self.assertEqual(
            placement.gui_route_label(SIDE, [runner("mini-a-glaeda", labels=(STD, SIDE, GUI))]),
            GUI,
        )

    def test_a_light_side_lane_borrows_the_std_gui_runners(self):
        # The light minis run no GUI runner, so a light side lane's GUI suites take the std minis'
        # live GUI label instead of the Blacksmith fallback; a live light GUI label still wins.
        light_side, light_gui = "glaeda-side-light-xcode-26.6", "glaeda-gui-light-xcode-26.6"
        light = runner("light-a-glaeda-1", labels=("glaeda-light-xcode-26.6", light_side))
        std_gui = runner("mini-a-glaeda-4", labels=(STD, GUI))
        self.assertEqual(placement.gui_route_label(light_side, [light, std_gui]), GUI)
        self.assertEqual(placement.gui_route_label(light_side, [light]), "")
        self.assertEqual(placement.gui_route_label(light_side, [light, runner("mini-a-glaeda-4", labels=(STD, GUI),
                                                                              status="offline")]), "")
        live_light = runner("light-b-glaeda-4", labels=("glaeda-light-xcode-26.6", light_gui))
        self.assertEqual(placement.gui_route_label(light_side, [light, live_light, std_gui]), light_gui)

    def test_session_route_requires_an_online_runner_with_the_session_label(self):
        gui = runner("mini-a-glaeda-4", labels=(STD, GUI, SESSION))
        gui_only = runner("mini-a-glaeda-4", labels=(STD, GUI))
        session = runner("mini-b-glaeda-5", labels=(SESSION,))
        self.assertEqual(placement.session_route_label(SIDE, None), "")
        self.assertEqual(placement.session_route_label(SIDE, []), "")
        self.assertEqual(placement.session_route_label(SIDE, [runner("mini-a-glaeda")]), "")
        # Before the fleet rollout no runner carries the session label: the gui route, as today.
        self.assertEqual(placement.session_route_label(SIDE, [gui_only]), GUI)
        self.assertEqual(placement.session_route_label(
            SIDE, [gui_only, runner("mini-b-glaeda-5", labels=(SESSION,), status="offline")]), GUI)
        # Once one online runner carries it, the session jobs take it.
        self.assertEqual(placement.session_route_label(SIDE, [gui]), SESSION)
        self.assertEqual(placement.session_route_label(SIDE, [gui_only, session]), SESSION)
        # A session runner can run them while the console gui runner is offline.
        self.assertEqual(placement.session_route_label(SIDE, [session]), SESSION)
        # Light side lanes borrow the std minis' session runners, as they do the gui runners.
        light_side = "glaeda-side-light-xcode-26.6"
        light = runner("light-a-glaeda-1", labels=("glaeda-light-xcode-26.6", light_side))
        self.assertEqual(placement.session_route_label(light_side, [light, gui]), SESSION)
        self.assertEqual(placement.session_route_label(light_side, [light, gui_only]), GUI)
        # Not an owned side label, or an AWS one: no session route.
        for label in ("", FALLBACK, STD, "glaeda-aws-side-std-xcode-26.6"):
            self.assertEqual(placement.session_route_label(label, [gui, session]), "", label)

    def test_free_gui_and_session_routes_skip_busy_owned_runners(self):
        busy = runner("mini-a-glaeda-4", busy=True, labels=(STD, GUI, SESSION))
        idle = runner("mini-b-glaeda-4", labels=(STD, GUI, SESSION))
        self.assertEqual(placement.free_gui_route_label(SIDE, [busy]), "")
        self.assertEqual(placement.free_session_route_label(SIDE, [busy]), "")
        self.assertEqual(placement.free_gui_route_label(SIDE, [busy, idle]), GUI)
        self.assertEqual(placement.free_session_route_label(SIDE, [busy, idle]), SESSION)

    def test_a_gui_label_is_routed_only_while_it_has_room(self):
        """#26809, 2026-10-29: eleven swift tests queued on the std gui label behind nine busy gui runners for
        45+ minutes. The label existed, so every run was sent to it; a queue deeper than the pool is no room."""
        Seen = placement.cascade.Seen
        small = placement.cascade.SMALL
        busy = [runner(f"mini-{host}-glaeda-4", busy=True, labels=(STD, GUI, SESSION)) for host in "abcdefghi"]
        idle = runner("mini-j-glaeda-4", labels=(STD, GUI, SESSION))
        incident = Seen(waits={}, owned_queued={GUI: 11, SESSION: 7})
        # An idle runner is room whatever the queue.
        self.assertEqual(placement.healthy_role_label(GUI, [*busy, idle], incident, {small: 0}), GUI)
        # Every runner busy and a queue shorter than the pool: each queued job has a machine within one job.
        self.assertEqual(placement.healthy_role_label(GUI, busy, Seen(waits={}, owned_queued={GUI: 8}), {small: 0}), GUI)
        # The incident: a queue deeper than the pool while Blacksmith 6 vCPU has a shorter queue per slot.
        self.assertEqual(placement.healthy_role_label(GUI, busy, incident, {small: 3}), "")
        self.assertEqual(placement.healthy_role_label(SESSION, busy, incident, {small: 3}), SESSION)
        # Blacksmith deeper per slot than the gui queue per runner: the owned queue is the shorter one.
        self.assertEqual(placement.healthy_role_label(GUI, busy, incident, {small: 28}), GUI)
        # Blacksmith's queue unread: a pool-deep owned queue is not taken blind.
        self.assertEqual(placement.healthy_role_label(GUI, busy, incident, None), "")
        # No snapshot (unread, stale): the queue is unknown and the live label stays, as before.
        self.assertEqual(placement.healthy_role_label(GUI, busy, None, None), GUI)
        # Nothing live, or unread runners: the input is kept as it was.
        self.assertEqual(placement.healthy_role_label("", busy, incident, None), "")
        self.assertEqual(placement.healthy_role_label(GUI, None, incident, None), GUI)

    def test_a_full_gui_label_stays_while_the_blacksmith_overflow_is_stalled_or_dead(self):
        """Run 41163886431 (#28823, 2026-10-31): the gui label read full (37 queued on 10 busy runners), so
        swift-test took `blacksmith-6vcpu-macos-26`, 91 queued on 10 slots with its oldest waiting 102 min,
        and never started in 106 min. A busy owned queue moves; a stalled Blacksmith queue does not."""
        Seen = placement.cascade.Seen
        small = placement.cascade.SMALL
        busy = [runner(f"mini-{host}-glaeda-4", busy=True, labels=(STD, GUI, SESSION)) for host in "abcdefghij"]
        full = {GUI: True, SESSION: True}
        stalled = Seen(waits={small: 102.0}, owned_queued={GUI: 37, SESSION: 5},
                       owned_full=full, owned_full_known=full)
        for label in (GUI, SESSION):
            with self.subTest(label=label):
                self.assertEqual(placement.healthy_role_label(label, busy, stalled, {small: 91}), label)
        # Dead (nothing started on it for an hour) holds the label too, whatever the queue reading.
        dead = Seen(waits={}, owned_queued={GUI: 37}, owned_full={GUI: True}, owned_full_known={GUI: True},
                    dead=frozenset({small}))
        self.assertEqual(placement.healthy_role_label(GUI, busy, dead, None), GUI)
        # A deep (not full) gui queue stays too while the overflow is stalled.
        deep = Seen(waits={small: 30.0}, owned_queued={GUI: 37})
        self.assertEqual(placement.healthy_role_label(GUI, busy, deep, {small: 3}), GUI)
        # A moving Blacksmith queue (oldest under the stall rule's 10 min) still takes a full label's jobs.
        moving = Seen(waits={small: 2.0}, owned_queued={GUI: 37}, owned_full={GUI: True},
                      owned_full_known={GUI: True})
        self.assertEqual(placement.healthy_role_label(GUI, busy, moving, {small: 3}), "")
        # A snapshot too old for the counts, or an unread Blacksmith queue, still shows the stall the snapshot
        # saw (next_macos_cascade.late_waits()): the label stays. Run 41175923956 (2026-10-31): no snapshot
        # under 15 min, so swift test took `blacksmith-6vcpu-macos-26` with its oldest job waiting 179 min.
        stale = Seen(waits={small: 179.0}, owned_queued={GUI: 37}, owned_full={GUI: True},
                     owned_full_known={GUI: True}, stale=True)
        for waiting in ({small: 166}, None):
            with self.subTest(waiting=waiting):
                self.assertEqual(placement.healthy_role_label(GUI, busy, stale, waiting), GUI)
        self.assertEqual(placement.healthy_role_label(GUI, busy, stalled, None), GUI)
        # A late snapshot of a moving queue, or one that saw no queue there, vouches for no stall: today's overflow.
        for waits in ({small: 2.0}, {}):
            with self.subTest(waits=waits):
                late = Seen(waits=waits, owned_queued={GUI: 37}, owned_full={GUI: True},
                            owned_full_known={GUI: True}, stale=True)
                self.assertEqual(placement.healthy_role_label(GUI, busy, late, None), "")
        # No online runner carries the label: a stalled overflow never revives an offline queue.
        offline = [runner("mini-a-glaeda-4", status="offline", labels=(STD, GUI))]
        self.assertEqual(placement.healthy_role_label(GUI, offline, stalled, {small: 91}), "")

    def test_glaeda_full_health_forces_gui_overflow(self):
        busy = [runner(f"mini-{host}-glaeda-4", busy=True, labels=(STD, GUI)) for host in "abc"]
        seen = placement.cascade.Seen(waits={}, owned_queued={GUI: 1},
                                      owned_full={GUI: True}, owned_full_known={GUI: True})
        self.assertEqual(placement.healthy_role_label(GUI, busy, seen, {placement.cascade.SMALL: 0}), "")

    def test_glaeda_listening_health_keeps_gui_route(self):
        busy = [runner(f"mini-{host}-glaeda-4", busy=True, labels=(STD, GUI)) for host in "abc"]
        seen = placement.cascade.Seen(waits={}, owned_queued={GUI: 1},
                                      owned_full={GUI: False}, owned_full_known={GUI: True})
        self.assertEqual(placement.healthy_role_label(GUI, busy, seen, {placement.cascade.SMALL: 0}), GUI)

    def test_known_empty_health_cannot_revive_an_unavailable_role_label(self):
        for label in (GUI, SESSION):
            seen = placement.cascade.Seen(waits={}, owned_queued={},
                                          owned_full={label: False}, owned_full_known={label: True})
            offline = runner("offline-mini", status="offline", labels=(STD, label))
            online = runner("online-mini", labels=(STD, label))
            for runners, expected in (([], ""), ([offline], ""), ([online], label)):
                with self.subTest(label=label, online=bool(expected)):
                    self.assertEqual(placement.healthy_role_label(label, runners, seen,
                                                                  {placement.cascade.SMALL: 0}), expected)

    def test_an_unserved_session_label_has_no_room_while_its_runners_are_busy(self):
        """cmux#24295, 2026-10-29: its daemon tests waited 90 minutes, twice, on the session label. Five session
        runners were online and busy and the queue was shorter than them, so the counts said room; the janitor
        had the label unserved (a job queued, none started in ten minutes) and opened a starved-label issue."""
        Seen = placement.cascade.Seen
        small = placement.cascade.SMALL
        busy = [runner(f"mini-{host}-glaeda-10", busy=True, labels=(STD, GUI, SESSION)) for host in "abcde"]
        counts = {SESSION: 2}
        self.assertEqual(placement.healthy_role_label(SESSION, busy, Seen(waits={}, owned_queued=counts), {small: 0}),
                         SESSION)
        unserved = Seen(waits={}, owned_queued=counts, unserved=frozenset({SESSION}))
        self.assertEqual(placement.healthy_role_label(SESSION, busy, unserved, {small: 0}), "")
        # Another label's starvation is not this one's, and an idle runner is room whatever the janitor saw.
        self.assertEqual(placement.healthy_role_label(GUI, busy, unserved, {small: 0}), GUI)
        idle = runner("mini-f-glaeda-10", labels=(STD, GUI, SESSION))
        self.assertEqual(placement.healthy_role_label(SESSION, [*busy, idle], unserved, {small: 0}), SESSION)
        # Neither keep that holds a busy owned queue holds an unserved one: a not-full health reading, or a
        # stalled Blacksmith overflow (cmux#24295's day: Blacksmith had no free slot).
        known = Seen(waits={}, owned_queued=counts, owned_full={SESSION: False}, owned_full_known={SESSION: True},
                     unserved=frozenset({SESSION}))
        self.assertEqual(placement.healthy_role_label(SESSION, busy, known, {small: 0}), "")
        stalled = Seen(waits={small: 102.0}, owned_queued=counts, unserved=frozenset({SESSION}))
        self.assertEqual(placement.healthy_role_label(SESSION, busy, stalled, {small: 91}), "")
        self.assertEqual(placement.healthy_role_label(SESSION, [*busy, idle], stalled, {small: 91}), SESSION)

    def test_gui_room_uses_queue_counts_independently_of_oldest_waits(self):
        busy = [runner(f"mini-{host}-glaeda-4", busy=True, labels=(STD, GUI)) for host in "abc"]
        small = placement.cascade.SMALL
        # The side-route dead-end rule reads wait minutes, while GUI room reads job counts.
        long_wait_short_queue = placement.cascade.Seen(waits={}, owned={GUI: 1000.0}, owned_queued={GUI: 1})
        short_wait_deep_queue = placement.cascade.Seen(waits={}, owned={GUI: 0.1}, owned_queued={GUI: 5})
        self.assertEqual(placement.healthy_role_label(GUI, busy, long_wait_short_queue, {small: 0}), GUI)
        self.assertEqual(placement.healthy_role_label(GUI, busy, short_wait_deep_queue, {small: 0}), "")

    def test_main_sends_the_gui_jobs_to_blacksmith_when_the_gui_queue_has_no_room(self):
        busy = [runner(f"mini-{host}-glaeda-4", busy=True, labels=(STD, SIDE, GUI)) for host in "abc"]
        small, large = placement.cascade.SMALL, placement.cascade.LARGE
        # A moving, empty 12 vCPU starts the GUI jobs now: they take it, the largest size (gui_overflow()).
        for owned, expected in (({GUI: 5}, ("", large)), ({GUI: 1}, (GUI, ""))):
            with self.subTest(owned_queued=owned), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                seen = placement.cascade.Seen(waits={}, owned_queued=owned)
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read",
                                          return_value=({large: 0, small: 0}, {large: 0, small: 0}, seen)), \
                        contextlib.redirect_stdout(io.StringIO()):
                    github.return_value.runners.return_value = busy
                    placement.main(env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output)))
                lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual((lines["gui_runner"], lines["gui_overflow"]), expected)

    def test_no_online_role_runner_names_overflow_even_without_a_side_route(self):
        offline = runner("mini-a-glaeda-4", status="offline", labels=(STD, GUI, SESSION))
        fleets = (([], ""), ([runner("mini-a-glaeda-3")], ""), ([offline], ""),
                  ([runner("mini-a-glaeda-5", labels=(STD, SESSION))], SESSION))
        for fleet, session in fleets:
            with self.subTest(fleet=fleet), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                summary = Path(tmp) / "summary"
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read", return_value=(None, None, None)), \
                        contextlib.redirect_stdout(io.StringIO()):
                    github.return_value.runners.return_value = fleet
                    placement.main(env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux",
                                       GITHUB_OUTPUT=str(output), GITHUB_STEP_SUMMARY=str(summary)))
                values = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual((values["gui_runner"], values["session_runner"], values["gui_overflow"]),
                                 ("", session, FALLBACK))
                self.assertIn("no online GUI runner", summary.read_text())
                # Feed the placement's actual output into each workflow expression, without inventing a
                # side route. No fixed gui/session label may override the empty-role decision.
                wiring = CmuxNextWiring()
                context = wiring.context()
                context["vars"]["CI_SESSION_LABEL"] = "1"
                context["needs"][wiring.PLACEMENT]["outputs"].update(values, placed_attempt="1")
                for name in GUI_JOBS:
                    job = wiring.workflow()["jobs"][name]
                    # PRs use the generic picker cascade. A role runner is never a
                    # prerequisite: the placement's deferred side/std route is the
                    # bounded fallback when no GUI/session role is available. A session job the placement
                    # spilled to an idle session runner (session_spill()) takes it instead.
                    expected = (values["session_spill_runner"] if f" {name} " in values.get("session_jobs", "")
                                else values["deferred_runner"] or FALLBACK)
                    self.assertEqual(evaluate(runs_on_route(job, name), context), expected, name)
                    self.assertEqual(evaluate(job_env(job)["CMUX_NEXT_RUNNER"], context), expected, name)

    def test_a_declined_gui_route_keeps_the_cascade_placement(self):
        """Review of #27201: the declined-route summary reused `owned`, the jobs the idle minis took, for the
        snapshot's queue counts, so cascade.place() read every queued pool label as a placed job and the fast
        tier lost its free Blacksmith slot while the busy owned pool was the only other route."""
        busy = [runner(f"mini-{host}-glaeda-4", busy=True, labels=(STD, SIDE, GUI)) for host in "abc"]
        small, large = placement.cascade.SMALL, placement.cascade.LARGE
        seen = placement.cascade.Seen(waits={}, owned_queued={GUI: 5, SIDE: 4, STD: 2})
        free = {large: 0, small: 0}
        places = []
        real_place = placement.cascade.place

        def spy(env_, owned, *args, **kwargs):
            places.append(tuple(owned))
            return real_place(env_, owned, *args, **kwargs)

        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            with mock.patch.object(placement.pool, "GitHub") as github, \
                    mock.patch.object(placement.cascade, "read", return_value=(dict(free), dict(free), seen)), \
                    mock.patch.object(placement.cascade, "place", side_effect=spy), \
                    contextlib.redirect_stdout(io.StringIO()):
                github.return_value.runners.return_value = busy
                placement.main(env(JOBS="fast-tier " + " ".join(JOBS), CASCADE_RUNS=" fast-tier ",
                                   ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output)))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
        # No idle mini took a job, so the cascade sees none placed, and the fast tier takes a free Blacksmith slot.
        self.assertEqual(places, [()])
        # 12 vCPU, empty and moving, still has a slot for each GUI job after the fast tier's.
        self.assertEqual(lines["gui_overflow"], large)
        self.assertIn(" fast-tier ", lines["blacksmith_12_jobs"] + lines["blacksmith_6_jobs"])

    def test_main_weighs_the_session_lane_like_the_role_routes(self):
        lane = "glaeda-session-light-xcode-26.6"
        light = [runner(f"mini-{host}-glaeda-2", busy=True, labels=(lane,)) for host in "ab"]
        small, large = placement.cascade.SMALL, placement.cascade.LARGE
        for queued, idle, expected in ((5, False, ""), (1, False, lane), (5, True, lane)):
            with self.subTest(queued=queued, idle=idle), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                fleet = [*light, runner("mini-c-glaeda-2", labels=(lane,))] if idle else light
                seen = placement.cascade.Seen(waits={}, owned_queued={lane: queued})
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read",
                                          return_value=({large: 0, small: 0}, {large: 0, small: 0}, seen)), \
                        contextlib.redirect_stdout(io.StringIO()):
                    github.return_value.runners.return_value = fleet
                    placement.main(env(SESSION_LANE=lane, ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux",
                                       GITHUB_OUTPUT=str(output)))
                lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual(lines["session_lane_runner"], expected)
        # Review of #27201 at 29a7db6f: an unreadable runner listing vouches for no lane.
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            with mock.patch.object(placement.pool, "GitHub") as github, \
                    mock.patch.object(placement.cascade, "read", return_value=(None, None, None)), \
                    contextlib.redirect_stdout(io.StringIO()):
                github.return_value.runners.side_effect = RuntimeError("HTTP 403")
                placement.main(env(SESSION_LANE=lane, ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux",
                                   GITHUB_OUTPUT=str(output)))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual(lines["session_lane_runner"], "")

    def test_the_rescues_full_rerun_takes_an_idle_gui_runner_first(self):
        """The routing order on the rescue's re-run, as on attempt 1: an owned GUI runner idle now, else the
        largest Blacksmith macOS size that starts the GUI jobs (run 41123927916's attempt 2 took 6 vCPU with
        no owned runner ever weighed)."""
        small, large = placement.cascade.SMALL, placement.cascade.LARGE
        idle_gui = runner("mini-a-glaeda-4", labels=(STD, GUI))
        busy_gui = runner("mini-b-glaeda-4", busy=True, labels=(STD, GUI))
        idle_session = runner("mini-c-glaeda-5", labels=(STD, SESSION))
        moving = placement.cascade.Seen(waits={large: 0.0, small: 0.0})
        stalled = placement.cascade.Seen(waits={large: 1431.0, small: 0.0})
        cases = (
            ([idle_gui, busy_gui], moving, {"gui_runner": GUI, "session_runner": GUI, "free_gui_runner": GUI,
                                            "free_session_runner": GUI, "gui_overflow": ""}),
            ([busy_gui, idle_session], moving, {"gui_runner": "", "session_runner": SESSION, "free_gui_runner": "",
                                                "free_session_runner": SESSION, "gui_overflow": large}),
            ([busy_gui], stalled, {"gui_runner": "", "session_runner": "", "free_gui_runner": "",
                                   "free_session_runner": "", "gui_overflow": small}),
        )
        for fleet, seen, expected in cases:
            queued = {large: 158 if seen is stalled else 0, small: 0}
            with self.subTest(expected=expected), tempfile.TemporaryDirectory() as tmp, \
                    contextlib.redirect_stdout(io.StringIO()):
                output = Path(tmp) / "out"
                with mock.patch.object(placement.cascade, "read",
                                       return_value=({large: 0, small: 0}, queued, seen)):
                    placement.rerun_main(env(GITHUB_RUN_ATTEMPT="2", GITHUB_TRIGGERING_ACTOR="cmux-bot[bot]",
                                             GITHUB_OUTPUT=str(output)), fleet)
                lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual({key: lines.get(key) for key in expected}, expected)

    def test_the_rescues_full_rerun_names_the_gui_overflow(self):
        # Its GUI jobs never read gui_runner; with no route written they fell back to the fixed gui label.
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            output = Path(tmp) / "out"
            with mock.patch.object(placement.cascade, "read", return_value=(None, None, None)):
                placement.rerun_main(env(GITHUB_RUN_ATTEMPT="2", GITHUB_TRIGGERING_ACTOR="github-actions[bot]",
                                         GITHUB_OUTPUT=str(output)), [])
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual(lines["gui_overflow"], placement.cascade.SMALL)

    def test_attempt_2_and_later_are_unchanged(self):
        # Attempt 2+ keeps its own route (the workflow's expression sends it to the fallback): no decision.
        idle = [runner(f"mini-{host}-glaeda-3") for host in "abc"]
        for attempt in ("2", "3"):
            self.assertEqual(placement.decide(env(GITHUB_RUN_ATTEMPT=attempt), idle)[:2], ((), ()))

    def test_uncertainty_keeps_todays_route(self):
        # Unreadable runners, or a route that is not an owned side label (a fork, owned pools off), decide
        # nothing: the jobs keep attempt 1's owned label and the rescue watches them, as before.
        idle = [runner("mini-a-glaeda-3")]
        self.assertEqual(placement.decide(env(), None)[:2], ((), ()))
        for label in ("", FALLBACK, "macos-26", STD, "glaeda-root-std-xcode-26.6"):
            self.assertEqual(placement.decide(env(SIDE_LABEL=label), idle)[:2], ((), ()), label)

    def test_dedicated_nightly_runner_requires_online_idle_exact_labels(self):
        dedicated = runner("cmux22", labels=(NIGHTLY_POOL, NIGHTLY_RUNNER, "glaeda-trusted-next-nightly"))
        route = {"NIGHTLY_POOL": NIGHTLY_POOL, "NIGHTLY_RUNNER": NIGHTLY_RUNNER}
        self.assertTrue(placement.nightly_runner_ready(route, [dedicated]))
        self.assertFalse(placement.nightly_runner_ready(route, [{**dedicated, "busy": True}]))
        self.assertFalse(placement.nightly_runner_ready(
            route, [runner("cmux22", labels=(NIGHTLY_POOL, "other-runner"))]))

    def test_it_reuses_the_main_pickers_idle_placement(self):
        # One rule for both callers: pr_runner_pool.idle_placement().
        runners = [runner("mini-a-glaeda-3"), runner("mini-b-glaeda-3")]
        self.assertEqual(placement.pool.idle_placement(runners, SIDE, JOBS), JOBS[:2])
        with mock.patch.object(placement.pool, "idle_placement", return_value=()) as shared:
            self.assertEqual(placement.decide(env(), runners)[:2], ((), ()))
        shared.assert_called_once()

    def test_a_refused_runner_read_retries_with_cmux_bot(self):
        # 2026-10-26 22:47Z: the routing App's runner read returned 403; cmux-bot reads again.
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            output = Path(tmp) / "out"
            refused, bot = mock.Mock(), mock.Mock()
            refused.runners.side_effect = OSError("HTTP Error 403: Forbidden")
            bot.runners.return_value = [runner("mini-a-glaeda-3")]
            clients = {"t": refused, "bot": bot}
            with mock.patch.object(placement.pool, "GitHub", side_effect=lambda token, repo, **_: clients[token]):
                placement.main(env(ROUTE_TOKEN="t", ROUTE_TOKEN_FALLBACK="bot", GITHUB_REPOSITORY="manaflow-ai/cmux",
                                   GITHUB_OUTPUT=str(output)))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual(lines["owned_jobs"], " cmux-scheme-compile ")
            bot.runners.assert_called_once_with(include_repository=False)

    def test_timeout_publishes_default_route_instead_of_hanging(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            output = Path(tmp) / "out"
            values = env(GITHUB_OUTPUT=str(output), GITHUB_STEP_SUMMARY=str(Path(tmp) / "summary"))
            with mock.patch.object(placement, "_main", side_effect=placement.PlacementDeadline("read timeout")):
                self.assertEqual(placement.main(values), 0)
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual(lines["runner"], placement.cascade.SMALL)
            self.assertEqual(lines["gui_overflow"], placement.cascade.SMALL)
            self.assertEqual(lines["watch"], "false")
            self.assertIn(placement.cascade.SMALL, Path(values["GITHUB_STEP_SUMMARY"]).read_text())

    def test_real_deadline_escapes_request_error_handlers_and_clears_partial_outputs(self):
        def blocked_read(_env):
            try:
                placement.signal.pause()
            except Exception:
                self.fail("the operation deadline was swallowed as a request failure")

        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            output = Path(tmp) / "out"
            output.write_text("blacksmith_12_jobs= fast-tier \nowned_jobs= fast-tier \n")
            previous = placement.signal.getsignal(placement.signal.SIGALRM)
            with mock.patch.object(placement, "_main", side_effect=blocked_read), \
                    mock.patch.object(placement, "PLACEMENT_DEADLINE_SECONDS", 0.01):
                self.assertEqual(placement.main(env(GITHUB_OUTPUT=str(output))), 0)
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual(lines["owned_jobs"], "")
            self.assertEqual(lines["blacksmith_12_jobs"], "")
            self.assertEqual(lines["free_retry_runner"], placement.cascade.SMALL)
            self.assertEqual(placement.signal.getsignal(placement.signal.SIGALRM), previous)
            self.assertEqual(placement.signal.getitimer(placement.signal.ITIMER_REAL), (0, 0))

    def test_main_writes_the_outputs(self):
        # The script's ::warning:: lines stay out of the guard job's log.
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            output = Path(tmp) / "out"
            fake = mock.Mock()
            fake.runners.return_value = [runner("mini-a-glaeda-3")]
            with mock.patch.object(placement.pool, "GitHub", return_value=fake):
                placement.main(env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output)))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual(lines["owned_jobs"], " cmux-scheme-compile ")
            self.assertEqual(lines["fallback_jobs"], "")
            self.assertEqual(lines["runner"], SIDE)
            self.assertEqual(lines["gui_runner"], "")
            self.assertEqual(lines["session_runner"], "")
            self.assertEqual(lines["watch"], "true")
            # Every job on the fallback: no owned job for the rescue to watch.
            output.write_text("")
            fake.runners.return_value = []
            with mock.patch.object(placement.pool, "GitHub", return_value=fake):
                placement.main(env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output)))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual((lines["owned_jobs"], lines["fallback_jobs"], lines["runner"], lines["watch"]),
                             ("", "", STD, "true"))
            # Unreadable: no decision, today's route, watched.
            output.write_text("")
            fake.runners.side_effect = RuntimeError("HTTP 403")
            with mock.patch.object(placement.pool, "GitHub", return_value=fake):
                placement.main(env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output)))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual((lines["fallback_jobs"], lines["runner"], lines["watch"]), ("", "", "true"))
            self.assertEqual((lines["gui_runner"], lines["session_runner"]), ("", ""))
            # A live gui runner without the session label: session_runner is the gui label.
            output.write_text("")
            fake.runners.side_effect = None
            fake.runners.return_value = [runner("mini-a-glaeda-4", labels=(STD, SIDE, GUI))]
            with mock.patch.object(placement.pool, "GitHub", return_value=fake):
                placement.main(env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output)))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual((lines["gui_runner"], lines["session_runner"]), (GUI, GUI))
            output.write_text("")
            fake.runners.return_value = [runner("mini-a-glaeda-4", labels=(STD, SIDE, GUI, SESSION))]
            with mock.patch.object(placement.pool, "GitHub", return_value=fake):
                placement.main(env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output)))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual((lines["gui_runner"], lines["session_runner"]), (GUI, SESSION))
            self.assertEqual((lines["free_gui_runner"], lines["free_session_runner"]), (GUI, SESSION))


class AutofixActionExportsRoute(unittest.TestCase):
    """Review of #27201 at 8a5fe9af: action exports need a logged-in session. Attempt 1 and a person's re-run take
    the owned gui label only when their own idle read found a gui runner free (mac_runner), else Blacksmith macOS;
    a rescue bot's re-run takes Blacksmith macOS, never vars.MACOS_RUNNER_26, which may name a generic owned pool
    with no session. They never name the session label, whatever vars.CI_SESSION_LABEL says (cmux#24295's 90-minute
    waits)."""

    READS = {"cmux-next-pr-autofix.yml": "action-areas", "cmux-next-base-autofix.yml": "pushed-exports"}

    def context(self, name: str, attempt: str, actor: str, mac_runner: str = GUI) -> dict:
        context = github_context("pull_request", ref="refs/pull/1/merge", CI_PR_POOL_OWNED="1",
                                 MACOS_RUNNER_26="glaeda-std-xcode-26.6")
        context["github"].update(repository="manaflow-ai/cmux", run_attempt=attempt, triggering_actor=actor,
                                 event={"pull_request": {"head": {"repo": {"full_name": "manaflow-ai/cmux"}}}})
        context["needs"] = {self.READS[name]: {"outputs": {"mac_runner": mac_runner}}}
        return context

    def test_an_idle_gui_runner_on_attempt_1_and_a_persons_rerun_blacksmith_otherwise(self):
        for name in self.READS:
            runs_on = runs_on_route(yaml.safe_load((WORKFLOWS / name).read_text())["jobs"]["action-exports"], "action-exports")
            with self.subTest(workflow=name):
                self.assertEqual(evaluate(runs_on, self.context(name, "1", "teamleaderleo")), GUI)
                self.assertEqual(evaluate(runs_on, self.context(name, "2", "teamleaderleo")), GUI)
                self.assertEqual(evaluate(runs_on, self.context(name, "1", "teamleaderleo", mac_runner="")), FALLBACK)
                for bot in RESCUE_BOTS:
                    for attempt in ("2", "3"):
                        self.assertEqual(evaluate(runs_on, self.context(name, attempt, bot)), FALLBACK, (bot, attempt))
                session = self.context(name, "2", "teamleaderleo")
                session["vars"]["CI_SESSION_LABEL"] = "1"
                self.assertEqual(evaluate(runs_on, session), GUI)
                self.assertNotIn(SESSION, runs_on)


LIGHT_SIDE = "glaeda-side-light-xcode-26.6"
LIGHT = "glaeda-light-xcode-26.6"
# The fleet dashboard at 2026-10-20 22:22Z: 133 jobs queued on the light side label's 3 online (all
# busy) runners, while 51 of the std side label's 60 online runners sat idle.
SNAPSHOT = ROOT / "tests/fixtures/side-lane-placement/fleet-2026-10-20T2222Z.json"


FAST = "glaeda-fast-light-xcode-26.6"


class NightlyRunnerStaysOffTheRoutes(unittest.TestCase):
    """The workflow takes the placement's runner outputs as they are (cmux-next.yml's release-compile and the
    other Mac jobs), so no output names the dedicated nightly-next runner or its pool, whether that runner is
    idle, busy or the only one online (test_ci_next_macos_cascade's guard on release-compile's runs-on)."""

    ROUTES = ("runner", "gui_runner", "session_runner", "free_gui_runner", "free_session_runner", "fast_runner",
              "gateway_runner", "retry_runner", "free_retry_runner")

    def place_step(self) -> tuple[dict, dict]:
        workflow = yaml.safe_load((WORKFLOWS / "cmux-next.yml").read_text())
        step = next(step for step in workflow["jobs"]["macos-placement"]["steps"] if step.get("id") == "place")
        return workflow, step

    def place_step_env(self, workflow: dict, step: dict, side: str, attempt: str, token: str) -> dict:
        """The step's `env:` as the workflow evaluates it on a feat push, from repository variables shaped like
        the real ones, so a workflow edit to SIDE_LABEL, NIGHTLY_POOL or any input reaches the guard."""
        context = github_context("push", ref="refs/heads/feat-cmux-next", CI_PR_POOL_OWNED="1", CI_SIDE_LANE_RUNNER=side,
                                 MACOS_RUNNER_26="blacksmith-12vcpu-macos-26", CI_NIGHTLY_NEXT_TRUSTED_POOL=NIGHTLY_POOL,
                                 CI_NIGHTLY_NEXT_TRUSTED_RUNNER=NIGHTLY_RUNNER,
                                 CI_NEXT_PROMOTE_POOL="glaeda-promote-side-trusted-std-xcode-26.6",
                                 CI_FAST_LANE_RUNNER="glaeda-fast-light-xcode-26.6",
                                 CI_COMPILE_CHECK_GATEWAY="glaeda-side-light-xcode-26.6")
        context["github"].update(repository="manaflow-ai/cmux", run_attempt=attempt, event={}, token="g")
        context["inputs"] = {}
        context["needs"] = {"path_route": {"outputs": {"native": "true", "swift_canary": "true", "scheme": "true"}}}
        context["steps"] = {"route-token": {"outputs": {"token": token}},
                            "snapshot-read-token": {"outputs": {"token": token}}}
        context["env"] = dict(context["env"], **{key: evaluate(value, context) if "${{" in str(value) else value
                                                 for key, value in workflow["env"].items()})
        values = {key: evaluate(value, context) if "${{" in str(value) else value for key, value in step["env"].items()}
        values = {key: "" if value is None else str(value) for key, value in values.items()}
        self.assertEqual(values["SIDE_LABEL"], context["env"]["CMUX_NEXT_SIDE_ROUTE"])
        return values

    def test_no_route_output_names_the_nightly_runner(self):
        workflow, step = self.place_step()
        # The step's `run:` with the script call stubbed: the shell after it can still add routes.
        call = "python3 scripts/ci/side_lane_placement.py\n"
        self.assertEqual(step["run"].count(call), 1)
        shell = step["run"].replace(call, ":\n")
        dedicated = runner("cmux22", labels=(NIGHTLY_POOL, NIGHTLY_RUNNER, "glaeda-trusted-next-nightly"))
        fleets = {"idle nightly and side": [dedicated, runner("mini-a-glaeda-3")],
                  "only the nightly runner online": [dedicated, runner("mini-a-glaeda-3", status="offline")],
                  "nightly runner busy": [{**dedicated, "busy": True}, runner("mini-a-glaeda-3", busy=True)],
                  # Fail-open states: no runner listed, the listing refused, no routing token.
                  "empty fleet": [], "unreadable fleet": RuntimeError("HTTP 403"), "no token": None}
        ready_with = {"idle nightly and side", "only the nightly runner online"}
        for why, runners in fleets.items():
            for side in (SIDE, "glaeda-side-light-xcode-26.6"):
                for attempt in ("1", "2"):
                    with self.subTest(why=why, side=side, attempt=attempt), tempfile.TemporaryDirectory() as tmp:
                        output = Path(tmp) / "out"
                        values = self.place_step_env(workflow, step, side, attempt, "" if runners is None else "t")
                        values.update(GITHUB_OUTPUT=str(output), GITHUB_REPOSITORY="manaflow-ai/cmux",
                                      GITHUB_RUN_ATTEMPT=attempt)
                        free = {placement.cascade.LARGE: 0, placement.cascade.SMALL: 0}
                        with mock.patch.object(placement.pool, "GitHub") as github, \
                                mock.patch.object(placement.cascade, "read", return_value=(free, dict(free), None)), \
                                contextlib.redirect_stdout(io.StringIO()):
                            if isinstance(runners, Exception):
                                github.return_value.runners.side_effect = runners
                            else:
                                github.return_value.runners.return_value = runners
                            placement.main(values)
                        # Then the rest of the step, as the runner runs it; a later line wins, as in GITHUB_OUTPUT.
                        subprocess.run(["bash", "-e", "-c", shell], check=True,
                                       env={"PATH": os.environ.get("PATH", "/usr/bin:/bin"), **values})
                        lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
                        for key in self.ROUTES:
                            value = lines.get(key, "")
                            self.assertNotIn(NIGHTLY_POOL, value, key)
                            self.assertNotIn(NIGHTLY_RUNNER, value, key)
                            self.assertNotIn("nightly", value, key)
                        # The step only knows the nightly runner on attempt 1 (NIGHTLY_POOL, NIGHTLY_RUNNER).
                        ready = attempt == "1" and why in ready_with
                        self.assertEqual(lines.get("nightly_runner_ready", ""), "true" if ready else "")


class FastRoute(unittest.TestCase):
    """The fast tier takes its reserved label only while a runner carrying it is idle (2026-10-25:
    15 runs' fast tiers queued an hour behind the two runners left on the light fast label)."""

    def test_an_idle_fast_runner_takes_the_fast_tier(self):
        runners = [runner("mini-a-glaeda-3", labels=(FAST,)), runner("mini-b-glaeda-3", busy=True, labels=(FAST,))]
        self.assertEqual(placement.fast_route({"FAST_LABEL": FAST}, runners), FAST)

    def test_a_busy_offline_or_unread_fast_pool_routes_nothing(self):
        busy = [runner("mini-a-glaeda-3", busy=True, labels=(FAST,)),
                runner("mini-b-glaeda-3", status="offline", labels=(FAST,))]
        self.assertEqual(placement.fast_route({"FAST_LABEL": FAST}, busy), "")
        self.assertEqual(placement.fast_route({"FAST_LABEL": FAST}, []), "")
        self.assertEqual(placement.fast_route({"FAST_LABEL": FAST}, None), "")
        self.assertEqual(placement.fast_route({}, [runner("mini-a-glaeda-3", labels=(FAST,))]), "")

    def test_the_fast_tier_leaves_jobs_and_the_cascade_only_when_routed(self):
        trimmed = placement.without_fast({"JOBS": "fast-tier swift-canary", "CASCADE_RUNS": " fast-tier swift-canary  "})
        self.assertEqual(trimmed["JOBS"], "swift-canary")
        self.assertEqual(trimmed["CASCADE_RUNS"], " swift-canary ")
        self.assertEqual(placement.without_fast({"CASCADE_RUNS": " fast-tier "})["CASCADE_RUNS"], "")

    def test_main_writes_fast_runner(self):
        idle = [runner("mini-a-glaeda-3", labels=(FAST,)), runner("mini-b-glaeda-1", busy=True)]
        for runners, expected in ((idle, FAST), (idle[1:], "")):
            with self.subTest(expected=expected), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                values = env(JOBS="fast-tier " + " ".join(JOBS), FAST_LABEL=FAST, CASCADE_RUNS=" fast-tier ",
                             GITHUB_OUTPUT=str(output), ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux")
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read", return_value=(None, None, None)), \
                        contextlib.redirect_stdout(io.StringIO()):
                    github.return_value.runners.return_value = runners
                    placement.main(values)
                self.assertIn(f"fast_runner={expected}\n", output.read_text())


LIGHT_SIDE = "glaeda-side-light-xcode-26.6"


def light_seen(pools=None, *, stale: bool = False, queued=None):
    """A janitor snapshot reading: `pools` as the snapshot lists them, `queued` its owned queue counts."""
    return placement.cascade.Seen(waits={}, snapshot={"pools": pools or {}}, stale=stale,
                                  owned_queued=queued or {})


class LightFastRoute(unittest.TestCase):
    """Leo, 2026-11-08: "Ci it's fine to start stuff in parallel sometimes the light minis are largely idling
    rn". With no fast runner idle, the fast tier takes an idle light side runner instead of the std side queue
    (p90 34 min in the week to 11-08), never while a nightly job waits on the light minis."""

    def values(self, **overrides):
        return {"FAST_LABEL": FAST, "SIDE_LABEL": SIDE, "JOBS": "fast-tier " + " ".join(JOBS),
                "GITHUB_RUN_ATTEMPT": "1", **overrides}

    def test_the_light_side_label_narrows_only_the_class(self):
        self.assertEqual(placement.light_side_label(SIDE), LIGHT_SIDE)
        self.assertEqual(placement.light_side_label("glaeda-side-light-xcode-26.6"), "")
        self.assertEqual(placement.light_side_label(STD), "")
        self.assertEqual(placement.light_side_label("blacksmith-6vcpu-macos-26"), "")

    def test_an_idle_light_side_runner_takes_the_fast_tier(self):
        runners = [runner("cmux17-glaeda-1", labels=(LIGHT_SIDE,)), runner("cmux17-glaeda-3", busy=True, labels=(FAST,))]
        self.assertEqual(placement.light_fast_route(self.values(), runners, light_seen()), LIGHT_SIDE)

    def test_a_nightly_or_release_job_waiting_on_the_light_family_keeps_it_free(self):
        runners = [runner("cmux17-glaeda-1", labels=(LIGHT_SIDE,))]
        for name in ("glaeda-light-xcode-26.6", "glaeda-trusted-light-xcode-26.6", LIGHT_SIDE):
            with self.subTest(name=name):
                seen = light_seen({name: {"reserved_queued": 1}})
                self.assertEqual(placement.light_fast_route(self.values(), runners, seen), "")
        # A nightly job on the std family does not hold the light minis.
        seen = light_seen({"glaeda-nightly-std-xcode-26.6": {"reserved_queued": 3}})
        self.assertEqual(placement.light_fast_route(self.values(), runners, seen), LIGHT_SIDE)

    def test_nothing_known_or_nothing_free_places_nothing(self):
        idle = [runner("cmux17-glaeda-1", labels=(LIGHT_SIDE,))]
        busy = [runner("cmux17-glaeda-1", busy=True, labels=(LIGHT_SIDE,)),
                runner("cmux18-glaeda-1", status="offline", labels=(LIGHT_SIDE,))]
        cases = {
            "unread runners": (self.values(), None, light_seen()),
            "no snapshot": (self.values(), idle, None),
            "stale snapshot": (self.values(), idle, light_seen(stale=True)),
            "busy or offline": (self.values(), busy, light_seen()),
            "queued jobs take the idle runner first": (self.values(), idle, light_seen(queued={LIGHT_SIDE: 1})),
            "a re-run": (self.values(GITHUB_RUN_ATTEMPT="2"), idle, light_seen()),
            "no fast tier in the run": (self.values(JOBS=" ".join(JOBS)), idle, light_seen()),
            "no fast lane configured": (self.values(FAST_LABEL=""), idle, light_seen()),
            "not an owned side label": (self.values(SIDE_LABEL=FALLBACK), idle, light_seen()),
        }
        for why, (values, runners, seen) in cases.items():
            with self.subTest(why=why):
                self.assertEqual(placement.light_fast_route(values, runners, seen), "")

    def test_main_sends_the_fast_tier_to_the_idle_light_side_runner(self):
        busy_fast = runner("cmux17-glaeda-3", busy=True, labels=(FAST,))
        idle_light = runner("cmux17-glaeda-1", labels=(LIGHT_SIDE,))
        cases = (([busy_fast, idle_light], LIGHT_SIDE),
                 ([runner("cmux17-glaeda-3", labels=(FAST,)), idle_light], FAST),
                 ([busy_fast], ""))
        for runners, expected in cases:
            with self.subTest(expected=expected), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                values = env(JOBS="fast-tier " + " ".join(JOBS), FAST_LABEL=FAST, CASCADE_RUNS=" fast-tier ",
                             GITHUB_OUTPUT=str(output), ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux")
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read", return_value=(None, None, light_seen())), \
                        contextlib.redirect_stdout(io.StringIO()) as printed:
                    github.return_value.runners.return_value = runners
                    placement.main(values)
                text = output.read_text()
                self.assertIn(f"fast_runner={expected}\n", text)
                owned = next(line for line in text.splitlines() if line.startswith("owned_jobs="))
                if expected:
                    self.assertNotIn(" fast-tier ", owned)
                if expected == LIGHT_SIDE:
                    self.assertIn(f"the fast tier takes idle light `{LIGHT_SIDE}`", printed.getvalue())


SPILL = ("swift-canary", "daemon-test", "generated-files")


class LightSpillRoute(unittest.TestCase):
    """Leo, 2026-11-11: "nobody seems to be doing stuff rn", with the std minis at 95 to 100% CPU and the light
    minis mostly idle. A PR's jobs a 16 GB light mini runs (LIGHT_SPILL_JOBS) that no idle std side runner took
    take an idle light side runner before the cascade; the Release and scheme compiles never do."""

    def values(self, **overrides):
        return {"SIDE_LABEL": SIDE, "JOBS": " ".join(JOBS), "LIGHT_SPILL_JOBS": " ".join(SPILL),
                "GITHUB_RUN_ATTEMPT": "1", **overrides}

    def light(self, count: int, *, busy: int = 0):
        return [runner(f"cmux{17 + index}-glaeda-1", busy=index < busy, labels=(LIGHT_SIDE,))
                for index in range(count)]

    def test_idle_light_runners_take_the_spill_jobs_std_did_not(self):
        runners = [runner("mini-a-glaeda-3", busy=True), *self.light(4)]
        # Only the listed jobs, in the run's job order, one per idle light runner.
        self.assertEqual(placement.light_spill_route(self.values(), runners, light_seen()),
                         (LIGHT_SIDE, ("daemon-test", "generated-files", "swift-canary")))
        self.assertEqual(placement.light_spill_route(self.values(), self.light(3, busy=2), light_seen()),
                         (LIGHT_SIDE, ("daemon-test",)))
        # A job an idle std runner already took stays there.
        self.assertEqual(placement.light_spill_route(self.values(), runners, light_seen(), owned=("daemon-test",)),
                         (LIGHT_SIDE, ("generated-files", "swift-canary")))

    def test_the_fast_tier_and_queued_jobs_take_the_idle_light_runners_first(self):
        runners = self.light(2)
        self.assertEqual(placement.light_spill_route(self.values(), runners, light_seen(), fast=LIGHT_SIDE),
                         (LIGHT_SIDE, ("daemon-test",)))
        self.assertEqual(placement.light_spill_route(self.values(), runners, light_seen(queued={LIGHT_SIDE: 2})),
                         ("", ()))

    def test_with_the_cloud_leg_full_the_jobs_queue_on_the_owned_light_label(self):
        # 2026-11-17, cmux#43307 (run 44001991089): no idle light runner at placement and the Blacksmith leg at
        # 17 in flight plus 91 queued of 10; its daemon tests went to that queue and waited there for hours.
        small = placement.GUI_OVERFLOW
        full, free = ({small: 17}, {small: 91}), ({small: 2}, {small: 0})
        busy = self.light(2, busy=2)
        self.assertEqual(placement.light_spill_route(self.values(), busy, light_seen(), live=full[0], waiting=full[1]),
                         (LIGHT_SIDE, ("daemon-test", "generated-files", "swift-canary")))
        # One idle light runner: the first job takes it and the rest queue there too.
        self.assertEqual(placement.light_spill_route(self.values(), [*busy, *self.light(1)], light_seen(),
                                                     live=full[0], waiting=full[1]),
                         (LIGHT_SIDE, ("daemon-test", "generated-files", "swift-canary")))
        # A cloud slot free now: the cascade keeps it, as before.
        self.assertEqual(placement.light_spill_route(self.values(), busy, light_seen(), live=free[0], waiting=free[1]),
                         ("", ()))
        # Never while a nightly waits on the light family, with the counts unread, or with no light runner online.
        nightly = light_seen({"glaeda-trusted-light-xcode-26.6": {"reserved_queued": 1}})
        self.assertEqual(placement.light_spill_route(self.values(), busy, nightly, live=full[0], waiting=full[1]),
                         ("", ()))
        self.assertEqual(placement.light_spill_route(self.values(), busy, light_seen()), ("", ()))
        offline = [runner("cmux17-glaeda-1", status="offline", labels=(LIGHT_SIDE,))]
        self.assertEqual(placement.light_spill_route(self.values(), offline, light_seen(), live=full[0], waiting=full[1]),
                         ("", ()))

    def test_nothing_known_nothing_free_or_nothing_listed_places_nothing(self):
        idle = self.light(3)
        cases = {
            "unread runners": (self.values(), None, light_seen()),
            "no snapshot": (self.values(), idle, None),
            "stale snapshot": (self.values(), idle, light_seen(stale=True)),
            "nightly waits on light": (self.values(), idle,
                                       light_seen({"glaeda-trusted-light-xcode-26.6": {"reserved_queued": 1}})),
            "busy": (self.values(), self.light(2, busy=2), light_seen()),
            "a re-run": (self.values(GITHUB_RUN_ATTEMPT="2"), idle, light_seen()),
            "no spill jobs (push, fork)": (self.values(LIGHT_SPILL_JOBS=""), idle, light_seen()),
            "compiles are never listed": (self.values(JOBS="release-compile cmux-scheme-compile"), idle, light_seen()),
            "already light": (self.values(SIDE_LABEL=LIGHT_SIDE), idle, light_seen()),
            "not an owned side label": (self.values(SIDE_LABEL=FALLBACK), idle, light_seen()),
        }
        for why, (values, runners, seen) in cases.items():
            with self.subTest(why=why):
                self.assertEqual(placement.light_spill_route(values, runners, seen), ("", ()))

    def test_main_writes_light_jobs_and_drops_them_from_the_cascade(self):
        busy_std = [runner(f"mini-{host}-glaeda-3", busy=True) for host in "ab"]
        cases = (([*busy_std, *self.light(2)], (LIGHT_SIDE, " daemon-test generated-files ")),
                 ([runner("mini-a-glaeda-3"), *self.light(2)], (LIGHT_SIDE, " generated-files swift-canary ")),
                 (busy_std, ("", "")))
        for runners, (expected_runner, expected_jobs) in cases:
            with self.subTest(expected=expected_jobs), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                values = env(LIGHT_SPILL_JOBS=" ".join(SPILL), CASCADE_RUNS=" daemon-test generated-files swift-canary ",
                             JOBS="daemon-test generated-files swift-canary release-compile",
                             GITHUB_OUTPUT=str(output), ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux")
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read", return_value=(None, None, light_seen())), \
                        contextlib.redirect_stdout(io.StringIO()) as printed:
                    github.return_value.runners.return_value = runners
                    placement.main(values)
                lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual((lines["light_runner"], lines["light_jobs"]), (expected_runner, expected_jobs))
                for job in expected_jobs.split():
                    self.assertNotIn(f" {job} ", lines["owned_jobs"])
                    self.assertNotIn(f" {job} ", lines.get("blacksmith_6_jobs", ""))
                    self.assertNotIn(f" {job} ", lines.get("blacksmith_12_jobs", ""))
                if expected_jobs:
                    self.assertIn(f"so they take idle light `{LIGHT_SIDE}`", printed.getvalue())

    def test_the_timeout_fallback_writes_empty_light_outputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            with contextlib.redirect_stdout(io.StringIO()):
                placement._timeout_fallback({"GITHUB_OUTPUT": str(output), "JOBS": " ".join(JOBS)})
            text = output.read_text()
            self.assertIn("light_runner=\n", text)
            self.assertIn("light_jobs=\n", text)

    def test_each_spill_job_reads_light_jobs_after_the_fork_clause(self):
        wiring = CmuxNextWiring()
        jobs = wiring.workflow()["jobs"]
        place = next(step for step in jobs[wiring.PLACEMENT]["steps"] if step.get("id") == "place")
        self.assertIn("LIGHT_SPILL_JOBS", place["env"])
        self.assertIn("light_jobs", jobs[wiring.PLACEMENT]["outputs"])

        def context(*args, **kwargs):
            value = wiring.context(*args, runner=SIDE, **kwargs)
            value["needs"]["swift-canary-fleet"] = {"outputs": {"verdict": ""}, "result": "skipped"}
            value["needs"][wiring.PLACEMENT]["outputs"].update(light_runner=LIGHT_SIDE, light_jobs=f" {name} ")
            return value

        for name in SPILL:
            with self.subTest(name=name):
                job = jobs[name]
                self.assertEqual(evaluate(job["runs-on"], context()), LIGHT_SIDE)
                self.assertEqual(evaluate(job["env"]["CMUX_NEXT_RUNNER"], context()), LIGHT_SIDE)
                # A fork never takes an owned runner; a re-run never reads attempt 1's idle light runner.
                self.assertEqual(evaluate(job["runs-on"], context(fork=True)), FORK_MAC)
                self.assertNotEqual(evaluate(job["runs-on"], context("2")), LIGHT_SIDE)


# The cmux-next.yml Mac jobs .github/runners.json `light_fit` measured to fit a 16 GiB light mini.
LIGHT_FIT = ("fast-tier", "daemon-test", "generated-files")


class LightRerunRoute(unittest.TestCase):
    """Leo, 2026-11-15: "you can decide on best routing for stuff". 32 jobs stayed queued on the std side label
    (2026-11-15 01:10Z) after light side runners freed: the light spill placed attempt 1 only, a queued job keeps
    its label, and a re-run's jobs read attempt 1's light placement only (#18147). The rescue now re-runs the
    placement of such a run (owned_pool_rescue.light_wait() on main), and that re-run moves each measured light-fit
    job no idle std side runner took onto an idle light side runner, and the job's runs-on takes it."""

    BOT = "cmux-bot[bot]"

    def values(self, **overrides):
        return env(**{"JOBS": "fast-tier " + " ".join(JOBS), "LIGHT_FIT_JOBS": " ".join(LIGHT_FIT),
                      "CASCADE_RUNS": " fast-tier cmux-scheme-compile daemon-test generated-files ",
                      "GITHUB_RUN_ATTEMPT": "2", "GITHUB_TRIGGERING_ACTOR": self.BOT, **overrides})

    def light(self, count: int, *, busy: int = 0):
        return [runner(f"cmux{17 + index}-glaeda-1", busy=index < busy, labels=(LIGHT_SIDE,))
                for index in range(count)]

    def rerun(self, values, runners, seen=None):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()) as printed:
            output = Path(tmp) / "out"
            with mock.patch.object(placement.cascade, "read", return_value=(None, None, seen or light_seen())):
                placement.rerun_main({**values, "GITHUB_OUTPUT": str(output)}, runners)
            return dict(line.split("=", 1) for line in output.read_text().splitlines()), printed.getvalue()

    def test_the_rescues_rerun_moves_the_fit_jobs_to_idle_light_runners(self):
        busy_std = [runner(f"mini-{host}-glaeda-3", busy=True) for host in "ab"]
        lines, printed = self.rerun(self.values(), [*busy_std, *self.light(2)])
        # Run order, one per idle light runner; the scheme compile is not shown to fit and stays off light.
        self.assertEqual((lines["light_runner"], lines["light_jobs"]), (LIGHT_SIDE, " fast-tier daemon-test "))
        for job in ("fast-tier", "daemon-test"):
            self.assertNotIn(f" {job} ", lines["owned_jobs"])
            self.assertNotIn(f" {job} ", lines.get("blacksmith_6_jobs", ""))
            self.assertNotIn(f" {job} ", lines.get("blacksmith_12_jobs", ""))
        self.assertIn(f"so they take idle light `{LIGHT_SIDE}`", printed)
        # Three idle light runners: every fit job that runs, never the compile.
        lines, _ = self.rerun(self.values(), [*busy_std, *self.light(3)])
        self.assertEqual(lines["light_jobs"], " fast-tier daemon-test generated-files ")

    def test_an_idle_std_runner_comes_first_and_nothing_known_places_nothing(self):
        idle = self.light(3)
        cases = {
            "idle std takes them": (self.values(), [*(runner(f"mini-{host}-glaeda-3") for host in "abcdefg"), *idle],
                                    None),
            "a person's re-run": (self.values(GITHUB_TRIGGERING_ACTOR="teamleaderleo"), idle, None),
            "a person's later re-run": (self.values(GITHUB_RUN_ATTEMPT="4", GITHUB_TRIGGERING_ACTOR="teamleaderleo"),
                                        idle, None),
            "no fit jobs (push, fork)": (self.values(LIGHT_FIT_JOBS=""), idle, None),
            "nightly waits on light": (self.values(), idle,
                                       light_seen({"glaeda-trusted-light-xcode-26.6": {"reserved_queued": 1}})),
            "stale snapshot": (self.values(), idle, light_seen(stale=True)),
            "busy light": (self.values(), self.light(2, busy=2), None),
            "unread runners": (self.values(), None, None),
        }
        for why, (values, runners, seen) in cases.items():
            with self.subTest(why=why):
                self.assertEqual(placement.light_rerun_route(values, runners, seen or light_seen(),
                                                             placement.pool.idle_placement(
                                                                 runners or [], SIDE, values["JOBS"].split())),
                                 ("", ()))

    def test_a_replaced_attempt_takes_its_light_label_and_a_carried_one_never_does(self):
        wiring = CmuxNextWiring()
        jobs = wiring.workflow()["jobs"]

        def context(attempt, actor):
            value = wiring.context(attempt, runner=SIDE, triggering_actor=actor)
            value["needs"].update({"swift-canary-fleet": {"outputs": {"verdict": ""}, "result": "skipped"},
                                   "fast-tier-fleet": {"outputs": {"verdict": ""}, "result": "skipped"},
                                   "fast-tier-handback-placement": {"outputs": {}, "result": "skipped"}})
            value["needs"][wiring.PLACEMENT]["outputs"].update(light_runner=LIGHT_SIDE,
                                                               light_jobs=f" {' '.join(LIGHT_FIT)} ")
            return value

        for name in LIGHT_FIT:
            job = jobs[name]
            routes = [runs_on_route(job, name)] + ([job_env(job)["CMUX_NEXT_RUNNER"]] if name in JOBS else [])
            for route in routes:
                with self.subTest(name=name, copy=route is not routes[0]):
                    # The rescue's attempt 2 placed afresh: its light label, not attempt 1's queue (#18147).
                    self.assertEqual(evaluate(route, context("2", self.BOT)), LIGHT_SIDE)
                    self.assertEqual(evaluate(route, context("1", "teamleaderleo")), LIGHT_SIDE)
                    # A person's re-run carries attempt 1's placement: it never reads that light runner.
                    self.assertNotEqual(evaluate(route, context("2", "teamleaderleo")), LIGHT_SIDE)

    def test_the_fit_set_is_the_measured_one_in_every_place(self):
        runners_json = json.loads((ROOT / ".github/runners.json").read_text(encoding="utf-8"))["light_fit"]
        measured = {key.split("#", 1)[1] for key, row in runners_json["jobs"].items()
                    if key.startswith("cmux-next.yml#") and row["light"]["runs"] >= runners_json["min_light_runs"]
                    and row["light"]["ok"] >= row["std"]["ok"] - runners_json["max_ok_drop"]}
        # Every listed job passes the measured rule, and the list is LIGHT_FIT.
        self.assertEqual(measured, {key.split("#", 1)[1] for key in runners_json["jobs"]})
        self.assertEqual(measured, set(LIGHT_FIT))
        jobs = CmuxNextWiring().workflow()["jobs"]
        place = next(step for step in jobs["macos-placement"]["steps"] if step.get("id") == "place")
        literal = re.findall(r"'([a-z -]+)'", place["env"]["LIGHT_FIT_JOBS"])
        # A pull request's fast tier is pr-pipeline.yml's `mac` job (note-556): the PR-only list names the rest.
        self.assertEqual(set(literal[-1].split()), measured - {"fast-tier"})
        # Exactly these jobs read light_jobs on the attempt their placement ran (the rescue moves only them).
        rerun_clause = re.compile(r"needs\.macos-placement\.outputs\.placed_attempt == format\('\{0\}', "
                                  r"github\.run_attempt\) && contains\(needs\.macos-placement\.outputs\.light_jobs, "
                                  r"' ([a-z-]+) '\)")
        readers = {name for name, job in jobs.items()
                   if isinstance(job, dict) and any(match == name for match in rerun_clause.findall(
                       str(job.get("runs-on") or "")))}
        self.assertEqual(readers, measured)


FRESH = "glaeda-dev-std-xcode-26.6"


class SessionSpill(unittest.TestCase):
    """2026-11-15 03:15Z: glaeda-side-std-xcode-26.6 had 57 jobs queued (oldest 76 min) on 8 online runners while
    glaeda-session-std-xcode-26.6 had none queued on 13 online. A same-repo PR's daemon tests and generated files
    take the session label while its queue is the shorter one; a push already does (session_runner)."""

    def side(self, count: int, *, busy: int):
        return [runner(f"mini{index}-glaeda-3", busy=index < busy) for index in range(count)]

    def session(self, count: int, *, busy: int):
        return [runner(f"mini{index}-glaeda-11", busy=index < busy, labels=(SESSION,)) for index in range(count)]

    def seen(self, **queued):
        return placement.cascade.Seen(waits={}, owned_queued=queued)

    def test_the_incident_moves_the_session_jobs_off_the_deep_side_queue(self):
        runners = self.side(8, busy=8) + self.session(13, busy=10)
        seen = self.seen(**{SIDE: 57, SESSION: 0})
        self.assertEqual(placement.session_spill(env(), runners, seen, SIDE),
                         (SESSION, ("daemon-test", "generated-files")))
        # Only the session jobs, never swift-test (it needs the gui token) or a compile.
        self.assertEqual(placement.session_spill(env(JOBS="swift-test release-compile"), runners, seen, SIDE), ("", ()))
        # A job an idle side or light runner took keeps that runner.
        self.assertEqual(placement.session_spill(env(), runners, seen, SIDE, ("daemon-test",)),
                         (SESSION, ("generated-files",)))

    def test_it_joins_only_the_shorter_queue(self):
        runners = self.side(4, busy=4) + self.session(4, busy=4)
        # Session 7/4 ahead of a new job against side 8/4: the first job moves, then 8/4 ties and the second stays.
        self.assertEqual(placement.session_spill(env(), runners, self.seen(**{SIDE: 8, SESSION: 7}), SIDE),
                         (SESSION, ("daemon-test",)))
        # The session queue as deep as the side one: nothing moves.
        self.assertEqual(placement.session_spill(env(), runners, self.seen(**{SIDE: 4, SESSION: 4}), SIDE), ("", ()))
        # A side runner idle beyond its queue: the side route is the shorter queue.
        idle_side = self.side(4, busy=2) + self.session(4, busy=4)
        self.assertEqual(placement.session_spill(env(), idle_side, self.seen(**{SIDE: 0, SESSION: 0}), SIDE), ("", ()))

    def test_without_queue_counts_only_idle_session_runners_count(self):
        runners = self.side(4, busy=4) + self.session(4, busy=3)
        for seen in (None, placement.cascade.Seen(waits={}, owned_queued={SIDE: 50}, stale=True)):
            with self.subTest(seen=seen):
                self.assertEqual(placement.session_spill(env(), runners, seen, SIDE), (SESSION, ("daemon-test",)))
        self.assertEqual(placement.session_spill(env(), self.side(4, busy=4) + self.session(4, busy=4), None, SIDE),
                         ("", ()))

    def test_an_unserved_full_offline_or_unread_session_label_takes_nothing(self):
        runners = self.side(4, busy=4) + self.session(4, busy=4)
        unserved = placement.cascade.Seen(waits={}, owned_queued={SIDE: 50}, unserved=frozenset({SESSION}))
        full = placement.cascade.Seen(waits={}, owned_queued={SIDE: 50}, owned_full={SESSION: True})
        for seen in (unserved, full):
            with self.subTest(seen=seen):
                self.assertEqual(placement.session_spill(env(), runners, seen, SIDE), ("", ()))
        self.assertEqual(placement.session_spill(env(), self.side(4, busy=4), self.seen(**{SIDE: 50}), SIDE), ("", ()))
        self.assertEqual(placement.session_spill(env(), None, self.seen(**{SIDE: 50}), SIDE), ("", ()))
        # An AWS side label has no session route (a headless host).
        aws = "glaeda-aws-side-std-xcode-26.6"
        self.assertEqual(placement.session_spill(env(SIDE_LABEL=aws), runners, self.seen(**{aws: 50}), aws), ("", ()))

    def test_placement_writes_the_spill_and_the_pr_jobs_take_it(self):
        runners = self.side(8, busy=8) + self.session(13, busy=10)
        seen = self.seen(**{SIDE: 57, SESSION: 0})
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            free = {placement.cascade.LARGE: 0, placement.cascade.SMALL: 0}
            with mock.patch.object(placement.pool, "GitHub") as github, \
                    mock.patch.object(placement.cascade, "read", return_value=(free, dict(free), seen)), \
                    contextlib.redirect_stdout(io.StringIO()):
                github.return_value.runners.return_value = runners
                placement.main(env(GITHUB_OUTPUT=str(output), ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux"))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)
        self.assertEqual(lines["session_spill_runner"], SESSION)
        self.assertEqual(lines["session_jobs"], " daemon-test generated-files ")
        wiring = CmuxNextWiring()
        jobs = wiring.workflow()["jobs"]
        for name in SESSION_JOBS:
            context = wiring.context(runner="")
            context["needs"][CmuxNextWiring.PLACEMENT]["outputs"].update(
                deferred_runner=SIDE, session_spill_runner=SESSION, session_jobs=lines["session_jobs"],
                placed_attempt="1")
            for key in ("runs-on", "CMUX_NEXT_RUNNER"):
                expression = runs_on_route(jobs[name], name) if key == "runs-on" else job_env(jobs[name])[key]
                with self.subTest(job=name, key=key):
                    self.assertEqual(evaluate(expression, context), SESSION)
                    # Another attempt's reading is not this attempt's: the job keeps the side queue.
                    stale = wiring.context("2", runner="")
                    stale["needs"][CmuxNextWiring.PLACEMENT]["outputs"].update(
                        deferred_runner=SIDE, session_spill_runner=SESSION, session_jobs=lines["session_jobs"],
                        placed_attempt="1")
                    self.assertNotEqual(evaluate(expression, stale), SESSION)
                    # A job the spill did not list keeps the side queue.
                    unlisted = wiring.context(runner="")
                    unlisted["needs"][CmuxNextWiring.PLACEMENT]["outputs"].update(
                        deferred_runner=SIDE, session_spill_runner=SESSION, session_jobs=" ", placed_attempt="1")
                    self.assertEqual(evaluate(expression, unlisted), SIDE)


class PlacementTakesTheShallowerOwnedQueue(unittest.TestCase):
    """Placement judges owned queues by the rescue's depth rule (#43799's deeper_queue()): more jobs queued, or as
    many with an older oldest one. On 2026-11-15 glaeda-side-std-xcode-26.6 had 61 queued, the oldest 203 min, while
    glaeda-gui-std-xcode-26.6 had 1; no runner was idle and no session runner took the job, yet a PR's daemon tests
    still queued on the side label."""

    def runners(self, *, session: int = 0):
        return ([runner(f"mini{index}-glaeda-3", busy=True) for index in range(8)]
                + [runner(f"mini{index}-glaeda-7", busy=True, labels=(GUI,)) for index in range(10)]
                + [runner(f"mini{index}-glaeda-11", busy=True, labels=(SESSION,)) for index in range(session)])

    def seen(self, waits=None, **depths):
        """A fresh janitor snapshot: label -> (queued, oldest queued minutes)."""
        return placement.cascade.Seen(
            waits=waits or {}, owned_queued={label: queued for label, (queued, _) in depths.items() if queued},
            owned={label: float(oldest) for label, (queued, oldest) in depths.items() if queued},
            snapshot={"pools": {label: {"queued": queued, "oldest_queued_minutes": oldest}
                                for label, (queued, oldest) in depths.items()}})

    def place(self, runners, seen, waiting=None) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            free = {placement.cascade.LARGE: 0, placement.cascade.SMALL: 0}
            waiting = {**free, **(waiting or {})}
            with mock.patch.object(placement.pool, "GitHub") as github, \
                    mock.patch.object(placement.cascade, "read", return_value=(free, waiting, seen)), \
                    contextlib.redirect_stdout(io.StringIO()):
                github.return_value.runners.return_value = runners
                placement.main(env(GITHUB_OUTPUT=str(output), ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux"))
            return dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)

    def pr_route(self, lines, name: str) -> str:
        wiring = CmuxNextWiring()
        context = wiring.context(runner="")
        context["needs"][CmuxNextWiring.PLACEMENT]["outputs"].update(
            deferred_runner=lines["deferred_runner"], session_spill_runner=lines["session_spill_runner"],
            session_jobs=lines["session_jobs"], placed_attempt="1")
        return evaluate(runs_on_route(wiring.workflow()["jobs"][name], name), context)

    def test_the_incident_daemon_tests_take_the_shallower_gui_queue(self):
        lines = self.place(self.runners(), self.seen(**{SIDE: (61, 203), GUI: (1, 2)}))
        self.assertEqual(lines["session_spill_runner"], GUI)
        self.assertIn(" daemon-test ", lines["session_jobs"])
        self.assertEqual(self.pr_route(lines, "daemon-test"), GUI)

    def test_a_deeper_gui_queue_keeps_the_daemon_tests_on_side(self):
        for gui in ((70, 240), (61, 204)):
            with self.subTest(gui=gui):
                lines = self.place(self.runners(), self.seen(**{SIDE: (61, 203), GUI: gui}))
                self.assertNotIn(" daemon-test ", lines["session_jobs"])
                self.assertEqual(self.pr_route(lines, "daemon-test"), SIDE)

    def test_never_onto_a_session_queue_deeper_than_the_side_one(self):
        # Per runner the session queue is shorter (12 on 13 against 10 on 8), but by the rescue's rule it is the
        # deeper one, so the rescue would hold a re-run off it: placement does not send the jobs there either.
        runners = self.runners(session=13)
        lines = self.place(runners, self.seen(**{SIDE: (10, 20), SESSION: (12, 300), GUI: (40, 90)}))
        self.assertNotEqual(lines["session_spill_runner"], SESSION)
        self.assertEqual(self.pr_route(lines, "daemon-test"), SIDE)

    def test_a_push_takes_the_gui_label_when_the_session_queue_is_deeper(self):
        # Blacksmith 6 vCPU stalled keeps a deep role label (healthy_role_label()); between the two owned labels
        # a push's daemon tests take the shallower one.
        small = placement.cascade.SMALL
        lines = self.place(self.runners(session=4),
                           self.seen({small: 102.0}, **{SIDE: (3, 5), SESSION: (20, 100), GUI: (12, 30)}),
                           {small: 50})
        self.assertEqual(lines["gui_runner"], GUI)
        self.assertEqual(lines["session_runner"], GUI)

    def test_the_rescues_attempt_5_is_placed_and_takes_the_shallower_gui_queue(self):
        # Run 43716323834 (#43733): the rescue re-ran 'cmux-next generated files' as attempt 5 and it queued on
        # glaeda-side-std-xcode-26.6 again while glaeda-gui-std-xcode-26.6 had 0 queued: macos-placement ran only
        # on attempt 1 and the bot's attempts up to 3.
        job = CmuxNextWiring().workflow()["jobs"]["macos-placement"]
        bots = "contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), github.triggering_actor)"
        self.assertIn(f"(github.run_attempt == 1 || {bots})", job["if"])
        self.assertNotIn("run_attempt <= 3", job["if"])
        for actor in RESCUE_BOTS:
            with self.subTest(actor=actor):
                values = env(GITHUB_RUN_ATTEMPT="5", GITHUB_TRIGGERING_ACTOR=actor)
                self.assertTrue(placement.cascade.bot_rerun(values))
                runners, seen = self.runners(), self.seen(**{SIDE: (42, 47), GUI: (0, 0)})
                with tempfile.TemporaryDirectory() as tmp:
                    output = Path(tmp) / "out"
                    free = {placement.cascade.LARGE: 0, placement.cascade.SMALL: 0}
                    printed = io.StringIO()
                    with mock.patch.object(placement.pool, "GitHub") as github, \
                            mock.patch.object(placement.cascade, "read", return_value=(free, dict(free), seen)), \
                            contextlib.redirect_stdout(printed):
                        github.return_value.runners.return_value = runners
                        placement.main({**values, "GITHUB_OUTPUT": str(output), "ROUTE_TOKEN": "t",
                                        "GITHUB_REPOSITORY": "manaflow-ai/cmux"})
                    lines = dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)
                self.assertIn("the rescue's re-run", printed.getvalue())
                self.assertEqual(lines["session_spill_runner"], GUI)
                self.assertIn(" generated-files ", lines["session_jobs"])


class BorrowIdlePool(unittest.TestCase):
    """2026-11-16 03:16Z, macos-pool-load: glaeda-side-std-xcode-26.6 had 44 queued (oldest 113 min) and
    glaeda-std-xcode-26.6 48 (oldest 178 min) while glaeda-gui-std-xcode-26.6 had 0 queued, and the slowest PR
    verdicts ended on the Release compile. A PR's Release compile with no idle side runner borrows an idle gui
    runner, bounded: never while the gui label has a queue, always leaving BORROW_RESERVE idle for the gui pool's
    own jobs, and never past BORROW_CAP borrowed at once. The detector for the handbook's idle-pool pattern."""

    COMPILE = "cmux-next Release compile (Xcode 26)"
    DEV = "glaeda-dev-std-xcode-26.6"

    def runners(self, *, gui_idle: int = 3, gui: int = 6, dev_idle: int = 0):
        return ([runner(f"mini{index}-glaeda-3", busy=True) for index in range(8)]
                + [runner(f"mini{index}-glaeda-7", busy=index >= gui_idle, labels=(GUI,)) for index in range(gui)]
                + [runner(f"mini{index}-glaeda-dev", busy=index >= dev_idle, labels=(self.DEV,)) for index in range(2)])

    def seen(self, *, side=(44, 113), gui=(0, 0), running=None, gates=None, stale=False, **extra):
        pools = {SIDE: {"queued": side[0], "oldest_queued_minutes": side[1]},
                 GUI: {"queued": gui[0], "oldest_queued_minutes": gui[1]},
                 self.DEV: {"queued": 0, "oldest_queued_minutes": 0}}
        snapshot = {"pools": pools, "running": running or {}}
        if gates is not None:
            snapshot["gates"] = {"labels": gates}
        return placement.cascade.Seen(waits={}, owned_queued={SIDE: side[0], GUI: gui[0]}, snapshot=snapshot,
                                      stale=stale, **extra)

    def borrow(self, runners=None, seen=None, taken=(), own=0, **values):
        values = {"BORROW_JOBS": "release-compile", "CASCADE_RUNS": " release-compile daemon-test ", **values}
        return placement.borrow_route(env(**values), self.runners() if runners is None else runners,
                                      self.seen() if seen is None else seen, taken, own)

    def test_the_incident_release_compile_borrows_an_idle_gui_runner(self):
        self.assertEqual(self.borrow(), (GUI, ("release-compile",)))

    def test_the_gui_pools_own_queue_stops_borrowing(self):
        self.assertEqual(self.borrow(seen=self.seen(gui=(1, 0))), ("", ()))
        gates = {GUI: {"queued": 2, "oldest_queued_s": 30}}
        self.assertEqual(self.borrow(seen=self.seen(gates=gates)), ("", ()))
        self.assertEqual(self.borrow(seen=self.seen(unserved=frozenset({GUI}))), ("", ()))
        self.assertEqual(self.borrow(seen=self.seen(owned_full={GUI: True})), ("", ()))

    def test_a_reserve_stays_idle_for_the_gui_pool(self):
        self.assertEqual(self.borrow(runners=self.runners(gui_idle=1)), ("", ()))
        self.assertEqual(self.borrow(runners=self.runners(gui_idle=2)), (GUI, ("release-compile",)))
        # This run's own GUI-label jobs come first.
        self.assertEqual(self.borrow(runners=self.runners(gui_idle=2), own=1), ("", ()))

    def test_no_more_than_the_cap_borrowed_at_once(self):
        cap = placement.BORROW_CAP
        lent = {f"mini{index}-glaeda-7": {"job": self.COMPILE} for index in range(3, 3 + cap)}
        self.assertEqual(self.borrow(runners=self.runners(gui_idle=3, gui=3 + cap), seen=self.seen(running=lent)),
                         ("", ()))
        one = dict(list(lent.items())[:cap - 1])
        self.assertEqual(self.borrow(seen=self.seen(running=one)), (GUI, ("release-compile",)))
        # The gui pool's own jobs running there are not borrowed ones.
        own = {name: {"job": "cmux-next swift test"} for name in lent}
        self.assertEqual(self.borrow(seen=self.seen(running=own)), (GUI, ("release-compile",)))

    def test_only_a_fresh_reading_of_a_backed_up_side_route_borrows(self):
        for seen in (None, self.seen(stale=True), self.seen(side=(0, 0))):
            with self.subTest(seen=seen):
                self.assertEqual(placement.borrow_route(
                    env(BORROW_JOBS="release-compile"), self.runners(), seen), ("", ()))
        self.assertEqual(placement.borrow_route(env(BORROW_JOBS="release-compile"), None, self.seen()), ("", ()))

    def test_only_listed_jobs_nobody_took_on_attempt_one(self):
        self.assertEqual(self.borrow(BORROW_JOBS=""), ("", ()))
        self.assertEqual(self.borrow(taken=("release-compile",)), ("", ()))
        self.assertEqual(self.borrow(CASCADE_RUNS=" daemon-test "), ("", ()))
        self.assertEqual(self.borrow(GITHUB_RUN_ATTEMPT="2"), ("", ()))
        # A job that is not borrowable never borrows, even listed.
        self.assertEqual(self.borrow(BORROW_JOBS="swift-test daemon-test", CASCADE_RUNS=" swift-test "), ("", ()))

    def test_never_the_dev_slot_or_the_nightly_labels(self):
        # glaeda's hook admits only feed compiles on the DEV slot, and nightly keeps its dedicated Macs.
        self.assertEqual(self.borrow(runners=self.runners(gui_idle=0, dev_idle=2)), ("", ()))
        for role in placement.LENDER_ROLES:
            with self.subTest(role=role):
                self.assertNotIn("dev", role(STD))
                self.assertNotIn("nightly", role(STD))

    def test_the_borrowed_name_is_the_workflows(self):
        jobs = CmuxNextWiring().workflow()["jobs"]
        for job, name in placement.BORROW_NAMES.items():
            with self.subTest(job=job):
                self.assertEqual(jobs[job]["name"], name)

    def test_placement_writes_the_borrow_and_the_pr_release_compile_takes_it(self):
        seen = self.seen()
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            free = {placement.cascade.LARGE: 0, placement.cascade.SMALL: 0}
            with mock.patch.object(placement.pool, "GitHub") as github, \
                    mock.patch.object(placement.cascade, "read", return_value=(free, dict(free), seen)), \
                    contextlib.redirect_stdout(io.StringIO()):
                github.return_value.runners.return_value = self.runners(gui_idle=5)
                placement.main(env(GITHUB_OUTPUT=str(output), ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux",
                                   BORROW_JOBS="release-compile", CASCADE_RUNS=" release-compile "))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)
        self.assertEqual(lines["borrow_runner"], GUI)
        self.assertEqual(lines["borrow_jobs"], " release-compile ")
        wiring = CmuxNextWiring()
        job = wiring.workflow()["jobs"]["release-compile"]
        for key in ("runs-on", "CMUX_NEXT_RUNNER"):
            expression = runs_on_route(job, "release-compile") if key == "runs-on" else job_env(job)[key]
            with self.subTest(key=key):
                context = wiring.context(runner=SIDE)
                context["needs"][CmuxNextWiring.PLACEMENT]["outputs"].update(
                    borrow_runner=GUI, borrow_jobs=lines["borrow_jobs"], placed_attempt="1")
                self.assertEqual(evaluate(expression, context), GUI)
                # Another attempt's reading is not this attempt's.
                carried = wiring.context("2", runner=SIDE)
                carried["needs"][CmuxNextWiring.PLACEMENT]["outputs"].update(
                    borrow_runner=GUI, borrow_jobs=lines["borrow_jobs"], placed_attempt="1")
                self.assertNotEqual(evaluate(expression, carried), GUI)
                # Nothing borrowed: the side route as before.
                unlisted = wiring.context(runner=SIDE)
                unlisted["needs"][CmuxNextWiring.PLACEMENT]["outputs"].update(
                    borrow_runner="", borrow_jobs=" ", placed_attempt="1")
                self.assertEqual(evaluate(expression, unlisted), SIDE)
        # Only a same-repo PR lists the job; a push's feed compile keeps its own slot.
        place = next(step for step in wiring.workflow()["jobs"]["macos-placement"]["steps"]
                     if step.get("id") == "place")
        self.assertIn("pull_request", place["env"]["BORROW_JOBS"])
        self.assertIn("'release-compile'", place["env"]["BORROW_JOBS"])


class FreshRoute(unittest.TestCase):
    """A feed's compile takes the freshness slot (one extra runner per owned std mini) while it is idle, then
    the side route and the cascade (2026-10-26: no DEV publish from 21:01Z, every DEV Release compile queued
    behind PR compiles on the 22 busy side runners)."""

    def test_idle_fresh_runners_take_the_feeds_compiles_only(self):
        idle = [runner("mini-a-glaeda-12", labels=(FRESH,)), runner("mini-b-glaeda-12", busy=True, labels=(FRESH,))]
        values = {"FRESH_LABEL": FRESH, "FRESH_JOBS": "cmux-scheme-compile", "FRESH_SLOT_JOBS": "cmux-scheme-compile",
                  "JOBS": " ".join(JOBS)}
        self.assertEqual(placement.fresh_route(values, idle), (FRESH, ("cmux-scheme-compile",)))
        # A feed's compile the slot's hook does not admit (a push's Release compile) never takes it.
        self.assertEqual(placement.fresh_route({**values, "FRESH_JOBS": "release-compile"}, idle), ("", ()))
        self.assertEqual(placement.fresh_route({**values, "FRESH_SLOT_JOBS": ""}, idle), ("", ()))
        # No FRESH_JOBS (a PR run), a job this run does not have, or no label: nothing takes the slot.
        self.assertEqual(placement.fresh_route({**values, "FRESH_JOBS": ""}, idle), ("", ()))
        self.assertEqual(placement.fresh_route({**values, "FRESH_JOBS": "not-a-job"}, idle), ("", ()))
        self.assertEqual(placement.fresh_route({**values, "FRESH_LABEL": ""}, idle), ("", ()))

    def test_a_busy_offline_or_unread_slot_routes_nothing(self):
        values = {"FRESH_LABEL": FRESH, "FRESH_JOBS": "cmux-scheme-compile", "FRESH_SLOT_JOBS": "cmux-scheme-compile",
                  "JOBS": " ".join(JOBS)}
        busy = [runner("mini-a-glaeda-12", busy=True, labels=(FRESH,)),
                runner("mini-b-glaeda-12", status="offline", labels=(FRESH,))]
        for runners in (busy, [], None, [runner("mini-c-glaeda-1")]):
            with self.subTest(runners=runners):
                self.assertEqual(placement.fresh_route(values, runners), ("", ()))

    def test_the_summary_names_why_the_slot_took_nothing(self):
        runners = [runner("mini-a-glaeda-2", busy=True, labels=(FRESH,)),
                   runner("mini-b-glaeda-2", status="offline", labels=(FRESH,)),
                   runner("mini-c-glaeda-2", status="offline", labels=(FRESH,)), runner("mini-d-glaeda-1")]
        self.assertEqual(placement.fresh_slot_state(FRESH, runners),
                         "busy: mini-a-glaeda-2; offline: mini-b-glaeda-2, mini-c-glaeda-2")
        self.assertEqual(placement.fresh_slot_state(FRESH, runners[1:]), "offline: mini-b-glaeda-2, mini-c-glaeda-2")
        self.assertEqual(placement.fresh_slot_state(FRESH, runners[3:]), "no runner carries it")
        self.assertEqual(placement.fresh_slot_state(FRESH, None), "runners unread")

    def test_routed_jobs_leave_the_side_route_and_the_cascade(self):
        trimmed = placement.without_jobs({"JOBS": "fast-tier release-compile", "CASCADE_RUNS": " release-compile ",
                                          "FIRST_JOBS": "release-compile", "FRESH_JOBS": "release-compile"},
                                         ("release-compile",))
        self.assertEqual(trimmed, {"JOBS": "fast-tier", "CASCADE_RUNS": "", "FIRST_JOBS": "", "FRESH_JOBS": ""})

    def test_main_writes_the_fresh_route(self):
        idle = [runner("mini-a-glaeda-12", labels=(FRESH,)), runner("mini-b-glaeda-1", busy=True)]
        for runners, label, jobs in ((idle, FRESH, " cmux-scheme-compile "), (idle[1:], "", "")):
            with self.subTest(label=label), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                values = env(FRESH_LABEL=FRESH, FRESH_JOBS="cmux-scheme-compile", FRESH_SLOT_JOBS="cmux-scheme-compile",
                             CASCADE_RUNS=" cmux-scheme-compile ",
                             GITHUB_OUTPUT=str(output), ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux")
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read", return_value=(None, None, None)), \
                        mock.patch.object(placement.cascade, "place", wraps=placement.cascade.place) as place, \
                        contextlib.redirect_stdout(io.StringIO()):
                    github.return_value.runners.return_value = runners
                    placement.main(values)
                text = output.read_text()
                self.assertIn(f"fresh_runner={label}\n", text)
                self.assertIn(f"fresh_jobs={jobs}\n", text)
                # A routed compile is no longer the cascade's: it takes no Blacksmith slot as well.
                cascade_env = place.call_args.args[0]
                self.assertEqual("cmux-scheme-compile" in cascade_env["CASCADE_RUNS"].split(), not label)


class FreshSlotJobs(unittest.TestCase):
    """cmux-next.yml's FRESH_SLOT_JOBS names exactly the jobs the slot's glaeda hook admits
    (dev_compile_refusal, glaeda#1636): a job it refuses would fail in setup instead of falling back."""

    def test_the_workflow_routes_only_what_the_slot_admits(self):
        workflow = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next.yml"
        text = workflow.read_text()
        match = re.search(r"^\s*FRESH_SLOT_JOBS:\s*(.+)$", text, re.MULTILINE)
        self.assertIsNotNone(match)
        self.assertEqual(set(match.group(1).split()), {"cmux-scheme-compile", "release-compile"})
        # Every slot job reads the slot in its runs-on (a slot job that never reads it would still be dropped
        # from the cascade by fresh_route() and lose its Blacksmith overflow).
        for job in match.group(1).split():
            self.assertIn(f"contains(needs.macos-placement.outputs.fresh_jobs, ' {job} ')", text)

    def test_a_pushs_release_compile_takes_an_idle_slot(self):
        idle = [runner("mini-a-glaeda-2", labels=(FRESH,)), runner("mini-b-glaeda-2", labels=(FRESH,))]
        values = {"FRESH_LABEL": FRESH, "FRESH_JOBS": "release-compile",
                  "FRESH_SLOT_JOBS": "cmux-scheme-compile release-compile", "JOBS": " ".join(JOBS)}
        self.assertEqual(placement.fresh_route(values, idle), (FRESH, ("release-compile",)))
        busy = [runner("mini-a-glaeda-2", busy=True, labels=(FRESH,))]
        self.assertEqual(placement.fresh_route(values, busy), ("", ()), "busy: the side route and the cascade")


class GatewayRoute(unittest.TestCase):
    """The build-fleet compiles take vars.CI_COMPILE_CHECK_GATEWAY, or a wider class of it, only while a
    runner is idle there. At 06:00Z on 2026-10-26 the light side label had 5 jobs running and 44 queued,
    the oldest 58 minutes, and PR #24155's app compile (build fleet) queued there three times."""

    def light(self, *busy: bool) -> list[dict]:
        return [runner(f"light-{index}-glaeda-1", busy=flag, labels=(LIGHT, LIGHT_SIDE))
                for index, flag in enumerate(busy)]

    def std(self, *busy: bool) -> list[dict]:
        return [runner(f"mini-{index}-glaeda-3", busy=flag) for index, flag in enumerate(busy)]

    def test_an_idle_gateway_runner_takes_the_compiles(self):
        self.assertEqual(placement.gateway_route({"GATEWAY_LABEL": LIGHT_SIDE}, self.light(True, False)), LIGHT_SIDE)

    def test_a_busy_light_gateway_spills_to_an_idle_std_side_runner(self):
        self.assertEqual(placement.compatible_labels(LIGHT_SIDE), (LIGHT_SIDE, SIDE))
        self.assertEqual(placement.gateway_route({"GATEWAY_LABEL": LIGHT_SIDE},
                                                 self.light(True, True) + self.std(True, False)), SIDE)

    def test_no_idle_runner_anywhere_routes_nothing(self):
        busy = self.light(True, True) + self.std(True) + [runner("mini-x-glaeda-3", status="offline")]
        self.assertEqual(placement.gateway_route({"GATEWAY_LABEL": LIGHT_SIDE}, busy), "")
        self.assertEqual(placement.gateway_route({"GATEWAY_LABEL": LIGHT_SIDE}, []), "")

    def test_unread_runners_and_an_unset_variable_route_nothing(self):
        # Nobody saw a runner free, so the gateway jobs skip and their Mac fallbacks run.
        self.assertEqual(placement.gateway_route({"GATEWAY_LABEL": LIGHT_SIDE}, None), "")
        self.assertEqual(placement.gateway_route({}, self.light(False)), "")

    def test_each_gateway_job_needs_its_own_idle_runner_beyond_the_runs_own_jobs(self):
        runners = self.light(False) + self.std(False, False)
        both = {"GATEWAY_LABEL": LIGHT_SIDE, "GATEWAY_JOBS": " app-compile-fleet swift-canary-fleet"}
        self.assertEqual(placement.gateway_route(both, runners), SIDE)
        self.assertEqual(placement.gateway_route(both, runners, {SIDE: 1}), "")
        self.assertEqual(placement.gateway_route({"GATEWAY_LABEL": LIGHT_SIDE}, runners, {LIGHT_SIDE: 1}), SIDE)

    def test_the_cascade_gains_the_mac_fallback_only_once(self):
        self.assertEqual(placement.with_gateway_cascade({"CASCADE_RUNS": " fast-tier ", "GATEWAY_CASCADE": "release-compile"})
                         ["CASCADE_RUNS"], " fast-tier release-compile ")
        self.assertEqual(placement.with_gateway_cascade({"CASCADE_RUNS": " release-compile ",
                                                         "GATEWAY_CASCADE": "release-compile"})["CASCADE_RUNS"],
                         " release-compile ")
        self.assertEqual(placement.with_gateway_cascade({"CASCADE_RUNS": ""}), {"CASCADE_RUNS": ""})

    def run_main(self, runners: list[dict], **overrides: str) -> dict[str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            values = env(SIDE_LABEL=LIGHT_SIDE, GITHUB_OUTPUT=str(output), ROUTE_TOKEN="t",
                         GITHUB_REPOSITORY="manaflow-ai/cmux", **overrides)
            free = {placement.cascade.LARGE: 0, placement.cascade.SMALL: 0}
            with mock.patch.object(placement.pool, "GitHub") as github, \
                    mock.patch.object(placement.cascade, "read", return_value=(free, dict(free), None)), \
                    mock.patch.object(placement, "fleet_queue_p90", return_value=None), \
                    contextlib.redirect_stdout(io.StringIO()):
                github.return_value.runners.return_value = runners
                placement.main(values)
            return dict(line.split("=", 1) for line in output.read_text().splitlines())

    def test_with_no_idle_gateway_the_compiles_skip_and_the_release_compile_takes_blacksmith(self):
        gateway = {"GATEWAY_LABEL": LIGHT_SIDE, "GATEWAY_JOBS": "app-compile-fleet", "GATEWAY_CASCADE": "release-compile",
                   "CASCADE_RUNS": " cmux-scheme-compile "}
        lines = self.run_main(self.light(True, True) + self.std(True, True), **gateway)
        self.assertEqual((lines["gateway_runner"], lines["gateway_attempt"]), ("", "1"))
        self.assertIn(" release-compile ", lines["blacksmith_12_jobs"])
        # The one idle std side runner is the run's scheme compile's, which races for it, not the gateway's.
        lines = self.run_main(self.light(True, True) + self.std(True, False), **gateway)
        self.assertEqual(lines["gateway_runner"], "")
        # A second idle runner takes the compile; the Mac fallback stays out of the cascade.
        lines = self.run_main(self.light(True, True) + self.std(True, False, False), **gateway)
        self.assertEqual((lines["gateway_runner"], lines["gateway_attempt"]), (SIDE, "1"))
        self.assertNotIn("release-compile", lines["blacksmith_12_jobs"])
        self.assertEqual(self.run_main(self.light(False), GITHUB_RUN_ATTEMPT="2", **gateway)["gateway_attempt"], "2")

    def test_only_the_side_jobs_that_run_count_against_the_gateway(self):
        runners = self.light(True) + self.std(False, False)
        values = env(SIDE_LABEL=LIGHT_SIDE, GATEWAY_JOBS="app-compile-fleet swift-canary-fleet",
                     CASCADE_RUNS=" swift-canary release-compile cmux-scheme-compile ")
        # GUI suites take another label; swift-canary and release-compile stand in for the gateway jobs.
        self.assertEqual(placement.gateway_taken(values, runners), {SIDE: 1})
        self.assertEqual(placement.gateway_taken({**values, "CASCADE_RUNS": " swift-canary "}, runners), {})
        self.assertEqual(placement.gateway_taken({**values, "CASCADE_RUNS": ""}, runners, FAST), {FAST: 1})

    def test_a_running_fleet_fast_check_keeps_its_mac_fallback_out_of_the_cascade(self):
        values = {"CASCADE_RUNS": " fast-tier release-compile ", "FIRST_JOBS": "release-compile"}
        trimmed = placement.without_cascade(values, "release-compile")
        self.assertEqual((trimmed["CASCADE_RUNS"], trimmed["FIRST_JOBS"]), (" fast-tier ", ""))
        push = {"GATEWAY_LABEL": LIGHT_SIDE, "GATEWAY_JOBS": "release-compile-fast",
                "CASCADE_RUNS": " release-compile ", "FIRST_JOBS": "release-compile"}
        free = {placement.cascade.LARGE: 0, placement.cascade.SMALL: 0}
        for runners, cascaded in ((self.light(False, False), False), (self.light(True, True), True)):
            with self.subTest(idle=not cascaded), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                values = env(SIDE_LABEL=LIGHT_SIDE, GITHUB_OUTPUT=str(output), ROUTE_TOKEN="t",
                             GITHUB_REPOSITORY="manaflow-ai/cmux", **push)
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read", return_value=(free, dict(free), None)), \
                        contextlib.redirect_stdout(io.StringIO()):
                    github.return_value.runners.return_value = runners + self.std(True)
                    placement.main(values)
                lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual("release-compile" in lines["blacksmith_12_jobs"], cascaded)

    def test_without_the_variable_nothing_is_judged(self):
        lines = self.run_main(self.light(False))
        self.assertEqual((lines["gateway_runner"], lines["gateway_attempt"]), ("", ""))

    def fleet_placed(self, *jobs: str):
        return placement.cascade.Placement({placement.cascade.LARGE: (), placement.cascade.SMALL: ()}, "", "placed",
                                           fleet_jobs=jobs)

    def test_a_fleet_client_needs_its_own_idle_gateway_runner(self):
        # fast-tier-fleet runs on gateway_runner beside GATEWAY_JOBS: with one idle runner for two jobs one
        # would queue behind the other until its timeout, so placement lists nothing and fast-tier keeps its route.
        values = {"GATEWAY_LABEL": LIGHT_SIDE, "GATEWAY_JOBS": "swift-canary-fleet"}
        placed = self.fleet_placed("fast-tier")
        two, one = self.light(False, False), self.light(False, True)
        self.assertEqual(placement.fleet_gateway(placed, values, two, LIGHT_SIDE).fleet_jobs, ("fast-tier",))
        self.assertEqual(placement.fleet_gateway(placed, values, one, LIGHT_SIDE).fleet_jobs, ())
        # The run's own jobs racing for the gateway's runners count too, as gateway_route() counts them.
        self.assertEqual(placement.fleet_gateway(placed, values, two, LIGHT_SIDE, {LIGHT_SIDE: 1}).fleet_jobs, ())
        self.assertEqual(placement.fleet_gateway(placed, {"GATEWAY_LABEL": LIGHT_SIDE}, one, LIGHT_SIDE).fleet_jobs,
                         ("fast-tier",))
        # No gateway, unread runners: no client runs, so nothing is listed.
        self.assertEqual(placement.fleet_gateway(placed, values, two, "").fleet_jobs, ())
        self.assertEqual(placement.fleet_gateway(placed, values, None, LIGHT_SIDE).fleet_jobs, ())
        dropped = placement.fleet_gateway(placed, values, one, LIGHT_SIDE)
        self.assertIn("no idle runner left for fast-tier-fleet", dropped.why)
        self.assertIs(placement.fleet_gateway(self.fleet_placed(), values, one, LIGHT_SIDE).fleet_jobs, ())

    def test_a_fleet_client_is_not_listed_when_the_fleet_queue_outlasts_its_wait(self):
        # note-558: with the fleet's light queue p90 past the client's 20 minutes, no client got a verdict
        # and its steps ran for nobody; the job keeps its route. An unread p90 fails open.
        values = {"GATEWAY_LABEL": LIGHT_SIDE}
        placed = self.fleet_placed("fast-tier")
        idle = self.light(False, False)
        wait = placement.FLEET_CLIENT_QUEUE_WAIT_S
        self.assertEqual(placement.fleet_gateway(placed, values, idle, LIGHT_SIDE, None, wait).fleet_jobs,
                         ("fast-tier",))
        self.assertEqual(placement.fleet_gateway(placed, values, idle, LIGHT_SIDE, None, None).fleet_jobs,
                         ("fast-tier",))
        dropped = placement.fleet_gateway(placed, values, idle, LIGHT_SIDE, None, 3317)
        self.assertEqual(dropped.fleet_jobs, ())
        self.assertIn("light queue p90 is 55 min", dropped.why)
        status = b'{"step_queue_wait_p90_seconds": {"light": 3317.0, "exclusive": 10}}'
        self.assertEqual(placement.fleet_queue_p90({}, lambda url: status), 3317.0)
        self.assertIsNone(placement.fleet_queue_p90({}, lambda url: b"not json"))
        self.assertIsNone(placement.fleet_queue_p90({}, lambda url: b"{}"))

        def unreachable(url):
            raise OSError("down")
        self.assertIsNone(placement.fleet_queue_p90({}, unreachable))
        seen = []
        placement.fleet_queue_p90({"CMUX_FLEET_CONTROLLER": "http://c:1/"}, lambda url: seen.append(url) or b"{}")
        self.assertEqual(seen, ["http://c:1/v1/status"])

    def test_a_kept_fleet_job_leaves_its_blacksmith_label_and_a_dropped_one_keeps_it(self):
        # next_macos_cascade.place() lists a job a Blacksmith macOS label took (cmux#38130: a cold 6 vCPU
        # build ran out the fast tier's 20 minutes); it leaves that label only for an idle gateway runner.
        small = placement.cascade.SMALL
        placed = placement.cascade.Placement({placement.cascade.LARGE: (), small: ("fast-tier", "generated-files")},
                                             "", "placed", fleet_jobs=("fast-tier",))
        values = {"GATEWAY_LABEL": LIGHT_SIDE, "GATEWAY_JOBS": "swift-canary-fleet"}
        kept = placement.fleet_gateway(placed, values, self.light(False, False), LIGHT_SIDE)
        self.assertEqual((kept.fleet_jobs, kept.jobs[small]), (("fast-tier",), ("generated-files",)))
        dropped = placement.fleet_gateway(placed, values, self.light(False, True), LIGHT_SIDE)
        self.assertEqual((dropped.fleet_jobs, dropped.jobs[small]), ((), ("fast-tier", "generated-files")))
        rerun = placement.fleet_gateway(placed, values, self.light(False, False), "")
        self.assertEqual((rerun.fleet_jobs, rerun.jobs[small]), ((), ("fast-tier", "generated-files")))
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            placement.cascade.write(kept, {"GITHUB_OUTPUT": str(out)})
            lines = dict(line.split("=", 1) for line in out.read_text().splitlines())
            self.assertEqual((lines["blacksmith_6_jobs"], lines["fleet_jobs"]), (" generated-files ", " fast-tier "))

    def test_main_lists_a_fleet_job_only_with_a_gateway_runner_for_its_client(self):
        values = {"GATEWAY_LABEL": LIGHT_SIDE, "GATEWAY_JOBS": "swift-canary-fleet", "CASCADE_RUNS": ""}
        for runners, listed in ((self.light(False, False), " fast-tier "), (self.light(False, True), "")):
            with self.subTest(idle=len([r for r in runners if not r.get("busy")])), \
                    mock.patch.object(placement.cascade, "place", return_value=self.fleet_placed("fast-tier")):
                lines = self.run_main(runners, **values)
                self.assertEqual(lines["gateway_runner"], LIGHT_SIDE)
                self.assertEqual(lines["fleet_jobs"], listed)

    def test_a_persons_rerun_places_the_fast_tier_on_an_idle_gateway(self):
        # #38130 (run 42434830670): attempt 2, a person's re-run of failed jobs, carried attempt 1's placement,
        # so the fast tier took Blacksmith 6 vCPU's cold build again and ran out its 20 minutes. The re-run's
        # own placement reads the gateway now and lists the tier for its build-fleet client.
        rerun = {"PLACEMENT": "rerun-fleet", "GITHUB_RUN_ATTEMPT": "2", "GITHUB_TRIGGERING_ACTOR": "someone",
                 "FAST_TIER_STATUS": "queued", "GATEWAY_LABEL": LIGHT_SIDE}
        lines = self.run_main(self.light(True, False), **rerun)
        self.assertEqual((lines["fleet_jobs"], lines["gateway_runner"], lines["gateway_attempt"]),
                         (" fast-tier ", LIGHT_SIDE, "2"))
        # A busy light gateway spills to an idle std side runner, as gateway_route() does.
        self.assertEqual(placement.rerun_fleet({**rerun, "GITHUB_RUN_ATTEMPT": "3"},
                                               self.light(True) + self.std(False))[0], SIDE)
        for why, values, runners in (
                ("no idle gateway runner", rerun, self.light(True, True)),
                ("runners unread", rerun, None),
                ("the tier's earlier result is carried", {**rerun, "FAST_TIER_STATUS": "completed"}, self.light(False)),
                ("the tier's status is unread", {**rerun, "FAST_TIER_STATUS": ""}, self.light(False)),
                ("attempt 1", {**rerun, "GITHUB_RUN_ATTEMPT": "1"}, self.light(False)),
                ("the rescue's re-run", {**rerun, "GITHUB_TRIGGERING_ACTOR": "github-actions[bot]"}, self.light(False)),
                ("no gateway variable", {**rerun, "GATEWAY_LABEL": ""}, self.light(False))):
            with self.subTest(why=why):
                self.assertEqual(placement.rerun_fleet(values, runners)[0], "")
        lines = self.run_main(self.light(True, True), **rerun)
        self.assertEqual((lines["fleet_jobs"], lines["gateway_runner"], lines["gateway_attempt"]), ("", "", ""))

    def test_the_pr_app_compile_takes_an_idle_gateway_before_the_quiet_period_ends(self):
        # Leo, 2026-11-08: the Linux checks start at once and only the Mac jobs wait. cmux-next.yml's
        # app-compile-placement judges the app compile's gateway at once; macos-placement places the Mac
        # jobs after the PR quiet period from its own reading.
        early = {"PLACEMENT": "app-compile", "GITHUB_RUN_ATTEMPT": "1", "GATEWAY_LABEL": LIGHT_SIDE,
                 "GATEWAY_JOBS": "app-compile-fleet"}
        lines = self.run_main(self.light(True, False), **early)
        self.assertEqual(lines, {"gateway_runner": LIGHT_SIDE, "gateway_attempt": "1"})
        # A busy light gateway spills to an idle std side runner, as gateway_route() does.
        self.assertEqual(placement.app_compile_gateway(early, self.light(True) + self.std(False))[0], SIDE)
        for why, values, runners in (
                ("no idle gateway runner", early, self.light(True, True)),
                ("runners unread", early, None),
                ("a re-run", {**early, "GITHUB_RUN_ATTEMPT": "2"}, self.light(False)),
                ("no gateway variable", {**early, "GATEWAY_LABEL": ""}, self.light(False))):
            with self.subTest(why=why):
                self.assertEqual(placement.app_compile_gateway(values, runners)[0], "")
        self.assertEqual(self.run_main(self.light(True, True), **early), {"gateway_runner": "", "gateway_attempt": ""})

    def test_a_rerun_lists_no_fleet_job(self):
        self.assertEqual(placement.fleet_gateway(self.fleet_placed("fast-tier"), {}, self.light(False, False), "")
                         .fleet_jobs, ())


class FastTierHandback(unittest.TestCase):
    """The fast tier's queued hand-back (cmux-next.yml's fast-tier-handback-placement, cmux#38627): a fleet step
    still queued after the client's wait hands the tier back, and it is placed again then, from a fresh
    reading: its own idle label, an idle owned side runner, Blacksmith 6 vCPU unless that is excluded, else
    the owned route. #38627's review: an unconditional Blacksmith 6 vCPU queued on a label under a declared
    outage, with no verdict and its timeout not yet started."""

    SMALL = "blacksmith-6vcpu-macos-26"
    NOW = __import__("datetime").datetime(2026, 11, 8, 15, 0, tzinfo=__import__("datetime").timezone.utc)

    def seen(self, outage: bool = False):
        shot = {"generated_at": "2026-11-08T14:58:00Z",
                "pools": {self.SMALL: {"queued": 3 if outage else 0, "running": 0, "oldest_queued_minutes": 0}}}
        if outage:
            shot["bs_health"] = {"label_outages": [{"pool": self.SMALL, "queued": 3, "last_start_s": 3600}]}
        return placement.cascade.seen(shot, self.NOW)

    def place(self, runners, outage: bool = False, read: bool = True, **values: str) -> tuple[str, str]:
        live, waiting = ({self.SMALL: 0}, {self.SMALL: 3 if outage else 0}) if read else (None, None)
        return placement.handback({"SIDE_LABEL": SIDE, "FAST_LABEL": FAST, **values}, runners, live, waiting,
                                  self.seen(outage) if read else None)

    def test_an_idle_owned_mac_wins_over_blacksmith(self):
        self.assertEqual(self.place([runner("mini-f-glaeda-1", labels=(FAST,)), runner("mini-a-glaeda-1")])[0], FAST)
        self.assertEqual(self.place([runner("mini-f-glaeda-1", busy=True, labels=(FAST,)),
                                     runner("mini-a-glaeda-1")])[0], SIDE)

    def test_no_idle_mini_takes_blacksmith_while_it_is_live(self):
        busy = [runner("mini-a-glaeda-1", busy=True), runner("mini-b-glaeda-1", busy=True)]
        self.assertEqual(self.place(busy)[0], self.SMALL)
        # Unread runners vouch for no idle mini; an unread Blacksmith reading excludes nothing.
        self.assertEqual(self.place(None)[0], self.SMALL)
        self.assertEqual(self.place(busy, read=False)[0], self.SMALL)

    def test_the_hand_back_keeps_the_owned_route_while_blacksmith_is_off(self):
        # With vars.CI_BLACKSMITH_MACOS off no runner serves 6 vCPU, so a fast tier the fleet handed back
        # (verdict `queued`) waits on the owned route there, never on a Blacksmith label with no runner.
        busy = [runner("mini-a-glaeda-1", busy=True), runner("mini-b-glaeda-1", busy=True)]
        for switch in ("", "off", "pr-rescue"):
            with self.subTest(switch=switch):
                label, why = self.place(busy, CI_BLACKSMITH_MACOS=switch)
                self.assertEqual(label, SIDE, why)
                self.assertIn("off", why)
        self.assertEqual(self.place(busy, CI_BLACKSMITH_MACOS="on")[0], self.SMALL)
        # An idle owned Mac still wins.
        self.assertEqual(self.place([runner("mini-a-glaeda-1")], CI_BLACKSMITH_MACOS="")[0], SIDE)

    def test_an_excluded_blacksmith_keeps_the_owned_route(self):
        busy = [runner("mini-a-glaeda-1", busy=True), runner("mini-b-glaeda-1", busy=True)]
        label, why = self.place(busy, outage=True)
        self.assertEqual(label, SIDE)
        self.assertIn("declared outage", why)
        # Runners unread too: the side label itself, never the excluded Blacksmith.
        self.assertEqual(self.place(None, outage=True)[0], SIDE)
        # No owned side label to wait on (unset, or not an owned label): Blacksmith 6 vCPU, as before.
        self.assertEqual(self.place(busy, outage=True, SIDE_LABEL="")[0], self.SMALL)
        self.assertEqual(self.place(None, outage=True, SIDE_LABEL=self.SMALL)[0], self.SMALL)

    def test_a_full_blacksmith_keeps_the_owned_route(self):
        # #38646's review: the pool snapshot macos-placement reads carries only queued and running counts (no
        # cap, capacity or bs_health), so label_full_or_dead() never calls 6 vCPU full there, and the hand-back
        # queued behind a full pool. A full label or pool (no slot free now) keeps the owned route.
        busy = [runner("mini-a-glaeda-1", busy=True), runner("mini-b-glaeda-1", busy=True)]
        shot = {"generated_at": "2026-11-08T14:58:00Z",
                "pools": {self.SMALL: {"queued": 0, "running": 10, "oldest_queued_minutes": 0}}}
        seen = placement.cascade.seen(shot, self.NOW)
        capacity = placement.cascade.CAPACITY[self.SMALL]
        values = {"SIDE_LABEL": SIDE, "FAST_LABEL": FAST}
        for live, waiting, expected in (
                ({self.SMALL: capacity}, {self.SMALL: 0}, SIDE),           # every slot running
                ({self.SMALL: capacity - 1}, {self.SMALL: 1}, SIDE),       # the last slot already promised
                # The shared 60 vCPU pool full on 12 vCPU: no 6 vCPU slot either.
                ({self.SMALL: 0, "blacksmith-12vcpu-macos-26": 5}, {self.SMALL: 0}, SIDE),
                ({self.SMALL: capacity - 1}, {self.SMALL: 0}, self.SMALL)):  # one slot free
            with self.subTest(live=live, waiting=waiting):
                label, why = placement.handback(values, busy, live, waiting, seen)
                self.assertEqual(label, expected, why)
                if expected == SIDE:
                    self.assertIn("full", why)

    def test_main_writes_the_runner(self):
        busy = [runner("mini-a-glaeda-1", busy=True)]
        for outage, expected in ((False, self.SMALL), (True, SIDE)):
            with self.subTest(outage=outage), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                values = {"PLACEMENT": "handback", "SIDE_LABEL": SIDE, "GITHUB_OUTPUT": str(output),
                          "ROUTE_TOKEN": "t", "GITHUB_REPOSITORY": "manaflow-ai/cmux"}
                read = ({self.SMALL: 0}, {self.SMALL: 3 if outage else 0}, self.seen(outage))
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read", return_value=read), \
                        contextlib.redirect_stdout(io.StringIO()):
                    github.return_value.runners.return_value = busy
                    placement.main(values)
                self.assertEqual(output.read_text(), f"runner={expected}\n")


class SpillToCompatiblePool(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(placement, "scripts/ci/side_lane_placement.py is missing")

    def test_the_starved_light_snapshot_spills_to_the_idle_std_side_runners(self):
        fleet = json.loads(SNAPSHOT.read_text())
        runners = fleet["runners"]
        self.assertEqual(fleet["pools"][LIGHT_SIDE]["queued"], 133)
        self.assertEqual(placement.route_label(LIGHT_SIDE, runners), SIDE)
        self.assertEqual(placement._online(LIGHT_SIDE, runners), 3)
        self.assertEqual(placement.pool.live_owned_free(runners, [LIGHT_SIDE, SIDE]), {LIGHT_SIDE: 0, SIDE: 51})
        owned, _, why = placement.decide(env(SIDE_LABEL=LIGHT_SIDE), runners)
        self.assertEqual(owned, JOBS)
        self.assertIn(SIDE, why)
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            output = Path(tmp) / "out"
            fake = mock.Mock()
            fake.runners.return_value = runners
            with mock.patch.object(placement.pool, "GitHub", return_value=fake), \
                    mock.patch.object(placement.cascade, "read", return_value=(None, None, None)):
                placement.main(env(SIDE_LABEL=LIGHT_SIDE, ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux",
                                   GITHUB_OUTPUT=str(output)))
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
        self.assertEqual(lines["runner"], SIDE)

    def test_the_own_class_keeps_its_jobs_while_it_has_as_much_room(self):
        light = [runner(f"light-{host}-glaeda-1", labels=(LIGHT, LIGHT_SIDE)) for host in "ab"]
        std = [runner("mini-a-glaeda-3"), runner("mini-b-glaeda-3", busy=True)]
        self.assertEqual(placement.route_label(LIGHT_SIDE, light + std), LIGHT_SIDE)
        # All busy everywhere: the larger online pool drains the queue faster.
        busy = [{**item, "busy": True} for item in light + std + [runner("mini-c-glaeda-3")]]
        self.assertEqual(placement.route_label(LIGHT_SIDE, busy), SIDE)
        # Light offline and std offline: the owned pool label, as before.
        self.assertEqual(placement.route_label(LIGHT_SIDE, [runner("light-a-glaeda", labels=(LIGHT,))]), LIGHT)

    def test_the_own_class_keeps_the_run_while_its_idle_runners_cover_every_job(self):
        light = [runner(f"light-{host}-glaeda-1", labels=(LIGHT, LIGHT_SIDE)) for host in "abc"]
        std = [runner(f"mini-{host}-glaeda-3") for host in "abcdefgh"]
        self.assertEqual(placement.side_route(LIGHT_SIDE, light + std, want=3), LIGHT_SIDE)
        self.assertEqual(placement.side_route(LIGHT_SIDE, light + std, want=4), SIDE)
        owned, _, why = placement.decide(env(SIDE_LABEL=LIGHT_SIDE, JOBS="a b c"), light + std)
        self.assertEqual(owned, ("a", "b", "c"))
        self.assertIn(LIGHT_SIDE, why)

    def test_a_std_job_never_takes_a_light_runner(self):
        light = [runner(f"light-{host}-glaeda-1", labels=(LIGHT, LIGHT_SIDE)) for host in "abcd"]
        std = [runner("mini-a-glaeda-3", busy=True)]
        self.assertEqual(placement.compatible_labels(SIDE), (SIDE,))
        self.assertEqual(placement.route_label(SIDE, light + std), SIDE)
        self.assertEqual(placement.decide(env(), light + std)[0], ())

    def test_compatibility_changes_only_the_class(self):
        # Role, trust and fleet namespace never mix: only the class token widens.
        cases = {
            LIGHT_SIDE: (LIGHT_SIDE, SIDE),
            "glaeda-aws-side-light-xcode-26.6": ("glaeda-aws-side-light-xcode-26.6", "glaeda-aws-side-std-xcode-26.6"),
            # Trusted and promote pools are not ordinary owned pools: they never widen.
            "glaeda-trusted-light-xcode-26.6": ("glaeda-trusted-light-xcode-26.6",),
            "glaeda-promote-side-trusted-std-xcode-26.6": ("glaeda-promote-side-trusted-std-xcode-26.6",),
            "glaeda-root-light-xcode-26.6": ("glaeda-root-light-xcode-26.6", "glaeda-root-std-xcode-26.6"),
            SIDE: (SIDE,),
            FALLBACK: (FALLBACK,),
            "": (),
        }
        for label, expected in cases.items():
            self.assertEqual(placement.compatible_labels(label), expected, label)
            for wider in expected[1:]:
                self.assertEqual(placement.pool._role_name(wider), placement.pool._role_name(label), wider)
                self.assertEqual(wider.replace("-std-", "-light-"), label, wider)

    def test_the_classes_are_the_pickers_classes_and_the_fleet_labels_classes(self):
        # One class list: every class an owned label names (OWNED_LABEL, the label manifest the fleet
        # registers) that the picker routes is in RUN_CLASSES, and the snapshot's live pools use no other.
        fleet = json.loads(SNAPSHOT.read_text())
        classes = {placement.pool.owned_class(label) for label in fleet["pools"] if placement.pool.persistent(label)}
        self.assertEqual(classes, set(placement.pool.RUN_CLASSES))
        self.assertEqual(placement.pool.RUN_CLASSES[-1], placement.pool.LIGHT_CLASS)

    def test_a_side_route_is_only_a_side_label(self):
        root = [runner("mini-a-glaeda", labels=(STD, "glaeda-root-std-xcode-26.6"))]
        self.assertEqual(placement.side_route(LIGHT_SIDE, root), "")
        self.assertEqual(placement.side_route(LIGHT, [runner("mini-a-glaeda-3")]), "")
        self.assertEqual(placement.side_route(LIGHT_SIDE, None), "")


class CmuxNextWiring(unittest.TestCase):
    PLACEMENT = "macos-placement"

    def workflow(self) -> dict:
        return yaml.safe_load((WORKFLOWS / "cmux-next.yml").read_text(encoding="utf-8"))

    def context(self, attempt: str = "1", fallback_jobs: str | None = "", runner: str = "",
                fork: bool = False,
                triggering_actor: str = "teamleaderleo") -> dict:
        context = github_context("pull_request", ref="refs/pull/1/merge", CI_PR_POOL_OWNED="1",
                                 CI_SIDE_LANE_RUNNER=SIDE)
        context["vars"].pop("MACOS_RUNNER_PR")
        head = "someone/cmux" if fork else "manaflow-ai/cmux"
        # PR Mac jobs run only with the full-ci label (the batch integration PR).
        context["github"].update(repository="manaflow-ai/cmux", run_attempt=attempt,
                                 triggering_actor=triggering_actor,
                                 event={"pull_request": {"head": {"repo": {"full_name": head}},
                                                         "labels": [{"name": "full-ci"}]}})
        outputs = {} if fallback_jobs is None else {"fallback_jobs": fallback_jobs, "runner": runner,
                                                    "gui_runner": GUI if runner else "",
                                                    "session_runner": GUI if runner else "",
                                                    "placed_attempt": placed_in(attempt, triggering_actor)}
        # path_route (#17164) gates every Mac job; these cases are native changes.
        context["needs"] = {"path_route": {"outputs": {"native": "true", "macos": "true", "scheme": "true",
                                                            "swift": "true", "swift_canary": "true", "daemon": "true", "generated": "true",
                                                            "tree_state": "ready",
                                                            # The PR's live labels (#57329), as path_route exports them.
                                                            "labels": ",full-ci,",
                                                            # The generated-files job runs here, for its own label.
                                                            "generated_host": "generated-files"}},
                            "push-head-preflight": {"outputs": {"current": "true"}},
                            "release-compile-fast": {"result": "skipped", "outputs": {"verdict": ""}},
                            # The GUI jobs wait for the shared web bundles (#21189).
                            "web-bundles": {"result": "success"},
                            # PR Mac jobs wait for the Linux cargo fast tier to be not red.
                            "fast-tier-cargo": {"result": "success"},
                            self.PLACEMENT: {"outputs": outputs}}
        return context

    def push_context(self, *args, **kwargs) -> dict:
        """A push keeps the historical GUI/session routing; PRs use the generic picker route."""
        context = self.context(*args, **kwargs)
        context["github"]["event_name"] = "push"
        context["github"]["ref"] = "refs/heads/topic"
        return context

    def test_every_mac_job_reads_the_placement(self):
        jobs = self.workflow()["jobs"]
        placement_job = jobs[self.PLACEMENT]
        place = next(step for step in placement_job["steps"] if step.get("id") == "place")
        self.assertIn("python3 scripts/ci/side_lane_placement.py", place["run"])
        placed = tuple(place["env"]["JOBS"].split())
        self.assertEqual(set(placed), set(PLACED_JOBS))
        for name in placed:
            job = jobs[name]
            with self.subTest(job=name):
                self.assertIn(self.PLACEMENT, job["needs"] if isinstance(job["needs"], list) else [job["needs"]])
                # A failed placement job must not skip the Mac jobs: they keep today's route.
                self.assertIn("!cancelled() && ", job["if"])
                self.assertIn("needs.macos-placement.outputs." + ("gui_runner" if name in GUI_JOBS else "runner"),
                              runs_on_route(job, name))
                if name not in JOBS:
                    # The fast tier picks its mini-only steps by runner.name and keeps no label copy.
                    self.assertNotIn("CMUX_NEXT_RUNNER", job_env(job))
                    continue
                # The job's own copy of its label (mini-only steps) agrees with runs-on.
                if name != "release-compile":
                    self.assertEqual(job_env(job)["CMUX_NEXT_RUNNER"], label_copy(runs_on_route(job, name)))

    def test_a_stack_blocker_pull_request_runs_its_mac_jobs_on_the_nightly_slot(self):
        """STACK_SLOT (cmux#45498, 2026-11-17): a labelled same-repository PR's Mac jobs take the nightly slot, a label
        no other PR job asks for, instead of queueing behind the side label's backlog. The placement's real output,
        with an idle std side runner and free Blacksmith slots, is fed into each job's runs-on."""
        slot = "mac-nightly"  # #61222 (RFD 0185)
        place = next(step for step in self.workflow()["jobs"][self.PLACEMENT]["steps"] if step.get("id") == "place")
        expression = place["env"]["STACK_SLOT"]
        label = [{"name": "stack-blocker"}]
        for name, labels, fork, attempt, event_name, want in (
                ("labelled", label, False, "1", "pull_request", slot),
                ("no label", [{"name": "full-ci"}], False, "1", "pull_request", ""),
                ("a fork", label, True, "1", "pull_request", ""),
                ("a rescue re-run", label, False, "2", "pull_request", ""),
                ("a push", label, False, "1", "push", "")):
            with self.subTest(name):
                context = self.context(attempt=attempt, fork=fork)
                context["github"]["event"]["pull_request"]["labels"] = labels
                context["needs"]["path_route"]["outputs"]["labels"] = "," + ",".join(l["name"] for l in labels) + ","
                context["github"]["event_name"] = event_name
                self.assertEqual(evaluate(expression, context), want)
        idle = [runner("mini-a-glaeda-3"), runner("mini-a-glaeda-4", labels=(STD, SIDE, GUI))]
        free = {placement.cascade.LARGE: 4, placement.cascade.SMALL: 4}
        for stack in (slot, ""):
            with self.subTest(stack=stack), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read", return_value=(free, dict(free), None)), \
                        contextlib.redirect_stdout(io.StringIO()):
                    github.return_value.runners.return_value = idle
                    placement.main(env(ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_OUTPUT=str(output),
                                       STACK_SLOT=stack, CASCADE_JOBS="swift-test daemon-test generated-files",
                                       CASCADE_RUNS=f" {' '.join(JOBS)} "))
                # GitHub keeps each output's last value
                values = dict(line.split("=", 1) for line in output.read_text().splitlines())
                context = self.context()
                context["github"]["event"]["pull_request"]["labels"] = label
                context["needs"]["path_route"]["outputs"]["labels"] = ",stack-blocker,"
                context["needs"][self.PLACEMENT]["outputs"].update(values, placed_attempt="1")
                routes = {name: evaluate(runs_on_route(self.workflow()["jobs"][name], name), context) for name in JOBS}
                if stack:
                    self.assertEqual(routes, dict.fromkeys(JOBS, slot))
                    for name in JOBS:
                        if name != "release-compile":
                            self.assertEqual(evaluate(job_env(self.workflow()["jobs"][name])["CMUX_NEXT_RUNNER"],
                                                      context), slot, name)
                else:
                    self.assertNotIn(slot, routes.values(), "without the label nothing takes the slot")
        self.assertEqual(placement.stack_slot_outputs({"STACK_SLOT": "glaeda-side-std-xcode-26.6"}), "",
                         "only a nightly slot label")
        self.assertEqual(placement.stack_slot_outputs({"STACK_SLOT": slot, "GITHUB_RUN_ATTEMPT": "2"}), "")

    def test_trusted_attempts_use_the_live_route_until_overflow(self):
        jobs = self.workflow()["jobs"]
        for name in JOBS:
            runs_on = runs_on_route(jobs[name], name)
            with self.subTest(job=name):
                # A live side label remains preferred; no live side label routes to the std pool.
                self.assertEqual(evaluate(runs_on, self.push_context(runner=SIDE)), on(name, SIDE))
                self.assertEqual(evaluate(runs_on, self.push_context(runner=STD)), on(name, STD))
                # Skipped or unreadable placement keeps today's configured route.
                self.assertEqual(evaluate(runs_on, self.push_context(fallback_jobs=None)),
                                 GUI_ROUTE if name in GUI_JOBS else SIDE)
                # A person's re-run carries attempt 1's reading: Blacksmith, never the owned label.
                self.assertEqual(evaluate(runs_on, self.push_context("2")), FALLBACK)
                # The rescue's first re-run overflows (test_the_rescues_first_rerun_overflows_to_blacksmith).
                self.assertEqual(evaluate(runs_on, self.push_context("2", triggering_actor="github-actions[bot]")),
                                 overflow(name))
                self.assertEqual(evaluate(runs_on, self.push_context("3", triggering_actor="teamleaderleo")), FALLBACK)
                # The rescue's third attempt: a free Blacksmith slot, else the owned side label.
                self.assertEqual(evaluate(runs_on, self.push_context("3", triggering_actor="github-actions[bot]")),
                                 overflow(name, placed=False))
                self.assertEqual(evaluate(runs_on, self.push_context("3", fallback_jobs=f" {name} ",
                                                                 triggering_actor="github-actions[bot]")),
                                 overflow(name, placed=False))
                self.assertEqual(evaluate(runs_on, self.context(fork=True)), FORK_MAC)

    def test_same_repo_pr_tests_never_use_a_console_gui_label(self):
        """PR test jobs use the generic picker route; display coverage is advisory on PRs."""
        jobs = self.workflow()["jobs"]
        context = self.context(runner=STD)
        outputs = context["needs"][self.PLACEMENT]["outputs"]
        outputs.update(gui_runner=GUI, session_runner=GUI,
                       owned_jobs=" swift-test daemon-test generated-files ", placed_attempt="1")
        for name in GUI_JOBS:
            with self.subTest(job=name):
                self.assertEqual(evaluate(runs_on_route(jobs[name], name), context), STD)
                self.assertEqual(evaluate(job_env(jobs[name])["CMUX_NEXT_RUNNER"], context), STD)
        # Without a current allocation, wait on the owned side pool, never an unbounded paid label.
        overflow = self.context(runner="")
        overflow["needs"][self.PLACEMENT]["outputs"].update(
            runner="", deferred_runner="", owned_jobs="", gui_runner=GUI, session_runner=GUI,
            gui_overflow=FALLBACK, placed_attempt="1")
        overflow["vars"].update(CI_SIDE_LANE_RUNNER="", MACOS_RUNNER_26="")
        for name in GUI_JOBS:
            self.assertEqual(evaluate(runs_on_route(jobs[name], name), overflow), SIDE_ROUTE, name)

    def test_pr_routes_ignore_missing_stale_or_gui_only_placement(self):
        jobs = self.workflow()["jobs"]
        for name in GUI_JOBS:
            for placed in (None, "0", "1"):
                context = self.context(runner="")
                outputs = context["needs"][self.PLACEMENT]["outputs"]
                outputs.update(placed_attempt=placed or "", gui_runner=GUI, session_runner=GUI,
                               free_gui_runner=GUI, free_session_runner=GUI, gui_overflow="")
                if placed is None:
                    outputs.clear()
                for key in ("runs-on", "CMUX_NEXT_RUNNER"):
                    expression = runs_on_route(jobs[name], name) if key == "runs-on" else job_env(jobs[name])[key]
                    with self.subTest(job=name, placement=placed, key=key):
                        self.assertEqual(evaluate(expression, context), SIDE)
            fork = self.context(runner=STD, fork=True)
            fork["needs"][self.PLACEMENT]["outputs"].update(owned_jobs=f" {name} ")
            self.assertEqual(evaluate(runs_on_route(jobs[name], name), fork), FORK_MAC)
            outside = self.context(runner=STD)
            outside["github"]["repository_owner"] = "outside"
            self.assertEqual(evaluate(runs_on_route(jobs[name], name), outside), "macos-26")

    def test_pr_stale_reruns_never_use_unallocated_blacksmith_variables(self):
        jobs = self.workflow()["jobs"]
        for name in GUI_JOBS:
            for attempt, actor in (("1", "teamleaderleo"), ("2", "cmux-bot[bot]"),
                                   ("3", "cmux-bot[bot]"), ("3", "teamleaderleo")):
                for side in (SIDE, "", "blacksmith-12vcpu-macos-26", GUI):
                    for placed in ("", "0"):
                        context = self.context(attempt, triggering_actor=actor)
                        context["vars"].update(CI_SIDE_LANE_RUNNER=side,
                                               MACOS_RUNNER_26="blacksmith-12vcpu-macos-26")
                        context["needs"][self.PLACEMENT]["outputs"].update(
                            placed_attempt=placed, blacksmith_12_jobs=f" {name} ",
                            owned_jobs=f" {name} ", runner=GUI,
                            retry_runner="blacksmith-12vcpu-macos-26",
                            retry_jobs=f" {name} ",
                            deferred_runner="blacksmith-12vcpu-macos-26")
                        for expression in (runs_on_route(jobs[name], name), job_env(jobs[name])["CMUX_NEXT_RUNNER"]):
                            with self.subTest(job=name, attempt=attempt, actor=actor, side=side, placed=placed):
                                # Attempt 1 with its placement skipped keeps the owned side label; a re-run
                                # carrying another attempt's reading takes the moving Blacksmith label.
                                self.assertEqual(evaluate(expression, context), (side if side == SIDE else SIDE_ROUTE) if attempt == "1" else FALLBACK)
                                for owned in ("", "0"):
                                    context["vars"]["CI_PR_POOL_OWNED"] = owned
                                    self.assertEqual(evaluate(expression, context), FALLBACK)
                                context["vars"]["CI_PR_POOL_OWNED"] = "1"

    def test_pr_tests_take_only_their_allocated_overflow_or_retry_route(self):
        jobs = self.workflow()["jobs"]
        for name in GUI_JOBS:
            for output, expected in (("blacksmith_12_jobs", LARGE_POOL),
                                     ("blacksmith_6_jobs", FALLBACK)):
                context = self.context(runner=STD)
                context["needs"][self.PLACEMENT]["outputs"].update(
                    {output: f" {name} ", "owned_jobs": "", "gui_runner": GUI})
                self.assertEqual(evaluate(runs_on_route(jobs[name], name), context), expected)
                # A reading from another attempt never authorizes paid overflow.
                context["needs"][self.PLACEMENT]["outputs"]["placed_attempt"] = "0"
                self.assertEqual(evaluate(runs_on_route(jobs[name], name), context), SIDE)
            for output, expected in (("retry_runner", FALLBACK), ("deferred_runner", SIDE)):
                retry = self.context("2", triggering_actor="cmux-bot[bot]")
                retry["needs"][self.PLACEMENT]["outputs"].update({output: expected})
                retry["needs"][self.PLACEMENT]["outputs"]["retry_jobs"] = f" {name} "
                self.assertEqual(evaluate(runs_on_route(jobs[name], name), retry), expected)

    def test_missing_gui_label_uses_blacksmith_instead_of_a_dead_gui_queue(self):
        jobs = self.workflow()["jobs"]
        context = self.push_context(runner=STD)
        # With no online gui or session runner, placement writes both empty and names the overflow (main()).
        context["needs"][self.PLACEMENT]["outputs"].update(gui_runner="", session_runner="", gui_overflow=FALLBACK)
        for name in GUI_JOBS:
            self.assertEqual(evaluate(runs_on_route(jobs[name], name), context), FALLBACK, name)

    def test_a_declined_gui_route_and_the_rescues_rerun_take_the_gui_overflow(self):
        jobs = self.workflow()["jobs"]
        bot = "github-actions[bot]"
        for name in GUI_JOBS:
            runs_on = runs_on_route(jobs[name], name)
            with self.subTest(job=name):
                # Attempt 1, gui queue deeper than the pool: placement writes the gui routes empty and the
                # overflow, and no session-lane variable pulls the job back onto an owned queue.
                declined = self.push_context(runner=STD)
                declined["vars"]["CI_SESSION_LANE_RUNNER"] = SESSION
                declined["needs"][self.PLACEMENT]["outputs"].update(gui_runner="", session_runner="",
                                                                    gui_overflow=FALLBACK)
                self.assertEqual(evaluate(runs_on, declined), FALLBACK)
                # The rescue's full re-run as rerun_main() writes it: no runner, the overflow named.
                rerun = self.push_context("2", triggering_actor=bot)
                rerun["needs"][self.PLACEMENT]["outputs"].update(runner="", gui_overflow=FALLBACK)
                self.assertEqual(evaluate(runs_on, rerun), FALLBACK)
                # All carried role readings are stale: a person's attempt 3 takes the safe overflow.
                carried = self.push_context("3", runner=STD)
                carried["needs"][self.PLACEMENT]["outputs"]["gui_overflow"] = FALLBACK
                self.assertEqual(evaluate(runs_on, carried), FALLBACK)
                # A carried session-lane variable cannot send that rerun back to an unverified owned label.
                if name == "generated-files":
                    rerun_lane = self.push_context("2", runner=STD)
                    rerun_lane["vars"]["CI_SESSION_LANE_RUNNER"] = SESSION
                    rerun_lane["needs"][self.PLACEMENT]["outputs"].update(gui_runner="", session_runner="",
                                                                          gui_overflow=FALLBACK, placed_attempt="1")
                    self.assertEqual(evaluate(runs_on, rerun_lane), FALLBACK)
                self.assertEqual(job_env(jobs[name])["CMUX_NEXT_RUNNER"], label_copy(runs_on))

    def test_a_human_rerun_never_takes_a_role_from_an_earlier_placement_attempt(self):
        jobs = self.workflow()["jobs"]
        for attempt in ("2", "3", "9"):
            for missing in (False, True):
                with self.subTest(attempt=attempt, missing=missing):
                    context = self.push_context(attempt, runner=STD)
                    context["vars"].update(CI_SESSION_LABEL="1", CI_SESSION_LANE_RUNNER=SESSION)
                    outputs = context["needs"][self.PLACEMENT]["outputs"]
                    outputs.update(placed_attempt="1", gui_runner=GUI, session_runner=SESSION,
                                   free_gui_runner=GUI, free_session_runner=SESSION, session_lane_runner=SESSION)
                    if missing:
                        outputs.clear()
                    for name in GUI_JOBS:
                        self.assertEqual(evaluate(runs_on_route(jobs[name], name), context), FALLBACK, name)
                        self.assertEqual(evaluate(job_env(jobs[name])["CMUX_NEXT_RUNNER"], context), FALLBACK, name)
        # A rerun with a placement that actually ran in this attempt can still take an owned role.
        fresh = self.push_context("2", runner=STD)
        fresh["needs"][self.PLACEMENT]["outputs"].update(placed_attempt="2", session_runner=SESSION)
        for name in GUI_JOBS:
            self.assertEqual(evaluate(runs_on_route(jobs[name], name), fresh), SESSION if name in SESSION_JOBS else GUI)

    def test_a_carried_free_role_label_is_not_read_on_a_later_attempt(self):
        # Review of #27201 at 175560bc: attempt 1's "free" reading may be busy or offline by a person's re-run.
        jobs = self.workflow()["jobs"]
        for name in ("generated-files",):
            rerun = self.push_context("2", runner=STD)
            rerun["needs"][self.PLACEMENT]["outputs"].update(free_session_runner=SESSION, free_gui_runner=GUI,
                                                            placed_attempt="1")
            self.assertEqual(evaluate(runs_on_route(jobs[name], name), rerun), FALLBACK)
            fresh = self.push_context(runner=STD)
            fresh["needs"][self.PLACEMENT]["outputs"]["free_session_runner"] = SESSION
            self.assertEqual(evaluate(runs_on_route(jobs[name], name), fresh), SESSION)

    def test_the_session_lane_variable_needs_this_attempts_room(self):
        # Review of #27201 at 175560bc: vars.CI_SESSION_LANE_RUNNER went around the health-checked session route.
        lane = "glaeda-session-light-xcode-26.6"
        runs_on = runs_on_route(self.workflow()["jobs"]["generated-files"], "generated-files")
        deep = self.push_context(runner=STD)
        deep["vars"]["CI_SESSION_LANE_RUNNER"] = lane
        deep["needs"][self.PLACEMENT]["outputs"]["session_lane_runner"] = ""
        self.assertEqual(evaluate(runs_on, deep), on("generated-files", STD))
        roomy = self.push_context(runner=STD)
        roomy["vars"]["CI_SESSION_LANE_RUNNER"] = lane
        roomy["needs"][self.PLACEMENT]["outputs"]["session_lane_runner"] = lane
        self.assertEqual(evaluate(runs_on, roomy), lane)
        # A person's re-run, placed in attempt 1: no fresh reading can vouch for the variable route.
        rerun = self.push_context("2", runner=STD)
        rerun["vars"]["CI_SESSION_LANE_RUNNER"] = lane
        rerun["needs"][self.PLACEMENT]["outputs"].update(session_lane_runner="", placed_attempt="1")
        self.assertEqual(evaluate(runs_on, rerun), FALLBACK)

    def test_bot_retry_uses_a_newly_free_owned_session_runner(self):
        job_spec = self.workflow()["jobs"]["generated-files"]
        context = self.push_context("2", triggering_actor="github-actions[bot]")
        context["needs"][self.PLACEMENT]["outputs"]["free_session_runner"] = SESSION
        self.assertEqual(evaluate(runs_on_route(job_spec, "generated-files"), context), SESSION)

    def test_session_jobs_take_a_live_session_label_and_otherwise_keep_the_gui_label(self):
        jobs = self.workflow()["jobs"]
        bot = "github-actions[bot]"
        for name in JOBS:
            runs_on = runs_on_route(jobs[name], name)
            with self.subTest(job=name):
                # No online session runner (placement wrote the gui label), or a trusted base whose
                # placement predates the output: every job keeps today's label.
                context = self.push_context(runner=STD)
                self.assertEqual(evaluate(runs_on, context), on(name, STD))
                del context["needs"][self.PLACEMENT]["outputs"]["session_runner"]
                self.assertEqual(evaluate(runs_on, context), on(name, STD))
                # A live session label moves only the session jobs.
                live = self.push_context(runner=STD)
                live["needs"][self.PLACEMENT]["outputs"]["session_runner"] = SESSION
                self.assertEqual(evaluate(runs_on, live), SESSION if name in SESSION_JOBS else on(name, STD))
                # The rescue's attempt 3 still drops the placement's label (a carried reading here).
                live["github"].update(run_attempt="3", triggering_actor=bot)
                self.assertEqual(evaluate(runs_on, live), overflow(name, placed=False))
                # No fresh placement on a person's rerun: static role labels cannot vouch for live room.
                rerun = self.push_context("2")
                rerun["needs"][self.PLACEMENT] = {"outputs": {}}
                self.assertEqual(evaluate(runs_on, rerun), FALLBACK)
                rerun["vars"]["CI_SESSION_LABEL"] = "1"
                self.assertEqual(evaluate(runs_on, rerun), FALLBACK)
                if name != "release-compile":
                    self.assertEqual(job_env(jobs[name])["CMUX_NEXT_RUNNER"], label_copy(runs_on))

    def test_a_bot_attempt_3_leaves_the_placement_label_for_blacksmith(self):
        # A rescue attempt 3 must drop the stale placement output and use the
        # hosted fallback; later bot attempts remain hosted as well.
        jobs = self.workflow()["jobs"]
        bot = "github-actions[bot]"
        for name in JOBS:
            runs_on = runs_on_route(jobs[name], name)
            with self.subTest(job=name):
                self.assertEqual(evaluate(runs_on, self.push_context("3", runner=STD, triggering_actor=bot)),
                                 overflow(name, placed=False))
                # A bot attempt 4+ follows a refusal on attempt 3 (owned_pool_rescue
                # REFUSAL_RESCUE_ATTEMPT): it leaves the fleet, which may have lost that runner.
                self.assertEqual(evaluate(runs_on, self.push_context("4", runner=STD, triggering_actor=bot)), FALLBACK)
                self.assertEqual(evaluate(runs_on, self.push_context("5", runner=SIDE, triggering_actor=bot)), FALLBACK)
                for attempt in ("4", "5"):
                    unplaced = self.push_context(attempt, triggering_actor=bot)
                    unplaced["needs"] = {}
                    self.assertFalse(str(evaluate(runs_on, unplaced)).startswith("glaeda-"), (name, attempt))
                # The placement never runs on attempt 3, so a retry label there was read in an earlier
                # attempt (a re-run of failed jobs carries it): stale, so the owned fallback, never it
                # (run 40398277457, 2026-10-26: a 39-minute-old slot, then 55 minutes with no runner).
                stale = self.push_context("3", runner=STD, triggering_actor=bot)
                stale["needs"][self.PLACEMENT]["outputs"]["retry_runner"] = FALLBACK
                stale["needs"][self.PLACEMENT]["outputs"]["retry_jobs"] = f" {name} "
                self.assertEqual(evaluate(runs_on, stale), overflow(name, placed=False))
                # A person's rerun needs a fresh placement, just like a bot's rerun: without one, Blacksmith.
                self.assertEqual(evaluate(runs_on, self.push_context("4", runner=STD)), FALLBACK)

    def test_a_cmux_bot_rerun_routes_like_the_github_actions_bot(self):
        """The rescue re-runs with the cmux-bot App's token, so its re-runs' triggering actor is
        cmux-bot[bot]. Counted as a person's, every one went back to the side label: DEV daily run
        40444295785 took 10 attempts, each refused by another mini, and never reached Blacksmith."""
        jobs = self.workflow()["jobs"]
        github_actions, cmux_bot = RESCUE_BOTS
        for name in PLACED_JOBS:
            job = jobs[name]
            labels = {"runs-on": runs_on_route(job, name)}
            if "CMUX_NEXT_RUNNER" in job_env(job):
                labels["CMUX_NEXT_RUNNER"] = job_env(job)["CMUX_NEXT_RUNNER"]
            for key, expression in labels.items():
                for attempt in ("2", "3", "4", "5"):
                    for runner, retry in ((STD, ""), (STD, FALLBACK), (SIDE, FALLBACK)):
                        with self.subTest(job=name, key=key, attempt=attempt, runner=runner, retry=retry):
                            routed = []
                            for actor in RESCUE_BOTS:
                                context = self.push_context(attempt, runner=runner, triggering_actor=actor)
                                context["needs"][self.PLACEMENT]["outputs"]["retry_runner"] = retry
                                routed.append(evaluate(expression, context))
                            self.assertEqual(routed[1], routed[0], (github_actions, cmux_bot))
                if key != "runs-on" or name not in JOBS:
                    continue
                # Without a fresh role placement a person's rerun also leaves the GUI/session queue.
                self.assertEqual(evaluate(expression, self.push_context("4", runner=STD, triggering_actor=cmux_bot)),
                                 FALLBACK, (name, key))
                # A person's re-run carries attempt 1's reading too, so it leaves the owned queue as well.
                self.assertEqual(evaluate(expression, self.push_context("4", runner=STD)), FALLBACK, (name, key))

    def test_the_rescues_first_rerun_overflows_to_blacksmith(self):
        """claude-sr2, 2026-10-21: the bot's first re-run (attempt 2) may go to Blacksmith macOS as
        overflow capacity. It used to queue on the minis again, so under saturation a pull request lost a
        second rescue window (about 10 minutes) and its running jobs before attempt 3 overflowed."""
        jobs = self.workflow()["jobs"]
        bot = "github-actions[bot]"
        for name in PLACED_JOBS:
            job = jobs[name]
            labels = {"runs-on": runs_on_route(job, name)}
            if "CMUX_NEXT_RUNNER" in job_env(job):
                labels["CMUX_NEXT_RUNNER"] = job_env(job)["CMUX_NEXT_RUNNER"]
            for key, expression in labels.items():
                with self.subTest(job=name, key=key):
                    # Minis first when placement is current; human reruns cannot reuse a stale role reading.
                    self.assertEqual(evaluate(expression, self.push_context(runner=STD)),
                                     SIDE if name == "fast-tier" else on(name, STD))
                    self.assertEqual(evaluate(expression, self.push_context("2", runner=STD)), FALLBACK)
                    # The rescue's attempt 2 takes the free Blacksmith slot the placement found. A GUI job's
                    # placement (rerun_main()) found no idle GUI or session runner: it names only the overflow.
                    free = self.push_context("2", runner=STD, triggering_actor=bot)
                    free["needs"][self.PLACEMENT]["outputs"]["retry_runner"] = FALLBACK
                    free["needs"][self.PLACEMENT]["outputs"]["retry_jobs"] = f" {name} "
                    if name in GUI_JOBS:
                        free["needs"][self.PLACEMENT]["outputs"].update(gui_runner="", session_runner="",
                                                                        gui_overflow=FALLBACK)
                    self.assertEqual(evaluate(expression, free), FALLBACK)
                    # The fast tier's own fast-lane mini is left the same way.
                    free["needs"][self.PLACEMENT]["outputs"]["fast_runner"] = "glaeda-fast-std-xcode-26.6"
                    self.assertEqual(evaluate(expression, free), FALLBACK)
                    # With no free slot it waits behind the fleet, never in a Blacksmith queue, as attempt 3 does.
                    full = self.push_context("2", runner=STD, triggering_actor=bot)
                    if name in GUI_JOBS:
                        full["needs"][self.PLACEMENT]["outputs"].update(gui_runner="", session_runner="",
                                                                        gui_overflow=FALLBACK)
                    self.assertEqual(evaluate(expression, full), SIDE if name == "fast-tier" else overflow(name))
                    # A dispatch run's attempt 2 overflows the same way.
                    free["github"].update(event_name="workflow_dispatch", ref="refs/heads/topic")
                    self.assertEqual(evaluate(expression, free), FALLBACK)

    def test_the_rescues_rerun_takes_the_owned_gui_runner_or_the_overflow_its_placement_found(self):
        """Run 41123927916 (cmux#28497): both attempts of swift-test ran on 6 vCPU. Attempt 1 because a
        `runner != ''` leg sent every declined GUI job there before gui_overflow was read, the bot's attempt 2
        because its GUI jobs never read gui_runner. The routing order holds on both now: an owned GUI or session
        runner idle now, else the Blacksmith size placement names (12 vCPU while it moves), 6 vCPU last."""
        jobs = self.workflow()["jobs"]
        large = "blacksmith-12vcpu-macos-26"
        for name in GUI_JOBS:
            job = jobs[name]
            for key, expression in (("runs-on", runs_on_route(job, name)), ("CMUX_NEXT_RUNNER", job_env(job)["CMUX_NEXT_RUNNER"])):
                with self.subTest(job=name, key=key):
                    for actor in RESCUE_BOTS:
                        # rerun_main() saw an idle GUI runner (and so a session route) for this attempt.
                        idle = self.push_context("2", triggering_actor=actor)
                        idle["needs"][self.PLACEMENT]["outputs"].update(
                            gui_runner=GUI, session_runner=GUI, free_gui_runner=GUI, free_session_runner=GUI)
                        self.assertEqual(evaluate(expression, idle), GUI, actor)
                        # None idle: the size it named, never 6 vCPU by a fixed leg.
                        busy = self.push_context("2", triggering_actor=actor)
                        busy["needs"][self.PLACEMENT]["outputs"]["gui_overflow"] = large
                        self.assertEqual(evaluate(expression, busy), large, actor)
                    # Attempt 1 with the GUI queue declined (the side route set): the size placement named.
                    declined = self.push_context(runner=STD)
                    declined["needs"][self.PLACEMENT]["outputs"].update(gui_runner="", session_runner="",
                                                                        gui_overflow=large)
                    self.assertEqual(evaluate(expression, declined), large)
                    # The same reading carried into a later attempt is stale: 6 vCPU, the last resort.
                    carried = self.push_context("3", runner=STD)
                    carried["needs"][self.PLACEMENT]["outputs"].update(gui_runner="", gui_overflow=large)
                    self.assertEqual(evaluate(expression, carried), FALLBACK)

    def test_placement_starts_only_where_attempt_1_may_take_the_side_label(self):
        # A fork, another owner, owned pools off or a re-run starts no Linux runner before the Mac jobs.
        jobs = self.workflow()["jobs"]
        # !cancelled(): a same-tree mode run (path routing skipped) still places its tree jobs.
        self.assertTrue(jobs[self.PLACEMENT]["if"].startswith("${{ !cancelled() && "))
        gate = jobs[self.PLACEMENT]["if"].replace("!cancelled() && ", "")
        self.assertTrue(evaluate(gate, self.context()))
        same_tree = self.context()
        same_tree["github"].update(event_name="workflow_dispatch", ref="refs/heads/feat-cmux-next")
        same_tree["inputs"] = {"same_tree_sha": "a" * 40, "same_tree_state": "ready"}
        same_tree["needs"] = {}
        self.assertTrue(evaluate(gate, same_tree))
        same_tree["inputs"]["same_tree_state"] = "failed"
        self.assertFalse(evaluate(gate, same_tree))
        push = self.context()
        push["github"].update(event_name="push", ref="refs/heads/feat-cmux-next")
        self.assertTrue(evaluate(gate, push))
        # A dispatch on a working branch runs every tier, so its Mac jobs are placed too (#22303).
        dispatch_on_a_branch = self.context()
        dispatch_on_a_branch["github"].update(event_name="workflow_dispatch", ref="refs/heads/issue-22303-next-pr-ci")
        dispatch_on_a_branch["inputs"] = {"same_tree_sha": ""}
        self.assertTrue(evaluate(gate, dispatch_on_a_branch))
        other_owner = self.context()
        other_owner["github"]["repository_owner"] = "someone"
        owned_off = self.context()
        owned_off["vars"]["CI_PR_POOL_OWNED"] = "0"
        no_mac_work = self.context()
        no_mac_work["needs"]["path_route"]["outputs"].update(native="false", macos="false")
        for why, context in {"fork": self.context(fork=True), "attempt 2": self.context("2"),
                             "attempt 3": self.context("3"), "another owner": other_owner,
                             "owned pools off": owned_off,
                             "no Mac work on the path route": no_mac_work}.items():
            self.assertFalse(evaluate(gate, context), why)
        # Fork/owner clauses and the owned-pool switch stay ahead of the safe fallback.
        # Disabled pools cannot take jobs because placement and rescue are disabled too.
        for name in JOBS:
            runs_on = runs_on_route(jobs[name], name)
            # A bot attempt 3 with no free Blacksmith slot (or, for a GUI job, no placement result)
            # does wait on an owned label, unwatched: the rescue's watch ends at attempt 2.
            for why, context in {"fork": self.context(fork=True),
                                 "another owner": other_owner, "owned pools off": owned_off}.items():
                context["needs"] = {}  # the skipped placement has no outputs
                self.assertFalse(str(evaluate(runs_on, context)).startswith("glaeda-"), (name, why))
            # A skipped placement leaves the Mac jobs running (!cancelled()) and its empty output keeps the label.
            gate = jobs[name]["if"].replace("always() && ", "").replace("!cancelled() && ", "")
            # A pull request's Swift canary is pr-pipeline.yml's `mac` job (note-556): it runs here off the PR only.
            # #72420: a pull request no longer compiles the Mac Release on our machines; a feat-cmux-next push still does.
            self.assertEqual(evaluate(gate, self.context()), name not in ("swift-canary", "release-compile"), name)
            # A PR with no placement output takes the static owned side fallback;
            # display/session labels are only considered for non-PR pushes.
            self.assertEqual(evaluate(runs_on, dict(self.context(), needs={})), SIDE)

    def test_the_watch_marker_follows_the_placement(self):
        steps = self.workflow()["jobs"][self.PLACEMENT]["steps"]
        names = [step.get("name") for step in steps]
        mark = next(step for step in steps if step.get("id") == "marker")
        # The marker comes after the placement and skips a run with every job on the fallback.
        self.assertLess(names.index(next(step["name"] for step in steps if step.get("id") == "place")),
                        names.index(mark["name"]))
        self.assertNotIn("steps.place.outputs.watch", mark["if"])
        upload = next(step for step in steps if step.get("uses", "").startswith("actions/upload-artifact"))
        # With no free overflow slot a bot re-run rejoins the same side label (retry_runner is
        # empty), so the sweeper on main watches it for refusals only and leaves a long queue
        # alone (run 39615562861 was cancelled and re-queued twice, 2026-10-21).
        name = upload["with"]["name"]
        for free, marker in (("blacksmith-6vcpu-macos-26", "owned-pool-watch"), ("", "owned-pool-watch-refusals"),
                             (None, "owned-pool-watch-refusals")):
            outputs = {} if free is None else {"free_retry_runner": free}
            self.assertEqual(evaluate(name, {"steps": {"place": {"outputs": outputs}}}), marker, free)
        checks = self.workflow()["jobs"]["checks"]["steps"]
        self.assertFalse(any(step.get("with", {}).get("name") == "owned-pool-watch" for step in checks))


    def push(self, run_id: str, event_name: str = "push") -> dict:
        context = self.context()
        context["github"].update(event_name=event_name, ref="refs/heads/feat-cmux-next", run_id=run_id, event={})
        return context

    @staticmethod
    def group(text: str, context: dict) -> str:
        """A concurrency group as Actions renders it: every `${{ }}` span evaluated and joined with the text around
        it. Since #62221 the groups end in a second span (a ready_for_review run's own `-ready-<run>` suffix)."""
        out, last = [], 0
        for start, end in _spans(text):
            value = evaluate(text[start + 3:end - 2], context)
            out += [text[last:start], "" if value is None else str(value)]
            last = end
        return "".join(out + [text[last:]])

    def test_a_newer_push_replaces_only_a_pending_mac_job(self):
        # 2026-10-07 00:20Z to 01:05Z: pushes about once a minute, and in none of 12
        # tip runs did "cmux-next swift test" complete. The owned-pool rescue cancelled
        # each push run whose Mac jobs waited 30 s for a mini while a newer push run
        # existed, so the newest run was always the next one cancelled. Each Mac job of
        # a push now holds one group per branch: one runs, one waits, and a newer push
        # replaces only the waiting job (cancel-in-progress false). Pull request and
        # dispatch runs keep a group per run.
        jobs = self.workflow()["jobs"]
        push_groups = {}
        for name in JOBS:
            with self.subTest(job=name):
                concurrency = jobs[name].get("concurrency")
                self.assertIsInstance(concurrency, dict, f"{name} has no job-level concurrency")
                # A push never cancels a running Mac job; a newer PR head may.
                cancel = concurrency["cancel-in-progress"]
                self.assertFalse(evaluate(cancel, self.push("101")) if isinstance(cancel, str) else cancel)
                group = concurrency["group"]
                first, second = self.group(group, self.push("101")), self.group(group, self.push("102"))
                if name == "release-compile":
                    # A started Release compile is never evicted: its group is
                    # per run, while superseded push jobs skip before queueing.
                    self.assertNotEqual(first, second)
                else:
                    self.assertEqual(first, second)
                push_groups[name] = first
                # Dispatch runs keep a group per run. Pull request runs are kept
                # apart per run or, for jobs that coalesce stale heads, per pull
                # request; either way two pull requests never share a group.
                one, other = (self.group(group, self.push(run_id, "workflow_dispatch")) for run_id in ("101", "102"))
                self.assertNotEqual(one, other, "workflow_dispatch")
                if name != "release-compile":
                    self.assertNotEqual(one, first, "workflow_dispatch")
                pulls = []
                for run_id, number in (("101", 1), ("102", 2)):
                    context = self.push(run_id, "pull_request")
                    context["github"]["event"] = {"pull_request": {"number": number}}
                    pulls.append(self.group(group, context))
                self.assertNotEqual(pulls[0], pulls[1], "pull_request")
                if name != "release-compile":
                    self.assertNotEqual(pulls[0], first, "pull_request")
        self.assertEqual(len(set(push_groups.values())), len(JOBS))

    def test_push_runs_upload_no_rescue_watch_marker(self):
        # The rescue sweeper adopts a run by its owned-pool-watch marker and cancels a
        # push run with a newer push run behind it, even while its swift test runs.
        # The per-branch job groups above bound the push queue instead.
        steps = self.workflow()["jobs"][self.PLACEMENT]["steps"]
        mark = next(step for step in steps if step.get("id") == "marker")

        def marked(context: dict) -> bool:
            context["env"]["CMUX_NEXT_SIDE_ROUTE"] = SIDE
            context["steps"] = {"place": {"outputs": {"watch": "true"}}}
            return bool(evaluate(mark["if"], context))

        self.assertTrue(marked(self.context()))
        self.assertTrue(marked(self.push("101", "workflow_dispatch")))
        self.assertFalse(marked(self.push("101")))


class FeedReplyFullText(unittest.TestCase):
    """The feed workflow's package tests need no secrets, so they take cmux-mac, the one own-branch Mac label
    (docs/design/ci-v2.md, "Blacksmith is a switch, not a route"), instead of always queuing on Blacksmith."""

    def runs_on(self, job: str) -> str:
        workflow = yaml.safe_load((WORKFLOWS / "test-feed-reply-providers.yml").read_text(encoding="utf-8"))
        return runs_on_route(workflow["jobs"][job], job)

    def context(self, attempt: str = "1", owned: str = "1", owner: str = "manaflow-ai", overflow: str = "") -> dict:
        context = github_context("workflow_dispatch", CI_PR_POOL_OWNED=owned, CI_SIDE_LANE_RUNNER=SIDE,
                                 CI_OVERFLOW_MAC=overflow)
        context["vars"].pop("MACOS_RUNNER_PR")
        context["github"].update(run_attempt=attempt, repository_owner=owner)
        return context

    def test_full_text_takes_cmux_mac_behind_the_overflow_switch(self):
        runs_on = self.runs_on("full-text")
        for attempt in ("1", "2"):
            for owned in ("1", "0"):
                self.assertEqual(evaluate(runs_on, self.context(attempt=attempt, owned=owned)), CMUX_MAC)
        self.assertEqual(evaluate(runs_on, self.context(overflow=FALLBACK)), FALLBACK)
        # Another owner keeps a hosted runner.
        self.assertEqual(evaluate(runs_on, self.context(owner="someone")), "macos-26")

    def test_verify_stays_hosted(self):
        # verify waits up to 30 min on another run and drives a GUI app; #68244 moved it off Blacksmith
        # onto the owned Mac label.
        self.assertEqual(evaluate(self.runs_on("verify"), self.context()), CMUX_MAC)


class SmallMacChecks(unittest.TestCase):
    """Host-only checks use the shared Mac pool on same-repository runs and an ephemeral Mac on forks."""

    # RFD 0165: the pipeline's host-only Mac leg ignores the Blacksmith overflow switch.
    JOBS = (("cmux-next-shell-integration.yml", "zsh-head-watch", FALLBACK),
            ("pr-pipeline.yml", "ios-macos", CMUX_MAC))

    def context(self, event: str = "pull_request", attempt: str = "1", owned: str = "1",
                head: str = "manaflow-ai/cmux", owner: str = "manaflow-ai", overflow: str = "") -> dict:
        context = github_context(event, CI_PR_POOL_OWNED=owned, CI_SIDE_LANE_RUNNER=SIDE, CI_OVERFLOW_MAC=overflow)
        context["github"].update(repository="manaflow-ai/cmux", run_attempt=attempt, repository_owner=owner,
                                 event={"pull_request": {"head": {"repo": {"full_name": head}}}})
        return context

    def test_own_branch_runs_take_cmux_mac_and_a_fork_blacksmith(self):
        for name, job, overflow_route in self.JOBS:
            runs_on = runs_on_route(yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))["jobs"][job], job)
            with self.subTest(workflow=name):
                for event in ("pull_request", "push", "workflow_dispatch"):
                    self.assertEqual(evaluate(runs_on, self.context(event=event)), CMUX_MAC, event)
                self.assertEqual(evaluate(runs_on, self.context(attempt="2")), CMUX_MAC)
                self.assertEqual(evaluate(runs_on, self.context(owned="0")), CMUX_MAC)
                self.assertEqual(evaluate(runs_on, self.context(overflow=FALLBACK)), overflow_route)
                self.assertEqual(evaluate(runs_on, self.context(head="someone/cmux")), FORK_MAC)
                self.assertEqual(evaluate(runs_on, self.context(owner="someone")), "macos-26")


class SingleHostRoute(unittest.TestCase):
    """The side route never resolves to a single-host label with no fallback.

    Leo (rulebook): "No job waits on one reserved machine: every reservation (a label one host serves) has a
    fallback within minutes ... a CI test fails on a runs-on that can resolve to a single-host label with no
    fallback." Each owned route the placement writes either has an idle runner now, or its jobs are moved off it:
    the reserved routes (fast, fresh, gateway) are written only while one of their runners is idle, and the side
    route's jobs take Blacksmith 6 vCPU while it is a dead end (route_wait(), next_macos_cascade.dead_end()).
    """

    LARGE, SMALL = "blacksmith-12vcpu-macos-26", "blacksmith-6vcpu-macos-26"

    def one_host(self, label: str, busy: bool = True) -> list[dict]:
        return [runner("cmux9s-mac-mini-glaeda-2", busy=busy, labels=(STD, label)),
                runner("cmux9s-mac-mini-glaeda-3", busy=busy, labels=(STD, label)),
                runner("cmux8s-mac-mini-glaeda-2", status="offline", labels=(STD, label))]

    def test_route_wait_calls_a_busy_single_host_label_a_dead_end(self):
        seen = placement.cascade.Seen(waits={}, owned={SIDE: 12.0})
        self.assertEqual(placement.route_wait(SIDE, self.one_host(SIDE), seen), float("inf"))
        self.assertEqual(placement.route_wait(SIDE, [], seen), float("inf"))
        self.assertIsNone(placement.route_wait(SIDE, self.one_host(SIDE, busy=False), seen))
        self.assertIsNone(placement.route_wait(SIDE, None, seen))
        two = [*self.one_host(SIDE), runner("cmux10s-mac-mini-glaeda-4", busy=True)]
        self.assertEqual(placement.route_wait(SIDE, two, seen), 12.0)
        self.assertEqual(placement.route_wait(SIDE, two, placement.cascade.Seen(waits={})), 0.0)
        self.assertIsNone(placement.route_wait(SIDE, two, None))

    def test_route_wait_reads_the_gates_when_the_snapshot_is_stale(self):
        # 2026-11-10: the janitor snapshot was late while glaeda's gates showed 55 jobs queued on the side label,
        # the oldest 21 hours; the stale snapshot alone voided the reading, so no dead end was seen.
        two = [*self.one_host(SIDE), runner("cmux10s-mac-mini-glaeda-4", busy=True)]
        now = dt.datetime(2026, 11, 10, 21, 30, tzinfo=dt.timezone.utc)
        gates = {"gates": {"labels": {SIDE: {"queued": 55, "oldest_queued_s": 76022, "as_of": "2026-11-10T21:22:15Z"}}}}
        seen = placement.cascade.Seen(waits={}, owned={SIDE: 1267.0}, stale=True, snapshot=gates, observed_at=now)
        self.assertEqual(placement.route_wait(SIDE, two, seen), 1267.0)
        # A gates reading as late as the janitor proves nothing either: its wait keeps aging after a drain.
        late = placement.cascade.Seen(waits={}, owned={SIDE: 1267.0}, stale=True, snapshot=gates,
                                      observed_at=now + dt.timedelta(hours=2))
        self.assertIsNone(placement.route_wait(SIDE, two, late))
        # A stale snapshot with no gates reading for the route still proves nothing.
        self.assertIsNone(placement.route_wait(SIDE, two, placement.cascade.Seen(
            waits={}, owned={SIDE: 1267.0}, stale=True, snapshot={"gates": {"labels": {}}})))
        self.assertIsNone(placement.route_wait(SIDE, two, placement.cascade.Seen(waits={}, owned={SIDE: 12.0},
                                                                                stale=True)))

    def test_no_reserved_route_names_a_busy_single_host_label(self):
        fast, fresh, gateway = ("glaeda-fast-light-xcode-26.6", "glaeda-dev-std-xcode-26.6",
                                "glaeda-side-light-xcode-26.6")
        values = {"FAST_LABEL": fast, "FRESH_LABEL": fresh, "FRESH_JOBS": "cmux-scheme-compile",
                  "FRESH_SLOT_JOBS": "cmux-scheme-compile", "JOBS": "cmux-scheme-compile",
                  "GATEWAY_LABEL": gateway, "GATEWAY_JOBS": "app-compile-fleet"}
        runners = self.one_host(fast) + self.one_host(fresh) + self.one_host(gateway)
        self.assertEqual(placement.fast_route(values, runners), "")
        self.assertEqual(placement.fresh_route(values, runners), ("", ()))
        self.assertEqual(placement.gateway_route(values, runners), "")

    def test_the_side_routes_jobs_leave_a_busy_single_host_label(self):
        # The incident's Blacksmith reads (2026-10-29 08:24Z): 6 vCPU busy and called stalled, 12 vCPU dead.
        counts = ({self.LARGE: 0, self.SMALL: 4}, {self.LARGE: 121, self.SMALL: 42},
                  placement.cascade.Seen(waits={self.LARGE: 1223.0, self.SMALL: 27.0}))
        for route_runners in (self.one_host(SIDE), []):
            with self.subTest(online=len(route_runners)), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                values = env(JOBS="fast-tier swift-canary", CASCADE_RUNS=" fast-tier swift-canary ",
                             GITHUB_OUTPUT=str(output), ROUTE_TOKEN="t", GITHUB_REPOSITORY="manaflow-ai/cmux")
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read", return_value=counts), \
                        contextlib.redirect_stdout(io.StringIO()):
                    github.return_value.runners.return_value = route_runners
                    placement.main(values)
                lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual(lines["blacksmith_6_jobs"], " fast-tier swift-canary ")


class AppFfiBuildPlacement(unittest.TestCase):
    """app-ffi-release.yml's build takes the route a feat-cmux-next push's Release compile takes (PLACEMENT=promote).

    On 2026-11-10 vars.CI_NEXT_PROMOTE_POOL was unset and every FFI build queued on blacksmith-6vcpu-macos-26
    behind PR CI for 11 to 66 minutes, while feat-cmux-next stayed red until its re-pin landed. The build now
    takes an idle promote runner, else a free Blacksmith slot (12 vCPU, then 6), and only the fallback queue when
    the cascade places nothing. That is with vars.CI_BLACKSMITH_MACOS `on`. Unset (Blacksmith macOS off, cmux#43103)
    it takes an idle promote runner, else vars.CI_SIDE_LANE_RUNNER: on 2026-11-14 blacksmith-6vcpu-macos-26 stalled
    (104 queued, oldest 106 min) and "Check the app FFI pin" went red on every push (hq#10943). The placement step's
    env and the build's runs-on are evaluated from the workflow itself, so a workflow edit reaches the test.
    """

    PROMOTE = "glaeda-promote-side-trusted-std-xcode-26.6"
    # The build reads fromJSON(vars.RUNNER_POOLS).macos_26_large: that pool's lead member, which runners.json moved
    # off the 12 vCPU label on 2026-11-27 (it stranded its jobs), not a fixed label.
    LARGE = LARGE_POOL

    def workflow(self) -> dict:
        return yaml.safe_load((WORKFLOWS / "app-ffi-release.yml").read_text())

    def context(self, *, promote: str, attempt: str = "1", event: str = "push", switch: str = "on") -> dict:
        context = github_context(event, ref="refs/heads/feat-cmux-next", CI_PR_POOL_OWNED="1", CI_SIDE_LANE_RUNNER=SIDE,
                                 CI_NEXT_PROMOTE_POOL=promote, CI_BLACKSMITH_MACOS=switch,
                                 CI_RELEASE_PIN_SLOT="off")  # the routes behind the release-pin slot
        context["github"].update(repository="manaflow-ai/cmux", run_attempt=attempt, event={}, token="g")
        context["steps"] = {"route-token": {"outputs": {"token": "t"}}}
        return context

    def route(self, runners: list[dict], *, promote: str = "", free: tuple[int, int] = (5, 10), attempt: str = "1",
              event: str = "push", ran: bool = True, queued: int = 0, switch: str = "on") -> tuple[str, dict[str, str]]:
        """(the build's runs-on, the placement's outputs) for `runners` and `free` (12 vCPU, 6 vCPU) Blacksmith slots."""
        workflow = self.workflow()
        context = self.context(promote=promote, attempt=attempt, event=event, switch=switch)
        step = next(step for step in workflow["jobs"]["placement"]["steps"] if step.get("id") == "place")
        self.assertEqual(step["run"].strip(), "python3 scripts/ci/side_lane_placement.py")
        values = {key: evaluate(value, context) if "${{" in str(value) else value for key, value in step["env"].items()}
        values = {key: "" if value is None else str(value) for key, value in values.items()}
        lines: dict[str, str] = {}
        if ran:
            cap = placement.cascade.CAPACITY
            live = {label: cap[label] - slots for label, slots in zip((placement.cascade.LARGE, placement.cascade.SMALL), free)}
            waiting = {label: queued if label == placement.cascade.SMALL else 0 for label in live}
            with tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "out"
                values.update(GITHUB_OUTPUT=str(output), GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_RUN_ATTEMPT=attempt)
                with mock.patch.object(placement.pool, "GitHub") as github, \
                        mock.patch.object(placement.cascade, "read", return_value=(live, waiting, None)), \
                        contextlib.redirect_stdout(io.StringIO()):
                    github.return_value.runners.return_value = runners
                    placement.main(values)
                lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
        outputs = {key: evaluate(value, {**context, "steps": {"place": {"outcome": "success" if ran else "skipped",
                                                                         "outputs": lines}}})
                   for key, value in workflow["jobs"]["placement"]["outputs"].items()}
        build = {**context, "needs": {"placement": {"outputs": {key: "" if value is None else str(value)
                                                                for key, value in outputs.items()}}}}
        return evaluate(runs_on_route(workflow["jobs"]["build"], "build"), build), lines

    def test_an_idle_promote_runner_takes_the_build(self):
        idle = runner("cmux14", labels=(self.PROMOTE,))
        label, lines = self.route([idle, runner("mini-a-glaeda-3")], promote=self.PROMOTE)
        self.assertEqual(label, self.PROMOTE)
        self.assertNotIn("app-ffi-build", lines["blacksmith_12_jobs"] + lines["blacksmith_6_jobs"])

    def test_no_promote_pool_takes_a_free_blacksmith_slot_never_an_idle_side_mini(self):
        # Blacksmith macOS on and the promote variable unset (2026-11-10), with an idle side mini: the free
        # 12 vCPU slot takes the build.
        label, lines = self.route([runner("mini-a-glaeda-3")], promote="")
        self.assertEqual(label, self.LARGE)
        self.assertEqual(lines["blacksmith_12_jobs"], " app-ffi-build ")
        self.assertNotIn("app-ffi-build", lines.get("owned_jobs", ""))
        self.assertEqual(lines["promote_runner"], "")

    def test_a_busy_or_offline_promote_runner_takes_a_free_blacksmith_slot(self):
        for why, promote in {"busy": runner("cmux14", busy=True, labels=(self.PROMOTE,)),
                             "offline": runner("cmux14", status="offline", labels=(self.PROMOTE,))}.items():
            with self.subTest(why=why):
                label, lines = self.route([promote], promote=self.PROMOTE)
                self.assertEqual(label, self.LARGE)
                self.assertEqual(lines["promote_runner"], "")

    def test_with_only_a_6_vcpu_slot_free_it_takes_that_slot(self):
        busy = runner("cmux14", busy=True, labels=(self.PROMOTE,))
        label, lines = self.route([busy], promote=self.PROMOTE, free=(0, 3))
        self.assertEqual(label, FALLBACK)
        self.assertEqual(lines["blacksmith_6_jobs"], " app-ffi-build ")

    def test_no_free_slot_keeps_the_6_vcpu_fallback(self):
        label, lines = self.route([], promote="", free=(0, 0))
        self.assertEqual(label, FALLBACK)
        self.assertEqual(lines["blacksmith_12_jobs"], "")

    def test_a_busy_promote_pool_with_no_free_slot_keeps_the_promote_pool(self):
        # 6 vCPU full and backed up past the overflow's backlog: the promote pool's queue holds only this build.
        busy = runner("cmux14", busy=True, labels=(self.PROMOTE,))
        label, lines = self.route([busy], promote=self.PROMOTE, free=(0, 0),
                                  queued=placement.cascade.OVERFLOW_BACKLOG)
        self.assertEqual(lines["promote_runner"], "")
        self.assertEqual(label, self.PROMOTE)

    def test_a_build_re_run_alone_never_reads_attempt_1s_placement(self):
        # A re-run of the build alone keeps attempt 1's placement outputs (placed_attempt 1).
        workflow = self.workflow()
        context = self.context(promote=self.PROMOTE, attempt="2")
        context["needs"] = {"placement": {"outputs": {"promote_runner": self.PROMOTE, "placed_attempt": "1",
                                                      "blacksmith_12_jobs": " app-ffi-build ",
                                                      "blacksmith_6_jobs": ""}}}
        self.assertEqual(evaluate(runs_on_route(workflow["jobs"]["build"], "build"), context), FALLBACK)

    def test_a_placement_that_did_not_run_keeps_the_earlier_route(self):
        label, _ = self.route([], promote=self.PROMOTE, ran=False)
        self.assertEqual(label, self.PROMOTE)
        label, _ = self.route([], promote="", ran=False)
        self.assertEqual(label, FALLBACK)

    def test_a_re_run_never_takes_the_promote_pool(self):
        idle = runner("cmux14", labels=(self.PROMOTE,))
        label, lines = self.route([idle], promote=self.PROMOTE, attempt="2")
        self.assertEqual(lines["promote_runner"], "")
        self.assertNotEqual(label, self.PROMOTE)

    def test_blacksmith_macos_off_takes_the_side_pool_on_every_route(self):
        # vars.CI_BLACKSMITH_MACOS unset (cmux#43103's off switch): no Blacksmith macOS label on any route, free
        # slots, a stalled queue, a re-run, a dispatch or a placement that did not run alike.
        for why, kwargs in {"free slots": {}, "no free slot": {"free": (0, 0)},
                            "stalled 6 vCPU queue": {"free": (0, 0), "queued": placement.cascade.OVERFLOW_BACKLOG},
                            "re-run": {"attempt": "2"}, "dispatch": {"event": "workflow_dispatch"},
                            "no placement": {"ran": False},
                            "busy promote pool": {"promote": self.PROMOTE}}.items():
            with self.subTest(why=why):
                runners = [runner("cmux14", busy=True, labels=(self.PROMOTE,))] if "promote" in kwargs else []
                label, lines = self.route(runners, switch="", **kwargs)
                self.assertEqual(label, SIDE)
                self.assertNotIn("app-ffi-build", lines.get("blacksmith_12_jobs", "") + lines.get("blacksmith_6_jobs", ""))

    def test_blacksmith_macos_off_still_takes_an_idle_promote_runner_first(self):
        idle = runner("cmux14", labels=(self.PROMOTE,))
        label, _ = self.route([idle], promote=self.PROMOTE, switch="")
        self.assertEqual(label, self.PROMOTE)

    def test_the_build_runs_whatever_the_placement_did(self):
        build = self.workflow()["jobs"]["build"]
        # portable-tests (#57324): the Linux portable FFI tests gate the Mac build, and placement routes it.
        self.assertEqual(build["needs"], ["placement", "portable-tests"])
        self.assertIn("!cancelled()", build["if"])


if __name__ == "__main__":
    unittest.main()
