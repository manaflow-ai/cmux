//! What one connection reads of the tab kinds (server/conversation_tabs_wire.rs negotiates
//! them): the outbound projection that shows a conversation, agent session or page tab as
//! `browser`, and a closed conversation tab as a browser tab, to a connection that did not
//! negotiate its capability. It sits below the server so that `Mux`'s `list-workspaces` flight
//! (tree_reply_flight.rs) holds no server type.

use serde_json::{Value, json};

use crate::state::conversation_tabs_store::{
    CONVERSATION_KIND, ConversationTabDowngrade, conversation_tabs_present,
    downgrade_conversation_tabs,
};

/// What one connection reads of the tab kinds: the capabilities it had negotiated at one moment.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct TabProjection {
    downgrade: Option<ConversationTabDowngrade>,
    closed: bool,
}

impl TabProjection {
    /// The projection of a connection whose negotiated tab capabilities leave it `downgrade`
    /// (none when it reads every kind canonically), and which reads closed kinds when `closed`.
    pub(crate) fn new(downgrade: Option<ConversationTabDowngrade>, closed: bool) -> Self {
        Self { downgrade, closed }
    }

    /// The projection of a connection that negotiated each tab capability.
    #[cfg(test)]
    pub(crate) fn canonical() -> Self {
        Self { downgrade: None, closed: true }
    }

    /// Whether this is the projection of a connection that negotiated each tab capability: it
    /// changes nothing.
    pub(crate) fn is_canonical(self) -> bool {
        self.downgrade.is_none() && self.closed
    }

    /// Rewrites `value`, a whole control message, as this connection reads it. Returns whether
    /// anything changed.
    pub(crate) fn project(self, value: &mut Value) -> bool {
        let mut changed = false;
        if let Some(downgrade) = self.downgrade
            && conversation_tabs_present()
        {
            changed |= downgrade_conversation_tabs(value, downgrade);
        }
        if !self.closed {
            changed |= downgrade_closed_tabs(value);
        }
        changed
    }

    /// [`Self::project`] of the raw reply `{"data": data, ..}`, for a caller that holds only its
    /// `data`: the reply's other fields (`id`, `ok`) are not tab values. `data` goes into that
    /// envelope and comes back, so the rewrite is the one of the whole message, with no copy.
    pub(crate) fn project_data(self, data: &mut Value) -> bool {
        // The envelope is a map made by hand. `json!` serializes an expression into a new
        // value, which is a deep copy of `data`.
        let mut envelope = serde_json::Map::new();
        envelope.insert("data".to_owned(), data.take());
        let mut reply = Value::Object(envelope);
        let changed = self.project(&mut reply);
        *data = reply.get_mut("data").map(Value::take).unwrap_or_default();
        changed
    }
}

/// Older native apps already understand live conversation tabs, but closed
/// kinds need their own opt-in. Keep the safe metadata and browser fallback.
///
/// Closed records have a small, stable schema (`closed -> members/screens/tabs`),
/// and history rows have the `kind:closed` discriminator. Walk only those known
/// containers: resource projections and other opaque payloads are deliberately
/// left byte-for-byte untouched.
fn downgrade_closed_tabs(value: &mut Value) -> bool {
    let Some(object) = value.as_object_mut() else { return false };
    let mut changed = false;

    if let Some(closed) = object.get_mut("closed") {
        changed |= downgrade_closed_groups(closed);
    }
    if let Some(entries) = object.get_mut("entries") {
        changed |= downgrade_closed_history_entries(entries);
    }
    // Resource responses wrap `closed.list` and `history.entries.list` under
    // `result`; the older control protocol uses the same payload under
    // `data`. These are the only response envelopes we unwrap, so an opaque
    // frontend projection containing a similarly shaped object is untouched.
    for key in ["result", "data"] {
        if let Some(payload) = object.get_mut(key) {
            changed |= downgrade_closed_response_payload(payload);
        }
    }
    // Session snapshots keep closed history in `extra.state.closed`; session
    // deltas carry the same records in `changes[].value`. These are explicit
    // protocol paths, so unrelated nested frontend data remains opaque.
    if let Some(extra) = object.get_mut("extra")
        && let Some(state) = extra.get_mut("state")
        && let Some(closed) = state.get_mut("closed")
    {
        changed |= downgrade_closed_groups(closed);
    }
    if let Some(changes) = object.get_mut("changes") {
        changed |= downgrade_closed_changes(changes);
    }
    // Journal stream records wrap the same state changes under `payload`.
    // This is a known journal envelope; do not recurse through arbitrary payload fields.
    if let Some(payload) = object.get_mut("payload").and_then(Value::as_object_mut)
        && let Some(changes) = payload.get_mut("changes")
    {
        changed |= downgrade_closed_changes(changes);
    }
    // A resource stream item is itself a history row. Do not recurse into its
    // arbitrary fields; only the closed-row discriminator is a known schema.
    changed |= downgrade_closed_history_entry_object(object);
    changed
}

