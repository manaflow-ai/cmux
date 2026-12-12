#!/usr/bin/env python3
"""Build-free contracts for the updater's persisted gate and process-local role.

The two Rust machines share hold policy. Check their committed sample tables
against independent rules, including the overlap of their hold queries.
Concrete expiry times, mutexes, file I/O and export freshness remain Rust tests.
"""
from __future__ import annotations

from copy import deepcopy
from itertools import product
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
GATE = ROOT / "schemas/updater-gate/table.json"
ROLE = ROOT / "schemas/updater-role/table.json"
GATE_SOURCE = "cmux-tui/crates/cmux-host/src/updater/gate/machine.rs"
ROLE_SOURCE = "cmux-tui/crates/cmux-host/src/updater/role/machine.rs"
GATE_SHELL = "cmux-tui/crates/cmux-host/src/updater/gate.rs"
ROLE_SHELL = "cmux-tui/crates/cmux-host/src/updater/role.rs"
HOLDS = ("none", "resume", "connect")
GATE_EVENTS = (
    "hold_resume", "hold_connect", "inside_hold_resume", "inside_hold_connect",
    "begin_bind", "end_bind", "held_left", "run_all", "run_all_but_resume", "run_nothing",
    "restart_queued", "flip_restart_queued", "run_finished_queued", "run_finished_unqueued",
    "service_started", "take_own_flip", "unreadable_file",
)
ROLE_EVENTS = (
    "start", "stop", "enter", "leave", "live_verb", "live_worker_current",
    "live_worker_stale", "live_worker_ahead", "hold_not_recorded_resume",
    "hold_not_recorded_connect", "held_left_all", "held_left_all_but_resume", "held_left_nothing",
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def gate_name(hold, restart, bind, flip):
    return f"hold={hold} restart={restart} bind={bind} own_flip={flip}"


def role_name(commit, hold):
    return f"commit={commit} unrecorded={hold}"


def fields(state):
    return dict(field.split("=") for field in state.split())


def honors(hold, policy):
    return (hold != "none" and policy == "all") or (hold == "connect" and policy == "all_but_resume")


def expected_gate(state, event):
    old = fields(state)
    hold, restart, bind, flip = (old[k] for k in ("hold", "restart", "bind", "own_flip"))
    verdict, write = "done", True
    if event in {"hold_resume", "hold_connect", "inside_hold_resume", "inside_hold_connect"}:
        hold = "connect" if hold == "connect" or event.endswith("connect") else "resume"
        if not event.startswith("inside"):
            verdict = "hold_taken_restart_pending" if restart == "pending" else "hold_taken"
    elif event == "begin_bind":
        if restart == "pending":
            verdict, write = "refused_restart_pending", False
        else:
            hold, bind, verdict = "connect", "in_flight", "bind_begun"
    elif event == "end_bind":
        hold, bind = "connect", "idle"
    elif event == "held_left":
        verdict, write = ("not_held" if hold == "none" else "held"), False
    elif event in {"run_all", "run_all_but_resume", "run_nothing"}:
        policy = event.removeprefix("run_")
        if honors(hold, policy):
            verdict, write = "refused_held", False
        elif bind == "in_flight":
            verdict, write = "refused_bind_in_flight", policy == "nothing"
            if write:  # Rollback reserves the restart while the existing bind drains.
                restart = "pending"
        else:
            restart = "pending"
            verdict = "run_skipping_resume_hold" if hold == "resume" and policy == "all_but_resume" else "run"
    elif event == "restart_queued":
        restart = "pending"
    elif event == "flip_restart_queued":
        restart, flip = "pending", "marked"
    elif event == "run_finished_queued":
        write = False
    elif event == "run_finished_unqueued":
        restart = "idle"
    elif event == "service_started":
        verdict = "started_as_queued_restart" if restart == "pending" else "started_cold"
        write = restart == "pending"
        restart = "idle"
    elif event == "take_own_flip":
        verdict, write = ("own_flip_fresh" if flip == "marked" else "no_own_flip"), flip == "marked"
        flip = "none"
    elif event == "unreadable_file":
        hold, restart, bind, flip = "connect", "pending", "in_flight", "none"
    else:
        raise ValueError(f"unmodeled gate event {event}")
    return gate_name(hold, restart, bind, flip), verdict, write


def expected_role(state, event):
    old = fields(state)
    commit, hold = old["commit"], old["unrecorded"]
    generation_moved = False
    if event == "start":
        verdict = "started"
    elif event == "stop":
        generation_moved = commit == "free"
        verdict = "stopped" if generation_moved else "refused_commit_held"
    elif event == "enter":
        verdict = "entered" if commit == "free" else "refused_commit_held"
        commit = "held"
    elif event == "leave":
        verdict = "left" if commit == "held" else "refused_not_entered"
        commit = "free"
    elif event in {"live_verb", "live_worker_current"}:
        verdict = "live"
    elif event in {"live_worker_stale", "live_worker_ahead"}:
        verdict = "refused_stale"
    elif event in {"hold_not_recorded_resume", "hold_not_recorded_connect"}:
        hold = "connect" if hold == "connect" or event.endswith("connect") else "resume"
        verdict = "kept"
    elif event.startswith("held_left_"):
        verdict = "held" if honors(hold, event.removeprefix("held_left_")) else "not_held"
    else:
        raise ValueError(f"unmodeled role event {event}")
    return role_name(commit, hold), verdict, generation_moved


def check_table(table, source, states, events, flag, expected):
    require(table["version"] == 1 and table["source"] == source, "unexpected source/version")
    require(len(table["states"]) == len(states) and set(table["states"]) == states, "state domain changed")
    require(len(table["events"]) == len(events) and set(table["events"]) == set(events), "event domain changed")
    domain = set(product(states, events))
    rows = {}
    for row in table["transitions"]:
        key = (row["from"], row["event"])
        require(key in domain and key not in rows, f"invalid or duplicate edge: {key}")
        actual = (row["to"], row["verdict"], row[flag])
        want = expected(*key)
        require(type(row[flag]) is bool and actual == want, f"{key}: expected {want!r}, got {actual!r}")
        rows[key] = row
    require(rows.keys() == domain, f"missing edges: {sorted(domain - rows.keys())}")
    return rows


def check_pair(gate, role):
    gates = {gate_name(*s) for s in product(HOLDS, ("idle", "pending"), ("idle", "in_flight"), ("none", "marked"))}
    roles = {role_name(*s) for s in product(("free", "held"), HOLDS)}
    a = check_table(gate, GATE_SOURCE, gates, GATE_EVENTS, "write", expected_gate)
    b = check_table(role, ROLE_SOURCE, roles, ROLE_EVENTS, "generation_moved", expected_role)
    comparisons = 0
    for state in sorted(roles):
        # The unrecorded in-memory gate holds only a hold: no bind, restart or flip.
        corresponding = gate_name(fields(state)["unrecorded"], "idle", "idle", "none")
        for policy in ("all", "all_but_resume", "nothing"):
            disk = a[corresponding, "run_" + policy]["verdict"] == "refused_held"
            memory = b[state, "held_left_" + policy]["verdict"] == "held"
            require(disk == memory, f"{state}: disk and memory disagree under {policy}")
            comparisons += 1
    return len(a), len(b), comparisons


class UpdaterModelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.gate = json.loads(GATE.read_text(encoding="utf-8"))
        cls.role = json.loads(ROLE.read_text(encoding="utf-8"))

    def test_both_exported_contracts_and_shared_hold_policy(self):
        gate, role, comparisons = check_pair(self.gate, self.role)
        self.assertEqual((gate, role, comparisons), (24 * 17, 6 * 13, 6 * 3))
        print(f"updater models: {gate} gate + {role} role cases; {comparisons} shared-policy checks")

    def test_unsafe_gate_mutations(self):
        for state, event, verdict in (
            (gate_name("none", "pending", "idle", "none"), "begin_bind", "bind_begun"),
            (gate_name("none", "idle", "in_flight", "none"), "run_nothing", "run"),
            (gate_name("connect", "idle", "idle", "none"), "run_all_but_resume", "run"),
        ):
            with self.subTest(event=event):
                gate = deepcopy(self.gate)
                next(r for r in gate["transitions"] if (r["from"], r["event"]) == (state, event))["verdict"] = verdict
                with self.assertRaisesRegex(ValueError, "expected"):
                    check_pair(gate, self.role)

    def test_unsafe_role_mutations(self):
        for state, event, field, value in (
            (role_name("held", "none"), "stop", "generation_moved", True),
            (role_name("free", "none"), "live_worker_stale", "verdict", "live"),
            (role_name("free", "connect"), "held_left_all_but_resume", "verdict", "not_held"),
        ):
            with self.subTest(event=event):
                role = deepcopy(self.role)
                next(r for r in role["transitions"] if (r["from"], r["event"]) == (state, event))[field] = value
                with self.assertRaisesRegex(ValueError, "expected"):
                    check_pair(self.gate, role)

    def test_missing_edge(self):
        gate = deepcopy(self.gate)
        gate["transitions"].pop()
        with self.assertRaisesRegex(ValueError, "missing edges"):
            check_pair(gate, self.role)


if __name__ == "__main__":
    unittest.main()
