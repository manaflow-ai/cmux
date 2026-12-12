//! What `cmux dev stress-mock run` reports of its turns, decided without I/O: why a prompt was
//! refused, how each turn that ran ended, and which chats were mid-turn before the run began.

use serde_json::{Value, json};

/// The most refused starts the summary lists; the rest are only counted.
pub(super) const FAILURES_KEPT: usize = 20;
/// The most refused starts a run prints as they happen.
pub(super) const FAILURES_SAID: usize = 5;
/// The longest error text kept for one refused start, in bytes.
pub(super) const ERROR_MAX: usize = 300;

/// `text` on one line, at most [`ERROR_MAX`] bytes (cut at a character).
pub(super) fn bounded(text: &str) -> String {
    let line = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if line.len() <= ERROR_MAX {
        return line;
    }
    let mut end = ERROR_MAX;
    while !line.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}...", line.get(..end).unwrap_or_default())
}

/// The prompts acpmux refused: the first [`FAILURES_KEPT`] with their error text, and how many
/// there were.
#[derive(Debug, Default)]
pub(super) struct Failures {
    kept: Vec<Value>,
    total: usize,
}

impl Failures {
    /// Records the refusal of `chat` (its workspace's name) `seconds` into the run. True while
    /// the run still prints each one ([`FAILURES_SAID`]).
    pub fn record(&mut self, chat: &str, session: &str, error: &str, seconds: f64) -> bool {
        self.total += 1;
        if self.kept.len() < FAILURES_KEPT {
            self.kept.push(json!({
                "chat": chat,
                "session": session,
                "error": bounded(error),
                "seconds": (seconds * 10.0).round() / 10.0,
            }));
        }
        self.total <= FAILURES_SAID
    }

    /// Every refusal recorded, listed or not.
    #[cfg(test)]
    pub fn total(&self) -> usize {
        self.total
    }

    /// The summary's `failures` array.
    pub fn listed(&self) -> Value {
        Value::Array(self.kept.clone())
    }
}

/// How a turn that started came to its end, read from the chat's row once it is ready again
/// (`lastTurn` of `_acpmux/wait`'s row, for this prompt).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum End {
    Completed,
    /// The harness failed the turn (the mock fails some on purpose).
    Failed,
    /// Stopped before its end, after the mock asked for an approval nobody answered: the mock
    /// ends the wait itself (`--approval-timeout`).
    ApprovalTimeout,
    /// Stopped before its end for another reason.
    Cancelled,
    /// The row named no end for this prompt (the wait timed out, or a later turn replaced it).
    Unknown,
}

/// The end of the turn of `prompt_id` in a `_acpmux/wait` answer. `asked` is whether the chat was
/// seen waiting on an approval during the turn.
pub(super) fn end_of(answer: &Value, prompt_id: &str, asked: bool) -> End {
    let last = answer.pointer("/sessions/0/lastTurn");
    let Some(last) = last.filter(|l| l.get("promptId").and_then(Value::as_str) == Some(prompt_id))
    else {
        return End::Unknown;
    };
    match last.get("status").and_then(Value::as_str) {
        Some("completed") => End::Completed,
        Some("failed") => End::Failed,
        Some("cancelled") if asked => End::ApprovalTimeout,
        Some("cancelled") => End::Cancelled,
        _ => End::Unknown,
    }
}

/// Whether a `_acpmux/wait` answer shows its chat waiting on an approval.
pub(super) fn waits_on_approval(answer: &Value) -> bool {
    let Some(row) = answer.pointer("/sessions/0") else { return false };
    row.get("status").and_then(Value::as_str) == Some("waiting")
        || row.get("pendingPermissions").and_then(Value::as_u64).is_some_and(|n| n > 0)
}

/// The ended turns by how they ended.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Ends {
    pub completed: usize,
    pub failed: usize,
    pub approval_timeouts: usize,
    pub cancelled: usize,
    pub unknown: usize,
}

impl Ends {
    pub fn count(&mut self, end: End) {
        match end {
            End::Completed => self.completed += 1,
            End::Failed => self.failed += 1,
            End::ApprovalTimeout => self.approval_timeouts += 1,
            End::Cancelled => self.cancelled += 1,
            End::Unknown => self.unknown += 1,
        }
    }

    /// The summary's `ends` object; `approval_timeouts` is also a field of its own.
    pub fn listed(&self) -> Value {
        json!({
            "completed": self.completed,
            "failed": self.failed,
            "approval_timeout": self.approval_timeouts,
            "cancelled": self.cancelled,
            "unknown": self.unknown,
        })
    }
}

/// `run`'s summary. `turns`, `failed`, `cut` and `reconnects` are as they always were (`counts`
/// is the first three); the rest say why: the refused starts with their error text, how the
/// ended turns ended, and how many chats an earlier run had left mid-turn.
pub(super) fn summary(
    say: String,
    counts: [usize; 3],
    reconnects: usize,
    failures: &Failures,
    ends: &Ends,
    carried_over: usize,
) -> Value {
    let [turns, failed, cut] = counts;
    json!({
        "ok": true,
        "say": say,
        "turns": turns,
        "failed": failed,
        "cut": cut,
        "reconnects": reconnects,
        "failures": failures.listed(),
        "ends": ends.listed(),
        "approval_timeouts": ends.approval_timeouts,
        "carried_over": carried_over,
    })
}

/// Which of `sessions` are mid-turn in acpmux's session rows (`_acpmux/sessions`): running, or
/// waiting on an approval, from a `run` before this one. A chat with no row is not.
pub(super) fn mid_turn(sessions: &[String], rows: &[Value]) -> Vec<bool> {
    let busy: std::collections::HashSet<&str> = rows
        .iter()
        .filter(|row| {
            let status = row.get("status").and_then(Value::as_str).unwrap_or_default();
            matches!(status, "running" | "waiting") || row.get("turn").is_some_and(|t| !t.is_null())
        })
        .filter_map(|row| row.get("sessionId").and_then(Value::as_str))
        .collect();
    sessions.iter().map(|s| busy.contains(s.as_str())).collect()
}
