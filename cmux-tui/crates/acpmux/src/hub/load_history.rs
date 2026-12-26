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
//!   show as they do live. The replay names no time: for Antigravity, per-turn and tool-call
//!   timestamps are read from its SQLite conversation store (`antigravity_history.rs`); when no
//!   timestamps are available (e.g. OpenCode or an unreadable store), each record takes the time
//!   of the adopt and `turn_end` / `turn_result` carry `untimed: true` so clients never display a
//!   synthetic `Worked for 0s`.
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

use super::antigravity_history::{TurnTiming, match_timings};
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

/// The timestamp for one replayed update of a timed turn, advancing `cursor` monotonically
/// within `[started, ended]`. Tool calls and tool completions take their own DB step timestamps
/// when present so the turn waterfall and time breakdown reflect real durations too.
fn update_at(
    kind: &str,
    msg: &Value,
    timing: &TurnTiming,
    cursor: &mut u64,
    started: u64,
    ended: u64,
) -> u64 {
    if matches!(kind, "tool_call" | "tool_call_update")
        && let Some(update) = update_of(msg)
        && let Some(id) = update.get("toolCallId").and_then(Value::as_str)
        && let Some(&(tool_start, tool_end)) = timing.tools.get(id)
    {
        let finished =
            matches!(update.get("status").and_then(Value::as_str), Some("completed" | "failed"));
        let raw = if kind == "tool_call_update" && finished {
            tool_end.or(tool_start)
        } else {
            tool_start.or(tool_end)
        };
        if let Some(ts) = raw {
            let clamped = ts.clamp(started, ended);
            *cursor = (*cursor).max(clamped);
            return clamped;
        }
    }
    *cursor
}

/// The records `turn` shows as, oldest first, `turn_started` first (as `native_history`'s
/// `turn_records` builds a transcript's turn), with no known timestamps (`untimed: true`).
#[cfg(test)]
pub(super) fn records(
    turn: &LoadedTurn,
    agent_sid: &str,
    turn_id: &str,
    prompt_id: &str,
) -> Vec<TurnRecord> {
    records_timed(turn, agent_sid, turn_id, prompt_id, None)
}

/// The records `turn` shows as, oldest first, `turn_started` first. When `timing` is `Some`,
/// records carry their recovered wall-clock timestamps; when `None`, records are stamped at adopt
/// time and `turn_end` / `turn_result` carry `untimed: true` so clients omit a bogus `0s`.
pub(super) fn records_timed(
    turn: &LoadedTurn,
    agent_sid: &str,
    turn_id: &str,
    prompt_id: &str,
    timing: Option<&TurnTiming>,
) -> Vec<TurnRecord> {
    let record = |dir, kind, msg, at| TurnRecord { dir, kind, msg, at, names_turn: false };
    let started = timing.map(|t| t.started_at);
    let ended = timing.map(|t| t.ended_at.max(t.started_at));
    let mut out = vec![record(
        "mux",
        "turn_started",
        json!({"prompt": turn.prompt.chars().take(200).collect::<String>(), "client": "adopt", "promptId": prompt_id, "turnId": turn_id, "control": "local"}),
        started,
    )];
    if !turn.prompt.is_empty() {
        out.push(record(
            "mux",
            "user_message",
            json!({"text": turn.prompt, "client": "adopt", "promptId": prompt_id, "turnId": turn_id}),
            started,
        ));
    }
    let mut cursor = started.unwrap_or(0);
    for (kind, msg) in &turn.updates {
        let at = timing.map(|t| {
            let turn_end = t.ended_at.max(t.started_at);
            update_at(kind, msg, t, &mut cursor, t.started_at, turn_end)
        });
        out.push(record("in", kind, msg.clone(), at));
    }
    for id in unsettled(turn) {
        out.push(record(
            "in",
            "tool_call_update",
            json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": agent_sid, "update": {"sessionUpdate": "tool_call_update", "toolCallId": id, "status": "failed"}}}),
            ended,
        ));
    }
    let (end_msg, result_msg) = if timing.is_none() {
        (
            json!({"stopReason": "end_turn", "turnId": turn_id, "untimed": true}),
            json!({"status": "completed", "stopReason": "end_turn", "turnId": turn_id, "promptId": prompt_id, "untimed": true}),
        )
    } else {
        (
            json!({"stopReason": "end_turn", "turnId": turn_id}),
            json!({"status": "completed", "stopReason": "end_turn", "turnId": turn_id, "promptId": prompt_id}),
        )
    };
    let mut end = record("mux", "turn_end", end_msg, ended);
    end.names_turn = true;
    out.push(end);
    // A settled turn: clients and restart recovery read `turn_result`, not `turn_end`.
    let mut result = record("mux", "turn_result", result_msg, ended);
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

impl Hub {
    /// Logs `turns` as past turns of `session`, their ids under `label`, stamping each turn with
    /// its recovered `timings` entry when available.
    fn log_loaded(
        &self,
        session: &Session,
        turns: &[LoadedTurn],
        timings: &[Option<TurnTiming>],
        agent_sid: &str,
        label: &str,
    ) {
        self.count_past_turns(session, turns.iter().map(|t| t.prompt.as_str()));
        for (i, turn) in turns.iter().enumerate() {
            let ids = (format!("{label}-{i}"), format!("{label}-prompt-{i}"));
            let timing = timings.get(i).and_then(Option::as_ref);
            self.append_past_turn(session, records_timed(turn, agent_sid, &ids.0, &ids.1, timing));
        }
    }

    /// After a load of `session`'s conversation answered: what the load replayed ([`collect`])
    /// becomes the turns the chat does not show yet (module docs). A chat that shows no message
    /// takes the replay's newest turns as its past (an adopt). A chat that shows some takes the
    /// turns after its own newest prompt, the ones a terminal ran while it had the conversation;
    /// none when that prompt is not in the replay.
    pub(super) async fn show_loaded(&self, session: &Arc<Session>) {
        let replayed = take(session);
        if replayed.is_empty() {
            return;
        }
        let agent_sid = session.read_meta(|m| m.agent_session_id.clone()).unwrap_or_default();
        // Read before the chat's log is looked at: from there to the last record nothing waits, so
        // no other record comes in between.
        let past = self.antigravity_db_turns(session, &agent_sid).await;
        if !self.shows_history(session) {
            let turns = turns(replayed, &agent_sid, crate::adopt_replay::MAX_TURNS);
            if !turns.is_empty() {
                let timings = match_timings(&turns, &past);
                self.log_loaded(session, &turns, &timings, &agent_sid, "adopted");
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
            let timings = match_timings(&turns, &past);
            self.log_loaded(session, &turns, &timings, &agent_sid, &label);
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "load_history_tests.rs"]
mod tests;
