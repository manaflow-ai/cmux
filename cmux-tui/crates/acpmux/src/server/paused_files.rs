//! `_acpmux/paused_files` (RFD 0144 piece 2, capability `paused-reads-v1`): the app's or phone's
//! file tree, file open, diff and search of a paused machine, answered from its replica and write journal
//! (`hub/paused_fs.rs`, `write_journal/browse.rs`) with no wake. Off unless
//! `writeJournal.servePausedReads` (and `writeJournal.enabled`) is on.
//!
//! The reply always says whether it answered. `{"answered": false, "reason": "notPaused"}`: the
//! machine runs (or the setting is off), so ask it as before. `"stale"`, `"machineOnly"` or
//! `"notText"`: only the machine can answer, so the client wakes it as before. A client of a
//! daemon without this method hears `method_not_found` and does the same; a daemon never asks a
//! client for anything new, so old clients see no change.
//!
//! Ops `read` and `diff` came after `list` and `search` under the same capability: a daemon from
//! before them answers `invalid_params`, which a client takes as not answered and wakes as before.
//!
//! The person only (their app on this machine or a paired phone): what is on a machine's disk is
//! theirs, as with `_acpmux/review_brief`.

use std::path::PathBuf;
use std::sync::Arc;

use serde_json::{Value, json};

use super::Conn;
use crate::hub::Hub;
use crate::rpc::{RpcError, method};
use crate::write_journal::browse::{ListOutcome, SearchOutcome};
use crate::write_journal::diff::{DiffOutcome, PauseDiff};
use crate::write_journal::paused::Routed;
use crate::write_journal::replica::NeedsMachine;
use crate::write_journal::replica::ReadOutcome;

/// Most hits one search returns.
pub const MAX_HITS: usize = 1000;

/// One checked request.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Ask {
    List { machine: String, path: PathBuf },
    Search { machine: String, root: PathBuf, query: String, max_hits: usize },
    Read { machine: String, path: PathBuf },
    Diff { machine: String, root: PathBuf },
}

fn bad(message: impl Into<String>) -> RpcError {
    RpcError::invalid_params(message)
}

fn text<'a>(params: &'a Value, key: &str) -> Result<&'a str, RpcError> {
    params
        .get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty() && !s.chars().any(char::is_control))
        .ok_or_else(|| bad(format!("{key} is required")))
}

fn absolute(params: &Value, key: &str) -> Result<PathBuf, RpcError> {
    let path = PathBuf::from(text(params, key)?);
    if !path.is_absolute() {
        return Err(bad(format!("{key} must be an absolute path")));
    }
    Ok(path)
}

/// `{"op": "list", "machine": M, "path": DIR}` or
/// `{"op": "search", "machine": M, "root": DIR, "query": Q, "maxHits": N}`,
/// `{"op": "read", "machine": M, "path": FILE}` or `{"op": "diff", "machine": M, "root": DIR}`.
pub(super) fn parse(params: &Value) -> Result<Ask, RpcError> {
    let machine = text(params, "machine")?.to_owned();
    match params.get("op").and_then(Value::as_str) {
        Some("list") => Ok(Ask::List { machine, path: absolute(params, "path")? }),
        Some("search") => {
            let max_hits = params
                .get("maxHits")
                .and_then(Value::as_u64)
                .map_or(200, |n| (n as usize).min(MAX_HITS));
            Ok(Ask::Search {
                machine,
                root: absolute(params, "root")?,
                query: text(params, "query")?.to_owned(),
                max_hits,
            })
        }
        Some("read") => Ok(Ask::Read { machine, path: absolute(params, "path")? }),
        Some("diff") => Ok(Ask::Diff { machine, root: absolute(params, "root")? }),
        other => Err(bad(format!(
            "op must be \"list\", \"search\", \"read\" or \"diff\", not {other:?}"
        ))),
    }
}

fn not_answered(reason: &str) -> Value {
    json!({"answered": false, "reason": reason})
}

fn needs(why: NeedsMachine) -> Value {
    not_answered(match why {
        NeedsMachine::Stale => "stale",
        NeedsMachine::MachineOnly => "machineOnly",
        NeedsMachine::NotText => "notText",
    })
}

