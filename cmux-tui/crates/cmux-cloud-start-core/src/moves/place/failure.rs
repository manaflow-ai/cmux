//! Why a move stopped, as values the chip and its menu turn into words: the cause, the code the
//! far side refused with, the agent profile it named, and whether Retry can help.
//!
//! The app hands [`super::reduce`] a failure as free text (`Event::Failed`'s `reason`, the move's
//! own message, which embeds the far side's refusal: `acpmux refused the request: <code>: ...`).
//! The cause is read from that text once, here, so no client parses it and no client shows the raw
//! `transfer.harness` code. Copy stays in the UI.
//!
//! Leo, 2026-12-03, on a move the Cloud machine refused for its agent profile: "move to cloud and
//! back, the ui that gemini did isn't in, and it is taking 40+ seconds with nothing happening".

use serde::{Deserialize, Serialize};

/// What stopped the move.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Cause {
    /// The destination has no agent profile by the chat's harness name (acpmux
    /// `transfer.harness`): the same move is refused again until that changes.
    AgentNotOnTarget,
    /// The destination refused the move for another reason it named (`<area>.<code>`).
    Refused,
    /// A step ran past its bound.
    TimedOut,
    /// Anything else: a dropped connection, a copy that stopped.
    Other,
}

impl Cause {
    /// Whether the chip offers Retry: never for a refusal the same move gets again.
    pub fn retry_helps(self) -> bool {
        !matches!(self, Cause::AgentNotOnTarget)
    }

    /// Whether the destination turned the move down, so nothing of the chat moved.
    pub fn refused(self) -> bool {
        matches!(self, Cause::AgentNotOnTarget | Cause::Refused)
    }
}

/// A stopped move's cause as the view sends it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Failure {
    pub cause: Cause,
    /// The refusal's code (`transfer.harness`), for logs and the menu's tooltip; never shown alone.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    /// The agent profile the destination lacks (`claude-sr2`), with [`Cause::AgentNotOnTarget`].
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    /// What the destination said after its code, in its own words (`the chat is mid-turn`), with
    /// [`Cause::Refused`]: the menu's detail line, never the code itself.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub said: Option<String>,
}

/// The marker a far-side refusal carries in the move's message (`CloudMoveFailure`, `cmux link
/// agent move`'s error), followed by its code.
const REFUSED: &str = "refused the request: ";

/// The cause of a move that stopped with `reason`.
pub fn failure(reason: &str) -> Failure {
    let code = refusal_code(reason);
    let cause = match code.as_deref() {
        Some("transfer.harness") => Cause::AgentNotOnTarget,
        Some(_) => Cause::Refused,
        None if reason.contains("timed out") => Cause::TimedOut,
        None => Cause::Other,
    };
    let agent =
        (cause == Cause::AgentNotOnTarget).then(|| quoted_after(reason, "agent \"")).flatten();
    let said = code
        .as_deref()
        .filter(|_| cause == Cause::Refused)
        .and_then(|code| said_after(reason, code));
    Failure { cause, code, agent, said }
}

/// The `<area>.<code>` after the refusal marker, or a bare one the reason starts with.
fn refusal_code(reason: &str) -> Option<String> {
    let rest = reason
        .find(REFUSED)
        .and_then(|at| reason.get(at + REFUSED.len()..))
        .unwrap_or_else(|| reason.trim_start());
    let code: String = rest
        .chars()
        .take_while(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, '_' | '.'))
        .collect();
    let named = code.contains('.') && !code.starts_with('.') && !code.ends_with('.');
    let follows = rest.get(code.len()..).is_some_and(|after| after.starts_with(':'));
    (named && follows).then_some(code)
}

/// The text between `marker` and the next `"`.
fn quoted_after(reason: &str, marker: &str) -> Option<String> {
    let start = reason.find(marker)? + marker.len();
    let after = reason.get(start..)?;
    let name = after.get(..after.find('"')?)?.trim();
    (!name.is_empty()).then(|| name.to_owned())
}

/// The destination's own words after `code` and its colon, trimmed; none when it said nothing.
fn said_after(reason: &str, code: &str) -> Option<String> {
    let at = reason.find(code)? + code.len();
    let said = reason.get(at..)?.trim_start_matches(':').trim();
    (!said.is_empty()).then(|| said.to_owned())
}
