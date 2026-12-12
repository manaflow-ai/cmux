#!/usr/bin/env python3
"""Explore the committed Cloud power model with no Rust build or provider calls.

This checks the finite, current-generation projection of power.rs. Its compiled
power/tests.rs suite still owns generation/payload semantics and export freshness.
The independent contract below is a test oracle, never a runtime reducer.
"""
from __future__ import annotations

from collections import deque
from copy import deepcopy
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
TABLE = ROOT / "schemas/cloud-machine-power/table.json"
SOURCE = ROOT / "cmux-tui/crates/cmux-cloud-machine/src/power.rs"
STARTS = ("provisioning", "unknown")
IN_FLIGHT = {"provisioning", "pausing", "starting", "deleting"}
AWAITING = IN_FLIGHT | {"running", "unknown"}
STATES = AWAITING | {"ready", "failed", "paused", "destroyed"}
INTENTS = ("pause", "resume", "delete", "attach")
OBSERVATIONS = ("running", "paused", "failed", "destroyed", "unknown")
EVENTS = INTENTS + ("succeeded", "failed", "timed_out", "daemon_ready") + tuple(
    "observed_" + value for value in OBSERVATIONS
)
REFUSALS = {
    "destroyed", "operation_in_flight", "not_running", "not_paused",
    "not_ready", "not_awaited", "stale_generation",
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def contract(state, event):
    """Expected (destination, ordered effects, refusal) for a current answer."""
    def refuse(reason):
        return state, (), reason

    def accept(destination, *effects):
        return destination, effects, None

    if state == "destroyed":
        return refuse("destroyed")
    if event in INTENTS:
        if state in IN_FLIGHT:
            return refuse("operation_in_flight")
        if event == "pause":
            return accept("pausing", "pause", "arm_timer") if state in {"running", "ready"} else refuse("not_running")
        if event == "resume":
            return accept("starting", "resume", "arm_timer") if state == "paused" else refuse("not_paused")
        if event == "delete":
            return accept("deleting", "delete", "arm_timer")
        if state == "ready":
            return accept("ready", "attach")
        return refuse("not_ready" if state == "running" else "not_running")
    if event == "timed_out" and state in AWAITING:
        return accept("unknown", "refresh", "arm_timer")
    if event == "daemon_ready" and state == "running":
        return accept("ready")
    if event == "succeeded" and state in IN_FLIGHT:
        if state in {"provisioning", "starting"}:
            return accept("running", "await_daemon", "arm_timer")
        return accept("paused" if state == "pausing" else "destroyed")
    if event == "failed" and state in IN_FLIGHT:
        if state in {"provisioning", "starting"}:
            return accept("failed")
        return accept("unknown", "refresh", "arm_timer")
    if event.startswith("observed_") and state == "unknown":
        observed = event[len("observed_"):]
        if observed == "running":
            return accept("running", "await_daemon", "arm_timer")
        return accept(observed)
    return refuse("not_awaited")


def explore(table):
    """Check every reachable edge once, returning coverage or a shortest witness."""
    require(table["version"] == 1 and table["source"] == SOURCE.relative_to(ROOT).as_posix(), "unsupported model version/source")
    states = {entry["state"]: entry for entry in table["states"]}
    require(len(states) == len(table["states"]) and set(states) == STATES, "state domain changed: extend the contract")
    require(len(table["events"]) == len(EVENTS) and set(table["events"]) == set(EVENTS), "event domain changed: extend the contract")
    require(len(table["refusals"]) == len(REFUSALS) and set(table["refusals"]) == REFUSALS, "refusal domain changed: extend the contract")
    for state, entry in states.items():
        require(entry["awaits"] is (state in AWAITING), f"{state}: awaiting metadata")
        require(entry["inFlight"] is (state in IN_FLIGHT), f"{state}: in-flight metadata")
        require(entry["status"] == ("running" if state == "ready" else state), f"{state}: status metadata")

    rows = {}
    for row in table["transitions"]:
        key = (row["from"], row["event"])
        require(key[0] in STATES and key[1] in EVENTS, f"unknown row: {key}")
        require(key not in rows, f"duplicate row: {key}")
        if "refusal" in row:
            require(set(row) == {"from", "event", "refusal"}, f"mixed refusal/transition: {key}")
            require(row["refusal"] in REFUSALS, f"unknown refusal: {key}")
            rows[key] = (key[0], (), row["refusal"])
        else:
            require(set(row) == {"from", "event", "to", "effects"}, f"invalid transition: {key}")
            require(row["to"] in STATES and isinstance(row["effects"], list), f"invalid destination/effects: {key}")
            rows[key] = (row["to"], tuple(row["effects"]), None)
    missing = {(state, event) for state in STATES for event in EVENTS} - rows.keys()
    require(not missing, f"missing rows: {sorted(missing)}")

    # The projection is Markovian: the next row depends only on state and event.
    # Keep a predecessor trace for diagnostics; never enumerate equivalent histories.
    traces = {state: (state,) for state in STARTS}
    pending = deque(STARTS)
    accepted = refused = 0
    while pending:
        state = pending.popleft()
        for event in EVENTS:
            actual = rows[state, event]
            expected = contract(state, event)
            target, _, refusal = actual
            trace = (*traces[state], f"{event} -> {target}")
            require(actual == expected, f"{' / '.join(trace)}: expected {expected!r}, got {actual!r}")
            if refusal is None:
                accepted += 1
            else:
                refused += 1
            if target not in traces:
                traces[target] = trace
                pending.append(target)
    require(set(traces) == STATES, f"unreachable states: {sorted(STATES - traces.keys())}")
    return len(traces), accepted, refused


class CloudPowerModelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.table = json.loads(TABLE.read_text(encoding="utf-8"))

    def test_export_names_its_tracked_rust_source(self):
        self.assertTrue(SOURCE.is_file(), f"model source is missing: {SOURCE.relative_to(ROOT)}")
        table = deepcopy(self.table)
        table["source"] = "cmux-tui/crates/cmux-cloud-machine/src/lib.rs"
        with self.assertRaisesRegex(ValueError, "unsupported model version/source"):
            explore(table)

    def test_complete_reachable_contract(self):
        states, accepted, refused = explore(self.table)
        self.assertEqual(states, len(STATES))
        self.assertEqual(accepted + refused, len(STATES) * len(EVENTS))
        print(f"cloud power model: {states} states, {accepted} transitions, {refused} refusals")

    def test_semantic_mutants_have_counterexamples(self):
        mutations = (
            ("running", "attach", "running", ["attach"]),
            ("destroyed", "resume", "starting", ["resume", "arm_timer"]),
            ("pausing", "delete", "deleting", ["delete", "arm_timer"]),
            ("starting", "succeeded", "ready", []),
            ("starting", "timed_out", "failed", []),
            ("ready", "pause", "pausing", ["arm_timer", "pause"]),
            ("ready", "attach", "ready", []),
            ("running", "daemon_ready", "running", []),
        )
        for state, event, target, effects in mutations:
            with self.subTest(state=state, event=event):
                table = deepcopy(self.table)
                row = next(r for r in table["transitions"] if (r["from"], r["event"]) == (state, event))
                row.pop("refusal", None)
                row.update(to=target, effects=effects)
                with self.assertRaisesRegex(ValueError, f"{event} -> {target}: expected"):
                    explore(table)

    def test_incomplete_or_ambiguous_tables_fail(self):
        table = deepcopy(self.table)
        row = table["transitions"].pop()
        with self.assertRaisesRegex(ValueError, "missing rows"):
            explore(table)
        table["transitions"].extend((row, row))
        with self.assertRaisesRegex(ValueError, "duplicate row"):
            explore(table)

    def test_new_event_requires_explicit_model_coverage(self):
        table = deepcopy(self.table)
        table["events"].append("new_event")
        with self.assertRaisesRegex(ValueError, "event domain changed"):
            explore(table)


if __name__ == "__main__":
    unittest.main()
