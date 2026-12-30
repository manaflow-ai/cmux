//! Incremental per-chat time and token attribution.
//!
//! The reducer consumes journal records in order. A session seeds it once from its
//! journal and then feeds it records as they are appended. Recent spans are bounded;
//! category totals remain complete for the lifetime of the chat.

use crate::store::EventRecord;
#[cfg(any(test, feature = "protocol-ir"))]
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, VecDeque};
use std::sync::Arc;

const MAX_SPANS: usize = 512;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
enum Category {
    Read,
    Edit,
    Run,
    Think,
    Person,
    Model,
}

impl Category {
    const ALL: [Self; 6] =
        [Self::Read, Self::Edit, Self::Run, Self::Think, Self::Person, Self::Model];

    fn id(self) -> &'static str {
        match self {
            Self::Read => "read",
            Self::Edit => "edit",
            Self::Run => "run",
            Self::Think => "think",
            Self::Person => "person",
            Self::Model => "model",
        }
    }

    fn of(id: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|category| category.id() == id)
    }
}

/// A span's category as its id (`"read"`), as [`TimeSpan::category`] writes it: a saved fold
/// (`FILE`) reads the same before and after spans kept it as a [`Category`].
mod category_id {
    use super::Category;
    use serde::{Deserialize, Deserializer, Serializer, de::Error};

