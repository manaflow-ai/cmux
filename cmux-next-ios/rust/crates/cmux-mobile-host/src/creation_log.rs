//! Why a phone's request did not happen, in hostd's log: every request line hostd refuses
//! itself (its policy, a chat that is not exposed, a full queue), every refusal the daemon
//! answers to a creation (`create-workspace`, `new-workspace`, `new-conversation-tab`,
//! `create-terminal`, `agent-session-start`), and every creation still unanswered when its
//! wait ran out or its channel ended (the daemon may make it with no one to tell: a workspace
//! the phone never shows). Before this, only a whole channel's refusal was logged, so a phone's
//! "Couldn't create a workspace" left nothing on the Mac to say why (2026-12-04).
//!
//! The records are pure ([`refused`], [`daemon_refusal`], [`unanswered`]); [`log`] writes one.
//! Only the command, the error code and the reason are logged, never a request's other fields
//! (names, folders, prompts).

use serde_json::Value;

/// The commands whose failure the person sees as "Couldn't create …" on the phone.
const CREATION_COMMANDS: &[&str] =
    &["create-workspace", "new-workspace", "new-conversation-tab", "create-terminal", "agent-session-start"];

/// The longest reason logged: a daemon error is one line, but never a dump.
const MAX_REASON: usize = 240;

/// Where a request ended without happening.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Outcome {
    /// hostd answered it with a refusal and never sent it on.
    RefusedByHost,
    /// The daemon answered `ok: false`.
    RefusedByDaemon,
    /// No answer in the splice's wait: the channel ends, and the daemon may still apply it.
    NoAnswer,
    /// The phone's channel ended with it in flight: the daemon may still apply it.
    ChannelEnded,
}

impl Outcome {
    fn message(self) -> &'static str {
        match self {
            Self::RefusedByHost => "phone request refused",
            Self::RefusedByDaemon => "phone creation refused by the daemon",
            Self::NoAnswer => "phone creation unanswered: the daemon may still make it",
            Self::ChannelEnded => {
                "phone creation in flight when its channel ended: the daemon may still make it"
            }
        }
    }
}

/// One log record: what was asked, how it ended, and why.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Record {
    pub(crate) outcome: Outcome,
    /// The request's `cmd` (or a `cmux.protocol/2` `operation`); `?` when it had none.
    pub(crate) cmd: String,
    pub(crate) code: String,
    pub(crate) reason: String,
}

/// The `cmd` of a request line: a v12 `cmd`, else a v2 `operation`.
pub(crate) fn command_of(request: &[u8]) -> Option<String> {
    let request: Value = serde_json::from_slice(request).ok()?;
    request.get("cmd").or_else(|| request.get("operation")).and_then(Value::as_str).map(str::to_owned)
}

/// Whether `cmd` makes something the phone shows (a workspace, a tab, a chat).
pub(crate) fn is_creation(cmd: &str) -> bool {
    CREATION_COMMANDS.contains(&cmd)
}

/// The error code and reason of a refusal line: v12 (`error`, `error_code`) or v2
/// (`error: {code, message}`).
fn error_of(answer: &Value) -> (String, String) {
    match answer.get("error") {
        Some(Value::Object(error)) => (
            error.get("code").and_then(Value::as_str).unwrap_or("error").to_owned(),
            error.get("message").and_then(Value::as_str).unwrap_or_default().to_owned(),
        ),
        Some(Value::String(message)) => {
            (answer.get("error_code").and_then(Value::as_str).unwrap_or("error").to_owned(), message.clone())
        }
        _ => ("error".to_owned(), String::new()),
    }
}

fn bounded(reason: String) -> String {
    let mut line: String =
        reason.chars().take(MAX_REASON).map(|c| if c == '\n' || c == '\r' { ' ' } else { c }).collect();
    if reason.chars().nth(MAX_REASON).is_some() {
        line.push('…');
    }
    line
}

/// hostd refused `request` with `answer` (its refusal line): logged for every command.
pub(crate) fn refused(request: &[u8], answer: &[u8]) -> Record {
    let answer: Value = serde_json::from_slice(answer).unwrap_or(Value::Null);
    let (code, reason) = error_of(&answer);
    Record {
        outcome: Outcome::RefusedByHost,
        cmd: command_of(request).unwrap_or_else(|| "?".to_owned()),
        code,
        reason: bounded(reason),
    }
}

/// The daemon's `reply` to `cmd`: a record when it refused a creation, else none.
pub(crate) fn daemon_refusal(cmd: &str, reply: &Value) -> Option<Record> {
    if !is_creation(cmd) || reply.get("ok").and_then(Value::as_bool) != Some(false) {
        return None;
    }
    let (code, reason) = error_of(reply);
    Some(Record { outcome: Outcome::RefusedByDaemon, cmd: cmd.to_owned(), code, reason: bounded(reason) })
}

/// A creation `cmd` that got no answer (`outcome` says how it ended).
pub(crate) fn unanswered(cmd: &str, outcome: Outcome) -> Option<Record> {
    if !is_creation(cmd) {
        return None;
    }
    let (code, reason) = match outcome {
        Outcome::NoAnswer => ("no_answer", "the daemon did not answer in time"),
        _ => ("channel_ended", "the phone's channel ended before the daemon answered"),
    };
    Some(Record { outcome, cmd: cmd.to_owned(), code: code.to_owned(), reason: reason.to_owned() })
}

/// Writes `record` to hostd's log (stderr, the Mac app's hostd log).
pub(crate) fn log(record: &Record) {
    let Record { outcome, cmd, code, reason } = record;
    match outcome {
        Outcome::RefusedByHost | Outcome::RefusedByDaemon => {
            tracing::info!(cmd = %cmd, code = %code, reason = %reason, "{}", outcome.message());
        }
        Outcome::NoAnswer | Outcome::ChannelEnded => {
            tracing::warn!(cmd = %cmd, code = %code, reason = %reason, "{}", outcome.message());
        }
    }
}

/// [`refused`], logged: the splice calls it with each refusal it answers.
pub(crate) fn log_refused(request: &[u8], answer: &[u8]) {
    log(&refused(request, answer));
}

#[cfg(test)]
#[path = "creation_log_tests.rs"]
mod tests;
