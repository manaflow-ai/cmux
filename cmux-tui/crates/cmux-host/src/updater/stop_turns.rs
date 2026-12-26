//! The turns an update's restarts cut, for the swap's `turns_lost` ([`super::look`]).
//!
//! The updater lists the sessions mid-turn before it restarts acpmux
//! ([`super::Pending::turns_at_restart`]). A message that comes after that list and before
//! acpmux stops is not on it: on 2026-12-26 acpmux logged "the restart before this start cut
//! 1 turn(s)" for one, and the swap reported `turns_lost: 0`. acpmux notes its own sessions
//! mid-turn at the very stop and names the ones its next daemon did not keep (acpmux
//! `update_turns.rs`, `updateTurns` in `daemon status`), so the count reads those too.
//!
//! Such a message can still run: the next daemon starts it again from the chat's inbox a
//! moment later. So a session counted as cut is looked at again for [`SETTLES_WITHIN`], and one
//! whose last turn ended after the stop is not lost, however short that turn was
//! ([`ended_since`]).
//!
//! Limit: a second message, sent within those seconds and answered while the first stays lost,
//! ends the session's last turn after the stop too, so that lost turn counts as 0.

use std::collections::BTreeMap;
use std::time::Duration;

use serde_json::Value;

/// How long a cut turn has to run again before it counts as lost.
pub const SETTLES_WITHIN: Duration = Duration::from_secs(10);
/// Between two looks.
pub const LOOK_EVERY: Duration = Duration::from_secs(1);

/// How acpmux words the end of a turn a restart cut (its `lastTurn`): no end of its own.
const CUT_WORDS: [&str; 2] = ["outcome_unknown", "daemon.restarting"];

/// acpmux's own count of its stops since the flip.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Stops {
    /// The first of them, in ms since the epoch.
    pub first_ms: u64,
    /// The sessions they cut, by name, each with the last stop that names it, in ms.
    pub cut: BTreeMap<String, u64>,
}

impl Stops {
    /// The stop an answer in session `name` must come after: the last one that cut it, or the
    /// first of all for a session only the updater listed. Measured against the first alone, an
    /// answer between two stops would hide the message the second one cut.
    fn stop_of(&self, name: &str) -> u64 {
        self.cut.get(name).copied().unwrap_or(self.first_ms)
    }
}

/// The stops acpmux counted at or after `since_ms`, from `acpmux --json daemon status`. None
/// when it counted no such stop (not yet, or its build does not count).
pub fn stops_since(status: &str, since_ms: u64) -> Option<Stops> {
    let v: Value = serde_json::from_str(status.trim()).ok()?;
    let stops = v.pointer("/updateTurns/recent")?.as_array()?;
    let mut out: Option<Stops> = None;
    for stop in stops {
        let Some(at) = stop.get("stoppedAtMs").and_then(Value::as_u64) else { continue };
        if at < since_ms {
            continue;
        }
        let out = out.get_or_insert(Stops { first_ms: at, cut: BTreeMap::new() });
        out.first_ms = out.first_ms.min(at);
        let lost = stop.get("lost").and_then(Value::as_array).into_iter().flatten();
        for name in lost.filter_map(|s| s.get("name")?.as_str()) {
            let last = out.cut.entry(name.to_owned()).or_insert(at);
            *last = (*last).max(at);
        }
    }
    out
}

/// Whether session `name` of `acpmux --json ls` ended a turn at or after `stop_ms`, and not as
/// one the restart cut: its message was answered (or failed by itself), so nothing was lost.
/// Its status alone does not say so: a short answer can end before the first look.
pub fn ended_since(ls: &str, name: &str, stop_ms: u64) -> bool {
    let Ok(v) = serde_json::from_str::<Value>(ls.trim()) else { return false };
    let rows = v.get("sessions").and_then(Value::as_array).into_iter().flatten();
    let own = rows
        .filter(|s| s.get("peer").is_none())
        .find(|s| s.get("name").and_then(Value::as_str) == Some(name));
    let Some(last) = own.and_then(|s| s.get("lastTurn")) else { return false };
    let word = |key: &str| last.get(key).and_then(Value::as_str);
    last.get("endedAt").and_then(Value::as_u64).is_some_and(|at| at >= stop_ms)
        && !["detail", "errorKind", "errorCode"]
            .into_iter()
            .filter_map(word)
            .any(|w| CUT_WORDS.contains(&w))
}

/// How many turns the restarts since `since_ms` cut for good: of the sessions in `at_restart`
/// and those acpmux names ([`stops_since`]), the ones [`super::turns_lost_in`] still finds cut
/// when `again` (one wait, false past the bound) says to stop. None when the session list was
/// needed and could not be read.
pub fn count(
    at_restart: &[String],
    since_ms: u64,
    mut acpmux: impl FnMut(&[&str]) -> Option<(bool, String)>,
    mut again: impl FnMut() -> bool,
) -> Option<u32> {
    loop {
        let status = acpmux(&["--json", "daemon", "status"]);
        let stops = status.as_ref().and_then(|(_, status)| stops_since(status, since_ms));
        let mut names = at_restart.to_vec();
        names.extend(stops.iter().flat_map(|s| s.cut.keys().cloned()));
        let lost = if names.is_empty() {
            Some(0)
        } else {
            match acpmux(&["--json", "ls"]) {
                Some((true, ls)) => {
                    if let Some(stops) = &stops {
                        names.retain(|name| !ended_since(&ls, name, stops.stop_of(name)));
                    }
                    super::turns_lost_in(&ls, &names)
                }
                _ => None,
            }
        };
        // acpmux did not run at all: another look says no more.
        if status.is_none() || (stops.is_some() && lost == Some(0)) || !again() {
            return lost;
        }
    }
}

#[cfg(test)]
#[path = "stop_turns_tests.rs"]
mod stop_turns_tests;
