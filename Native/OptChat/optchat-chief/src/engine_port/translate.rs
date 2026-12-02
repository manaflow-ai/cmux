//! The engine's normalized thread events, read as the acpmux event log the
//! Chief folds (`fold.rs`, `cmux_chief::acp::TurnFolder`).
//!
//! One `ThreadLog` per engine thread (a Chief "session"). It takes the
//! thread stream (`orchestration.subscribeThread`: a projection snapshot, then
//! domain events with a `sequence`) and appends `AcpmuxEvent`s with its own
//! seq, in the shapes acpmux recorded:
//!
//! | engine | acpmux event |
//! |---|---|
//! | `assistant_message` item text growth | `in` `agent_message_chunk` (the delta) |
//! | `reasoning` item text growth | `in` `agent_thought_chunk` |
//! | tool-like items (`command_execution`, `file_change`, `file_search`, `web_search`, `dynamic_tool`, `subagent`) | `in` `tool_call`, then `tool_call_update` at a final status |
//! | `approval_request` item, `runtime-request.updated` | `mux` `permission_request` / `permission_decision` |
//! | run start / end of a run this port started, or a person's | `mux` `turn_started`, `turn_end {stopReason}` / `turn_error {error}` |
//! | run the engine started itself (a wake, a provider continuation) | `mux` `background_turn {state}` |
//!
//! Every step is idempotent (items remember what they emitted, runs what they
//! marked), so a snapshot that comes again after a reconnect adds only what is new.
//!
//! What the log no longer has (acpmux recorded it, the engine does not send it):
//! Claude Code's raw stream-json lines (`claude.*`), so no per-request usage,
//! cache read/write split, time to first token, Claude session id, or
//! `claude.result` boundaries of answers before a late steer; acpmux's echo of
//! a sent prompt; `turn_result.carriedTo`; `session_info_update` (goal state).

use std::collections::{HashMap, HashSet};
use std::sync::mpsc::Sender;

use cmux_chief::acp::AcpmuxEvent;
use serde_json::{Map, Value, json};

use crate::acpmux::{AgentEvent, TurnSignal};

/// A run that ended, as the engine names its final statuses.
pub fn is_final_run(status: &str) -> bool {
    matches!(
        status,
        "completed" | "interrupted" | "failed" | "cancelled" | "rolled_back"
    )
}

/// A run doing work now.
pub fn is_live_run(status: &str) -> bool {
    matches!(status, "preparing" | "starting" | "running" | "waiting")
}

fn is_final_item(status: &str) -> bool {
    matches!(status, "completed" | "failed" | "cancelled" | "interrupted")
}

/// ISO time to ms since the epoch.
pub fn ms(time: Option<&Value>) -> Option<u64> {
    let text = time?.as_str()?;
    chrono::DateTime::parse_from_rfc3339(text)
        .ok()
        .and_then(|t| u64::try_from(t.timestamp_millis()).ok())
}

/// The turn a `start_prompt` waits on.
pub struct TurnRoute {
    pub tx: Sender<TurnSignal>,
    /// The engine message id of the prompt; its run is the turn.
    pub message_id: String,
    pub run_id: Option<String>,
    /// The harness streamed output in this prompt already.
    pub spoke: bool,
}

#[derive(Default)]
struct ItemSeen {
    /// Bytes of text already emitted as chunks.
    text: usize,
    /// The tool_call went out.
    called: bool,
    /// The final tool_call_update went out.
    done: bool,
}

#[derive(Default)]
struct RunSeen {
    status: String,
    user_message: String,
    background: bool,
    started: bool,
    ended: bool,
    /// The run's failure text (its `error` item).
    error: Option<String>,
    usage: Option<Value>,
}

/// Something to do once the state lock is released.
pub enum Effect {
    Agent(AgentEvent),
}