pub(super) fn list_reply(routed: Routed<ListOutcome>) -> Value {
    match routed {
        Routed::NotPaused => not_answered("notPaused"),
        Routed::NeedsMachine(why) | Routed::Answered(ListOutcome::NeedsMachine(why)) => needs(why),
        Routed::Answered(ListOutcome::NotFound) => json!({"answered": true, "found": false}),
        Routed::Answered(ListOutcome::Entries(entries)) => json!({
            "answered": true,
            "found": true,
            "entries": entries
                .iter()
                .map(|e| json!({"name": e.name, "isDir": e.is_dir, "size": e.size}))
                .collect::<Vec<_>>(),
        }),
    }
}

pub(super) fn search_reply(routed: Routed<SearchOutcome>) -> Value {
    match routed {
        Routed::NotPaused => not_answered("notPaused"),
        Routed::NeedsMachine(why) | Routed::Answered(SearchOutcome::NeedsMachine(why)) => {
            needs(why)
        }
        Routed::Answered(SearchOutcome::Hits { hits, truncated }) => json!({
            "answered": true,
            "truncated": truncated,
            "hits": hits
                .iter()
                .map(|h| json!({"path": h.path, "line": h.line, "text": h.text}))
                .collect::<Vec<_>>(),
        }),
    }
}

pub(super) fn read_reply(routed: Routed<ReadOutcome>) -> Value {
    match routed {
        Routed::NotPaused => not_answered("notPaused"),
        Routed::NeedsMachine(why) | Routed::Answered(ReadOutcome::NeedsMachine(why)) => needs(why),
        Routed::Answered(ReadOutcome::NotFound) => json!({"answered": true, "found": false}),
        Routed::Answered(ReadOutcome::Text(text)) => {
            json!({"answered": true, "found": true, "text": text})
        }
    }
}

/// `atPause` is the folder's `git diff HEAD` when the pause could read it, else
/// `atPauseMissing` says why (`notGit`, `tooLarge`, `timedOut`, `failed`) and only that part
/// needs the machine. `sincePause` is the agent's changes since, which the daemon always has.
pub(super) fn diff_reply(routed: Routed<DiffOutcome>) -> Value {
    match routed {
        Routed::NotPaused => not_answered("notPaused"),
        Routed::NeedsMachine(why) | Routed::Answered(DiffOutcome::NeedsMachine(why)) => needs(why),
        Routed::Answered(DiffOutcome::Diff { at_pause, since_pause, changed, truncated }) => {
            let mut reply = json!({
                "answered": true,
                "sincePause": since_pause,
                "changedSincePause": changed,
                "sincePauseTruncated": truncated,
            });
            match at_pause {
                PauseDiff::Captured { text, untracked, untracked_truncated } => {
                    reply["atPause"] = json!(text);
                    reply["untrackedAtPause"] = json!(untracked);
                    reply["untrackedTruncated"] = json!(untracked_truncated);
                }
                PauseDiff::Missing(why) => reply["atPauseMissing"] = json!(why),
            }
            reply
        }
    }
}

pub(super) async fn handle(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    if !conn.person_for(hub, method::MUX_PAUSED_FILES) {
        return Err(RpcError::method_not_found(method::MUX_PAUSED_FILES));
    }
    let io = |e: std::io::Error| RpcError::new(-32000, format!("paused files: {e}"));
    match parse(params)? {
        Ask::List { machine, path } => {
            hub.paused_list_dir(&machine, &path).await.map(list_reply).map_err(io)
        }
        Ask::Search { machine, root, query, max_hits } => {
            hub.paused_search(&machine, &root, &query, max_hits).await.map(search_reply).map_err(io)
        }
        Ask::Read { machine, path } => {
            hub.paused_open(&machine, &path).await.map(read_reply).map_err(io)
        }
        Ask::Diff { machine, root } => {
            hub.paused_diff(&machine, &root).await.map(diff_reply).map_err(io)
        }
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "paused_files_tests.rs"]
mod tests;
