//! An adopted chat whose harness keeps no transcript acpmux reads (Antigravity, OpenCode: their
//! stores are databases) shows its past from what the agent itself replays on `session/load`.
//!
//! ACP's load sends the conversation's history as `session/update` notifications before it
//! answers. The log keeps none of that replay (`unread_records.rs`): a chat acpmux ran already
//! holds those turns, and a second copy would double them. A chat adopted from outside holds
//! none, so it opened empty. For such a store the load's replay is held in memory while the load
//! runs ([`collect`], the tap's [`keep`]) and, as the load answers, becomes turns
//! ([`Hub::show_loaded`]), with the same records a live turn leaves
//! (`turn_started`, `user_message`, the agent's own updates as it sent them, `turn_end`,
//! `turn_result`), so every client draws them, as it does a Claude Code or Codex chat's
//! (`adoption.rs` `replay_adopted`).
//!
//! - A person's message opens a turn; everything the agent sent after it, up to the next
//!   person's message, is that turn. A block of the message that is cmux's own context for the
//!   agent (`<cmux-…-context>`, `prompt_context.rs`) is left out, as a transcript's is.
//! - The agent's updates are logged as it sent them, so its thoughts, tool calls, diffs and plan
//!   show as they do live. The replay names no time, so each record has the time of the adopt.
//! - A tool call the replay left unsettled (a turn cut off mid-tool) is settled as failed: a
//!   past turn runs nothing.
//! - Only the newest [`MAX_TURNS`](crate::adopt_replay::MAX_TURNS) turns are logged.
//!
//! The same replay brings in what a terminal ran. A chat handed to a terminal
//! (`release_to_watch.rs`) cannot follow it, so when it takes its conversation back (Take Over:
//! Switch to Chat) its agent loads the conversation again and that load replays every turn, the
//! terminal's too. [`Hub::show_loaded`] logs only the turns the chat does not show yet: the ones
//! after its newest prompt, found in the replay by the prompts before it ([`first_unshown`]).
//! Only those two loads hold their replay (`lifecycle_cold_start.rs`): any other start of a chat
//! replays what the chat shows already, and holds and adds nothing.
//!
//! A new conversation can have a past too: a chat that moved to Cloud goes on in a new chat, and
//! its bridge says so in its answer to `session/new` ([`has_past`]). The daemon loads that
//! conversation once ([`Hub::load_past`]), so the past shows as turns, the person's words too.

use super::native_history::TurnRecord;
use super::*;

/// The replayed session updates that are a conversation's past, and the kind each is logged as.
/// Any other update of a load (the agent's modes, commands and usage) is its state, not history.
const PAST: [(&str, &str); 5] = [
    ("agent_message_chunk.replay", "agent_message_chunk"),
    ("agent_thought_chunk.replay", "agent_thought_chunk"),
    ("tool_call.replay", "tool_call"),
    ("tool_call_update.replay", "tool_call_update"),
    ("plan.replay", "plan"),
];
/// A person's message in the replay.
const PROMPT: &str = "user_message_chunk.replay";

