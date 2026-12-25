//! `HomeInboxSource`'s decisions: which owner events ask for the rows again, whether an owner reply
//! is kept (and which rows a failed Cloud read leaves in place), and each pin, place, mark-unread
//! and mute edit (whether an op is sent, the row list shown meanwhile, the ops in order). Swift
//! keeps the daemon reads and writes, the generation and the observation.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};

/// `HomeInboxRequest.Row` as far as the edits read or change it; every other key rides along.
#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
pub struct InboxRow {
    pub id: String,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pin_position: Option<u64>,
    #[serde(default)]
    pub marked_unread: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub muted: Option<bool>,
    #[serde(flatten)]
    pub rest: Map<String, Value>,
}

/// `HomeInboxRequest.Response`; rows stay as the owner sent them.
#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
pub struct InboxReply {
    #[serde(default)]
    pub rows: Vec<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cloud: Option<String>,
    #[serde(flatten)]
    pub rest: Map<String, Value>,
}

/// An owner event as `HomeInboxSource.note` reads it.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum OwnerEvent {
    /// `DaemonEvent.conversationChanged`.
    ConversationChanged,
    /// `DaemonEvent.unknown(name, _)`.
    Unknown { name: String },
    /// `DaemonEvent.cloudConversations`: the case name of the cloud event (`inboxChanged`, ...).
    Cloud { cloud: String },
}

/// Owner events after which the rows are asked again, besides `conversation-changed`.
const ROW_EVENTS: [&str; 2] = ["conversation-inbox-changed", "chief-changed"];

/// Whether `event` makes the source read the rows again.
pub fn refresh_on(is_cloud: bool, event: &OwnerEvent) -> bool {
    match event {
        OwnerEvent::ConversationChanged => !is_cloud,
        OwnerEvent::Unknown { name } => ROW_EVENTS.contains(&name.as_str()) && !is_cloud,
        OwnerEvent::Cloud { cloud } => {
            is_cloud
                && matches!(
                    cloud.as_str(),
                    "inboxChanged" | "inboxReset" | "resynced" | "subscriptionState"
                )
        }
    }
}

/// One owner reply: `None` while an edit is unanswered, else the reply to keep. A Cloud that did
/// not answer keeps the last rows and changes only the state.
pub fn accept(
    reply: &InboxReply,
    last: Option<&InboxReply>,
    pending_writes: u64,
) -> Option<InboxReply> {
    let mut next = reply.clone();
    if next.cloud.as_deref() == Some("unavailable")
        && let Some(last) = last
    {
        next.rows = last.rows.clone();
    }
    (pending_writes == 0).then_some(next)
}

/// An edit's result: the rows to show (`None`: the source has no reply, nothing to change) and the
/// ops to send in order.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Edit {
    pub rows: Option<Vec<InboxRow>>,
    pub ops: Vec<PinOp>,
}

/// One `inbox.pin` op: the row and the position it gets (`None`: after the caller's last pin or an unpin).
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct PinOp {
    pub id: String,
    pub on: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub position: Option<u64>,
}

fn first_unpinned(list: &[InboxRow]) -> usize {
    list.iter().position(|row| !row.pinned).unwrap_or(list.len())
}

/// `setPinned`: pins (after the other pins) or unpins `id` at time `now` (ms).
pub fn set_pinned(rows: Option<&[InboxRow]>, id: &str, on: bool, now: u64) -> Edit {
    if on && rows.is_some_and(|rows| rows.iter().any(|row| row.id == id && row.pinned)) {
        return Edit { rows: rows.map(<[InboxRow]>::to_vec), ops: Vec::new() };
    }
    let position = on.then_some(now);
    let mut list = rows.map(<[InboxRow]>::to_vec);
    if let Some(list) = list.as_mut() {
        if let Some(row) = list.iter_mut().find(|row| row.id == id) {
            row.pinned = on;
            row.pin_position = position;
        }
        if on && let Some(index) = list.iter().position(|row| row.id == id) {
            let row = list.remove(index);
            let at = first_unpinned(list);
            list.insert(at, row);
        }
    }
    Edit { rows: list, ops: vec![PinOp { id: id.to_owned(), on, position }] }
}