/// One thread's translated log and the state that keeps it idempotent.
pub struct ThreadLog {
    pub thread: String,
    pub events: Vec<AcpmuxEvent>,
    next_seq: u64,
    /// The last engine sequence read (resume point).
    pub engine_seq: u64,
    /// The first snapshot (or `synchronized`) came.
    pub synced: bool,
    /// The live subscription's request id.
    pub subscription: Option<String>,
    pub route: Option<TurnRoute>,
    items: HashMap<String, ItemSeen>,
    runs: HashMap<String, RunSeen>,
    run_order: Vec<String>,
    /// Message id -> (createdBy, creationSource).
    messages: HashMap<String, (String, String)>,
    /// Message ids this port sent (prompts and steers).
    pub ours: HashSet<String>,
    /// Runtime request id -> status.
    requests: HashMap<String, String>,
    /// Requests already announced to the brain.
    announced: HashSet<String>,
    /// Requests that wait for an answer, as ACP permission requests.
    pub pending: std::collections::BTreeMap<String, Value>,
    /// The assistant item the last chunk came from (a new one starts a paragraph).
    last_text_item: Option<String>,
}

impl ThreadLog {
    pub fn new(thread: &str) -> ThreadLog {
        ThreadLog {
            thread: thread.to_owned(),
            events: Vec::new(),
            next_seq: 1,
            engine_seq: 0,
            synced: false,
            subscription: None,
            route: None,
            items: HashMap::new(),
            runs: HashMap::new(),
            run_order: Vec::new(),
            messages: HashMap::new(),
            ours: HashSet::new(),
            requests: HashMap::new(),
            announced: HashSet::new(),
            pending: std::collections::BTreeMap::new(),
            last_text_item: None,
        }
    }

    /// The run doing work now, if any.
    pub fn active_run(&self) -> Option<String> {
        self.run_order
            .iter()
            .rev()
            .find(|id| self.runs.get(*id).is_some_and(|r| is_live_run(&r.status)))
            .cloned()
    }

    /// The queued run of message `message`, if it still waits.
    pub fn queued_run_of(&self, message: &str) -> Option<String> {
        self.runs
            .iter()
            .find(|(_, r)| r.user_message == message && r.status == "queued")
            .map(|(id, _)| id.clone())
    }

    fn push(&mut self, dir: &str, kind: &str, msg: Map<String, Value>, at: Option<u64>) {
        let seq = self.next_seq;
        self.next_seq += 1;
        self.events.push(AcpmuxEvent {
            session_id: Some(self.thread.clone()),
            seq,
            at,
            dir: dir.to_owned(),
            kind: kind.to_owned(),
            msg,
            valid: true,
        });
        // The running turn hears it as acpmux's route told it (acpmux.rs `route`).
        if let Some(turn) = self.route.as_mut() {
            let output = matches!(
                kind,
                "agent_message_chunk" | "agent_thought_chunk" | "usage_update"
            );
            let noise = output || kind == "user_message_chunk";
            let first = output && !turn.spoke;
            turn.spoke |= output;
            let signal = if dir == "in" {
                TurnSignal::Changed
            } else {
                TurnSignal::Noted
            };
            if first || !noise {
                let _ = turn.tx.send(signal);
            } else if kind == "agent_message_chunk" {
                let _ = turn.tx.send(TurnSignal::Streamed);
            }
        }
    }

    /// A harness update (`session/update`) of `kind` with `update`'s fields.
    fn update(&mut self, kind: &str, mut update: Map<String, Value>, sub: bool, at: Option<u64>) {
        update.insert("sessionUpdate".into(), json!(kind));
        // A subagent's step: fold.rs keeps it out of the turn's log by its
        // `<session>/<child>` id.
        let session = if sub {
            format!("{}/sub", self.thread)
        } else {
            self.thread.clone()
        };
        let mut msg = Map::new();
        msg.insert("method".into(), json!("session/update"));
        msg.insert(
            "params".into(),
            json!({"sessionId": session, "update": Value::Object(update)}),
        );
        self.push("in", kind, msg, at);
    }

    fn mux(&mut self, kind: &str, fields: Value, at: Option<u64>) {
        let msg = match fields {
            Value::Object(map) => map,
            _ => Map::new(),
        };
        self.push("mux", kind, msg, at);
    }

