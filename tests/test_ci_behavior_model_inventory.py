#!/usr/bin/env python3
"""Inventory exported behavior tables before using them for model exploration.

This checks source presence and abstract graph closure, not source equivalence
or runtime behavior. Existing debt is reported separately from clean tables.
"""
from __future__ import annotations

import json
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
# Keep the concrete paths visible to the affected-test planner. Discovery below
# also includes new schemas/*/table.json files; this list is not a discovery filter.
WATCHED = {
    "schemas/auth-coordinator/table.json": "cmux-tui/crates/cmux-auth-coordinator/src/coordinator/mod.rs",
    "schemas/auto-session-holder/table.json": "cmux-tui/crates/cmux-auto-session/src/holder.rs",
    "schemas/cloud-machine-power/table.json": "cmux-tui/crates/cmux-cloud-machine/src/power.rs",
    "schemas/mobile-link-reconnect/table.json": "cmux-next-ios/rust/crates/cmux-mobile-link/src/reconnect/mod.rs",
    "schemas/sidebar-row/table.json": "cmux-tui/crates/cmux-layout-reducer/src/sidebar_row.rs",
    "schemas/terminal-size-claim/table.json": "cmux-tui/crates/cmux-terminal-sizing/src/claim.rs",
    "schemas/updater-gate/table.json": "cmux-tui/crates/cmux-host/src/updater/gate/machine.rs",
    "schemas/updater-role/table.json": "cmux-tui/crates/cmux-host/src/updater/role/machine.rs",
}
# These exports currently name absent source files. Do not count them as live
# verification coverage. Removing an obsolete table or restoring its source is OK.
MISSING_SOURCE_DEBT = {name: WATCHED[name] for name in (
    "schemas/auto-session-holder/table.json", "schemas/mobile-link-reconnect/table.json",
)}
# The auth export samples two capture states, but more capture states can be
# reached by its rows. A closed graph needs rows for these destinations too.
OPEN_GRAPH_DEBT = {"schemas/auth-coordinator/table.json": {
    "signed_out/running/unloaded/capturing", "restoring/idle/unloaded/capturing",
    "restoring/running/unloaded/capturing", "restoring_signed_in/idle/unloaded/capturing",
    "restoring_signed_in/running/unloaded/capturing", "signed_in/running/unloaded/capturing",
    "signed_out/idle/loaded/capturing", "signed_in/idle/loaded/capturing",
}}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def domain(values, label):
    require(isinstance(values, list) and bool(values), f"{label}: empty or invalid domain")
    require(all(isinstance(v, str) and v for v in values), f"{label}: invalid name")
    require(len(values) == len(set(values)), f"{label}: duplicate name")
    return set(values)


# Dimensions are declared independently of the rows: deriving their values from
# the export would let a missing mode or generation silently reduce coverage.
SIDEBAR_SOURCE = WATCHED["schemas/sidebar-row/table.json"]
TERMINAL_SOURCE = WATCHED["schemas/terminal-size-claim/table.json"]
ROW_FIELDS = {"from", "event", "to", "refusal", "effects", "verdict", "write", "generation_moved"}


def axis_options(source, event):
    if source == SIDEBAR_SOURCE and event != "interact":
        return tuple((("generation", value),) for value in ("older", "same", "newer"))
    if source == TERMINAL_SOURCE:
        return tuple((("mode", value),) for value in ("fit", "keep_host_size"))
    return ((),)


def unique_object(pairs):
    obj = {}
    for key, value in pairs:
        require(key not in obj, f"duplicate JSON key: {key}")
        obj[key] = value
    return obj


def graph(table):
    """Require one transition per full sample coordinate, including its axes."""
    require(table.get("version") == 1, "unsupported table version")
    raw_states = table.get("states", table.get("phases"))
    require(isinstance(raw_states, list), "missing state domain")
    states = domain([v.get("state") if isinstance(v, dict) else v for v in raw_states], "states")
    events = domain(table.get("events"), "events")
    rows = table.get("transitions")
    source = table.get("source")
    expected = {(state, event, axes)
                for state in states for event in events
                for axes in axis_options(source, event)}
    seen, outside = set(), set()
    count = 0

    def edge(state, event, target, axes=()):
        nonlocal count
        require(state in states and event in events, f"unknown origin/event: {state}, {event}")
        require(isinstance(target, str) and bool(target), f"invalid target: {state}, {event}")
        key = (state, event, axes)
        require(key in expected, f"unknown sample coordinate: {key}")
        require(key not in seen, f"duplicate sample coordinate: {key}")
        seen.add(key)
        if target not in states:
            outside.add(target)
        count += 1

    if isinstance(rows, list):
        for row in rows:
            require(isinstance(row, dict), "invalid transition row")
            state, event = row.get("from"), row.get("event")
            extra = row.keys() - ROW_FIELDS
            require(extra <= {"mode", "generation"}, f"unknown row fields: {sorted(extra)}")
            require(all(isinstance(row[k], str) for k in extra), "invalid sample axis")
            axes = tuple((k, row[k]) for k in sorted(extra))
            if "refusal" in row:
                require("to" not in row and isinstance(row["refusal"], str), "ambiguous refusal row")
                target = state
            else:
                target = row.get("to")
            edge(state, event, target, axes)
    elif isinstance(rows, dict):
        for state, mapping in rows.items():
            require(isinstance(mapping, dict), f"{state}: invalid event map")
            for event, value in mapping.items():
                require(isinstance(value, str) and bool(value), "invalid compact transition")
                edge(state, event, state if value == "-" else value.partition(":")[0])
    else:
        raise ValueError("unsupported transition encoding")
    missing = expected - seen
    require(not missing, f"missing state/event pairs (sample coordinates): {sorted(missing)}")
    return len(states), count, outside


