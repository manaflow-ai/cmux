//! Asking the target before a move begins. A dry run, and a real move before it freezes or
//! copies anything, sends the target daemon `_acpmux/transfer_preflight` with what the source
//! knows of the chat by then; the target answers with `transfer_receive`'s own check
//! (`hub/transfer_in.rs` `receive_admission`), so a refusal it can give without the bytes (its
//! harness is not configured there, the chat is there already, a stale epoch, the schema) reaches
//! the person with the same code and text, and the chat is never frozen for a move that cannot
//! land.
use super::*;

/// A client of the target's daemon: the ssh forward that carries it (none for this machine's
/// own daemon, `--machine local`), and the daemon's `initialize` reply on it.
pub(super) struct Opened {
    pub(super) forward: Option<Forward>,
    pub(super) dst: std::sync::Arc<Client>,
    pub(super) init: Value,
}

impl Opened {
    pub(super) async fn close(self) {
        if let Some(forward) = self.forward {
            forward.close().await;
        }
    }
}

pub(super) async fn open(target: &Target, remote: &RemoteDaemon) -> Result<Opened> {
    let (forward, dst, init) = super::transfer::connect_target(&target.ssh, &remote.socket).await?;
    Ok(Opened { forward, dst, init })
}

/// The manifest the target is asked about ([`crate::transfer_preflight::manifest`]): one builder for
/// this CLI's dry run and the app's `cmux link agent move --preflight`.
pub(super) use crate::transfer_preflight::manifest;

/// What the target said of the chat.
#[derive(Debug, PartialEq)]
pub(super) enum Answer {
    /// It would take it. `lacking`: the recorded env names a start there would lack (none from
    /// a target older than the question, or with the manifest off there).
    Takes { lacking: Vec<String> },
    /// Its acpmux is older than the question: it could not be asked.
    Unasked,
}

/// Asks the target. `Err`: its refusal, as `transfer_receive` would give it.
/// `as_harness`: the move's `--as`, which the target checks as `transfer_receive` will.
pub(super) async fn ask(
    dst: &Client,
    id: &str,
    info: &Value,
    as_harness: Option<&str>,
) -> Result<Answer> {
    let mut params = json!({"manifest": manifest(id, info)});
    if let Some(name) = as_harness {
        params.set("asHarness", json!(name));
    }
    match dst.request("_acpmux/transfer_preflight", params).await {
        Ok(answer) => Ok(Answer::Takes { lacking: lacking(&answer) }),
        Err(e) if unasked(&e) => Ok(Answer::Unasked),
        Err(e) => Err(e),
    }
}

/// The preflight answer's `envLacking` names (and a hub move's `moved` answer's).
pub(super) fn lacking(answer: &Value) -> Vec<String> {
    answer
        .get("envLacking")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default()
}

/// The line a move prints when its target lacks recorded env: the chat would start there
/// without it (its first turn may fail on a missing key). A statement, never a gate.
pub(super) fn lacking_text(chat: &str, target: &str, lacking: &[String]) -> Option<String> {
    (!lacking.is_empty()).then(|| {
        format!(
            "{chat}: {target} lacks env its agent started with here: {} (set it in that \
             machine's harness profile or preset, or the chat starts there without it)",
            lacking.join(", ")
        )
    })
}

/// Whether the error is a daemon that does not know the request (JSON-RPC method not found).
fn unasked(e: &anyhow::Error) -> bool {
    e.downcast_ref::<crate::client::DaemonError>().is_some_and(|e| e.0.code == -32601)
}

/// The receipt's `errorCode` for a target's refusal: the daemon's own code, the `transfer.WHAT`
/// its message begins with.
/// Named chats to move, or the calling chat from `ACPMUX_SESSION_ID` / `ACPMUX_SESSION_NAME`
/// when an agent runs `session move` on itself without naming a session.
pub(super) fn own(sessions: &[String]) -> Vec<String> {
    sessions_or_own_with(sessions, |k| std::env::var(k).ok())
}

pub(super) fn sessions_or_own_with(
    sessions: &[String],
    env: impl Fn(&str) -> Option<String>,
) -> Vec<String> {
    if !sessions.is_empty() {
        return sessions.to_vec();
    }
    ["ACPMUX_SESSION_ID", "ACPMUX_SESSION_NAME"]
        .into_iter()
        .find_map(env)
        .map(|v| v.trim().to_owned())
        .filter(|v| !v.is_empty())
        .into_iter()
        .collect()
}

pub(super) fn refusal_code(e: &anyhow::Error) -> Option<&'static str> {
    let message = e.downcast_ref::<crate::client::DaemonError>()?.0.message.as_str();
    [
        "transfer.auth",
        "transfer.signed_out",
        "transfer.harness",
        "transfer.exists",
        "transfer.stale_epoch",
        "transfer.epoch_unreadable",
        "transfer.schema",
        "transfer.approved_prompts",
    ]
    .into_iter()
    .find(|code| message.strip_prefix(code).is_some_and(|rest| rest.starts_with(':')))
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_target_ask_tests.rs"]
mod tests;
