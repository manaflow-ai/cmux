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

/// One message's indexed text is at most this many bytes; the rest is left out.
pub const MAX_TEXT: usize = 64 * 1024;
/// Hits returned when the query names no limit, and the most it may name.
pub const DEFAULT_LIMIT: usize = 20;
pub const MAX_LIMIT: usize = 200;

/// The record kinds a message is read from, or that end the agent's message being written.
pub const KINDS: &[&str] =
    &["user_message", "agent_message_chunk", "tool_call", "turn_started", "turn_result"];

/// Who a message is from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    User,
    Assistant,
    Tool,
}

impl Role {
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "user" => Some(Self::User),
            "assistant" => Some(Self::Assistant),
            "tool" => Some(Self::Tool),
            _ => None,
        }
    }
}

/// One searchable message: where it starts in the log, and its text.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub seq: u64,
    pub at: u64,
    pub role: Role,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub steer: bool,
    pub text: String,
}

/// Turns log records, in order, into [`Entry`]s. The agent's chunks join into one message until
/// another `messageId`, a prompt, a tool call or a turn's start or end.
#[derive(Debug, Default)]
pub struct Projector {
    pub entries: Vec<Entry>,
    /// The `messageId` ("" when the chunks carry none) of the last entry while it still takes
    /// chunks.
    pub open: Option<String>,
}

impl Projector {
    pub fn feed(&mut self, rec: &EventRecord) {
        if rec.kind.ends_with(".replay") {
            return;
        }
        match rec.kind.as_str() {
            // A line the harness wrote into a turn: not the person's words.
            "user_message" if crate::adopt_replay::harness_row(&rec.msg) => {}
            "user_message" => {
                self.open = None;
                if let Some(text) = rec.msg.get("text").and_then(Value::as_str) {
                    self.push(rec, Role::User, text);
                }
            }
            "agent_message_chunk" if rec.dir == "in" => {
                let Some(params) = rec.msg.get("params") else { return };
                // A subagent's text is the subagent's, as the transcript leaves it out.
                if crate::subagents::is_subagents(params) {
                    return;
                }
                let Some(text) = params.pointer("/update/content/text").and_then(Value::as_str)
                else {
                    return;
                };
                let id =
                    params.pointer("/update/messageId").and_then(Value::as_str).unwrap_or_default();
                if self.open.as_deref() == Some(id)
                    && let Some(last) = self.entries.last_mut()
                {
                    push_capped(&mut last.text, text);
                } else {
                    self.push(rec, Role::Assistant, text);
                    self.open = Some(id.to_owned());
                }
            }
            "tool_call" if rec.dir == "in" => {
                let Some(params) = rec.msg.get("params") else { return };
                if crate::subagents::is_subagents(params) {
                    return;
                }
                self.open = None;
                if let Some(title) = params.pointer("/update/title").and_then(Value::as_str) {
                    self.push(rec, Role::Tool, title);
                }
            }
            "turn_started" | "turn_result" => self.open = None,
            _ => {}
        }
    }

    fn push(&mut self, rec: &EventRecord, role: Role, text: &str) {
        let steer = role == Role::User && rec.msg.get("steer") == Some(&Value::Bool(true));
        self.push_fields(rec.seq, rec.at, role, steer, text);
    }

    fn push_fields(&mut self, seq: u64, at: u64, role: Role, steer: bool, text: &str) {
        let mut entry = Entry { seq, at, role, steer, text: String::new() };
        push_capped(&mut entry.text, text);
        self.entries.push(entry);
    }

