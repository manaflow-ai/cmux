#!/usr/bin/env python3
"""Build-free checks of the sidebar row export and the Swift state inventory.

This is a finite-model test, not execution of Swift or Rust. The Rust export
freshness tests and native behavior tests still own production conformance.
"""
from __future__ import annotations

from copy import deepcopy
from itertools import product
import json
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
TABLE = ROOT / "schemas/sidebar-row/table.json"
SWIFT = ROOT / "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Model/SidebarRowState.swift"
SOURCE = "cmux-tui/crates/cmux-layout-reducer/src/sidebar_row.rs"
STATES = ("placeholder", "placeholder_titled", "stale", "creating", "live", "gone")
EVENTS = ("launch_snapshot", "listed", "unlisted", "create_failed", "create_closed", "interact")
AGES = ("older", "same", "newer")
REFUSALS = {"row_gone", "names_no_workspace", "awaits_live_list", "not_creating",
            "stale_create", "stale_connection", "unchanged", "pending"}
SWIFT_MODEL = {"placeholder": {"placeholder", "placeholder_titled"},
               "stale": {"stale"}, "creating": {"creating"}, "live": {"live"}}
# Explicit coverage debt: the Swift move lifecycle has no row-model counterpart.
# Do not expand this set just to make the inventory green.
UNCOVERED = {"moving"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def expected(state, event, age):
    def refuse(reason):
        return state, (), reason

    def accept(target, *effects):
        return target, effects, None

    if state == "gone":
        return refuse("row_gone")
    if event == "interact":
        return accept(state, "allow") if state in {"live", "stale"} else refuse("pending")
    if event in {"create_failed", "create_closed"}:
        if state != "creating":
            return refuse("not_creating")
        return accept("gone", "relayout", "release_name") if age == "same" else refuse("stale_create")
    if state in SWIFT_MODEL["placeholder"]:
        return accept("gone", "relayout") if event == "unlisted" else refuse("names_no_workspace")
    if state == "creating":
        return accept("live", "patch_in_place", "release_name") if event == "listed" else refuse("awaits_live_list")
    if age == "older":
        return refuse("stale_connection")
    if event == "unlisted":
        return accept("gone", "relayout")
    if event == "launch_snapshot" and state == "live":
        return accept("stale", "relayout") if age == "newer" else refuse("stale_connection")
    target = "live" if event == "listed" else "stale"
    if target != state:
        return accept(target, "relayout")
    return accept(state, "patch_in_place") if age == "newer" else refuse("unchanged")


def check_model(table):
    require(table["version"] == 1 and table["source"] == SOURCE, "unsupported model source/version")
    require(table["swift"] == str(SWIFT.relative_to(ROOT)), "unexpected Swift model path")
    states = {row["state"]: row for row in table["states"]}
    require(len(states) == len(table["states"]) and set(states) == set(STATES), "state domain changed")
    require(len(table["events"]) == len(EVENTS) and set(table["events"]) == set(EVENTS), "event domain changed")
    require(len(table["refusals"]) == len(REFUSALS) and set(table["refusals"]) == REFUSALS, "refusal domain changed")
    looks = {"placeholder": ("bar", "bar"), "placeholder_titled": ("pending_title", "row"),
             "stale": ("last_known", "row"), "creating": ("final", "row"), "live": ("final", "row")}
    for state, row in states.items():
        pending = state in {"placeholder", "placeholder_titled", "creating"}
        require(row["pending"] is pending, f"{state}: pending metadata")
        render = None
        if state != "gone":
            look, box = looks[state]
            render = {"look": look, "layoutBox": box, "interactive": not pending, "saved": not pending,
                      "liveStatus": state == "live", "provisional": state in {"placeholder", "placeholder_titled", "stale"}}
        require(row["render"] == render, f"{state}: render contract")

    domain = {(s, e, age) for s, e in product(STATES, EVENTS) for age in ((None,) if e == "interact" else AGES)}
    seen = set()
    accepted = refused = 0
    for row in table["transitions"]:
        key = (row["from"], row["event"], row.get("generation"))
        require(key in domain, f"unknown edge: {key}")
        require(key not in seen, f"duplicate edge: {key}")
        seen.add(key)
        fields = {"from", "event"} | ({"generation"} if key[2] is not None else set())
        if "refusal" in row:
            require(set(row) == fields | {"refusal"}, f"mixed refusal/transition: {key}")
            actual = (key[0], (), row["refusal"])
            refused += 1
        else:
            require(set(row) == fields | {"to", "effects"}, f"invalid transition: {key}")
            require(isinstance(row["effects"], list), f"invalid effects: {key}")
            actual = (row["to"], tuple(row["effects"]), None)
            accepted += 1
        want = expected(*key)
        require(actual == want, f"{key}: expected {want!r}, got {actual!r}")
    require(seen == domain, f"missing edges: {sorted(domain - seen)}")
    return accepted, refused


def swift_inventory(text):
    """Read this small enum's restricted grammar; unsupported syntax fails closed.

    Deliberately avoid a permissive regex that silently skips new case syntax.
    If the declaration grows beyond this grammar, use a real parser or extend it
    with a regression fixture before counting those cases as covered.
    """
    require("/*" not in text and "*/" not in text, "unsupported Swift block comment syntax")
    source = re.sub(r"//[^\n]*", "", text).strip()
    pattern = (r"import\s+Foundation\s+public\s+nonisolated\s+enum\s+SidebarRowState\s*:\s*"
               r"Hashable\s*,\s*Sendable\s*\{\s*(?P<cases>(?:case\s+[A-Za-z_][A-Za-z0-9_]*\s*)+)"
               r"public\s+var\s+isPending\s*:\s*Bool\s*\{\s*(?P<pending>self\s*==\s*\.[A-Za-z_][A-Za-z0-9_]*"
               r"(?:\s*\|\|\s*self\s*==\s*\.[A-Za-z_][A-Za-z0-9_]*)*)\s*\}\s*\}")
    match = re.fullmatch(pattern, source)
    require(match is not None, "unsupported SidebarRowState syntax: update inventory parser")
    cases = re.findall(r"\bcase\s+([A-Za-z_][A-Za-z0-9_]*)", match["cases"])
    pending = set(re.findall(r"\.([A-Za-z_][A-Za-z0-9_]*)", match["pending"]))
    require(len(cases) == len(set(cases)) and pending <= set(cases), "invalid Swift case/pending declaration")
    return set(cases), pending


def check_inventory(table, text):
    cases, pending = swift_inventory(text)
    require(set(SWIFT_MODEL) <= cases, "modeled Swift state removed: update mapping")
    missing = cases - SWIFT_MODEL.keys()
    require(missing == UNCOVERED, f"Swift model coverage changed: uncovered={sorted(missing)}, expected debt={sorted(UNCOVERED)}")
    states = {row["state"]: row for row in table["states"]}
    mapped = set().union(*SWIFT_MODEL.values())
    require(mapped | {"gone"} == set(states), "Rust model state mapping changed")
    for swift_state, rust_states in SWIFT_MODEL.items():
        for state in rust_states:
            require(states[state]["pending"] is (swift_state in pending), f"{swift_state}: Swift/Rust pending mismatch")
    require(UNCOVERED <= pending, "unmodeled moving row must remain pending")
    return len(SWIFT_MODEL), len(cases), missing


class SidebarRowModelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.table = json.loads(TABLE.read_text(encoding="utf-8"))
        cls.swift = SWIFT.read_text(encoding="utf-8")

    def test_all_exported_edges(self):
        accepted, refused = check_model(self.table)
        self.assertEqual(accepted + refused, len(STATES) * (5 * len(AGES) + 1))
        print(f"sidebar model: {accepted + refused} cases, {accepted} transitions, {refused} refusals")

    def test_swift_coverage_inventory(self):
        covered, total, missing = check_inventory(self.table, self.swift)
        print(f"sidebar Swift state mapping: {covered}/{total}; uncovered: {', '.join(sorted(missing))}")

    def test_transition_mutants(self):
        mutations = (("live", "unlisted", "older", "gone", ["relayout"]),
                     ("creating", "listed", "same", "live", ["patch_in_place"]),
                     ("creating", "listed", "newer", "live", ["relayout", "release_name"]),
                     ("creating", "create_failed", "newer", "gone", ["relayout", "release_name"]),
                     ("gone", "interact", None, "live", ["allow"]))
        for state, event, age, target, effects in mutations:
            with self.subTest(state=state, event=event, age=age):
                table = deepcopy(self.table)
                row = next(r for r in table["transitions"] if (r["from"], r["event"], r.get("generation")) == (state, event, age))
                row.pop("refusal", None)
                row.update(to=target, effects=effects)
                with self.assertRaisesRegex(ValueError, "expected"):
                    check_model(table)

    def test_render_mutant(self):
        table = deepcopy(self.table)
        next(r for r in table["states"] if r["state"] == "creating")["render"]["interactive"] = True
        with self.assertRaisesRegex(ValueError, "creating: render contract"):
            check_model(table)

    def test_missing_duplicate_edges(self):
        table = deepcopy(self.table)
        row = table["transitions"].pop()
        with self.assertRaisesRegex(ValueError, "missing edges"):
            check_model(table)
        table["transitions"].extend((row, row))
        with self.assertRaisesRegex(ValueError, "duplicate edge"):
            check_model(table)

    def test_new_swift_state_is_uncovered(self):
        swift = self.swift.replace("case moving", "case moving\n    case reconnecting")
        with self.assertRaisesRegex(ValueError, "coverage changed.*reconnecting"):
            check_inventory(self.table, swift)

    def test_unsupported_swift_case_syntax_fails_closed(self):
        swift = self.swift.replace("case moving", "case moving, reconnecting")
        with self.assertRaisesRegex(ValueError, "unsupported SidebarRowState syntax"):
            check_inventory(self.table, swift)

    def test_pending_mismatch(self):
        swift = self.swift.replace("self == .creating", "self == .live")
        with self.assertRaisesRegex(ValueError, "pending mismatch"):
            check_inventory(self.table, swift)


if __name__ == "__main__":
    unittest.main()
