//! The local row and its optional peer form share one bounded conversion.
use super::super::{Hub, Session};
use acpmux_book::index::{ForkOf, MAX_TITLE_BYTES, RowKey, Summary};
use serde_json::{Map, Value};
use std::io;

const TEXT_CHARS: usize = 160;
/// Applies to each summary list, including names, URLs, warnings and tag ids.
const LIST_ITEMS: usize = 8;
/// The summary extra's count of a row's `heldMessages` (absent at 0).
pub(crate) const HELD_COUNT: &str = "heldCount";
const EXTRA_KEYS: &[&str] = &[
    "name",
    "handle",
    // The chat's own icon (`session_icon.rs`); an image is left to the full summary.
    "icon",
    "shortName",
    "indicator",
    "titleSource",
    "lastPrompt",
    "model",
    "cwd",
    "family",
    "agentSessionId",
    "startedBy",
    // Who launched it, and from which machine (`hub/created_by.rs`): a hub listing's remote row
    // names its launcher fleet-wide (RFD 0220 B6's workaround ledger).
    "createdBy",
    "createdMs",
    "preview",
    "subagentsRunning",
    "subagentNames",
    "recentSubagents",
    "subagentsSeen",
    "commandsRunning",
    "pullRequests",
    "usageWarnings",
    "lastMessage",
    "lane",
    // An ephemeral one-shot (`server/ephemeral.rs`): a lane recomputed from this row still
    // requires an open (`views::sidebar_requires_open`), and a client can count background work.
    "ephemeral",
    "turn",
    "tags",
    "effort",
    "createdAt",
    "inputSince",
    "lastTurn",
    "pendingPermissions",
    "waitingOn",
    "seenSeq",
    "gitBranch",
    "pullRequest",
    "forkSeq",
    "queued",
    "waitsForSlot",
    "turnCount",
    "retry",
    "retryDeciding",
    "lifecycleReceipt",
    "stale",
    // What it costs its machine now, versioned (`residency.rs`): the list counts resident chats.
    "residency",
    "watching",
    "loopEpisode",
    "coldArchive",
    "autoSession",
    "waitingPrompt",
    "since",
    "stuckError",
    "stuckSince",
];

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn json(value: &impl serde::Serialize) -> io::Result<Box<serde_json::value::RawValue>> {
    serde_json::value::to_raw_value(value).map_err(io::Error::other)
}

fn cut(text: &mut String, chars: usize) {
    if text.chars().count() > chars {
        *text = text.chars().take(chars.saturating_sub(1)).collect();
        text.push('…');
    }
}

fn cut_title(text: &mut String) {
    cut(text, TEXT_CHARS);
    if text.len() > MAX_TITLE_BYTES {
        let mut end = MAX_TITLE_BYTES.saturating_sub('…'.len_utf8());
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        text.truncate(end);
        text.push('…');
    }
}

fn cut_values(value: &mut Value) {
    match value {
        Value::String(text) => cut(text, TEXT_CHARS),
        Value::Array(values) => {
            values.truncate(LIST_ITEMS);
            for value in values {
                cut_values(value);
            }
        }
        Value::Object(values) => {
            for value in values.values_mut() {
                cut_values(value);
            }
        }
        _ => {}
    }
}

fn retain(value: Option<&mut Value>, keys: &[&str]) {
    if let Some(Value::Object(values)) = value {
        values.retain(|key, _| keys.contains(&key.as_str()));
    }
}

/// A handle derived from the session id costs the row bytes and says nothing a reader cannot
/// derive itself (`session_handle::display`, `session_handle::matches`), so only a given one rides.
fn derived_handle(row: &Map<String, Value>, value: &Value) -> bool {
    let id = row.get("sessionId").and_then(Value::as_str);
    match (id, value.as_str()) {
        (Some(id), Some(handle)) => crate::session_handle::default_handle(id) == handle,
        _ => value.is_null(),
    }
}