/// `place`: these rows pinned at these positions, ahead of the unpinned rows. Without rows nothing
/// is sent.
pub fn place(rows: Option<&[InboxRow]>, positions: &[(String, u64)]) -> Edit {
    let Some(rows) = rows else { return Edit { rows: None, ops: Vec::new() } };
    let mut index_by_id: HashMap<&str, usize> = HashMap::with_capacity(rows.len());
    for (i, row) in rows.iter().enumerate() {
        index_by_id.entry(row.id.as_str()).or_insert(i);
    }
    let mut placed_ids: HashSet<&str> = HashSet::with_capacity(positions.len());
    let mut pinned = Vec::with_capacity(positions.len());
    let mut ops = Vec::with_capacity(positions.len());
    for (id, position) in positions {
        placed_ids.insert(id.as_str());
        if let Some(&idx) = index_by_id.get(id.as_str())
            && let Some(orig) = rows.get(idx)
        {
            let mut row = orig.clone();
            row.pinned = true;
            row.pin_position = Some(*position);
            ops.push(PinOp { id: row.id.clone(), on: true, position: Some(*position) });
            pinned.push(row);
        }
    }
    let mut list: Vec<InboxRow> = Vec::with_capacity(rows.len());
    list.extend(rows.iter().filter(|row| !placed_ids.contains(row.id.as_str())).cloned());
    let at = first_unpinned(&list);
    list.splice(at..at, pinned);
    Edit { rows: Some(list), ops }
}

/// `adopt`: `ids` in this order at `base`, `base + 1`, ...
pub fn adopt_positions(ids: &[String], base: u64) -> Vec<(String, u64)> {
    ids.iter().enumerate().map(|(i, id)| (id.clone(), base.saturating_add(i as u64))).collect()
}

/// A mark or mute edit's result.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct FlagEdit {
    pub send: bool,
    pub rows: Option<Vec<InboxRow>>,
}

/// `setMarkedUnread`: nothing is sent when the row is missing or already so.
pub fn set_marked_unread(rows: Option<&[InboxRow]>, id: &str, on: bool) -> FlagEdit {
    let shown = |rows: Option<&[InboxRow]>| rows.map(<[InboxRow]>::to_vec);
    match rows.and_then(|rows| rows.iter().find(|row| row.id == id)) {
        Some(row) if row.marked_unread != on => {
            let mut list = shown(rows);
            if let Some(row) =
                list.as_mut().and_then(|list| list.iter_mut().find(|row| row.id == id))
            {
                row.marked_unread = on;
            }
            FlagEdit { send: true, rows: list }
        }
        _ => FlagEdit { send: false, rows: shown(rows) },
    }
}

/// `setMuted`: only a Cloud source mutes, and nothing is sent when the row is missing or already so.
pub fn set_muted(is_cloud: bool, rows: Option<&[InboxRow]>, id: &str, on: bool) -> FlagEdit {
    let shown = |rows: Option<&[InboxRow]>| rows.map(<[InboxRow]>::to_vec);
    match rows.and_then(|rows| rows.iter().find(|row| row.id == id)) {
        Some(row) if is_cloud && row.muted.unwrap_or(false) != on => {
            let mut list = shown(rows);
            if let Some(row) =
                list.as_mut().and_then(|list| list.iter_mut().find(|row| row.id == id))
            {
                row.muted = Some(on);
            }
            FlagEdit { send: true, rows: list }
        }
        _ => FlagEdit { send: false, rows: shown(rows) },
    }
}

/// `canMute`: a Cloud source and a row it lists.
pub fn can_mute(is_cloud: bool, rows: Option<&[InboxRow]>, id: &str) -> bool {
    is_cloud && rows.is_some_and(|rows| rows.iter().any(|row| row.id == id))
}