    /// One item of the thread stream.
    pub fn apply_stream(&mut self, item: &Value, effects: &mut Vec<Effect>) {
        match item.get("kind").and_then(Value::as_str) {
            Some("snapshot") => {
                if let Some(projection) = item.get("projection") {
                    self.apply_projection(projection, effects);
                }
                if let Some(seq) = item.get("snapshotSequence").and_then(Value::as_u64) {
                    self.engine_seq = self.engine_seq.max(seq);
                }
                self.synced = true;
            }
            Some("synchronized") => self.synced = true,
            Some("event") => {
                if let Some(seq) = item.get("sequence").and_then(Value::as_u64) {
                    self.engine_seq = self.engine_seq.max(seq);
                }
                if let Some(event) = item.get("event") {
                    self.apply_event(event, effects);
                }
            }
            _ => {
                if let Some(seq) = item.get("sequence").and_then(Value::as_u64) {
                    self.engine_seq = self.engine_seq.max(seq);
                }
            }
        }
    }

    /// A whole projection, oldest first: the messages, the runtime requests'
    /// states, then each run with its items in order.
    fn apply_projection(&mut self, p: &Value, effects: &mut Vec<Effect>) {
        let list = |key: &str| {
            p.get(key)
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default()
        };
        for message in list("messages") {
            self.note_message(&message);
        }
        for request in list("runtimeRequests") {
            if let (Some(id), Some(status)) = (
                request.get("id").and_then(Value::as_str),
                request.get("status").and_then(Value::as_str),
            ) {
                self.requests.insert(id.to_owned(), status.to_owned());
            }
        }
        let mut items = list("turnItems");
        items.sort_by_key(|i| i.get("ordinal").and_then(Value::as_u64).unwrap_or(0));
        let mut runs = list("runs");
        runs.sort_by_key(|r| r.get("ordinal").and_then(Value::as_u64).unwrap_or(0));
        // Items of no run first (notices), then each run in order.
        for item in items
            .iter()
            .filter(|i| i.get("runId").is_none_or(Value::is_null))
        {
            self.apply_item(item, None, effects);
        }
        for run in &runs {
            let id = run.get("id").and_then(Value::as_str).unwrap_or("");
            // Historical runs that ended before this port watched are a
            // person's turns, never background brackets.
            let done = run
                .get("status")
                .and_then(Value::as_str)
                .is_some_and(is_final_run);
            let mut start = run.clone();
            if done {
                start["status"] = json!("running");
            }
            self.apply_run(&start, None, effects);
            for item in items
                .iter()
                .filter(|i| i.get("runId").and_then(Value::as_str) == Some(id))
            {
                self.apply_item(item, None, effects);
            }
            self.apply_run(run, None, effects);
        }
    }

    fn note_message(&mut self, message: &Value) {
        if let Some(id) = message.get("id").and_then(Value::as_str) {
            let by = message
                .get("createdBy")
                .and_then(Value::as_str)
                .unwrap_or("");
            let source = message
                .get("creationSource")
                .and_then(Value::as_str)
                .unwrap_or("");
            self.messages
                .insert(id.to_owned(), (by.to_owned(), source.to_owned()));
        }
    }

    fn apply_event(&mut self, event: &Value, effects: &mut Vec<Effect>) {
        let kind = event.get("type").and_then(Value::as_str).unwrap_or("");
        let payload = event.get("payload").cloned().unwrap_or(Value::Null);
        let at = ms(event.get("occurredAt"));
        match kind {
            "message.updated" => self.note_message(&payload),
            "run.created" | "run.updated" => self.apply_run(&payload, at, effects),
            "turn-item.updated" => self.apply_item(&payload, at, effects),
            "runtime-request.updated" => self.apply_request(&payload, at),
            "provider-turn.updated" => {
                let usage = payload
                    .get("tokenUsage")
                    .or_else(|| payload.get("turnTokenUsage"))
                    .cloned();
                if let (Some(run), Some(usage)) =
                    (event.get("runId").and_then(Value::as_str), usage)
                    && let Some(seen) = self.runs.get_mut(run)
                {
                    seen.usage = Some(usage);
                }
            }
            _ => {}
        }
    }

