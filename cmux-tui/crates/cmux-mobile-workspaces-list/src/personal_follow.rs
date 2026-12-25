//! A phone's copy of one Mac's `list-personal` reply, kept current by the change sets its daemon
//! puts on `personal-changed` (capability `personal-deltas-v1`) instead of a whole `list-personal`
//! after every change. The change set and how it applies are the daemon's own
//! (`cmux_layout_reducer::personal_rows`); this module decides when the phone may trust one.
//!
//! Before, the phone read `list-personal` whole after every `personal-changed`: 65 to 73 KB on the
//! wire each on a Mac with 1,200 to 1,400 workspaces, 100 times while the Mac added 100 workspaces
//! (3.48 MB, 2026-12-14). The change set of one added workspace is under 300 bytes.
//!
//! The rule is that the phone never draws from a reply that could differ from the Mac's:
//!
//! - [`PersonalFollow::load`] takes a reply only when its workspace rows are what a change set
//!   can be applied to: each has its key once and sits at its `index`. Any other reply is not
//!   followed (`None`), and the phone reads `list-personal` after each change, as it did before.
//! - [`PersonalFollow::apply`] takes an event only when it says the revision it starts from and
//!   that is the revision held, it carries a change set and nothing this build does not know, and
//!   the rows that result have the count and the order the Mac says they have; so for the room
//!   pins' change set, when the event has one (`cmux_layout_reducer::personal_pins`). Anything else is
//!   [`Step::Reread`]: the phone reads `list-personal` again. An event at or below the revision
//!   held changes nothing ([`Step::Held`]): the reply held already has it.
//!
//! One follower is one line's: a new line to the Mac (whose daemon may be another registry, with
//! revisions of its own) reads `list-personal` first and makes a new follower.

use cmux_layout_reducer::{personal_pins, personal_rows};
use serde_json::{Value, json};

/// What an event did to the reply held.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// The change set is in: the reply now, as `list-personal` would answer it.
    Applied(Vec<u8>),
    /// Nothing to do: the event is at or below the revision held.
    Held,
    /// The reply held may not be the Mac's: read `list-personal` and [`PersonalFollow::load`] it.
    Reread,
}

/// One Mac's `list-personal` reply, followed by its change sets.
#[derive(Debug)]
pub struct PersonalFollow {
    /// The reply as read (`{"ok":true,"data":{...}}`, or the bare data).
    reply: Value,
    /// Whether the personal state is under `data`.
    wrapped: bool,
    revision: u64,
}

/// The parts of a `personal-changed` event this build reads.
const EVENT_PARTS: [&str; 5] =
    ["event", "personal_revision", "previous_revision", "workspaces", "pins"];

impl PersonalFollow {
    /// The follower of `reply` (a whole `list-personal` reply), or `None` when its rows are not
    /// ones a change set applies to.
    pub fn load(reply: &[u8]) -> Option<Self> {
        let reply: Value = serde_json::from_slice(reply).ok()?;
        if reply.get("ok") == Some(&Value::Bool(false)) {
            return None;
        }
        let wrapped = reply.get("data").is_some_and(Value::is_object);
        let data = if wrapped { reply.get("data")? } else { &reply };
        let revision = data.get("personal_revision")?.as_u64()?;
        let rows = data.get("workspaces")?.as_array()?;
        for (index, row) in rows.iter().enumerate() {
            if row.get("index").and_then(Value::as_u64) != u64::try_from(index).ok() {
                return None;
            }
        }
        // Each row has its key, once: a change set of nothing applies.
        let nothing = personal_rows::changes(rows, rows)?;
        (personal_rows::apply(rows, &nothing)?.as_slice() == rows.as_slice()).then_some(Self {
            reply,
            wrapped,
            revision,
        })
    }

    /// The `personal_revision` of the reply held.
    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// The reply held, as `list-personal` would answer it.
    pub fn reply(&self) -> Vec<u8> {
        serde_json::to_vec(&self.reply).unwrap_or_default()
    }

    /// Takes one `personal-changed` event.
    pub fn apply(&mut self, event: &[u8]) -> Step {
        let Ok(event) = serde_json::from_slice::<Value>(event) else { return Step::Reread };
        let Some(parts) = event.as_object() else { return Step::Reread };
        if parts.get("event").and_then(Value::as_str) != Some("personal-changed") {
            return Step::Reread;
        }
        let Some(revision) = parts.get("personal_revision").and_then(Value::as_u64) else {
            return Step::Reread;
        };
        if revision <= self.revision {
            return Step::Held;
        }
        // A part a newer Mac added (another table's changes) is not skipped.
        if parts.keys().any(|part| !EVENT_PARTS.contains(&part.as_str())) {
            return Step::Reread;
        }
        if parts.get("previous_revision").and_then(Value::as_u64) != Some(self.revision) {
            return Step::Reread;
        }
        let Some(changes) = parts.get("workspaces") else { return Step::Reread };
        let data = if self.wrapped { self.reply.get_mut("data") } else { Some(&mut self.reply) };
        let Some(data) = data.and_then(Value::as_object_mut) else { return Step::Reread };
        let Some(rows) = data.get("workspaces").and_then(Value::as_array) else {
            return Step::Reread;
        };
        let Some(next) = personal_rows::apply(rows, changes) else { return Step::Reread };
        // The pins' change set comes with the rows' (a workspace the Mac app adds is pinned to
        // its window's room first): both go in, or neither does.
        let pins = match parts.get("pins") {
            None => None,
            Some(changes) => {
                let held = data.get("pins").and_then(Value::as_array);
                let Some(next) = held.and_then(|held| personal_pins::apply(held, changes)) else {
                    return Step::Reread;
                };
                Some(next)
            }
        };
        data.insert("workspaces".to_string(), Value::Array(next));
        if let Some(pins) = pins {
            data.insert("pins".to_string(), Value::Array(pins));
        }
        data.insert("personal_revision".to_string(), json!(revision));
        self.revision = revision;
        Step::Applied(self.reply())
    }
}

#[cfg(test)]
#[path = "personal_follow_tests.rs"]
mod tests;
