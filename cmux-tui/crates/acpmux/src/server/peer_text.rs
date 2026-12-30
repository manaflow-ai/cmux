//! What a peer daemon reads of a session's own words (hq#2509). A summary
//! carries what the person typed and what the agent said (`title`,
//! `lastPrompt`, `preview`, `lastMessage`, the running turn's and queued
//! prompts, the last turn's error, a cold-archived chat's last messages in
//! `coldArchive.last`), and a peer shows it on another screen,
//! so a connection proven a peer (`peer_auth.rs`) gets those fields masked
//! (`secret_scan`): a pasted token reads `[GitHub Personal Access Token]`.
//! So do a chat's title and preview. The unix socket, the local app and the
//! Web keep the raw text, and so does a peer daemon served as Web (its peer
//! token withheld over plain `ws://`). Every peer is masked: the peer token
//! is one per launch, shared by every peer, so nothing here tells one peer
//! from another to trust.
//!
//! A peer may not rewrite a queued prompt that holds a secret
//! (`server/requests.rs`, `Hub::queued_holds_secret`): its edit would start
//! from the masked text and write the mask over the secret, and putting the
//! secret back would let it move one where a later summary no longer masks
//! it. It may still move, send or remove one.
//!
//! Only these summary fields are masked. What the session itself says
//! (`session/update`, `_acpmux/event`, history records, a chat transcript's
//! turns, tool output) still reaches a peer raw.

use crate::rpc::{Message, method};
use serde_json::Value;

/// Whether a connection reads session text masked: a peer's.
pub fn masks(origin: super::Origin) -> bool {
    origin == super::Origin::Peer
}

/// `msg` as a peer may read it: the session text in every summary and chat
/// it carries masked. Agent updates and records pass as they are.
/// None when nothing in it changed.
pub fn masked(msg: &Message) -> Option<Message> {
    match msg {
        Message::Notification { method, params: Some(params) }
            if method != method::SESSION_UPDATE && method != method::MUX_EVENT =>
        {
            if !needs_mask(params) {
                return None;
            }
            let mut params = params.clone();
            mask_text(&mut params)
                .then(|| Message::Notification { method: method.clone(), params: Some(params) })
        }
        Message::Response { id, result: Some(result), error } => {
            if !needs_mask(result) {
                return None;
            }
            let mut result = result.clone();
            mask_text(&mut result).then(|| Message::Response {
                id: id.clone(),
                result: Some(result),
                error: error.clone(),
            })
        }
        _ => None,
    }
}

/// A session row (a summary) as a peer reads it; None when nothing in it changed. What
/// `session_patch.rs` diffs for a peer, so a patch carries only masked text.
pub fn masked_row(row: &Value) -> Option<Value> {
    if !needs_mask(row) {
        return None;
    }
    let mut row = row.clone();
    mask_text(&mut row).then_some(row)
}

/// How much of one field a peer reads: a prompt may be megabytes, and
/// masking all of it for every summary sent would stall the connection.
const PEER_TEXT_CHARS: usize = 16_384;
/// How much of a field is scanned: past the cut, so a secret that starts
/// before it is still whole when it is masked.
const PEER_SCAN_CHARS: usize = PEER_TEXT_CHARS + 4096;

/// Masks the session text of every summary and chat in `v`; whether any changed.
fn mask_text(v: &mut Value) -> bool {
    let mut changed = false;
    match v {
        Value::Array(items) => items.iter_mut().for_each(|item| changed |= mask_text(item)),
        Value::Object(map) => {
            if SUMMARY_KEYS.iter().all(|k| map.contains_key(*k)) {
                // Peers may learn liveness and its class, never new diagnostic details.
                changed |= map.remove("stuckError").is_some();
                changed |= map.remove("stuckSince").is_some();
                for key in ["title", "lastPrompt", "preview"] {
                    changed |= mask_field(map.get_mut(key));
                }
                changed |= mask_field(map.get_mut("lastMessage").and_then(|m| m.get_mut("text")));
                changed |= mask_field(map.get_mut("waitingPrompt"));
                if let Some(turn) = map.get_mut("turn") {
                    // What it does now: a tool call's title, often a command with its arguments.
                    for key in ["prompt", "activity"] {
                        changed |= mask_field(turn.get_mut(key));
                    }
                }
                changed |= mask_field(map.get_mut("lastTurn").and_then(|t| t.get_mut("errorText")));
                if let Some(Value::Array(queue)) = map.get_mut("queue") {
                    for queued in queue {
                        changed |= mask_field(queued.get_mut("prompt"));
                    }
                }
                // A cold-archived chat's last messages (`hub/cold_archive.rs`): each cut there
                // after masking, so a secret the cut split is masked already.
                if let Some(Value::Array(last)) =
                    map.get_mut("coldArchive").and_then(|cold| cold.get_mut("last"))
                {
                    for message in last {
                        changed |= mask_field(message.get_mut("text"));
                    }
                }
            } else if map.contains_key("attention") || map.contains_key("turns") {
                // A chat (`chats/activity.rs`) or its transcript: its harness title and preview.
                for key in ["title", "preview"] {
                    changed |= mask_field(map.get_mut(key));
                }
            } else if map.get("_meta").and_then(|m| m.get("acpmux")).is_some_and(is_summary) {
                // An ACP `session/list` entry: its title is the summary's.
                changed |= mask_field(map.get_mut("title"));
            }
            map.values_mut().for_each(|child| changed |= mask_text(child));
        }
        _ => {}
    }
    changed
}

