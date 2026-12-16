//! The personal workspace rows' changes on a `subscribe` stream (`personal-deltas-v1`): a client
//! that holds a `list-personal` reply is sent the rows that were added, removed or moved since,
//! on the `personal-changed` event itself, instead of reading the whole reply after each one.
//!
//! Before, a phone read `list-personal` whole after every `personal-changed`: on a Mac with 1,204
//! workspaces, 100 workspaces added at the bottom cost it 100 replies and 3.48 MB on the wire
//! (2026-12-14), where the row of one added workspace is under 300 bytes. `list-personal {known}`
//! (`list-personal-known-v1`) only saves the read when nothing personal changed.
//!
//! For a subscriber that said the capability, `personal-changed` is
//! `{"event":"personal-changed","personal_revision","previous_revision","workspaces":{...}}`:
//!
//! - `previous_revision`: the `personal_revision` this subscription was last told (when it
//!   started, or by its last `personal-changed`). A client applies the event only when that is the
//!   revision of the reply it holds; it ignores an event whose `personal_revision` is not above
//!   the one it holds, and reads `list-personal` for any other.
//! - `workspaces`: the change set of the reply's `workspaces`
//!   (`cmux_layout_reducer::personal_rows`). It is left out when the change is not one of their
//!   order and of the room pins alone: a session, profile, group, terminal or browser profile
//!   record changed, or a workspace row that stays changed its group or theme. It is also left out
//!   when the client's rows are not numbered by their place (`index` 0, 1, 2, ...) before and
//!   after: a remote device that may not see an incognito workspace gets the rows after it with
//!   the places they have on the Mac, and a change set says no `index`. The client reads
//!   `list-personal` then, as it did.
//! - `pins`: the change set of the reply's `pins` (`cmux_layout_reducer::personal_pins`), beside
//!   `workspaces` and only with it, when a pin changed. The Mac app pins a new workspace to its
//!   window's room before it creates it, so a workspace added from the Mac changes both: without
//!   this part each such add was a whole `list-personal` read (31 and 30 of them, 1.74 and 1.89 MB,
//!   for two bursts of 50 adds on a pair, 2026-12-14).
//!
//! Nothing here trusts a commit path to say what it wrote: the change set is the difference
//! between the reply this subscription was last told and the one `list-personal` answers this
//! client now, read when the event is about to be written. Both are the client's own view: a
//! remote device's leaves out what it may not see, as its `list-personal` does
//! (`incognito_remote::prune_reply`). One event can cover several commits, and an event that
//! finds nothing new says the revision it already said.

use cmux_layout_reducer::{personal_pins, personal_rows};
use serde_json::{Value, json};

use crate::Mux;

/// A subscriber that says this in `set-client-info` before `subscribe` gets `personal-changed`
/// with `previous_revision` and, when the change is one of the workspace rows' order, their
/// change set. `identify` lists it.
pub(crate) const PERSONAL_DELTAS_CAPABILITY: &str = "personal-deltas-v1";

/// What `list-personal` answers one client: its `personal_revision`, its `workspaces`, its `pins`,
/// and every other part as one value.
struct View {
    revision: u64,
    workspaces: Vec<Value>,
    pins: Vec<Value>,
    /// Each row's `index` is its place in `workspaces`: what a client that applies a change set
    /// numbers them (`personal_rows::apply`).
    numbered_by_place: bool,
    rest: Value,
}

impl View {
    fn read(mux: &Mux, client: u64) -> Option<Self> {
        let mut reply = serde_json::to_value(mux.personal_snapshot().ok()?).ok()?;
        super::super::incognito_remote::prune_reply(mux, client, &mut reply);
        let parts = reply.as_object_mut()?;
        let revision = parts.remove("personal_revision")?.as_u64()?;
        let Value::Array(workspaces) = parts.remove("workspaces")? else { return None };
        let Value::Array(pins) = parts.remove("pins")? else { return None };
        let numbered_by_place = workspaces.iter().enumerate().all(|(place, row)| {
            row.get("index").and_then(Value::as_u64) == u64::try_from(place).ok()
        });
        Some(Self { revision, workspaces, pins, numbered_by_place, rest: reply })
    }
}