    pub(super) fn serialize<S: Serializer>(category: &Category, out: S) -> Result<S::Ok, S::Error> {
        out.serialize_str(category.id())
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(input: D) -> Result<Category, D::Error> {
        let id = <std::borrow::Cow<'de, str>>::deserialize(input)?;
        Category::of(&id).ok_or_else(|| D::Error::custom(format!("unknown category {id}")))
    }
}

/// A finished turn's span as the fold keeps it: its category an enum, and its turn's ids shared
/// with every other span of the turn, not a copy each. A chat keeps up to [`MAX_SPANS`] of them
/// for as long as it is open; as [`TimeSpan`]s, with three `String`s each, a full window held
/// 344 bytes a span, 176 KB a chat (`time_breakdown/memory_tests.rs`), now about a third of it.
/// Saved as a [`TimeSpan`] is written.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
struct Span {
    turn_seq: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    turn_id: Option<Arc<str>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    prompt_id: Option<Arc<str>>,
    #[serde(with = "category_id")]
    category: Category,
    start_at: u64,
    end_at: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    turn_tokens: Option<u64>,
}

impl Span {
    fn time_span(&self) -> TimeSpan {
        TimeSpan {
            turn_seq: self.turn_seq,
            turn_id: self.turn_id.as_deref().map(str::to_owned),
            prompt_id: self.prompt_id.as_deref().map(str::to_owned),
            category: self.category.id().to_owned(),
            start_at: self.start_at,
            end_at: self.end_at,
            tokens: self.tokens,
            turn_tokens: self.turn_tokens,
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct TimeCategory {
    pub id: String,
    pub wall_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tokens: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct TimeSpan {
    pub turn_seq: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    /// The prompt the turn answers (its record's `promptId`): a chat on the row store names a turn
    /// by its prompt, not by `turnId`. None for a turn whose records carry no `promptId`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prompt_id: Option<String>,
    pub category: String,
    pub start_at: u64,
    pub end_at: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tokens: Option<u64>,
    /// Whole-turn usage, not usage attributed to this interval.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn_tokens: Option<u64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct TimeBreakdown {
    pub total_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_tokens: Option<u64>,
    pub tokens_complete: bool,
    pub categories: Vec<TimeCategory>,
    pub spans: Vec<TimeSpan>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Segment {
    category: Category,
    start_at: u64,
    end_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct TurnState {
    seq: u64,
    id: Option<Arc<str>>,
    /// A turn saved before spans named their prompt has none.
    #[serde(default)]
    prompt_id: Option<Arc<str>>,
    start_at: u64,
    last_at: u64,
    phase: Category,
    waiting_requests: BTreeMap<String, Option<Value>>,
    status_waiting: bool,
    end_marker: bool,
    tools: BTreeMap<String, Category>,
    segments: VecDeque<Segment>,
    /// Durations evicted from the bounded recent span window.
    segment_totals: BTreeMap<Category, u64>,
}

impl TurnState {
    fn new(seq: u64, id: Option<Arc<str>>, prompt_id: Option<Arc<str>>, at: u64) -> Self {
        Self {
            seq,
            id,
            prompt_id,
            start_at: at,
            last_at: at,
            phase: Category::Model,
            waiting_requests: BTreeMap::new(),
            status_waiting: false,
            end_marker: false,
            tools: BTreeMap::new(),
            segments: VecDeque::new(),
            segment_totals: BTreeMap::new(),
        }
    }

    fn category(&self) -> Category {
        if self.status_waiting || !self.waiting_requests.is_empty() {
            return Category::Person;
        }
        // Concurrent tools share wall time. Attribute overlap to the lowest tool id
        // deterministically rather than counting the same interval more than once.
        self.tools.values().next().copied().unwrap_or(self.phase)
    }

    fn advance(&mut self, at: u64) {
        let at = at.max(self.last_at);
        if self.end_marker || at <= self.last_at {
            return;
        }
        let category = self.category();
        if let Some(last) = self.segments.back_mut()
            && last.category == category
            && last.end_at == self.last_at
        {
            last.end_at = at;
        } else {
            if self.segments.len() >= MAX_SPANS
                && let Some(evicted) = self.segments.pop_front()
            {
                *self.segment_totals.entry(evicted.category).or_default() +=
                    evicted.end_at.saturating_sub(evicted.start_at);
            }
            self.segments.push_back(Segment { category, start_at: self.last_at, end_at: at });
        }
        self.last_at = at;
    }
}

#[derive(Debug, Default)]
pub(crate) struct State {
    pub(crate) initialized: bool,
    /// A background seed is reading the journal (`views.rs` `seed_time_breakdown`): at most one.
    pub(crate) seeding: bool,
    /// A turn's end asked for the chat's one fold while a seed ran: that seed runs it before it
    /// lets go, unless it installed a breakdown (review of #42481, F2: the ask was dropped).
    pub(crate) backfill_asked: bool,
    /// The newest record the saved copy (`FILE`) covers: 0 when none was saved.
    pub(crate) saved_seq: u64,
    /// What the last change row that carried the breakdown held ([`Self::row_snapshot`]): the
    /// turns ended by then, and when. None until a row carried it.
    rowed: Option<(u64, u64)>,
    /// The record whose change row last carried the breakdown: every build of that record's row
    /// carries it, not only the first ([`Self::row_snapshot`]).
    rowed_seq: Option<u64>,
    reducer: Reducer,
}

/// The longest a running turn's time goes unsent on its chat's change rows
/// ([`State::row_snapshot`]).
pub(crate) const ROW_EVERY_MS: u64 = 5_000;

/// The fold saved beside the chat's log (`<chat folder>/time-breakdown.json`), with the last
/// `seq` it covers. A daemon restores it and folds only the records past that `seq`, so no open
/// of a chat reads its whole journal for the time breakdown. It is a cache of the journal: a copy
/// that is missing, does not read, is another shape ([`SCHEMA`]) or covers records the log does
/// not hold is not used.
pub(crate) const FILE: &str = "time-breakdown.json";
/// Records folded past the saved copy before the next save: a restart folds at most this many.
pub(crate) const SAVE_EVERY: u64 = 2_000;
const SCHEMA: u32 = 1;

#[derive(Serialize)]
struct SavedRef<'a> {
    schema: u32,
    reducer: &'a Reducer,
}

#[derive(Deserialize)]
struct Saved {
    schema: u32,
    reducer: Reducer,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct Reducer {
    turn: Option<TurnState>,
    totals: BTreeMap<Category, u64>,
    /// The newest [`MAX_SPANS`] finished spans. The oldest goes before a new one comes, so the
    /// window never outgrows its bound: a `Vec` pushed past it and then cut kept the capacity it
    /// doubled to, room for 1,024.
    spans: VecDeque<Span>,
    total_ms: u64,
    total_tokens: u64,
    ended_turns: u64,
    token_turns: u64,
    last_seq: u64,
}

impl State {
    /// The fold saved by [`Self::save`]; `None` when the bytes do not read or are another shape.
    pub(crate) fn restore(bytes: &[u8]) -> Option<Self> {
        let saved = serde_json::from_slice::<Saved>(bytes).ok()?;
        (saved.schema == SCHEMA).then(|| Self {
            saved_seq: saved.reducer.last_seq,
            reducer: saved.reducer,
            ..Self::default()
        })
    }

    /// The bytes to save, and the `seq` they cover.
    pub(crate) fn save(&self) -> Option<(Vec<u8>, u64)> {
        let bytes =
            serde_json::to_vec(&SavedRef { schema: SCHEMA, reducer: &self.reducer }).ok()?;
        Some((bytes, self.reducer.last_seq))
    }

    pub(crate) fn record(&mut self, record: &EventRecord) {
        if record.seq <= self.reducer.last_seq {
            return;
        }
        self.reducer.last_seq = record.seq;
        self.reducer.record(record);
    }

    /// The newest record folded in so far.
    pub(crate) fn last_seq(&self) -> u64 {
        self.reducer.last_seq
    }

    /// Active wall time per finished turn. The reducer already survives a daemon swap.
    /// Before the first reply its elapsed active turn is a lower bound on its service time.
    pub(crate) fn reply_period_ms(&self, now: u64) -> Option<u64> {
        let r = &self.reducer;
        let waiting = r.totals.get(&Category::Person).copied().unwrap_or_default();
        r.total_ms
            .saturating_sub(waiting)
            .checked_div(r.ended_turns)
            .or_else(|| r.turn.as_ref().map(|turn| now.saturating_sub(turn.start_at)))
            .filter(|period| *period > 0)
    }

    /// The breakdown for the chat's next change row (an attached `session_changed`), when that
    /// row owes it: a turn ended since the last row that carried it, or a turn has run
    /// [`ROW_EVERY_MS`] past that row. Every other row leaves it out and the reader keeps the
    /// one it holds. It is up to [`MAX_SPANS`] spans, 60 to 78 KB of a row: sent with every
    /// record, six rows a turn, each took 6.5 ms to build and went out ahead of the turn's first
    /// token on the same connection, 50 ms later to a peer's view of the chat than to its own
    /// (`tests/transfer_cli/view_latency.rs`).
    ///
    /// `seq` is the record the row follows. One record's row is built more than once: once per
    /// cell (with tools, and with tools less the breakdown for a client that draws none), and again
    /// when the shared copy (`SharedRow`, a weak share) was already let go. Every build of the
    /// record that owed the breakdown carries it; before, the first build took it, so a phone's
    /// lean row (or a second watcher's rebuild) left the pane's row without it.
    pub(crate) fn row_snapshot(&mut self, now: u64, seq: u64) -> Option<TimeBreakdown> {
        if !self.initialized {
            return None;
        }
        if self.rowed_seq == Some(seq) {
            return Some(self.snapshot(now));
        }
        let ended = self.reducer.ended_turns;
        let owed = self.rowed.is_none_or(|(turns, at)| {
            turns != ended
                || (self.reducer.turn.is_some() && now.saturating_sub(at) >= ROW_EVERY_MS)
        });
        owed.then(|| {
            self.rowed = Some((ended, now));
            self.rowed_seq = Some(seq);
            self.snapshot(now)
        })
    }

    pub(crate) fn snapshot(&self, now: u64) -> TimeBreakdown {
        let mut reducer = self.reducer.clone();
        if let Some(turn) = reducer.turn.as_mut() {
            turn.advance(now);
        }
        reducer.output(true)
    }
}

impl Reducer {
    fn record(&mut self, record: &EventRecord) {
        let at = record.at;
        if record.msg.get("params").is_some_and(crate::subagents::is_subagents) {
            return;
        }
        match record.kind.as_str() {
            "user_message" if self.turn.as_ref().is_none_or(|turn| turn.end_marker) => {
                self.start_turn(
                    turn_seq(&record.msg).unwrap_or(record.seq),
                    turn_id(&record.msg),
                    prompt_id(&record.msg),
                    at,
                );
            }
            "turn_started" => {
                let seq = turn_seq(&record.msg).unwrap_or(record.seq);
                let id = turn_id(&record.msg);
                let prompt = prompt_id(&record.msg);
                if self.turn.as_ref().is_some_and(|turn| {
                    turn.end_marker || (turn.id.is_some() && id.is_some() && turn.id != id)
                }) {
                    self.start_turn(seq, id, prompt, at);
                } else if let Some(turn) = self.turn.as_mut() {
                    turn.seq = seq;
                    if id.is_some() {
                        turn.id = id;
                    }
                    if prompt.is_some() {
                        turn.prompt_id = prompt;
                    }
                } else {
                    self.start_turn(seq, id, prompt, at);
                }
            }
            "tool_call" => {
                self.ensure_turn(record);
                if let Some(turn) = self.turn.as_mut() {
                    turn.advance(at);
                    if let Some(id) = tool_id(&record.msg)
                        && !terminal_tool_update(&record.msg)
                    {
                        turn.tools.insert(id, tool_category(&record.msg));
                    }
                    turn.phase = Category::Model;
                }
            }
            "tool_call_update" => {
                if let Some(turn) = self.turn.as_mut() {
                    turn.advance(at);
                    if terminal_tool_update(&record.msg)
                        && let Some(id) = tool_id(&record.msg)
                    {
                        turn.tools.remove(&id);
                    } else if value(&record.msg, "kind").is_some()
                        && let Some(id) = tool_id(&record.msg)
                        && let Some(category) = turn.tools.get_mut(&id)
                    {
                        *category = tool_category(&record.msg);
                    }
                }
            }
            "agent_thought_chunk" => {
                self.ensure_turn(record);
                if let Some(turn) = self.turn.as_mut()
                    && turn.phase != Category::Think
                {
                    turn.advance(at);
                    turn.phase = Category::Think;
                }
            }
            "agent_message_chunk" => {
                self.ensure_turn(record);
                if let Some(turn) = self.turn.as_mut()
                    && turn.phase != Category::Model
                {
                    turn.advance(at);
                    turn.phase = Category::Model;
                }
            }
            "permission_request" | "permission_reissued" => {
                self.ensure_turn(record);
                if let Some(turn) = self.turn.as_mut() {
                    turn.advance(at);
                    turn.waiting_requests.insert(
                        permission_id(&record.msg),
                        record.msg.get("agentRequestId").cloned(),
                    );
                }
            }
            "permission_decision"
            | "permission_auto"
            | "permission_resolved"
            | "permission_withdrawn" => {
                if let Some(turn) = self.turn.as_mut() {
                    turn.advance(at);
                    if record.kind == "permission_withdrawn"
                        && let Some(request) = record.msg.get("agentRequestId")
                    {
                        turn.waiting_requests.retain(|_, agent| agent.as_ref() != Some(request));
                    } else {
                        turn.waiting_requests.remove(&permission_id(&record.msg));
                    }
                    if turn.waiting_requests.is_empty() {
                        turn.status_waiting = false;
                    }
                    turn.phase = Category::Model;
                }
            }
            "status" => {
                if let Some(turn) = self.turn.as_mut()
                    && record.msg.get("status").and_then(Value::as_str) == Some("waiting")
                {
                    turn.advance(at);
                    turn.status_waiting = true;
                } else if let Some(turn) = self.turn.as_mut()
                    && matches!(
                        record.msg.get("status").and_then(Value::as_str),
                        Some("running" | "working")
                    )
                {
                    turn.advance(at);
                    turn.status_waiting = false;
                } else if let Some(turn) = self.turn.as_mut()
                    && matches!(
                        record.msg.get("status").and_then(Value::as_str),
                        Some("closed" | "idle")
                    )
                {
                    turn.advance(at);
                    turn.end_marker = true;
                }
            }
            "turn_result" => {
                if self.turn.as_ref().is_some_and(|turn| {
                    let id = turn_id(&record.msg);
                    turn.id.is_some() && id.is_some() && turn.id != id
                }) {
                    return;
                }
                if let Some(mut turn) = self.turn.take() {
                    turn.advance(at);
                    self.finish(turn, usage(&record.msg));
                }
            }
            "turn_end" | "turn_error" => {
                if let Some(turn) = self.turn.as_mut() {
                    turn.advance(at);
                    turn.end_marker = true;
                    // Some harnesses emit an end marker before the result carrying usage. Keep
                    // the turn open so that result can close it and retain its token totals.
                }
            }
            _ => {}
        }
    }

    fn start_turn(&mut self, seq: u64, id: Option<Arc<str>>, prompt_id: Option<Arc<str>>, at: u64) {
        if let Some(mut turn) = self.turn.take() {
            turn.advance(at);
            self.finish(turn, None);
        }
        self.turn = Some(TurnState::new(seq, id, prompt_id, at));
    }

    fn ensure_turn(&mut self, record: &EventRecord) {
        if self.turn.is_none() {
            self.start_turn(
                turn_seq(&record.msg).unwrap_or(record.seq),
                turn_id(&record.msg),
                prompt_id(&record.msg),
                record.at,
            );
        }
    }

    fn finish(&mut self, turn: TurnState, usage: Option<u64>) {
        self.ended_turns = self.ended_turns.saturating_add(1);
        let mut by_category = turn.segment_totals;
        for segment in &turn.segments {
            let ms = segment.end_at.saturating_sub(segment.start_at);
            *by_category.entry(segment.category).or_default() += ms;
            if self.spans.len() >= MAX_SPANS {
                self.spans.pop_front();
            }
            self.spans.push_back(Span {
                turn_seq: turn.seq,
                turn_id: turn.id.clone(),
                prompt_id: turn.prompt_id.clone(),
                category: segment.category,
                start_at: segment.start_at,
                end_at: segment.end_at,
                tokens: None,
                turn_tokens: usage,
            });
        }
        let duration = turn.last_at.saturating_sub(turn.start_at);
        self.total_ms = self.total_ms.saturating_add(duration);
        for (category, ms) in by_category {
            *self.totals.entry(category).or_default() += ms;
        }
        if let Some(tokens) = usage {
            self.token_turns = self.token_turns.saturating_add(1);
            self.total_tokens = self.total_tokens.saturating_add(tokens);
            // The journal reports whole-turn usage. Category attribution stays unknown:
            // elapsed test/permission time is not evidence of tokens spent in that category.
        }
    }

    fn output(&self, include_current: bool) -> TimeBreakdown {
        let mut totals = self.totals.clone();
        let mut total_ms = self.total_ms;
        let mut spans: Vec<TimeSpan> = self.spans.iter().map(Span::time_span).collect();
        if include_current && let Some(mut turn) = self.turn.clone() {
            let at = turn.last_at;
            turn.advance(at);
            for (category, ms) in &turn.segment_totals {
                total_ms = total_ms.saturating_add(*ms);
                *totals.entry(*category).or_default() += *ms;
            }
            for segment in turn.segments {
                let ms = segment.end_at.saturating_sub(segment.start_at);
                total_ms = total_ms.saturating_add(ms);
                *totals.entry(segment.category).or_default() += ms;
                spans.push(TimeSpan {
                    turn_seq: turn.seq,
                    turn_id: turn.id.as_deref().map(str::to_owned),
                    prompt_id: turn.prompt_id.as_deref().map(str::to_owned),
                    category: segment.category.id().to_owned(),
                    start_at: segment.start_at,
                    end_at: segment.end_at,
                    tokens: None,
                    turn_tokens: None,
                });
            }
        }
        if spans.len() > MAX_SPANS {
            let excess = spans.len() - MAX_SPANS;
            spans.drain(..excess);
        }
        let complete =
            self.ended_turns > 0 && self.token_turns == self.ended_turns && self.turn.is_none();
        TimeBreakdown {
            total_ms,
            total_tokens: (self.token_turns > 0).then_some(self.total_tokens),
            tokens_complete: complete,
            categories: Category::ALL
                .into_iter()
                .map(|id| TimeCategory {
                    id: id.id().to_owned(),
                    wall_ms: totals.get(&id).copied().unwrap_or(0),
                    tokens: None,
                })
                .collect(),
            spans,
        }
    }
}

fn value<'a>(msg: &'a Value, key: &str) -> Option<&'a Value> {
    msg.get(key)
        .or_else(|| msg.pointer(&format!("/params/{key}")))
        .or_else(|| msg.pointer(&format!("/params/update/{key}")))
        .or_else(|| msg.pointer(&format!("/update/{key}")))
}

fn turn_seq(msg: &Value) -> Option<u64> {
    value(msg, "turnSeq").and_then(Value::as_u64)
}

fn turn_id(msg: &Value) -> Option<Arc<str>> {
    value(msg, "turnId").and_then(Value::as_str).map(Arc::from)
}

fn prompt_id(msg: &Value) -> Option<Arc<str>> {
    value(msg, "promptId").and_then(Value::as_str).filter(|id| !id.is_empty()).map(Arc::from)
}

fn tool_id(msg: &Value) -> Option<String> {
    value(msg, "toolCallId").or_else(|| value(msg, "id")).and_then(Value::as_str).map(str::to_owned)
}

fn tool_category(msg: &Value) -> Category {
    match value(msg, "kind").and_then(Value::as_str).unwrap_or_default() {
        "read" | "search" => Category::Read,
        "edit" | "delete" | "move" | "fileChange" => Category::Edit,
        "fetch" | "web" => Category::Model,
        _ => Category::Run,
    }
}

fn terminal_tool_update(msg: &Value) -> bool {
    matches!(
        value(msg, "status").and_then(Value::as_str),
        Some("completed" | "failed" | "cancelled" | "canceled" | "done")
    )
}

fn permission_id(msg: &Value) -> String {
    value(msg, "permissionId").and_then(Value::as_str).unwrap_or("legacy").to_owned()
}

fn usage(msg: &Value) -> Option<u64> {
    // Durable results are flat; imported provider results can carry `usage`. Pick one
    // shape, never add aliases or a root and its nested copy twice.
    for source in [Some(msg), msg.get("usage"), msg.pointer("/result/usage")].into_iter().flatten()
    {
        let number =
            |keys: &[&str]| keys.iter().find_map(|key| source.get(*key).and_then(Value::as_u64));
        if let Some(total) = number(&["totalTokens", "total_tokens"]) {
            return Some(total);
        }
        let input = number(&["inputTokens", "input_tokens", "promptTokens"]);
        let output = number(&["outputTokens", "output_tokens"]);
        let read = number(&[
            "cacheReadTokens",
            "cachedReadTokens",
            "cache_read_input_tokens",
            "cache_read_tokens",
        ]);
        let write = number(&[
            "cacheWriteTokens",
            "cachedWriteTokens",
            "cache_creation_input_tokens",
            "cache_write_tokens",
        ]);
        // Only a durable record marked by turn_usage guarantees fresh input. Older
        // records without that marker may already include cache: leave unknown rather
        // than double count cached input.
        if (read.is_some() || write.is_some())
            && source.get("inputExcludesCache") != Some(&Value::Bool(true))
        {
            return None;
        }
        if let Some(total) =
            [input, output, read, write].into_iter().flatten().reduce(u64::saturating_add)
        {
            return Some(total);
        }
    }
    None
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests;

#[cfg(all(test, acpmux_tests_rest))]
mod memory_tests;
