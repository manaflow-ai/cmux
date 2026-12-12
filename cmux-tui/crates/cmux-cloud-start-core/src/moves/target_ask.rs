//! Move to Cloud asks the machine first: whether it would take the chat, before the machine is
//! updated, the folder copied, the login carried or the chat frozen (`cmux link agent preflight`,
//! the target daemon's `agent-transfer-preflight`, acpmux's `_acpmux/transfer_preflight`). Leo's
//! move sat on Setting up for 40+ seconds before the machine refused its agent profile at carry
//! (Leo, 2026-12-03: "it is taking 40+ seconds with nothing happening"); asked first, the same
//! refusal comes back in about a second and nothing has moved.
//!
//! Pure: the app runs the CLI once the machine's daemon is reachable and hands its output here;
//! [`verdict`] says whether the move goes on, and a refusal's words are the machine's own, which
//! [`super::place::failure`] reads into the chip's Not moved.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use super::cli::Answer;

/// `link agent preflight`'s bound: three reads of daemon memory and acpmux config, each bounded
/// at 10 s inside the CLI. Past this the move goes on to its own checks, as before.
pub const TIMEOUT_SECONDS: u64 = 15;

/// What the move does after asking.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Verdict {
    /// The machine takes the chat: the move goes on. `lacking`: env names a start there would
    /// lack (a statement, never a stop).
    Go { lacking: Vec<String> },
    /// The question could not be answered (an older daemon, a timeout, a lost link): the move
    /// goes on and its own receive answers, as before this step.
    Unasked,
    /// The machine, or this Mac's daemon, refused: the move stops here with these words, and
    /// nothing has moved.
    Refused { code: String, reason: String },
}

impl Verdict {
    pub fn goes_on(&self) -> bool {
        !matches!(self, Verdict::Refused { .. })
    }

    /// The words the move stops with (the reading's `refusal`, which the app throws as is); None
    /// when it goes on.
    pub fn refusal(&self) -> Option<&str> {
        match self {
            Verdict::Refused { reason, .. } => Some(reason),
            _ => None,
        }
    }
}

/// Codes that are no answer about the chat: a daemon that was not reached, was busy, or does
/// not know the question. The move goes on; a refusal would only hide what it says itself.
const NO_ANSWER: &[&str] = &[
    super::cli::BAD_ANSWER,
    "target_unreachable",
    "source_unreachable",
    "agent_transfer.unavailable",
    "agent_transfer.timeout",
    "agent_transfer.limit",
    "agent_transfer.busy",
    "agent_transfer.bad_request",
    "agent_transfer.not_trusted",
];

/// The verdict of `link agent preflight`'s answer (`answer`, `object` from [`super::cli::parse`]).
pub fn verdict(answer: &Answer, object: Option<&Map<String, Value>>) -> Verdict {
    if answer.ok {
        let field = |key: &str| object.and_then(|o| o.get(key));
        if field("unasked") == Some(&Value::Bool(true)) {
            return Verdict::Unasked;
        }
        let lacking = field("env_lacking")
            .and_then(Value::as_array)
            .map(|names| names.iter().filter_map(Value::as_str).map(str::to_owned).collect())
            .unwrap_or_default();
        return Verdict::Go { lacking };
    }
    let code = answer.error_code.clone().unwrap_or_else(|| super::cli::BAD_ANSWER.to_owned());
    if NO_ANSWER.contains(&code.as_str()) {
        return Verdict::Unasked;
    }
    let reason = answer.error.clone().filter(|e| !e.is_empty()).unwrap_or_else(|| code.clone());
    Verdict::Refused { code, reason }
}

/// Names in `reply` the chat's agent `link agent preflight` named (its `agent`), whatever the
/// verdict: the app picks the login the move carries by it, not by the tab's record, which a chat
/// started from the CLI leaves without one (a Codex chat carried a Claude login, 2026-12-05).
pub fn name_agent(object: Option<&Map<String, Value>>, reply: &mut Map<String, Value>) {
    let agent = object.and_then(|object| object.get("agent")).and_then(Value::as_str);
    if let Some(agent) = agent.filter(|agent| !agent.is_empty()) {
        reply.insert("agent".into(), Value::String(agent.to_owned()));
    }
}

#[cfg(test)]
#[path = "target_ask_tests.rs"]
mod tests;