/// An extra key whose value a reader already assumes when it is absent, so the summary drops it.
fn implied_extra(row: &Map<String, Value>, key: &str, value: &Value) -> bool {
    match key {
        "handle" => derived_handle(row, value),
        "icon" => value.get("kind").and_then(Value::as_str) == Some("image"),
        // Every chat's row carries `autoSession` (#54159), Auto off on almost all; the
        // off default is what a reader assumes when it is absent, and its ~90 bytes in
        // both forms push a full row past MAX_SUMMARY_BYTES. Nulls say the same as a missing key.
        "autoSession" => *value == crate::auto_session::record::AutoRecord::row_of(None),
        _ => false,
    }
}

fn selected_extra(row: &Map<String, Value>, state: &str) -> Value {
    let mut values: Map<String, Value> = row
        .iter()
        .filter(|(key, value)| {
            EXTRA_KEYS.contains(&key.as_str())
                && !said_nothing(value)
                && !implied_extra(row, key, value)
        })
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    // Status describes the session; state may instead say stuck or stopping.
    // Ordinary rows need no second copy of the same string on the wire.
    if let Some(status) = row.get("status").and_then(Value::as_str)
        && status != state
    {
        values.insert("status".into(), Value::String(status.to_owned()));
    }
    retain(values.get_mut("lastMessage"), &["role", "text"]);
    retain(values.get_mut("lane"), &["state", "since", "error", "step", "title", "requiresOpen"]);
    retain(
        values.get_mut("turn"),
        &["startedAt", "prompt", "notice", "activity", "stalledSince", "turnId"],
    );
    retain(values.get_mut("lastTurn"), &["status", "endedAt"]);
    retain(
        values.get_mut("createdBy"),
        &["kind", "workspace", "session", "via", "process", "host", "lead"],
    );
    retain(values.get_mut("pullRequest"), &["number", "title", "state", "reviewReady", "checks"]);
    retain(values.get_mut("coldArchive"), &["archivedAt", "messages"]);
    retain(
        values.get_mut("tags"),
        // `cmux.chief` names the Home Chief that owns the chat: its readers (cmux-tui-core's
        // `chief-work` and update plan, row 7c) find the Chief's roots by it.
        &[
            "notifications",
            "mux.parent",
            "mux.children",
            "cmux.chief",
            "cmux.chief.participant",
            "archived",
        ],
    );
    if let Some(Value::Array(warnings)) = values.get_mut("usageWarnings") {
        for warning in warnings {
            retain(Some(warning), &["text"]);
        }
    }
    // How many other sessions' messages its Claude Code holds (`native_messaging.rs`), not the
    // messages: `acpmux pending` fetches only the rows whose summary counts some, or a permission.
    if let Some(held) = row.get("heldMessages").and_then(Value::as_array).filter(|h| !h.is_empty())
    {
        values.insert(HELD_COUNT.into(), Value::from(held.len()));
    }
    // A retain can leave an object empty (tags that held only unlisted keys).
    values.retain(|_, value| !said_nothing(value));
    Value::Object(values)
}

/// A null, an empty list or an empty object tells a reader nothing a missing key does not: every
/// reader of the extra (`cli::list_read`, the sidebar, a peer's `cmux ls`) already treats a missing
/// key as unset, since an older peer's row lacks the newer keys. Each record replaces the whole
/// row, so leaving one off clears nothing stale. A typical row carried about 20 of them, and with
/// the peer form, which holds a second copy of the extra, they pushed it past the 2 KiB bound.
fn said_nothing(value: &Value) -> bool {
    match value {
        Value::Null => true,
        Value::Array(values) => values.is_empty(),
        Value::Object(values) => values.is_empty(),
        _ => false,
    }
}

fn extra(row: &Map<String, Value>, state: &str) -> Value {
    let mut value = selected_extra(row, state);
    cut_values(&mut value);
    value
}

/// Field names and enum values are preserved. Only display text is eligible
/// for repeated shrinking; structural ids and states must keep their meaning.
fn shrinkable(key: &str) -> bool {
    matches!(
        key,
        "name"
            | "shortName"
            | "title"
            | "text"
            | "lastPrompt"
            | "preview"
            | "prompt"
            | "waitingPrompt"
            | "activity"
            | "error"
            | "stuckError"
            | "cwd"
            | "gitBranch"
            | "model"
    )
}