    fn apply_request(&mut self, request: &Value, at: Option<u64>) {
        let (Some(id), Some(status)) = (
            request.get("id").and_then(Value::as_str),
            request.get("status").and_then(Value::as_str),
        ) else {
            return;
        };
        let before = self.requests.insert(id.to_owned(), status.to_owned());
        if status != "pending" {
            self.pending.remove(id);
        }
        if status != "pending" && before.as_deref() != Some(status) && self.announced.contains(id) {
            let outcome = match request.get("decision").and_then(Value::as_str) {
                Some(decision) if status == "resolved" => {
                    json!({"outcome": "selected", "optionId": decision})
                }
                _ => json!({"outcome": "cancelled"}),
            };
            self.mux(
                "permission_decision",
                json!({"permissionId": id, "outcome": outcome}),
                at,
            );
        }
    }

    /// Whether the run of `message` is the engine's own work: a message the
    /// server or the provider wrote (a wake, a continuation), not one a
    /// person or this port sent.
    fn background_message(&self, message: &str) -> bool {
        !self.ours.contains(message)
            && self
                .messages
                .get(message)
                .is_some_and(|(_, source)| matches!(source.as_str(), "server" | "provider"))
    }

    fn apply_run(&mut self, run: &Value, at: Option<u64>, effects: &mut Vec<Effect>) {
        let Some(id) = run.get("id").and_then(Value::as_str) else {
            return;
        };
        let status = run.get("status").and_then(Value::as_str).unwrap_or("");
        let message = run
            .get("userMessageId")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        if !self.runs.contains_key(id) {
            self.run_order.push(id.to_owned());
            let background = self.background_message(&message);
            self.runs.insert(
                id.to_owned(),
                RunSeen {
                    user_message: message.clone(),
                    background,
                    ..RunSeen::default()
                },
            );
        }
        // The turn this port started: its run.
        if let Some(turn) = self.route.as_mut()
            && turn.message_id == message
            && turn.run_id.is_none()
        {
            turn.run_id = Some(id.to_owned());
        }
        let seen = self.runs.get_mut(id).expect("inserted above");
        seen.status = status.to_owned();
        let (background, started, ended) = (seen.background, seen.started, seen.ended);
        if (is_live_run(status) || is_final_run(status)) && !started {
            self.runs.get_mut(id).expect("present").started = true;
            if background {
                self.mux(
                    "background_turn",
                    json!({"state": "started", "runId": id}),
                    at,
                );
                if self.route.is_none() {
                    effects.push(Effect::Agent(AgentEvent::BackgroundTurn {
                        session_id: self.thread.clone(),
                        state: "started".into(),
                    }));
                }
            } else {
                self.mux("turn_started", json!({"runId": id}), at);
            }
        }
        if is_final_run(status) && !ended {
            let seen = self.runs.get_mut(id).expect("present");
            seen.ended = true;
            let error = seen.error.clone();
            let usage = seen.usage.clone();
            if background {
                self.mux(
                    "background_turn",
                    json!({"state": "ended", "runId": id}),
                    at,
                );
                if self.route.is_none() {
                    effects.push(Effect::Agent(AgentEvent::BackgroundTurn {
                        session_id: self.thread.clone(),
                        state: "ended".into(),
                    }));
                }
            } else {
                let stop = match status {
                    "completed" => "end_turn",
                    "failed" => "error",
                    _ => "cancelled",
                };
                if status == "failed" {
                    let text = error.unwrap_or_else(|| "the turn failed".into());
                    self.mux("turn_error", json!({"error": text, "runId": id}), at);
                } else {
                    self.mux("turn_end", json!({"stopReason": stop, "runId": id}), at);
                }
            }
            // The waiting prompt's answer, shaped as acpmux's session/prompt answer.
            let ours = self
                .route
                .as_ref()
                .is_some_and(|t| t.run_id.as_deref() == Some(id));
            if ours && let Some(turn) = self.route.take() {
                let answer = if status == "failed" {
                    Err(self
                        .runs
                        .get(id)
                        .and_then(|r| r.error.clone())
                        .unwrap_or_else(|| "the turn failed".into()))
                } else {
                    let mut answer = json!({
                        "stopReason": if status == "completed" { "end_turn" } else { "cancelled" },
                    });
                    if let Some(usage) = usage.as_ref().and_then(acp_usage) {
                        answer["usage"] = usage;
                    }
                    Ok(answer)
                };
                let _ = turn.tx.send(TurnSignal::Done(answer));
            }
        }
    }

