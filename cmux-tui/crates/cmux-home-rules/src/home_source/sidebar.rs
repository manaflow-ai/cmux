//! `HomeSidebarSource`'s deleted conversations and `HomeInboxSource`'s read timeout.
//!
//! As in Messages' Recently Deleted a deleted conversation still exists: it stays hidden until a
//! message newer than the one it had when deleted, and Show Hidden Conversations lists them all.

use crate::ops::{OpError, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeMap;

/// A listed row: its id and newest message.
#[derive(Debug, Clone, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SeqRow {
    pub id: String,
    pub last_seq: u64,
}

/// `HomeSidebarSource.shows`: the rows deleted with no newer message since, in list order.
pub fn hidden_rows(rows: &[SeqRow], hidden: &BTreeMap<String, u64>) -> Vec<String> {
    rows.iter()
        .filter(|row| hidden.get(&row.id).is_some_and(|seq| row.last_seq <= *seq))
        .map(|row| row.id.clone())
        .collect()
}

/// The deleted conversations after Undo (`id`) or Show Hidden Conversations (no `id`), and how
/// many were listed again.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Unhidden {
    pub hidden: BTreeMap<String, u64>,
    pub removed: usize,
}

/// `HomeSidebarSource.unhide(_:)` and `unhideAll()`.
pub fn unhide(mut hidden: BTreeMap<String, u64>, id: Option<&str>) -> Unhidden {
    match id {
        Some(id) => {
            let removed = usize::from(hidden.remove(id).is_some());
            Unhidden { hidden, removed }
        }
        None => Unhidden { removed: hidden.len(), hidden: BTreeMap::new() },
    }
}

/// `HomeInboxSource.read`: the Cloud rows are every page of the inbox, read by the daemon within
/// its budget plus one page's read, so they wait the Cloud's network timeout; the local rows answer
/// at once (no timeout of their own).
pub fn inbox_read_timeout(owners: &[String]) -> bool {
    owners.iter().any(|owner| owner == "cloud")
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct HiddenRequest {
    rows: Vec<SeqRow>,
    hidden: BTreeMap<String, u64>,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct UnhideRequest {
    id: Option<String>,
    hidden: BTreeMap<String, u64>,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct TimeoutRequest {
    owners: Vec<String>,
}

pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "hiddenRows" => {
            let req: HiddenRequest = parse(request)?;
            reply(&json!({ "hidden": hidden_rows(&req.rows, &req.hidden) }))
        }
        "unhide" => {
            let req: UnhideRequest = parse(request)?;
            reply(&unhide(req.hidden, req.id.as_deref()))
        }
        "inboxReadTimeout" => {
            let req: TimeoutRequest = parse(request)?;
            reply(&json!({ "networkTimeout": inbox_read_timeout(&req.owners) }))
        }
        _ => Err(OpError::Unknown),
    }
}