fn longest(value: &mut Value) -> Option<&mut String> {
    match value {
        Value::Object(values) => values
            .iter_mut()
            .filter_map(|(key, value)| {
                if matches!(key.as_str(), "pullRequests" | "subagentNames")
                    && let Value::Array(values) = value
                {
                    return values
                        .iter_mut()
                        .filter_map(|value| match value {
                            Value::String(text) if text.chars().count() > 1 => Some(text),
                            _ => None,
                        })
                        .max_by_key(|text| text.len());
                }
                if shrinkable(key)
                    && let Value::String(text) = value
                {
                    return (text.chars().count() > 1).then_some(text);
                }
                longest(value)
            })
            .max_by_key(|text| text.len()),
        Value::Array(values) => values.iter_mut().filter_map(longest).max_by_key(|text| text.len()),
        _ => None,
    }
}

struct Form {
    row: Summary,
    extra: Value,
}

impl Form {
    fn refresh(&mut self) -> io::Result<()> {
        self.row.extra = json(&self.extra)?;
        Ok(())
    }

    fn shrink(&mut self) -> bool {
        let text = match longest(&mut self.extra) {
            Some(text) if text.len() > self.row.title.len() => text,
            _ => &mut self.row.title,
        };
        let count = text.chars().count();
        if count <= 1 {
            return false;
        }
        cut(text, count / 2);
        true
    }
}

pub(crate) fn summary_from_session(hub: &Hub, session: &Session) -> io::Result<Summary> {
    let value = hub.session_list_summary(session);
    let row = value.as_object().ok_or_else(|| invalid("v1 summary is not an object"))?;
    let meta = session.meta();
    let mut summary = Summary::new(session.id.clone());
    summary.title = row.get("title").and_then(Value::as_str).unwrap_or(&meta.name).to_owned();
    cut_title(&mut summary.title);
    summary.harness = row
        .get("harness")
        .and_then(Value::as_str)
        .ok_or_else(|| invalid("v1 summary has no harness"))?
        .to_owned();
    summary.state = row
        .get("state")
        .or_else(|| row.get("status"))
        .and_then(Value::as_str)
        .ok_or_else(|| invalid("v1 summary has no state"))?
        .to_owned();
    summary.last_activity = row.get("updatedAt").and_then(Value::as_u64).unwrap_or(0);
    let count = row.get("unreadTurns").and_then(Value::as_u64).unwrap_or(0);
    let unread = row.get("unread").and_then(Value::as_bool).unwrap_or(false);
    summary.unread = if count == 0 && unread { 1 } else { count.min(u32::MAX as u64) as u32 };
    // v1 keeps this on metadata but does not serialize it in SessionSummary.
    summary.workspace = meta.workspace_id.clone();
    summary.parent =
        super::super::views::activity_parent_id(&meta).map(|id| RowKey::new("local", id));
    summary.fork_of = meta.parent_id.as_ref().map(|id| ForkOf {
        key: RowKey::new("local", id.as_str()),
        seq: meta.fork_seq.unwrap_or(0),
    });
    summary.folder =
        row.get("cwd").and_then(Value::as_str).map(|path| path.trim_end_matches('/').to_owned());
    // Keep the typed archive bit beside the row. The tag remains in `extra` for
    // older readers, but callers must not parse opaque bytes on every parent fold.
    let now = crate::store::now_ms();
    summary.archived = meta
        .tags
        .get("archived")
        .is_some_and(|tag| tag.expires_at.is_none_or(|expires_at| expires_at > now));
    // Apply typed field bounds once, while extra is empty. Subsequent fitting
    // never uses the index's empty-extra fallback.
    summary = summary.prepare()?;
    let local_extra = extra(row, &summary.state);
    let mut local = Form { row: summary, extra: local_extra };

    // Mask before cutting: a text boundary must not leave a partial secret.
    // v1 bounds the scan itself. It recognizes a summary by these three keys.
    // Keep them on the temporary
    // mask input, then convert the result to the same typed Summary shape.
    let mut mask_input =
        selected_extra(row, &local.row.state).as_object().cloned().unwrap_or_default();
    mask_input.insert("sessionId".into(), Value::String(local.row.chat_id.clone()));
    mask_input.insert("harness".into(), Value::String(local.row.harness.clone()));
    mask_input.insert("lastSeq".into(), row.get("lastSeq").cloned().unwrap_or(Value::from(0)));
    mask_input.insert(
        "title".into(),
        Value::String(row.get("title").and_then(Value::as_str).unwrap_or(&meta.name).to_owned()),
    );
    let masked = crate::server::peer_text::masked(&crate::rpc::Message::Response {
        id: Value::from(0),
        result: Some(Value::Object(mask_input)),
        error: None,
    });
    let mut peer = match masked {
        Some(crate::rpc::Message::Response { result: Some(Value::Object(masked)), .. }) => {
            let mut summary = local.row.clone();
            summary.title =
                masked.get("title").and_then(Value::as_str).unwrap_or_default().to_owned();
            cut_title(&mut summary.title);
            summary = summary.prepare()?;
            let peer_extra = extra(&masked, &summary.state);
            if summary.title == local.row.title && peer_extra == local.extra {
                None
            } else {
                Some(Form { row: summary, extra: peer_extra })
            }
        }
        _ => None,
    };
    loop {
        local.refresh()?;
        if let Some(peer) = peer.as_mut() {
            peer.refresh()?;
            local.row.peer_form = Some(json(&peer.row)?);
        }
        if local.row.validate().is_ok() {
            return Ok(local.row);
        }
        let shrank_local = local.shrink();
        let shrank_peer = peer.as_mut().is_some_and(Form::shrink);
        if !shrank_local && !shrank_peer {
            return Err(invalid(&format!(
                "summary metadata exceeds 2 KiB after text cuts: local_extra={} peer_form={}",
                local.row.extra.get().len(),
                local.row.peer_form.as_ref().map_or(0, |value| value.get().len()),
            )));
        }
    }
}