    fn apply_item(&mut self, item: &Value, at: Option<u64>, effects: &mut Vec<Effect>) {
        let Some(id) = item.get("id").and_then(Value::as_str).map(str::to_owned) else {
            return;
        };
        let kind = item.get("type").and_then(Value::as_str).unwrap_or("");
        let status = item.get("status").and_then(Value::as_str).unwrap_or("");
        let at = at.or_else(|| ms(item.get("updatedAt")));
        // An item under another item (a subagent's own steps).
        let sub = item.get("parentItemId").is_some_and(|p| !p.is_null());
        match kind {
            "assistant_message" | "reasoning" => {
                let text = item.get("text").and_then(Value::as_str).unwrap_or("");
                let seen = self.items.entry(id.clone()).or_default();
                let from = seen.text;
                if text.len() <= from || !text.is_char_boundary(from) {
                    return;
                }
                seen.text = text.len();
                let mut delta = text[from..].to_owned();
                let chunk = if kind == "reasoning" {
                    "agent_thought_chunk"
                } else {
                    // A second answer of the turn starts a paragraph of its own.
                    if from == 0
                        && !sub
                        && self
                            .last_text_item
                            .as_deref()
                            .is_some_and(|last| last != id)
                    {
                        delta.insert_str(0, "\n\n");
                    }
                    if !sub {
                        self.last_text_item = Some(id.clone());
                    }
                    "agent_message_chunk"
                };
                let mut update = Map::new();
                update.insert("content".into(), json!({"type": "text", "text": delta}));
                self.update(chunk, update, sub, at);
            }
            "error" => {
                let text = item
                    .pointer("/failure/message")
                    .and_then(Value::as_str)
                    .unwrap_or("the turn failed")
                    .to_owned();
                if let Some(run) = item.get("runId").and_then(Value::as_str)
                    && let Some(seen) = self.runs.get_mut(run)
                {
                    seen.error = Some(text);
                }
            }
            "approval_request" => self.apply_approval(&id, item, at, effects),
            "command_execution" | "file_change" | "file_search" | "web_search" | "dynamic_tool"
            | "subagent" => {
                let (name, input) = tool_of(kind, item);
                let seen = self.items.entry(id.clone()).or_default();
                let (called, done) = (seen.called, seen.done);
                if !called {
                    self.items.get_mut(&id).expect("present").called = true;
                    self.last_text_item = None;
                    let mut update = Map::new();
                    update.insert("toolCallId".into(), json!(id));
                    update.insert(
                        "title".into(),
                        item.get("title").cloned().unwrap_or_else(|| json!(name)),
                    );
                    update.insert("rawInput".into(), input);
                    update.insert("status".into(), json!("in_progress"));
                    update.insert("_meta".into(), json!({"claude": {"tool": name}}));
                    self.update("tool_call", update, sub, at);
                }
                if is_final_item(status) && !done {
                    self.items.get_mut(&id).expect("present").done = true;
                    let failed = status != "completed"
                        || item.get("outputIndicatesFailure") == Some(&json!(true));
                    let mut update = Map::new();
                    update.insert("toolCallId".into(), json!(id));
                    update.insert(
                        "status".into(),
                        json!(if failed { "failed" } else { "completed" }),
                    );
                    update.insert(
                        "content".into(),
                        json!([{"type": "content", "content": {"type": "text", "text": tool_output(kind, item)}}]),
                    );
                    self.update("tool_call_update", update, sub, at);
                }
            }
            // Plans, todos, notices, checkpoints, compactions, handoffs, forks,
            // questions and the person's own message: not in the Chief's log.
            _ => {}
        }
    }

    fn apply_approval(
        &mut self,
        id: &str,
        item: &Value,
        at: Option<u64>,
        effects: &mut Vec<Effect>,
    ) {
        let Some(request) = item.get("requestId").and_then(Value::as_str) else {
            return;
        };
        let state = self.requests.get(request).map(String::as_str);
        let open = !matches!(state, Some("resolved" | "expired" | "cancelled"))
            && !is_final_item(item.get("status").and_then(Value::as_str).unwrap_or(""));
        if !open || self.announced.contains(request) {
            return;
        }
        self.announced.insert(request.to_owned());
        let asked = permission_request(id, item);
        self.pending.insert(request.to_owned(), asked.clone());
        self.mux(
            "permission_request",
            json!({"permissionId": request, "request": asked}),
            at,
        );
        effects.push(Effect::Agent(AgentEvent::Permission {
            session_id: self.thread.clone(),
            permission_id: request.to_owned(),
            request: asked,
        }));
    }
}