/// The keys every session summary has (`Hub::session_summary`), this daemon's or a peer's. A
/// page cut by `fields` keeps them (`hub/page_first.rs` `KEPT_FIELDS`), or it would go unmasked.
const SUMMARY_KEYS: [&str; 3] = ["sessionId", "harness", "lastSeq"];

fn is_summary(v: &Value) -> bool {
    SUMMARY_KEYS.iter().all(|k| v.get(*k).is_some())
}

/// Read-only pre-check matching [`mask_text`] with zero `Value` or `String` allocations on clean
/// rows/messages (the common case for peer fan-out).
fn needs_mask(v: &Value) -> bool {
    match v {
        Value::Array(items) => items.iter().any(needs_mask),
        Value::Object(map) => {
            if SUMMARY_KEYS.iter().all(|k| map.contains_key(*k)) {
                if map.contains_key("stuckError")
                    || map.contains_key("stuckSince")
                    || ["title", "lastPrompt", "preview"]
                        .iter()
                        .any(|key| field_needs_mask(map.get(*key)))
                    || field_needs_mask(map.get("lastMessage").and_then(|m| m.get("text")))
                    || field_needs_mask(map.get("waitingPrompt"))
                    || map.get("turn").is_some_and(|turn| {
                        field_needs_mask(turn.get("prompt"))
                            || field_needs_mask(turn.get("activity"))
                    })
                    || field_needs_mask(map.get("lastTurn").and_then(|t| t.get("errorText")))
                    || map
                        .get("queue")
                        .and_then(Value::as_array)
                        .is_some_and(|q| q.iter().any(|item| field_needs_mask(item.get("prompt"))))
                    || map
                        .get("coldArchive")
                        .and_then(|cold| cold.get("last"))
                        .and_then(Value::as_array)
                        .is_some_and(|last| {
                            last.iter().any(|msg| field_needs_mask(msg.get("text")))
                        })
                {
                    return true;
                }
            } else if map.contains_key("attention") || map.contains_key("turns") {
                if field_needs_mask(map.get("title")) || field_needs_mask(map.get("preview")) {
                    return true;
                }
            } else if map.get("_meta").and_then(|m| m.get("acpmux")).is_some_and(is_summary)
                && field_needs_mask(map.get("title"))
            {
                return true;
            }
            map.values().any(needs_mask)
        }
        _ => false,
    }
}

fn is_long_text(text: &str) -> bool {
    // Byte length is an upper bound on char count, skipping the char walk for >99% of fields.
    text.len() > PEER_TEXT_CHARS && text.chars().nth(PEER_TEXT_CHARS).is_some()
}

fn field_needs_mask(field: Option<&Value>) -> bool {
    let Some(Value::String(text)) = field else { return false };
    is_long_text(text) || !crate::secret_scan::find(text).is_empty()
}

fn apply_found(text: &str, found: &[crate::secret_scan::Found]) -> String {
    let mut out = String::with_capacity(text.len());
    let mut at = 0;
    for f in found {
        out.push_str(text.get(at..f.range.start).unwrap_or_default());
        out.push('[');
        out.push_str(f.label);
        out.push(']');
        at = f.range.end;
    }
    out.push_str(text.get(at..).unwrap_or_default());
    out
}

fn mask_field(field: Option<&mut Value>) -> bool {
    let Some(Value::String(text)) = field else { return false };
    if !is_long_text(text) {
        let found = crate::secret_scan::find(text);
        if found.is_empty() {
            return false;
        }
        let masked = apply_found(text, &found);
        if masked == *text {
            return false;
        }
        *text = masked;
        return true;
    }
    let scan_end = text.char_indices().nth(PEER_SCAN_CHARS).map_or(text.len(), |(idx, _)| idx);
    let head = text.get(..scan_end).unwrap_or(text);
    let found = crate::secret_scan::find(head);
    let mut masked = if found.is_empty() {
        let cut = head.char_indices().nth(PEER_TEXT_CHARS).map_or(head.len(), |(idx, _)| idx);
        let mut out = String::with_capacity(cut + '…'.len_utf8());
        out.push_str(head.get(..cut).unwrap_or(head));
        out
    } else {
        let mut out = apply_found(head, &found);
        let cut = out.char_indices().nth(PEER_TEXT_CHARS).map_or(out.len(), |(idx, _)| idx);
        out.truncate(cut);
        out
    };
    masked.push('…');
    if masked == *text {
        return false;
    }
    *text = masked;
    true
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "peer_text_tests.rs"]
mod tests;