    /// Feeds one canonical log line whose prefix `(dir, kind)` has already been extracted,
    /// deserializing only the fields `Projector::feed` inspects and skipping the rest of `msg`
    /// without building a `serde_json::Value` tree. Falls back to `EventRecord` on unexpected
    /// field shapes so behavior matches [`Self::feed`] for every valid JSON line.
    pub(crate) fn feed_canonical_line(&mut self, line: &[u8], dir: &[u8], kind: &[u8]) {
        if kind.ends_with(b".replay") {
            return;
        }
        match kind {
            b"user_message" => {
                if let Ok(rec) = serde_json::from_slice::<LineUser<'_>>(line) {
                    if rec.kind != "user_message" {
                        self.feed_fallback(line);
                        return;
                    }
                    let harness = rec
                        .msg
                        .meta
                        .as_ref()
                        .and_then(|m| m.line_origin.as_deref())
                        .is_some_and(|origin| origin != "person");
                    if harness {
                        return;
                    }
                    self.open = None;
                    if let Some(text) = rec.msg.text.as_deref() {
                        let steer = rec.msg.steer == Some(true);
                        self.push_fields(rec.seq, rec.at, Role::User, steer, text);
                    }
                } else {
                    self.feed_fallback(line);
                }
            }
            b"agent_message_chunk" if dir == b"in" => {
                if let Ok(rec) = serde_json::from_slice::<LineChunk<'_>>(line) {
                    if rec.kind != "agent_message_chunk" || rec.dir != "in" {
                        self.feed_fallback(line);
                        return;
                    }
                    let Some(params) = rec.msg.params else { return };
                    if params.meta.is_some_and(|m| m.acpmux.is_some_and(|a| a.subagent)) {
                        return;
                    }
                    let Some(update) = params.update else { return };
                    let Some(text) = update.content.and_then(|c| c.text) else { return };
                    let id = update.message_id.as_deref().unwrap_or_default();
                    if self.open.as_deref() == Some(id)
                        && let Some(last) = self.entries.last_mut()
                    {
                        push_capped(&mut last.text, &text);
                    } else {
                        self.push_fields(rec.seq, rec.at, Role::Assistant, false, &text);
                        self.open = Some(id.to_owned());
                    }
                } else {
                    self.feed_fallback(line);
                }
            }
            b"tool_call" if dir == b"in" => {
                if let Ok(rec) = serde_json::from_slice::<LineToolCall<'_>>(line) {
                    if rec.kind != "tool_call" || rec.dir != "in" {
                        self.feed_fallback(line);
                        return;
                    }
                    let Some(params) = rec.msg.params else { return };
                    let Some(params) = params else {
                        // `"params": null`: `rec.msg.get("params")` is `Some(&Null)`, not a
                        // subagent, and closes any open reply.
                        self.open = None;
                        return;
                    };
                    if params.meta.is_some_and(|m| m.acpmux.is_some_and(|a| a.subagent)) {
                        return;
                    }
                    self.open = None;
                    if let Some(title) = params.update.and_then(|u| u.title) {
                        self.push_fields(rec.seq, rec.at, Role::Tool, false, &title);
                    }
                } else {
                    self.feed_fallback(line);
                }
            }
            b"turn_started" | b"turn_result" => {
                if let Ok(rec) = serde_json::from_slice::<LineTurn<'_>>(line) {
                    if rec.kind == "turn_started" || rec.kind == "turn_result" {
                        self.open = None;
                    } else {
                        self.feed_fallback(line);
                    }
                } else {
                    self.feed_fallback(line);
                }
            }
            _ => {}
        }
    }

    fn feed_fallback(&mut self, line: &[u8]) {
        if let Ok(rec) = serde_json::from_slice::<EventRecord>(line) {
            self.feed(&rec);
        }
    }
}

fn present<'de, D: serde::Deserializer<'de>>(d: D) -> Result<bool, D::Error> {
    serde::de::IgnoredAny::deserialize(d).map(|_| true)
}

fn some_option<'de, T: serde::Deserialize<'de>, D: serde::Deserializer<'de>>(
    d: D,
) -> Result<Option<Option<T>>, D::Error> {
    Option::<T>::deserialize(d).map(Some)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LineUser<'a> {
    seq: u64,
    at: u64,
    #[serde(borrow)]
    #[allow(dead_code)]
    dir: std::borrow::Cow<'a, str>,
    #[serde(borrow)]
    kind: std::borrow::Cow<'a, str>,
    #[serde(borrow)]
    msg: UserMsg<'a>,
    #[serde(default)]
    #[allow(dead_code)]
    host_seq: Option<u64>,
}

#[derive(Deserialize)]
struct UserMsg<'a> {
    #[serde(default, borrow)]
    text: Option<std::borrow::Cow<'a, str>>,
    #[serde(default)]
    steer: Option<bool>,
    #[serde(default, rename = "_meta", borrow)]
    meta: Option<UserMeta<'a>>,
}

