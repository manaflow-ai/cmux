//! The `home_service` area: the rules of Home's conversation list (CmuxNextApp's `HomeService`):
//! whether a changed head applies, reloads the list or is skipped, where it sorts, which listed
//! heads a reload keeps the newer known copy of, and whether a read cursor moves. The app keeps
//! the list and the daemon calls; it sends only the revs and stamps these rules read.

use crate::ops::{OpError, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;

/// This area's op names (without the `home_service.` prefix).
pub const OPS: &[&str] =
    &["list_update_plan", "list_insert_index", "list_merge_plan", "mark_read_plan"];

/// What a head change does to the list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdatePlan {
    /// `reload` (the head is unknown), `skip` (not newer) or `apply`.
    pub action: &'static str,
    /// A gap in revs: the list reloads as well as applying.
    pub reload: bool,
}

/// `updateList`'s decision: `known_rev` is the listed head's rev, if the list has it.
pub fn list_update_plan(known_rev: Option<u64>, event_rev: u64) -> UpdatePlan {
    match known_rev {
        None => UpdatePlan { action: "reload", reload: true },
        Some(known) if event_rev <= known => UpdatePlan { action: "skip", reload: false },
        Some(known) => UpdatePlan { action: "apply", reload: event_rev > known + 1 },
    }
}

/// Where a head stamped `updated_at` goes in a list ordered newest first: before the first head
/// not newer than it, else at the end.
pub fn list_insert_index(updated_ats: &[String], updated_at: &str) -> usize {
    updated_ats
        .iter()
        .position(|existing| existing.as_str() <= updated_at)
        .unwrap_or(updated_ats.len())
}

/// A reload's merge: per listed head, whether the known copy (same id, newer rev) stays.
pub fn list_merge_plan(current: &[(String, u64)], listed: &[(String, u64)]) -> Vec<bool> {
    let known: HashMap<&str, u64> = current.iter().map(|(id, rev)| (id.as_str(), *rev)).collect();
    listed.iter().map(|(id, rev)| known.get(id.as_str()).is_some_and(|known| known > rev)).collect()
}

/// Whether reading up to `seq` moves a cursor that stands at `cursor`.
pub fn mark_read_plan(cursor: u64, seq: u64) -> bool {
    seq > cursor
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UpdateReq {
    #[serde(default)]
    known_rev: Option<u64>,
    event_rev: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct InsertReq {
    updated_ats: Vec<String>,
    updated_at: String,
}

#[derive(Deserialize)]
struct Head {
    id: String,
    rev: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MergeReq {
    #[serde(default)]
    current: Vec<Head>,
    #[serde(default)]
    listed: Vec<Head>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReadReq {
    cursor: u64,
    seq: u64,
}

pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "list_update_plan" => {
            let r: UpdateReq = parse(request)?;
            reply(&list_update_plan(r.known_rev, r.event_rev))
        }
        "list_insert_index" => {
            let r: InsertReq = parse(request)?;
            reply(&serde_json::json!({ "index": list_insert_index(&r.updated_ats, &r.updated_at) }))
        }
        "list_merge_plan" => {
            let r: MergeReq = parse(request)?;
            let pair =
                |heads: Vec<Head>| heads.into_iter().map(|h| (h.id, h.rev)).collect::<Vec<_>>();
            reply(
                &serde_json::json!({ "keepKnown": list_merge_plan(&pair(r.current), &pair(r.listed)) }),
            )
        }
        "mark_read_plan" => {
            let r: ReadReq = parse(request)?;
            reply(&serde_json::json!({ "moves": mark_read_plan(r.cursor, r.seq) }))
        }
        _ => Err(OpError::Unknown),
    }
}
