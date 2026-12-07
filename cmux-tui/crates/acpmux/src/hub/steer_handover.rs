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

/// How a chat's agent takes a steer it never said it takes, kept only for one that hands its
/// turn over: the steers it holds, and a note each time it answers one.
#[derive(Default)]
pub(super) struct Style {
    /// It aborts a tool call in flight for a steer (Gemini CLI): a steer goes in between them.
    between_tools: bool,
    /// Steers written to it that it has not answered yet, by prompt id: while one is, an
    /// earlier prompt's answer does not end the turn.
    in_agent: StdMutex<std::collections::HashSet<String>>,
    /// Told when it answers one of `in_agent`.
    pub(super) answered: Notify,
}

impl Style {
    /// Whether a steer is still with the agent.
    pub(super) fn pending(&self) -> bool {
        !self.in_agent.lock().unwrap_or_else(|e| e.into_inner()).is_empty()
    }
}

/// Each chat's [`Style`] by session id, for a chat whose agent hands its turn over.
static STYLES: std::sync::LazyLock<StdMutex<HashMap<String, Arc<Style>>>> =
    std::sync::LazyLock::new(Default::default);

/// Records how the agent `info` names takes a steer, for chat `session_id`; returns whether it
/// steers without saying so.
fn note(session_id: &str, info: Option<&Value>) -> bool {
    let takes = takes(info);
    let mut styles = STYLES.lock().unwrap_or_else(|e| e.into_inner());
    if hands_over(info) {
        let between_tools = takes == Takes::HandsOverBetweenTools;
        let keep = styles.get(session_id).is_some_and(|s| s.between_tools == between_tools);
        if !keep {
            styles.insert(
                session_id.to_owned(),
                Arc::new(Style { between_tools, ..Default::default() }),
            );
        }
    } else {
        styles.remove(session_id);
    }
    takes != Takes::Not
}

/// The chat's [`Style`], when its agent hands its turn over.
pub(super) fn style(session: &Session) -> Option<Arc<Style>> {
    STYLES.lock().unwrap_or_else(|e| e.into_inner()).get(&session.id).cloned()
}

/// Whether the chat's agent hands its turn over to a steer.
pub(super) fn hands_over_now(session: &Session) -> bool {
    style(session).is_some()
}

/// Records what a started agent's `initialize` answer says about steering; returns `steering`.
pub(in crate::hub) fn note_init(session: &Session, init: &Value) -> bool {
    note(&session.id, init.get("agentInfo"));
    let steers = steers(init);
    session.steering.store(steers, Ordering::SeqCst);
    steers
}

/// A chat adopted from the store, not started yet, by its saved `agentInfo`: whether it steers
/// though its saved `steering` may say not (Claude Code's adapter always does).
pub(in crate::hub) fn adopted(session_id: &str, info: Option<&Value>) -> bool {
    note(session_id, info) || crate::claude_stdio::steers_by_info(info)
}

/// How often a steer that waits for the turn's tool calls looks again ([`between_tools`]).
const TOOLS_POLL: std::time::Duration = std::time::Duration::from_millis(100);

/// Waits, for an agent that aborts a tool call in flight when a steer arrives, until turn
/// `turn_id` has none in flight, or no longer runs. At once for every other agent.
pub(super) async fn between_tools(session: &Session, turn_id: &str) {
    if !style(session).is_some_and(|s| s.between_tools) {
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
/// turn ([`InAgent::holds_after`]).
pub(super) struct InAgent<'a> {
    session: &'a Session,
    id: StdMutex<Option<(Arc<Style>, String)>>,
}

impl<'a> InAgent<'a> {
    /// Tracks nothing until [`InAgent::written`].
    pub(super) fn new(session: &'a Session) -> Self {
        Self { session, id: StdMutex::new(None) }
    }

    /// The steer `prompt_id` reached the agent.
    pub(super) fn written(&self, prompt_id: &str) {
        let Some(style) = style(self.session) else { return };
        if prompt_id.is_empty() {
            return;
        }
        style.in_agent.lock().unwrap_or_else(|e| e.into_inner()).insert(prompt_id.to_owned());
        *self.id.lock().unwrap_or_else(|e| e.into_inner()) = Some((style, prompt_id.to_owned()));
    }

    /// The agent answered it: an earlier prompt that waits on it looks again.
    pub(super) fn answered(&self) {
        let Some((style, id)) = self.id.lock().unwrap_or_else(|e| e.into_inner()).take() else {
            return;
        };
        style.in_agent.lock().unwrap_or_else(|e| e.into_inner()).remove(&id);
        style.answered.notify_waiters();
    }

    /// The chat's [`Style`] when `answer`, the agent's to this prompt of turn `turn_id` (its own,
    /// or this steer), is one it gave only because a later steer took the turn over: the agent
    /// hands over, no Stop is ending the turn, and another steer is still with the agent.
    pub(super) fn holds_after(
        &self,
        turn_id: &str,
        answer: &Result<Value, RpcError>,
    ) -> Option<Arc<Style>> {
        let style = style(self.session)?;
        if answer.is_err() || super::super::cancel::is_stopping(self.session, turn_id) {
            return None;
        }
        let own =
            self.id.lock().unwrap_or_else(|e| e.into_inner()).as_ref().map(|(_, id)| id.clone());
        let others = style
            .in_agent
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .any(|id| Some(id) != own.as_ref());
        others.then_some(style)
    }
}

impl Drop for InAgent<'_> {
    fn drop(&mut self) {
        self.answered();
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "steer_handover_tests.rs"]
mod tests;