#[derive(Deserialize)]
struct UserMeta<'a> {
    #[serde(default, rename = "lineOrigin", borrow)]
    line_origin: Option<std::borrow::Cow<'a, str>>,
}

#[derive(Deserialize)]
struct SubagentMeta {
    #[serde(default)]
    acpmux: Option<SubagentAcpmux>,
}

#[derive(Deserialize)]
struct SubagentAcpmux {
    #[serde(default, deserialize_with = "present")]
    subagent: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LineChunk<'a> {
    seq: u64,
    at: u64,
    #[serde(borrow)]
    dir: std::borrow::Cow<'a, str>,
    #[serde(borrow)]
    kind: std::borrow::Cow<'a, str>,
    #[serde(borrow)]
    msg: ChunkMsg<'a>,
    #[serde(default)]
    #[allow(dead_code)]
    host_seq: Option<u64>,
}

#[derive(Deserialize)]
struct ChunkMsg<'a> {
    #[serde(default, borrow)]
    params: Option<ChunkParams<'a>>,
}

#[derive(Deserialize)]
struct ChunkParams<'a> {
    #[serde(default, rename = "_meta")]
    meta: Option<SubagentMeta>,
    #[serde(default, borrow)]
    update: Option<ChunkUpdate<'a>>,
}

#[derive(Deserialize)]
struct ChunkUpdate<'a> {
    #[serde(default, rename = "messageId", borrow)]
    message_id: Option<std::borrow::Cow<'a, str>>,
    #[serde(default, borrow)]
    content: Option<ChunkContent<'a>>,
}

#[derive(Deserialize)]
struct ChunkContent<'a> {
    #[serde(default, borrow)]
    text: Option<std::borrow::Cow<'a, str>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LineToolCall<'a> {
    seq: u64,
    at: u64,
    #[serde(borrow)]
    dir: std::borrow::Cow<'a, str>,
    #[serde(borrow)]
    kind: std::borrow::Cow<'a, str>,
    #[serde(borrow)]
    msg: ToolCallMsg<'a>,
    #[serde(default)]
    #[allow(dead_code)]
    host_seq: Option<u64>,
}

#[derive(Deserialize)]
struct ToolCallMsg<'a> {
    #[serde(default, borrow, deserialize_with = "some_option")]
    params: Option<Option<ToolCallParams<'a>>>,
}

#[derive(Deserialize)]
struct ToolCallParams<'a> {
    #[serde(default, rename = "_meta")]
    meta: Option<SubagentMeta>,
    #[serde(default, borrow)]
    update: Option<ToolCallUpdate<'a>>,
}

#[derive(Deserialize)]
struct ToolCallUpdate<'a> {
    #[serde(default, borrow)]
    title: Option<std::borrow::Cow<'a, str>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LineTurn<'a> {
    #[allow(dead_code)]
    seq: u64,
    #[allow(dead_code)]
    at: u64,
    #[serde(borrow)]
    #[allow(dead_code)]
    dir: std::borrow::Cow<'a, str>,
    #[serde(borrow)]
    kind: std::borrow::Cow<'a, str>,
    #[allow(dead_code)]
    msg: serde::de::IgnoredAny,
    #[serde(default)]
    #[allow(dead_code)]
    host_seq: Option<u64>,
}

/// Project a cold archive or a fork directly, keeping only the reply still being written.
pub(crate) fn project_records(
    scan: impl FnOnce(&mut dyn FnMut(EventRecord)) -> anyhow::Result<()>,
    visit: &mut dyn FnMut(Entry),
) -> anyhow::Result<()> {
    let mut projector = Projector::default();
    scan(&mut |record| {
        projector.feed(&record);
        let ready = projector.entries.len().saturating_sub(usize::from(projector.open.is_some()));
        projector.entries.drain(..ready).for_each(&mut *visit);
    })?;
    projector.entries.into_iter().for_each(visit);
    Ok(())
}

/// `text` appended to `to` up to [`MAX_TEXT`] bytes, cut at a character boundary.
fn push_capped(to: &mut String, text: &str) {
    let room = MAX_TEXT.saturating_sub(to.len());
    if text.len() <= room {
        to.push_str(text);
        return;
    }
    let mut end = room;
    while end > 0 && !text.is_char_boundary(end) {
        end = end.saturating_sub(1);
    }
    to.push_str(text.get(..end).unwrap_or_default());
}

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