/// The ACP `usage` of a prompt answer from the engine's token use
/// (`fold::answer_usage` reads it as the last request's).
fn acp_usage(usage: &Value) -> Option<Value> {
    let input = usage
        .get("inputTokens")
        .or_else(|| usage.get("usedTokens"))
        .and_then(Value::as_u64)?;
    Some(json!({
        "inputTokens": input,
        "cachedReadTokens": usage.get("cachedInputTokens").and_then(Value::as_u64).unwrap_or(0),
        "cachedWriteTokens": usage.get("cacheWriteInputTokens").and_then(Value::as_u64).unwrap_or(0),
        "outputTokens": usage.get("outputTokens").and_then(Value::as_u64).unwrap_or(0),
    }))
}

/// A tool item's harness-style name and input (what the approval and trace code reads).
fn tool_of(kind: &str, item: &Value) -> (String, Value) {
    let field = |k: &str| item.get(k).cloned().unwrap_or(Value::Null);
    match kind {
        "command_execution" => ("Bash".into(), json!({"command": field("input")})),
        "file_change" => ("Edit".into(), json!({"file_path": field("fileName")})),
        "file_search" => ("Grep".into(), json!({"pattern": field("pattern")})),
        "web_search" => ("WebSearch".into(), json!({"query": field("patterns")})),
        "subagent" => ("Task".into(), json!({"prompt": field("prompt")})),
        _ => (
            item.get("toolName")
                .and_then(Value::as_str)
                .unwrap_or("tool")
                .to_owned(),
            match field("input") {
                Value::Null => json!({}),
                other => other,
            },
        ),
    }
}

fn tool_output(kind: &str, item: &Value) -> String {
    let text = |v: Option<&Value>| match v {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Null) | None => String::new(),
        Some(other) => other.to_string(),
    };
    match kind {
        "command_execution" | "dynamic_tool" => text(item.get("output")),
        "file_change" => text(item.get("diffStr")),
        "subagent" => text(item.get("result")),
        _ => text(item.get("results")),
    }
}

/// An `approval_request` item as an ACP permission request: the tool call it
/// asks about and one option per decision (`optionId` = the engine decision).
pub fn permission_request(item_id: &str, item: &Value) -> Value {
    let prompt = item
        .get("prompt")
        .or_else(|| item.get("title"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    let (tool, input) = match item.get("requestKind").and_then(Value::as_str) {
        Some("command") => ("Bash", json!({"command": prompt})),
        Some("file-change") => ("Edit", json!({"file_path": prompt})),
        Some("file-read") => ("Read", json!({"file_path": prompt})),
        Some("mcp-elicitation") => ("mcp", json!({"description": prompt})),
        _ => ("tool", json!({"description": prompt})),
    };
    let kind_of = |decision: &str| match decision {
        "accept" => "allow_once",
        "acceptForSession" | "acceptAlways" => "allow_always",
        "decline" => "reject_once",
        _ => "reject_always",
    };
    let mut options: Vec<Value> = item
        .get("options")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|o| {
            let decision = o.get("decision")?.as_str()?;
            Some(json!({
                "optionId": decision,
                "name": o.get("label").cloned().unwrap_or_else(|| json!(decision)),
                "kind": kind_of(decision),
            }))
        })
        .collect();
    if options.is_empty() {
        options = ["accept", "acceptForSession", "decline"]
            .iter()
            .map(|d| json!({"optionId": d, "name": d, "kind": kind_of(d)}))
            .collect();
    }
    json!({
        "toolCall": {
            "toolCallId": item_id,
            "title": if prompt.is_empty() { tool.to_owned() } else { prompt.clone() },
            "rawInput": input,
            "_meta": {"claude": {"tool": tool}},
        },
        "options": options,
        "reason": item.get("reason").cloned().unwrap_or(Value::Null),
    })
}