def inspect(root, path):
    name = path.relative_to(root).as_posix()
    table = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_object)
    source = table.get("source")
    require(isinstance(source, str) and source, f"{name}: missing source")
    source_path = root / source
    require(not Path(source).is_absolute() and ".." not in Path(source).parts and
            source_path.resolve().is_relative_to(root.resolve()), f"{name}: source escapes repository")
    if name in WATCHED:
        require(source == WATCHED[name], f"{name}: source changed; update inventory routing")
    present = source_path.is_file()
    states, count, outside = graph(table)
    require(present or MISSING_SOURCE_DEBT.get(name) == source, f"{name}: missing source {source}")
    unexpected = outside - OPEN_GRAPH_DEBT.get(name, set())
    require(not unexpected, f"{name}: undeclared destination states: {sorted(unexpected)}")
    return name, states, count, present, outside


class BehaviorModelInventoryTests(unittest.TestCase):
    def test_repository_inventory(self):
        paths = sorted(ROOT.glob("schemas/*/table.json"))
        require(bool(paths), "no behavior tables found")
        names = {p.relative_to(ROOT).as_posix() for p in paths}
        missing = WATCHED.keys() - names - MISSING_SOURCE_DEBT.keys()
        require(not missing, f"known model exports removed: {sorted(missing)}")
        for path in paths:
            name, states, count, present, outside = inspect(ROOT, path)
            status = "closed sample graph" if present and not outside else "coverage debt"
            print(f"{name}: {status}; {states} declared states, {count} rows; source present={present}; "
                  f"undeclared destinations={sorted(outside)}")

    def fixture(self, root, table):
        path = root / "schemas/fixture/table.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(table), encoding="utf-8")
        return path

    def test_new_missing_source_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            table = {"version": 1, "source": "fixture.rs", "states": ["idle"], "events": ["tick"],
                     "transitions": [{"from": "idle", "event": "tick", "to": "idle"}]}
            path = self.fixture(root, table)
            with self.assertRaisesRegex(ValueError, "missing source"):
                inspect(root, path)
            (root / "fixture.rs").touch()
            self.assertEqual(inspect(root, path)[1:], (1, 1, True, set()))
            table["transitions"][0]["to"] = "new_state"
            path = self.fixture(root, table)
            with self.assertRaisesRegex(ValueError, "undeclared destination states.*new_state"):
                inspect(root, path)

    def test_incomplete_or_unknown_graph_fails(self):
        table = {"version": 1, "states": ["idle"], "events": ["tick"], "transitions": []}
        with self.assertRaisesRegex(ValueError, "missing state/event pairs"):
            graph(table)
        table["transitions"] = [{"from": "idle", "event": "other", "to": "idle"}]
        with self.assertRaisesRegex(ValueError, "unknown origin/event"):
            graph(table)
        table["transitions"] = {"idle": {"tick": "-"}}
        self.assertEqual(graph(table), (1, 1, set()))
        table["version"] = 2
        with self.assertRaisesRegex(ValueError, "unsupported table version"):
            graph(table)

    def test_source_cannot_escape_repository(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = self.fixture(root, {"source": "../outside.rs"})
            with self.assertRaisesRegex(ValueError, "source escapes repository"):
                inspect(root, path)


    def test_sidebar_generation_and_terminal_mode_are_independent_axes(self):
        for source, event, axis, values in (
            (SIDEBAR_SOURCE, "listed", "generation", ("older", "same", "newer")),
            (TERMINAL_SOURCE, "stop", "mode", ("fit", "keep_host_size")),
        ):
            with self.subTest(source=source):
                rows = [{"from": "idle", "event": event, "to": "idle", axis: value}
                        for value in values]
                table = {"version": 1, "source": source, "states": ["idle"],
                         "events": [event], "transitions": rows}
                self.assertEqual(graph(table), (1, len(values), set()))
                with self.assertRaisesRegex(ValueError, "missing state/event pairs"):
                    graph({**table, "transitions": rows[:-1]})
                with self.assertRaisesRegex(ValueError, "duplicate sample coordinate"):
                    graph({**table, "transitions": rows[:-1] + [rows[0]]})
                with self.assertRaisesRegex(ValueError, "duplicate sample coordinate"):
                    graph({**table, "transitions": rows + [rows[0]]})
                with self.assertRaisesRegex(ValueError, "unknown sample coordinate"):
                    graph({**table, "transitions": [{**rows[0], axis: "impossible"}, *rows[1:]]})

    def test_dimensionless_events_reject_axes_and_duplicate_rows(self):
        row = {"from": "idle", "event": "interact", "to": "idle"}
        table = {"version": 1, "source": SIDEBAR_SOURCE, "states": ["idle"],
                 "events": ["interact"], "transitions": [row]}
        self.assertEqual(graph(table), (1, 1, set()))
        with self.assertRaisesRegex(ValueError, "unknown sample coordinate"):
            graph({**table, "transitions": [{**row, "generation": "same"}]})
        with self.assertRaisesRegex(ValueError, "duplicate sample coordinate"):
            graph({**table, "transitions": [row, row]})
        with self.assertRaisesRegex(ValueError, "unknown row fields"):
            graph({**table, "transitions": [{**row, "new_axis": "value"}]})

    def test_duplicate_json_keys_are_refused_before_compact_rows_can_collapse(self):
        with self.assertRaisesRegex(ValueError, "duplicate JSON key: tick"):
            json.loads('{"idle":{"tick":"-","tick":"other"}}', object_pairs_hook=unique_object)


if __name__ == "__main__":
    unittest.main()