/// What one subscription was last told of the personal state.
pub(super) struct Follower {
    client: u64,
    /// None when it could not be read: the next event says no revision it starts from.
    held: Option<View>,
}

impl Follower {
    /// The follower of a subscription `client` starts now: a `list-personal` it reads after its
    /// `subscribe` is this state or a later one.
    pub(super) fn start(mux: &Mux, client: u64) -> Self {
        Self { client, held: View::read(mux, client) }
    }

    /// The `personal-changed` event for what was written since this subscription was last told.
    /// `personal_revision` is the event's own revision when the state cannot be read now.
    pub(super) fn changed(&mut self, mux: &Mux, personal_revision: u64) -> Value {
        let Some(now) = View::read(mux, self.client) else {
            self.held = None;
            return personal_changed_json(personal_revision, None, None);
        };
        let previous = self.held.as_ref().map(|held| held.revision);
        // Both change sets or neither: a client applies an event whole or reads the reply.
        let (changes, why_none) = match &self.held {
            None => (None, "nothing held".to_string()),
            Some(held) if held.rest != now.rest => {
                (None, format!("other parts changed ({})", differing_parts(&held.rest, &now.rest)))
            }
            Some(held) if !(held.numbered_by_place && now.numbered_by_place) => {
                (None, "rows not numbered by their place".to_string())
            }
            Some(held) => {
                let pins = if held.pins == now.pins {
                    Some(None)
                } else {
                    personal_pins::changes(&held.pins, &now.pins).map(Some)
                };
                match (personal_rows::changes(&held.workspaces, &now.workspaces), pins) {
                    (Some(rows), Some(pins)) => (Some((rows, pins)), String::new()),
                    (None, _) => {
                        (None, "a row that stays changed, or a row has no key".to_string())
                    }
                    (_, None) => (None, "the pins have no change set".to_string()),
                }
            }
        };
        let event = personal_changed_json(now.revision, previous, changes);
        // One line per event, so a run can say which adds cost the client a whole `list-personal`
        // read and why (a pair read it whole 38 times for 100 workspaces added, 2026-12-15, and
        // nothing named the cause). Part names and counts only.
        eprintln!(
            "personal-changed: client {} revision {}->{} change set {} rows {}->{} pins {}->{} bytes {}",
            self.client,
            previous.map_or_else(|| "none".to_string(), |revision| revision.to_string()),
            now.revision,
            if why_none.is_empty() { "sent".to_string() } else { format!("left out: {why_none}") },
            self.held.as_ref().map_or(0, |held| held.workspaces.len()),
            now.workspaces.len(),
            self.held.as_ref().map_or(0, |held| held.pins.len()),
            now.pins.len(),
            event.to_string().len(),
        );
        self.held = Some(now);
        event
    }
}

/// The names of the parts (`sessions`, `profiles`, `groups`, `terminals`, ...) that differ.
fn differing_parts(before: &Value, after: &Value) -> String {
    let (Some(before), Some(after)) = (before.as_object(), after.as_object()) else {
        return "not an object".to_string();
    };
    let mut names: Vec<&str> = before
        .keys()
        .chain(after.keys())
        .filter(|name| before.get(name.as_str()) != after.get(name.as_str()))
        .map(String::as_str)
        .collect();
    names.sort_unstable();
    names.dedup();
    names.join(", ")
}

/// `changes`: the workspace rows' change set and, when a pin changed, the pins'.
fn personal_changed_json(
    revision: u64,
    previous: Option<u64>,
    changes: Option<(Value, Option<Value>)>,
) -> Value {
    let mut event = json!({
        "event": "personal-changed",
        "personal_revision": revision,
    });
    if let (Some(previous), Some(parts)) = (previous, event.as_object_mut()) {
        parts.insert("previous_revision".to_string(), json!(previous));
        if let Some((workspaces, pins)) = changes {
            parts.insert("workspaces".to_string(), workspaces);
            if let Some(pins) = pins {
                parts.insert("pins".to_string(), pins);
            }
        }
    }
    event
}
