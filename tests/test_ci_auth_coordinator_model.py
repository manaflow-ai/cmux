#!/usr/bin/env python3
"""Verify sign-out ordering and restore ownership in the exported auth model.

The table samples one live flow/read/recovery and, in two states, one capture.
This test does not infer concrete ticket validity, effect payloads or transitions
out of undeclared destination states. The compiled reducer tests own those.
"""
from __future__ import annotations

from copy import deepcopy
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
TABLE = ROOT / "schemas/auth-coordinator/table.json"
SOURCE = "cmux-tui/crates/cmux-auth-coordinator/src/coordinator/mod.rs"
# Name the implementation and generator for affected-test selection.
GENERATOR = "cmux-tui/crates/cmux-auth-coordinator/src/coordinator/table.rs"
SESSION = "cmux-tui/crates/cmux-auth-coordinator/src/coordinator/session.rs"
RESTORE = "cmux-tui/crates/cmux-auth-coordinator/src/coordinator/restore.rs"
TEAMS = "cmux-tui/crates/cmux-auth-coordinator/src/coordinator/teams.rs"
SIGN_IN = "cmux-tui/crates/cmux-auth-coordinator/src/coordinator/sign_in.rs"
STATE = "cmux-tui/crates/cmux-auth-coordinator/src/coordinator/state.rs"
EVENT = "cmux-tui/crates/cmux-auth-coordinator/src/event.rs"
SESSIONS = {"signed_out", "restoring", "restoring_signed_in", "signed_in"}
RESTORES = {"idle", "running"}
TEAM_STATES = {"loaded", "unloaded"}
RESTORE_ANSWERS = {
    "tokens_probed", "token_storage_availability", "probe_retry_due",
    "cached_session_validated", "surviving_refresh_token_read",
    "stale_session_cleared", "auto_login_finished",
}
REQUEST_EFFECTS = (
    "cancel_in_flight_work", "notify_session_will_transition",
    "publish_session_identity", "clear_phase_dampers",
    "capture_teardown_credentials_and_clear_local_session",
)
CLEAR_EFFECTS = (
    "end_sign_out_credential_capture", "log_sign_out", "clear_cached_user",
    "clear_session_cache", "persist_selected_team", "publish_session_identity",
    "wait_for_post_sign_in_hooks", "server_teardown",
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def parts(name):
    fields = name.split("/")
    require(len(fields) == 3 or (len(fields) == 4 and fields[3] == "capturing"),
            f"unknown auth state: {name}")
    session, restore, teams = fields[:3]
    require(session in SESSIONS and restore in RESTORES and teams in TEAM_STATES,
            f"unknown auth region: {name}")
    return session, restore, teams, len(fields) == 4


def ordered(effects, required):
    """Each required effect occurs once, in the specified relative order."""
    if any(effects.count(effect) != 1 for effect in required):
        return False
    indices = [effects.index(effect) for effect in required]
    return indices == sorted(indices)


def check(table):
    require(table["version"] == 1 and table["source"] == SOURCE, "unsupported model source/version")
    states = {state["state"]: state for state in table["states"]}
    events = set(table["events"])
    require(len(states) == len(table["states"]) and len(events) == len(table["events"]),
            "duplicate state or event")
    require(events >= RESTORE_ANSWERS | {"restore_launch", "restore_foreground",
                                       "sign_out_requested", "sign_out_local_cleared"},
            "required event absent")
    require({parts(name) for name in states} >=
            {(s, r, t, False) for s in SESSIONS for r in RESTORES for t in TEAM_STATES},
            "noncapturing sample domain incomplete")
    require(any(parts(name)[3] for name in states), "capture samples absent")
    for name, meta in states.items():
        session, _, teams, capturing = parts(name)
        authenticated = session in {"signed_in", "restoring_signed_in"}
        require(meta["isAuthenticated"] is authenticated, f"{name}: authenticated metadata")
        require(meta["isRestoringSession"] is (session in {"restoring", "restoring_signed_in"}),
                f"{name}: restoring metadata")
        require(meta["teamScope"] is (authenticated and teams == "loaded" and not capturing),
                f"{name}: team scope metadata")
        if capturing:
            require(meta["tokenTransition"] is True, f"{name}: token transition during capture")

    seen = set()
    accepted = refused = 0
    for row in table["transitions"]:
        origin, event = row["from"], row["event"]
        key = (origin, event)
        label = f"{origin} / {event}"
        require(origin in states and event in events and key not in seen, f"{label}: invalid matrix row")
        seen.add(key)
        session, restore, _, capturing = parts(origin)
        refusal = row.get("refusal")
        if "refusal" in row:
            require(isinstance(refusal, str) and refusal in table["refusals"] and
                    "to" not in row and "effects" not in row, f"{label}: malformed refusal")
            target, effects = origin, []
            refused += 1
        else:
            target, effects = row["to"], row["effects"]
            require(isinstance(effects, list), f"{label}: malformed effects")
            accepted += 1
        next_session, next_restore, next_teams, next_capture = parts(target)

        if event == "sign_out_requested":
            require(refusal is None and next_session == session and next_restore == restore and
                    next_teams == "unloaded" and next_capture and ordered(effects, REQUEST_EFFECTS) and
                    effects[0] == REQUEST_EFFECTS[0] and effects[-1] == REQUEST_EFFECTS[-1],
                    f"{label}: sign-out must revoke scope and announce before credential capture")
            if states[origin]["teamScope"]:
                require("publish_team_scope" in effects and
                        effects.index("publish_team_scope") < effects.index(REQUEST_EFFECTS[-1]),
                        f"{label}: team scope revocation missing")
        if event == "sign_out_local_cleared":
            if capturing:
                require(refusal is None and next_session == "signed_out" and
                        next_teams == "unloaded" and not next_capture and
                        ordered(effects, CLEAR_EFFECTS) and effects[-1] == "server_teardown",
                        f"{label}: single-capture local clear must precede server teardown")
            else:
                require(refusal == "unknown_sign_out_capture", f"{label}: unsolicited clear")
        if event in {"restore_launch", "restore_foreground"}:
            expected, forbidden = (("probe_stored_tokens", "join_restore") if restore == "idle"
                                   else ("join_restore", "probe_stored_tokens"))
            require(refusal is None and next_restore == "running" and expected in effects and
                    forbidden not in effects, f"{label}: restore ownership")
        if event in RESTORE_ANSWERS and restore == "idle":
            require(refusal == "stale_restore", f"{label}: idle restore answer")
        if capturing and event != "sign_out_local_cleared":
            require(next_capture, f"{label}: lost capture")
        if not capturing and event != "sign_out_requested":
            require(not next_capture, f"{label}: unexpected capture")
        if "server_teardown" in effects:
            require(event == "sign_out_local_cleared", f"{label}: unexpected teardown")
        if REQUEST_EFFECTS[-1] in effects:
            require(event == "sign_out_requested", f"{label}: unexpected credential capture")

    missing = {(s, e) for s in states for e in events} - seen
    require(not missing, f"missing pairs: {sorted(missing)}")
    return accepted, refused


class AuthModelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.table = json.loads(TABLE.read_text(encoding="utf-8"))

    def test_exported_auth_contract(self):
        accepted, refused = check(self.table)
        print(f"auth model: {accepted + refused} sample edges, {accepted} accepted, {refused} refused")

    def test_sign_out_effect_order_and_scope(self):
        for fault in ("order", "scope", "missing_scope_effect"):
            with self.subTest(fault=fault):
                table = deepcopy(self.table)
                row = next(r for r in table["transitions"]
                           if r["from"] == "signed_in/idle/loaded" and r["event"] == "sign_out_requested")
                if fault == "order":
                    row["effects"][0], row["effects"][1] = row["effects"][1], row["effects"][0]
                elif fault == "scope":
                    row["to"] = "signed_in/idle/loaded/capturing"
                else:
                    row["effects"].remove("publish_team_scope")
                with self.assertRaisesRegex(ValueError, "sign-out must revoke|scope revocation missing"):
                    check(table)

    def test_clear_requires_capture_and_local_first(self):
        table = deepcopy(self.table)
        row = next(r for r in table["transitions"]
                   if r["from"] == "signed_in/idle/loaded" and r["event"] == "sign_out_local_cleared")
        row.pop("refusal")
        row.update(to="signed_out/idle/unloaded", effects=[])
        with self.assertRaisesRegex(ValueError, "unsolicited clear"):
            check(table)
        table = deepcopy(self.table)
        row = next(r for r in table["transitions"]
                   if r["from"] == "signed_in/idle/unloaded/capturing" and r["event"] == "sign_out_local_cleared")
        row["effects"].insert(0, row["effects"].pop())
        with self.assertRaisesRegex(ValueError, "local clear must precede"):
            check(table)

    def test_restore_owner_and_capture_lifetime(self):
        for origin, event, change, reason in (
            ("signed_in/running/loaded", "restore_launch", {"effects": ["probe_stored_tokens"]}, "restore ownership"),
            ("signed_in/idle/loaded", "tokens_probed",
             {"to": "signed_in/idle/loaded", "effects": ["validate_cached_session"]}, "idle restore answer"),
            ("signed_in/idle/unloaded/capturing", "restore_launch",
             {"to": "signed_in/running/unloaded"}, "lost capture"),
        ):
            with self.subTest(origin=origin, event=event):
                table = deepcopy(self.table)
                row = next(r for r in table["transitions"] if (r["from"], r["event"]) == (origin, event))
                row.pop("refusal", None)
                row.update(change)
                with self.assertRaisesRegex(ValueError, reason):
                    check(table)

    def test_metadata_and_completeness(self):
        table = deepcopy(self.table)
        next(s for s in table["states"] if s["state"] == "signed_in/idle/unloaded/capturing")["teamScope"] = True
        with self.assertRaisesRegex(ValueError, "team scope metadata"):
            check(table)
        table = deepcopy(self.table)
        table["transitions"].pop()
        with self.assertRaisesRegex(ValueError, "missing pairs"):
            check(table)


if __name__ == "__main__":
    unittest.main()
