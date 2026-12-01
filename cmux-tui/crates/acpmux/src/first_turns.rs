//! How this daemon's recent sessions' first turns ended, so placement stops sending starts to a
//! host whose new sessions die before they do any work (hq `docs/handbook/
//! session-dead-at-its-first-turn.md`).
//!
//! 2026-11-30 09:40Z-10:45Z: every session started on cherry-chi-1 and cherry-chi-2 ended its
//! first turn with "the agent showed no sign of work for 10-23m; acpmux ended the turn
//! (stalledTurnEndMs)". The hosts' model front held every first request (the gateway answered
//! 429 "no non-exhausted claude accounts available", then 529), and placement kept sending them
//! new lanes. The same briefs ran elsewhere.
//!
//! `finish_turn` records each first turn's end here: failed, or answered. `_acpmux/host_health`
//! reports the verdict (`firstTurns`), and placement refuses a host while it says `dying`
//! (`placement::weigh`). One answered first turn clears it, so a host comes back on its own.

use serde_json::{Value, json};
use std::collections::VecDeque;
use std::sync::Mutex;

/// How many first turns in a row must fail for a host to count as dying.
pub const DEATHS_IN_A_ROW: usize = 3;

/// How recent the newest failure must be: an old run of failures says nothing about the host now.
pub const RECENT_MS: u64 = 30 * 60 * 1000;

/// The outcomes kept: enough for the run and a little history for the reading.
const KEPT: usize = 16;

/// One first turn's end: when, and whether it failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Outcome {
    pub at_ms: u64,
    pub died: bool,
}

/// The recent first-turn outcomes, newest last. Constant size.
#[derive(Default, Debug)]
pub struct FirstTurns {
    outcomes: VecDeque<Outcome>,
}

impl FirstTurns {
    pub fn record(&mut self, at_ms: u64, died: bool) {
        if self.outcomes.len() == KEPT {
            self.outcomes.pop_front();
        }
        self.outcomes.push_back(Outcome { at_ms, died });
    }

    /// The failures at the end of the record, newest last, back to the last answered one.
    fn run(&self) -> usize {
        self.outcomes.iter().rev().take_while(|o| o.died).count()
    }

    /// Whether new sessions here die at their first turn now: the last [`DEATHS_IN_A_ROW`] first
    /// turns all failed and the newest within [`RECENT_MS`] of `now_ms`.
    pub fn dying(&self, now_ms: u64) -> bool {
        self.run() >= DEATHS_IN_A_ROW
            && self.outcomes.back().is_some_and(|o| now_ms.saturating_sub(o.at_ms) <= RECENT_MS)
    }

    /// The reading `_acpmux/host_health` carries: `{dying, deathsInARow, lastDeathAgoMs?}`.
    pub fn reading(&self, now_ms: u64) -> Value {
        let mut v = json!({"dying": self.dying(now_ms), "deathsInARow": self.run()});
        if let Some(o) = self.outcomes.iter().rev().find(|o| o.died) {
            v["lastDeathAgoMs"] = json!(now_ms.saturating_sub(o.at_ms));
        }
        v
    }
}

static HERE: Mutex<FirstTurns> = Mutex::new(FirstTurns { outcomes: VecDeque::new() });

/// Record a first turn's end on this daemon.
pub fn record(died: bool) {
    HERE.lock().unwrap_or_else(|e| e.into_inner()).record(crate::store::now_ms(), died);
}

/// This daemon's reading, for `_acpmux/host_health`.
pub fn reading() -> Value {
    HERE.lock().unwrap_or_else(|e| e.into_inner()).reading(crate::store::now_ms())
}

/// Why placement refuses a host from its health reading `h`, when its `firstTurns` says dying.
pub fn refusal(h: &Value) -> Option<String> {
    let ft = h.get("firstTurns")?;
    if ft.get("dying").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let n = ft.get("deathsInARow").and_then(Value::as_u64).unwrap_or(DEATHS_IN_A_ROW as u64);
    let ago = ft
        .get("lastDeathAgoMs")
        .and_then(Value::as_u64)
        .map_or(String::new(), |ms| format!(", the last {}m ago", ms / 60_000));
    Some(format!(
        "its last {n} sessions died at their first turn{ago} (session-dead-at-its-first-turn); \
         it takes starts again after one answers"
    ))
}

#[cfg(test)]
#[path = "first_turns_tests.rs"]
mod tests;