fn downgrade_closed_changes(value: &mut Value) -> bool {
    let Some(changes) = value.as_array_mut() else { return false };
    let mut changed = false;
    for change in changes {
        let is_closed_upsert = change.get("resource").and_then(Value::as_str) == Some("closed")
            && change.get("kind").and_then(Value::as_str) == Some("state_upsert");
        if is_closed_upsert && let Some(value) = change.get_mut("value") {
            changed |= downgrade_closed_group(value);
        }
    }
    changed
}

fn downgrade_closed_response_payload(value: &mut Value) -> bool {
    match value {
        Value::Array(items) => {
            let history = items.iter().any(|item| {
                item.get("kind").and_then(Value::as_str) == Some("closed")
                    && item.get("closed_kind").is_some()
            });
            if history {
                downgrade_closed_history_entries(value)
            } else {
                downgrade_closed_groups(value)
            }
        }
        Value::Object(_) => downgrade_closed_tabs(value),
        _ => false,
    }
}

fn downgrade_closed_groups(value: &mut Value) -> bool {
    match value {
        Value::Array(items) => {
            let mut changed = false;
            for item in items {
                changed |= downgrade_closed_group(item);
            }
            changed
        }
        Value::Object(_) => downgrade_closed_group(value),
        _ => false,
    }
}

fn downgrade_closed_group(value: &mut Value) -> bool {
    let Some(object) = value.as_object_mut() else { return false };
    if !matches!(
        object.get("kind").and_then(Value::as_str),
        Some("tab" | "screen" | "workspace" | "window" | "group")
    ) {
        return false;
    }
    let mut changed = false;
    // `public_item` exposes a group's first member at the top level and all
    // members under `members`; both contain only the closed record schema.
    for key in ["screens", "members"] {
        if let Some(children) = object.get_mut(key) {
            changed |= downgrade_closed_group_children(children);
        }
    }
    changed
}

fn downgrade_closed_group_children(value: &mut Value) -> bool {
    match value {
        Value::Array(items) => {
            let mut changed = false;
            for item in items {
                changed |= {
                    if item.get("tabs").is_some() {
                        downgrade_closed_screens(item)
                    } else {
                        downgrade_closed_group(item)
                    }
                };
            }
            changed
        }
        Value::Object(object) if object.contains_key("tabs") => downgrade_closed_screens(value),
        Value::Object(_) => downgrade_closed_group(value),
        _ => false,
    }
}

fn downgrade_closed_screens(value: &mut Value) -> bool {
    let Some(object) = value.as_object_mut() else { return false };
    let Some(tabs) = object.get_mut("tabs") else { return false };
    let Some(tabs) = tabs.as_array_mut() else { return false };
    let mut changed = false;
    for tab in tabs {
        let Some(tab) = tab.as_object_mut() else { continue };
        if tab.get("kind").and_then(Value::as_str) == Some(CONVERSATION_KIND) {
            tab.insert("kind".into(), json!("browser"));
            changed = true;
        }
    }
    changed
}

fn downgrade_closed_history_entries(value: &mut Value) -> bool {
    let Some(entries) = value.as_array_mut() else { return false };
    let mut changed = false;
    for entry in entries {
        changed |= downgrade_closed_history_entry(entry);
    }
    changed
}

fn downgrade_closed_history_entry(value: &mut Value) -> bool {
    let Some(object) = value.as_object_mut() else { return false };
    downgrade_closed_history_entry_object(object)
}

fn downgrade_closed_history_entry_object(object: &mut serde_json::Map<String, Value>) -> bool {
    if object.get("kind").and_then(Value::as_str) == Some("closed")
        && object.get("closed_kind").and_then(Value::as_str) == Some("conversation_tab")
    {
        object.insert("closed_kind".into(), json!("browser_tab"));
        true
    } else {
        false
    }
}
