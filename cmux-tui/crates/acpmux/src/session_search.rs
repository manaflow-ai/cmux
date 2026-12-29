//! `_acpmux/session_search {sessionId, query, role?, sinceMs?, limit?}` (HQ#6365): the messages of
//! one session that hold every word of `query`, newest first: `{sessionId, hits: [{seq, at, role,
//! snippet}], entries, tookMs}`. `role` is `user` (a prompt), `assistant` (the agent's reply text,
//! its chunks joined into one message) or `tool` (a tool call's title); `seq` is the log record the
//! message starts at. With `withTurnTime: true`, a hit also carries `turnStartedAt`, the opening
//! prompt's timestamp.
//!
//! Words match as `_acpmux/chats_search`'s do ([`Needle`]): every word, any case and order, within
//! one message. Raw grep over the log cannot find a sentence: the agent's text is logged a few
//! words per `agent_message_chunk` record. A file store keeps each segment's messages in a text
//! copy beside the log (`store/text_index.rs`), so a search reads those and only the log bytes
//! appended since, never the whole log again.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::chats::search::{Needle, flatten, snippet};
use crate::store::{EventRecord, Store};

pub use acpmux_store::session_search::{
    DEFAULT_LIMIT, Entry, KINDS, MAX_LIMIT, MAX_TEXT, Projector, Role, project_records,
};

/// What one search asks.
#[derive(Debug)]
pub struct Query {
    pub needle: Needle,
    pub role: Option<Role>,
    pub since_ms: Option<u64>,
    pub limit: usize,
    pub with_turn_time: bool,
}

impl Query {
    /// The query in `_acpmux/session_search`'s params.
    pub fn from_params(params: &Value) -> Result<Self, String> {
        let text = params.get("query").and_then(Value::as_str).ok_or("query must be a string")?;
        let needle = Needle::parse(text)?;
        let role = match params.get("role") {
            None | Some(Value::Null) => None,
            Some(v) => Some(
                v.as_str().and_then(Role::parse).ok_or("role must be user, assistant or tool")?,
            ),
        };
        let since_ms = match params.get("sinceMs") {
            None | Some(Value::Null) => None,
            Some(v) => Some(v.as_u64().ok_or("sinceMs must be a number of ms since the epoch")?),
        };
        let limit = match params.get("limit") {
            None | Some(Value::Null) => DEFAULT_LIMIT,
            Some(v) => {
                let n = v.as_u64().filter(|n| *n > 0).ok_or("limit must be a positive number")?;
                usize::try_from(n).unwrap_or(MAX_LIMIT).min(MAX_LIMIT)
            }
        };
        let with_turn_time = match params.get("withTurnTime") {
            None | Some(Value::Null) => false,
            Some(value) => value.as_bool().ok_or("withTurnTime must be a boolean")?,
        };
        Ok(Self { needle, role, since_ms, limit, with_turn_time })
    }
}

/// The newest `query.limit` messages of session `id` that match, as `_acpmux/session_search`
/// answers.
pub fn search(store: &dyn Store, id: &str, query: &Query) -> anyhow::Result<Value> {
    Ok(json!(search_messages(store, id, query, TextView::Session)?))
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum TextView {
    Session,
    Conversation,
    PeerConversation,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct MessageHit {
    pub seq: u64,
    pub at: u64,
    pub role: Role,
    pub snippet: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn_started_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn_time: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct MessageHits {
    session_id: String,
    pub hits: Vec<MessageHit>,
    entries: u64,
    took_ms: u64,
    #[serde(skip)]
    pub matched_entries: usize,
}

/// Cross-session search includes prompts and replies and identifies their enclosing turn.
pub(crate) fn search_messages(
    store: &dyn Store,
    id: &str,
    query: &Query,
    view: TextView,
) -> anyhow::Result<MessageHits> {
    let started = std::time::Instant::now();
    // Messages come oldest first: only the newest `limit` hits are kept, each as its snippet, so
    // a search holds at most `limit` snippets however many messages match.
    let mut hits = std::collections::VecDeque::new();
    let mut entries = 0_u64;
    let mut matched_entries = 0_usize;
    let mut turn_at = None;
    let mut visit = |entry: Entry| {
        entries = entries.saturating_add(1);
        if entry.role == Role::User && !entry.steer {
            turn_at = Some(entry.at);
        }
        if view != TextView::Session && entry.role == Role::Tool {
            return;
        }
        if query.role.is_some_and(|r| r != entry.role)
            || query.since_ms.is_some_and(|since| entry.at < since)
        {
            return;
        }
        // A peer's text is matched as masked: the mask's labels are words too.
        let text = if view == TextView::PeerConversation {
            crate::secret_scan::mask(&entry.text)
        } else {
            entry.text
        };
        if !query.needle.may_match(&text) {
            return;
        }
        let flat = flatten(&text);
        if let Some(at) = query.needle.find(&flat) {
            matched_entries = matched_entries.saturating_add(1);
            if hits.len() >= query.limit {
                hits.pop_front();
            }
            hits.push_back(MessageHit {
                seq: entry.seq,
                at: entry.at,
                role: entry.role,
                snippet: snippet(&flat, at),
                turn_started_at: if query.with_turn_time { turn_at } else { None },
                turn_time: (view != TextView::Session || query.with_turn_time)
                    .then(|| crate::clock_text::iso(turn_at.unwrap_or(entry.at))),
            });
        }
    };
    if view != TextView::Session {
        store.conversation_entries(id, &mut visit)?;
    } else {
        store.text_entries(id, &mut visit)?;
    }
    Ok(MessageHits {
        session_id: id.to_owned(),
        hits: hits.into_iter().rev().collect(),
        entries,
        took_ms: u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
        matched_entries,
    })
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "session_search_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "session_search_bench_tests.rs"]
mod bench_tests;
