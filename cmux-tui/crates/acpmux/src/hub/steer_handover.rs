//! Steering for agents that never say they steer (https://github.com/manaflow-ai/cmux/issues/74119).
//!
//! acpmux steered only agents whose `initialize` says `_meta.steering.supported` (Claude Code's
//! adapter, Codex). Every other agent's queued prompt offered Stop & send, which cancelled the
//! turn, where Claude and Codex chats offer Send now. Three of them take a `session/prompt` sent
//! while their turn runs all the same, each in its own way (probed with `agy acp` 1.5.23,
//! `opencode acp` 1.19.6, Gemini CLI 0.72's ACP source):
//!
//! - Antigravity hands its turn over: it answers the running prompt `end_turn` at once, the work
//!   goes on (a running command is not stopped), the model reads the new words at its next step,
//!   and the new prompt's answer ends the turn.
//! - OpenCode folds it in: the model reads it at its next step, and every prompt of the turn is
//!   answered when the turn ends, as codex-acp's last one is (`steer_end.rs`).
//! - Gemini CLI hands its turn over by aborting the running prompt (`cancelled`), a tool call in
//!   flight with it: acpmux writes the steer only once no tool call of the turn is in flight, so
//!   it stops at most the model's current reply, as Send now stops Claude Code's current step.
//!
//! An answer a prompt got only because a later steer took the turn over does not end the turn:
//! it waits for the answer that does (`steer_end.rs` `agent_prompt_hook`), and every prompt of
//! the turn takes that one.

use super::*;
use std::sync::atomic::Ordering;

/// The `agentInfo.name` Antigravity's ACP server gives at `initialize`.
pub(crate) const ANTIGRAVITY_AGENT: &str = "Antigravity ACP Server";
/// OpenCode's.
pub(crate) const OPENCODE_AGENT: &str = "OpenCode";
/// Gemini CLI's.
pub(crate) const GEMINI_AGENT: &str = "gemini-cli";

/// How an agent that says nothing about steering at `initialize` takes a prompt sent while its
/// turn runs (module docs).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Takes {
    /// It does not: Stop & send cancels the turn.
    Not,
    /// Into the running turn, every prompt answered at its end (OpenCode).
    Folds,
    /// It answers the running prompt and runs the turn on under the new one (Antigravity).
    HandsOver,
    /// As `HandsOver`, aborting a tool call in flight: written between tool calls (Gemini CLI).
    HandsOverBetweenTools,
}

/// What an agent's `agentInfo` says about how it takes a steer it never said it takes.
pub(crate) fn takes(info: Option<&Value>) -> Takes {
    match info.and_then(|i| i.get("name")).and_then(Value::as_str) {
        Some(ANTIGRAVITY_AGENT) => Takes::HandsOver,
        Some(OPENCODE_AGENT) => Takes::Folds,
        Some(GEMINI_AGENT) => Takes::HandsOverBetweenTools,
        _ => Takes::Not,
    }
}

/// Whether an agent's `agentInfo` names one that hands its turn over to a steer.
pub(crate) fn hands_over(info: Option<&Value>) -> bool {
    matches!(takes(info), Takes::HandsOver | Takes::HandsOverBetweenTools)
}

/// Whether an agent's `initialize` answer says it takes steers: it says so
/// (`_meta.steering.supported`), or it is one that takes them all the same.
pub(crate) fn steers(init: &Value) -> bool {
    init.pointer("/_meta/steering/supported").and_then(Value::as_bool).unwrap_or(false)
        || takes(init.get("agentInfo")) != Takes::Not
}

/// Records what a started agent's `initialize` answer says about steering; returns `steering`.
pub(super) fn note_init(session: &Session, init: &Value) -> bool {
    let steering = steers(init);
    session.steering.store(steering, Ordering::SeqCst);
    note_takes(session, init.get("agentInfo"));
    steering
}

/// Records how the agent `info` names takes a steer (`Session::steer_handover`,
/// `Session::steer_between_tools`).
pub(super) fn note_takes(session: &Session, info: Option<&Value>) {
    let takes = takes(info);
    session.steer_handover.store(hands_over(info), Ordering::SeqCst);
    session.steer_between_tools.store(takes == Takes::HandsOverBetweenTools, Ordering::SeqCst);
}

/// How often a steer that waits for the turn's tool calls looks again ([`between_tools`]).
const TOOLS_POLL: std::time::Duration = std::time::Duration::from_millis(100);

/// Waits, for an agent that aborts a tool call in flight when a steer arrives, until turn
/// `turn_id` has none in flight, or no longer runs. At once for every other agent.
pub(super) async fn between_tools(session: &Session, turn_id: &str) {
    if !session.steer_between_tools.load(Ordering::SeqCst) {
        return;
    }
    loop {
        let busy = {
            let turn = session.turn.lock().unwrap_or_else(|e| e.into_inner());
            turn.as_ref().is_some_and(|t| t.turn_id == turn_id && t.doing.tool_in_flight())
        };
        if !busy {
            return;
        }
        tokio::time::sleep(TOOLS_POLL).await;
    }
}

/// A steer written to an agent that hands its turn over, until the agent answers it (or its
/// request is dropped): while it is with the agent an earlier prompt's answer does not end the
/// turn ([`InAgent::holds`]).
pub(super) struct InAgent<'a> {
    session: &'a Session,
    id: std::sync::Mutex<Option<String>>,
}

impl<'a> InAgent<'a> {
    /// Tracks nothing until [`InAgent::written`].
    pub(super) fn new(session: &'a Session) -> Self {
        Self { session, id: std::sync::Mutex::new(None) }
    }

    /// The steer `prompt_id` reached the agent.
    pub(super) fn written(&self, prompt_id: &str) {
        if !self.session.steer_handover.load(Ordering::SeqCst) || prompt_id.is_empty() {
            return;
        }
        let mut now = self.session.steer_now.lock().unwrap_or_else(|e| e.into_inner());
        now.in_agent.insert(prompt_id.to_owned());
        drop(now);
        *self.id.lock().unwrap_or_else(|e| e.into_inner()) = Some(prompt_id.to_owned());
    }

    /// The agent answered it: an earlier prompt that waits on it looks again.
    pub(super) fn answered(&self) {
        let Some(id) = self.id.lock().unwrap_or_else(|e| e.into_inner()).take() else { return };
        self.session.steer_now.lock().unwrap_or_else(|e| e.into_inner()).in_agent.remove(&id);
        self.session.steer_answered.notify_waiters();
    }

    /// Whether `answer`, the agent's to this prompt of turn `turn_id` (its own, or this steer),
    /// is one it gave only because a later steer took the turn over: the agent hands over, no
    /// Stop is ending the turn, and another steer is still with the agent.
    pub(super) fn holds_after(&self, turn_id: &str, answer: &Result<Value, RpcError>) -> bool {
        if !self.session.steer_handover.load(Ordering::SeqCst)
            || answer.is_err()
            || super::cancel::is_stopping(self.session, turn_id)
        {
            return false;
        }
        let own = self.id.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let now = self.session.steer_now.lock().unwrap_or_else(|e| e.into_inner());
        now.in_agent.iter().any(|id| Some(id) != own.as_ref())
    }
}

impl Drop for InAgent<'_> {
    fn drop(&mut self) {
        self.answered();
    }
}

/// Whether a steer is still with an agent that hands its turn over.
pub(super) fn pending(session: &Session) -> bool {
    !session.steer_now.lock().unwrap_or_else(|e| e.into_inner()).in_agent.is_empty()
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "steer_handover_tests.rs"]
mod tests;