/// Converts one peer table row into the list index's typed summary. The row is
/// supplied from `RemoteRows::live_of_peer`, so fields rewritten by the v1
/// stale marker are not carried into the v2 row. Remote rows never transit to
/// another peer, hence `peer_form` stays empty.
pub(super) fn summary_from_remote(peer: &str, row: &super::super::PeerRow) -> io::Result<Summary> {
    let value = row.value();
    let chat_id =
        row.session_id().ok_or_else(|| invalid("remote summary has no sessionId"))?.to_owned();
    let mut summary = Summary::new(chat_id);
    summary.origin = peer.to_owned();
    // A null or empty `title` (a hub row whose machine did not say) falls back to its name.
    let text = |key: &'static str| value.get(key).and_then(Value::as_str).filter(|t| !t.is_empty());
    summary.title = text("title").or_else(|| text("name")).unwrap_or_default().to_owned();
    cut_title(&mut summary.title);
    summary.harness = row.harness().unwrap_or_default().to_owned();
    summary.state = value
        .get("state")
        .and_then(Value::as_str)
        .or_else(|| row.status())
        .unwrap_or("closed")
        .to_owned();
    summary.last_activity = row.updated_ms();
    let count = value.get("unreadTurns").and_then(Value::as_u64).unwrap_or(0);
    let unread = value.get("unread").and_then(Value::as_bool).unwrap_or(false);
    summary.unread = if count == 0 && unread { 1 } else { count.min(u32::MAX as u64) as u32 };
    summary.workspace = value
        .get("workspaceId")
        .or_else(|| value.get("workspace"))
        .and_then(Value::as_str)
        .map(str::to_owned);
    summary.folder =
        value.get("cwd").and_then(Value::as_str).map(|path| path.trim_end_matches('/').to_owned());
    summary.pinned = value.get("pinned").and_then(Value::as_bool).unwrap_or(false);
    let mut opaque = value
        .as_object()
        .map(|row| extra(row, &summary.state))
        .and_then(|value| value.as_object().cloned())
        .unwrap_or_default();
    for key in ["stale", "lastSeen", "stuckReason", "stuckSince", "stuckError"] {
        opaque.remove(key);
    }
    summary.extra = json(&Value::Object(opaque))?;
    summary.prepare()
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "summary_tests.rs"]
mod tests;