/// One past exchange a load replayed: the person's prompt and the agent's updates after it.
#[derive(Debug, Clone, PartialEq, Default)]
pub(super) struct LoadedTurn {
    pub prompt: String,
    /// Each update's kind as a live turn logs it, and its `session/update` message as sent.
    pub updates: Vec<(&'static str, Value)>,
}

/// The update of a logged `session/update` message.
fn update_of(msg: &Value) -> Option<&Value> {
    msg.get("params").and_then(|p| p.get("update"))
}

/// The turns in `replayed` (a load's `.replay` records, oldest first, as `(kind, message)`), at
/// most the newest `max`. Updates of another session than `agent_sid` (a subagent's) are left out.
pub(super) fn turns(
    replayed: impl IntoIterator<Item = (String, Value)>,
    agent_sid: &str,
    max: usize,
) -> Vec<LoadedTurn> {
    let mut out: Vec<LoadedTurn> = Vec::new();
    // Whether the newest record was a person's chunk: the next one continues that message.
    let mut in_prompt = false;
    for (kind, msg) in replayed {
        let own = msg
            .get("params")
            .and_then(|p| p.get("sessionId"))
            .and_then(Value::as_str)
            .is_none_or(|sid| sid == agent_sid);
        if !own {
            continue;
        }
        if kind == PROMPT {
            if !in_prompt {
                out.push(LoadedTurn::default());
            }
            in_prompt = true;
            let text = update_of(&msg)
                .and_then(|u| u.get("content"))
                .filter(|c| c.get("type").and_then(Value::as_str) == Some("text"))
                .and_then(|c| c.get("text"))
                .and_then(Value::as_str)
                // What cmux added for the agent beside the person's words (`prompt_context.rs`)
                // comes back as a block of its own: never the person's text.
                .filter(|text| !crate::prompt_context::is_context_text(text));
            if let (Some(text), Some(turn)) = (text, out.last_mut()) {
                turn.prompt.push_str(text);
            }
            continue;
        }
        let Some((_, live)) = PAST.iter().find(|(replay, _)| *replay == kind) else { continue };
        in_prompt = false;
        // A conversation whose first prompt the agent no longer holds (compacted away) still
        // shows what the agent did: a turn with no prompt, as a page that begins inside a turn.
        if out.is_empty() {
            out.push(LoadedTurn::default());
        }
        if let Some(turn) = out.last_mut() {
            turn.updates.push((live, msg));
        }
    }
    let skip = out.len().saturating_sub(max);
    out.drain(..skip);
    out
}

/// The tool calls of `turn` the replay left running or pending, in the order they started.
pub(super) fn unsettled(turn: &LoadedTurn) -> Vec<String> {
    let mut open: std::collections::HashMap<&str, usize> = std::collections::HashMap::new();
    let mut seq: usize = 0;
    for (_, msg) in &turn.updates {
        let Some(update) = update_of(msg) else { continue };
        let Some(id) = update.get("toolCallId").and_then(Value::as_str) else { continue };
        let status = update.get("status").and_then(Value::as_str);
        let starts = update.get("sessionUpdate").and_then(Value::as_str) == Some("tool_call");
        match status {
            Some("completed" | "failed") => {
                open.remove(id);
            }
            // A call with no status is pending (ACP's default); an update with none changes none.
            None if !starts => {}
            _ => {
                open.entry(id).or_insert_with(|| {
                    let order = seq;
                    seq += 1;
                    order
                });
            }
        }
    }
    if open.is_empty() {
        return Vec::new();
    }
    let mut ordered: Vec<(&str, usize)> = open.into_iter().collect();
    ordered.sort_unstable_by_key(|&(_, order)| order);
    ordered.into_iter().map(|(id, _)| id.to_owned()).collect()
}

/// The records `turn` shows as, oldest first, `turn_started` first (as `native_history`'s
/// `turn_records` builds a transcript's turn).
pub(super) fn records(
    turn: &LoadedTurn,
    agent_sid: &str,
    turn_id: &str,
    prompt_id: &str,
) -> Vec<TurnRecord> {
    let record = |dir, kind, msg| TurnRecord { dir, kind, msg, at: None, names_turn: false };
    let mut out = vec![record(
        "mux",
        "turn_started",
        json!({"prompt": turn.prompt.chars().take(200).collect::<String>(), "client": "adopt", "promptId": prompt_id, "turnId": turn_id, "control": "local"}),
    )];
    if !turn.prompt.is_empty() {
        out.push(record(
            "mux",
            "user_message",
            json!({"text": turn.prompt, "client": "adopt", "promptId": prompt_id, "turnId": turn_id}),
        ));
    }
    for (kind, msg) in &turn.updates {
        out.push(record("in", kind, msg.clone()));
    }
    for id in unsettled(turn) {
        out.push(record(
            "in",
            "tool_call_update",
            json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": agent_sid, "update": {"sessionUpdate": "tool_call_update", "toolCallId": id, "status": "failed"}}}),
        ));
    }
    let mut end = record("mux", "turn_end", json!({"stopReason": "end_turn", "turnId": turn_id}));
    end.names_turn = true;
    out.push(end);
    // A settled turn: clients and restart recovery read `turn_result`, not `turn_end`.
    let mut result = record(
        "mux",
        "turn_result",
        json!({"status": "completed", "stopReason": "end_turn", "turnId": turn_id, "promptId": prompt_id}),
    );
    result.names_turn = true;
    out.push(result);
    out
}

/// How many of a chat's newest prompts place it in a replay ([`first_unshown`]).
const PLACED_BY: usize = 16;

/// A prompt as two copies of it compare: the chat logs the person's words, the agent replays
/// the text it was sent, and the two may differ in their white space.
fn words(prompt: &str) -> String {
    prompt.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Where the turns a chat does not show yet begin in a replay. `replayed`: each replayed turn's
/// prompt, oldest first (empty for a turn with none). `shown`: the chat's own newest prompts,
/// oldest first. The chat's newest prompt is found in the replay; when the person sent the same
/// words more than once, the copy with the most of the chat's earlier prompts right before it is
/// the one, and of equal ones the oldest, so a turn the terminal ran is never left out. None when
/// the replay does not hold the chat's newest prompt (the agent compacted or rewound the
/// conversation, or the prompt is still on its way to it): nothing can be placed.
pub(super) fn first_unshown(replayed: &[&str], shown: &[String]) -> Option<usize> {
    let Some(newest) = shown.last().map(|p| words(p)) else { return Some(0) };
    let replayed: Vec<String> = replayed.iter().map(|p| words(p)).collect();
    // How many of the chat's prompts, newest first, the replay holds in a row ending at `at`.
    let run = |at: usize| {
        shown
            .iter()
            .rev()
            .zip(replayed.get(..=at).unwrap_or_default().iter().rev())
            .take_while(|(mine, theirs)| words(mine) == **theirs)
            .count()
    };
    let mut best: Option<(usize, usize)> = None;
    let matches =
        replayed.iter().enumerate().filter(|(_, prompt)| !newest.is_empty() && **prompt == newest);
    for (at, _) in matches {
        let run = run(at);
        if best.is_none_or(|(_, most)| run > most) {
            best = Some((at, run));
        }
    }
    best.map(|(at, _)| at + 1)
}

/// What a load replayed of a conversation's past, oldest first, as `(kind, message)`.
pub(crate) type Replayed = std::collections::VecDeque<(String, Value)>;

/// How many replayed records a load holds at most, the newest: a conversation's newest
/// [`MAX_TURNS`](crate::adopt_replay::MAX_TURNS) turns fit many times over, and a harness that
/// replays without end holds no more memory than this.
const HELD_RECORDS: usize = 100_000;

fn held(session: &Session) -> parking_lot::MutexGuard<'_, Option<Replayed>> {
    session.loaded_replay.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Starts to hold what `session`'s load replays, from nothing.
pub(super) fn collect(session: &Session) {
    *held(session) = Some(Replayed::new());
}

/// The tap's: holds replayed record `kind` of `session` while a load collects, when it is part
/// of the conversation's past. The log keeps no such record (`unread_records.rs`).
pub(super) fn keep(session: &Session, kind: &str, msg: &Value) {
    if kind != PROMPT && !PAST.iter().any(|(replay, _)| *replay == kind) {
        return;
    }
    if let Some(held) = held(session).as_mut() {
        if held.len() == HELD_RECORDS {
            held.pop_front();
        }
        held.push_back((kind.to_owned(), msg.clone()));
    }
}

/// What `session`'s load replayed since [`collect`], which ends the collecting.
pub(super) fn take(session: &Session) -> Replayed {
    held(session).take().unwrap_or_default()
}

/// Whether an agent's answer to `session/new` says its new conversation holds turns already
/// (`_meta.acpmux.hasPast`). An agent says it only to a daemon that reads them
/// (`_meta.acpmux.loadsPast` on the request).
pub(super) fn has_past(answer: &Value) -> bool {
    answer.pointer("/_meta/acpmux/hasPast").and_then(Value::as_bool) == Some(true)
}

/// Titles a chat that goes on another one by that one's title (`_meta.acpmux.title` of `answer`),
/// as a fork keeps its parent's: the person looks for the name they know, and the past's first
/// prompt, which titles a chat with none, is not it.
pub(super) fn keep_past_title(m: &mut SessionMeta, answer: &Value) {
    let title = answer.pointer("/_meta/acpmux/title").and_then(Value::as_str).unwrap_or_default();
    if title.trim().is_empty() || m.title.is_some() {
        return;
    }
    m.title = Some(short_text(title.trim(), 80));
    m.title_source = Some(super::titles::KEPT.to_owned());
    m.title_prompt = None;
}

impl Hub {
    /// Shows the past of the conversation `session`'s agent just opened ([`has_past`]): one load,
    /// with the `params` it was opened with; `opened` is the agent's answer to that. A load that
    /// fails leaves the chat as it is: it goes on, and shows nothing of its past.
    pub(super) async fn load_past(
        &self,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        mut params: Value,
        opened: &Value,
    ) {
        keep_past_title(&mut session.meta.lock().unwrap_or_else(|e| e.into_inner()), opened);
        let sid = session.read_meta(|m| m.agent_session_id.clone());
        let (Some(sid), Some(root)) = (sid, params.as_object_mut()) else { return };
        root.insert("sessionId".into(), json!(sid));
        let hold = super::lifecycle::ReplayHold::start(session, child);
        collect(session);
        session.loading.store(true, Ordering::SeqCst);
        let answer = child.request(crate::rpc::method::SESSION_LOAD, params).await;
        session.loading.store(false, Ordering::SeqCst);
        hold.end().await;
        match answer {
            Ok(answer) => {
                self.absorb_session_response(session, &answer);
                self.show_loaded(session);
            }
            Err(error) => {
                drop(take(session));
                tracing::warn!(session = %session.id, %error, "the new conversation's past did not load");
            }
        }
    }

    /// Logs `turns` as past turns of `session`, their ids under `label`.
    fn log_loaded(&self, session: &Session, turns: &[LoadedTurn], agent_sid: &str, label: &str) {
        self.count_past_turns(session, turns.iter().map(|t| t.prompt.as_str()));
        for (i, turn) in turns.iter().enumerate() {
            let ids = (format!("{label}-{i}"), format!("{label}-prompt-{i}"));
            self.append_past_turn(session, records(turn, agent_sid, &ids.0, &ids.1));
        }
    }

    /// After a load of `session`'s conversation answered: what the load replayed ([`collect`])
    /// becomes the turns the chat does not show yet (module docs). A chat that shows no message
    /// takes the replay's newest turns as its past (an adopt). A chat that shows some takes the
    /// turns after its own newest prompt, the ones a terminal ran while it had the conversation;
    /// none when that prompt is not in the replay.
    pub(super) fn show_loaded(&self, session: &Arc<Session>) {
        let replayed = take(session);
        if replayed.is_empty() {
            return;
        }
        let agent_sid = session.read_meta(|m| m.agent_session_id.clone()).unwrap_or_default();
        if !self.shows_history(session) {
            let turns = turns(replayed, &agent_sid, crate::adopt_replay::MAX_TURNS);
            if !turns.is_empty() {
                self.log_loaded(session, &turns, &agent_sid, "adopted");
            }
            return;
        }
        // The chat's own newest prompts, as it shows them: a line the harness wrote into a turn
        // (`steer`) is no prompt of the person's.
        let mut shown: std::collections::VecDeque<String> = std::collections::VecDeque::new();
        let _ = self.store.scan_kinds(&session.id, &["user_message"], &mut |rec| {
            if rec.msg.get("steer").and_then(Value::as_bool) != Some(true) {
                if shown.len() == PLACED_BY {
                    shown.pop_front();
                }
                let text = rec.msg.get("text").and_then(Value::as_str).unwrap_or_default();
                shown.push_back(text.to_owned());
            }
            true
        });
        let mut turns = turns(replayed, &agent_sid, usize::MAX);
        if turns.is_empty() {
            return;
        }
        let prompts: Vec<&str> = turns.iter().map(|t| t.prompt.as_str()).collect();
        let shown: Vec<String> = shown.into();
        let Some(first) = first_unshown(&prompts, &shown) else {
            // Said in the log, so a chat that misses a terminal's turns names why.
            self.append(session, "mux", "history_unplaced", json!({"turns": turns.len()}));
            return;
        };
        turns.drain(..first.min(turns.len()));
        let skip = turns.len().saturating_sub(crate::adopt_replay::MAX_TURNS);
        turns.drain(..skip);
        if !turns.is_empty() {
            // The log's place of this load names its turns: no two loads share one.
            let label = format!("loaded-{}", Self::revision(session));
            self.log_loaded(session, &turns, &agent_sid, &label);
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "load_history_tests.rs"]
mod tests;
