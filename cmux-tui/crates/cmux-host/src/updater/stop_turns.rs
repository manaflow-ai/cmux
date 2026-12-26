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
//! moment later. So a session counted as cut is looked at again for [`SETTLES_WITHIN`].

use std::time::Duration;

use serde_json::Value;

/// How long a cut turn has to run again before it counts as lost.
pub const SETTLES_WITHIN: Duration = Duration::from_secs(10);
/// Between two looks.
pub const LOOK_EVERY: Duration = Duration::from_secs(1);

/// The sessions acpmux names as cut by its stops at or after `since_ms`, from `acpmux --json
/// daemon status`. None when it counted no such stop (not yet, or its build does not count).
pub fn cut_at_stop(status: &str, since_ms: u64) -> Option<Vec<String>> {
    let v: Value = serde_json::from_str(status.trim()).ok()?;
    let stops = v.pointer("/updateTurns/recent")?.as_array()?;
    let mut counted = false;
    let mut names = Vec::new();
    for stop in stops {
        if stop.get("stoppedAtMs").and_then(Value::as_u64).is_none_or(|at| at < since_ms) {
            continue;
        }
        counted = true;
        let lost = stop.get("lost").and_then(Value::as_array).into_iter().flatten();
        names.extend(lost.filter_map(|s| s.get("name")?.as_str().map(str::to_owned)));
    }
    counted.then_some(names)
}

/// How many turns the restarts since `since_ms` cut for good: of the sessions in `at_restart`
/// and those acpmux names ([`cut_at_stop`]), the ones [`super::turns_lost_in`] still finds cut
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
        let cut = status.as_ref().and_then(|(_, status)| cut_at_stop(status, since_ms));
        let mut names = at_restart.to_vec();
        names.extend(cut.iter().flatten().cloned());
        let lost = if names.is_empty() {
            Some(0)
        } else {
            match acpmux(&["--json", "ls"]) {
                Some((true, ls)) => super::turns_lost_in(&ls, &names),
                _ => None,
            }
        };
        // acpmux did not run at all: another look says no more.
        if status.is_none() || (cut.is_some() && lost == Some(0)) || !again() {
            return lost;
        }
    }
}

#[cfg(test)]
#[path = "stop_turns_tests.rs"]
mod stop_turns_tests;
