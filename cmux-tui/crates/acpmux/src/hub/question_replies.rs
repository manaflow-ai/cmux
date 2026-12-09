//! Part of `Hub`; see `hub/mod.rs`. Who asked a question, and the old turn-end reply's last
//! delivery.
//!
//! A session's `acpmux send --no-wait --class question` (or `block`) to a session it did not
//! start goes into the receiver's inbox (`inbox.rs`). From W5-S (bench round 4 A5 defect 2,
//! 2026-11-08) until 2026-12-09, the turn that answered it reported to the asker when it ended,
//! and the notice told the receiver "End your turn with your answer: acpmux sends this turn's
//! reply to ... when it ends". So the receiver wrote its answer to the other agent as its
//! turn's text, and that text drew in its chat as if said to the person reading it. Leo,
//! 2026-12-09, reading a coordinator's reply meant for another agent: "idk why you're sending
//! this in the thing to me tho instead of just purely as the acpmux send".
//!
//! Now no turn's text goes to an agent that did not wait for it: the notice tells the receiver
//! to answer with `inbox_reply` or the send tool (`acpmux send` in a shell) and to end its turn
//! silently, or with one line for the person (`inbox::reply_hint`). A caller that waits for the
//! reply on its send (`acpmux send` without `--no-wait`) still reads that turn's reply, as
//! before; a subagent still reads the reply to its own send to a lane (`lane_reports.rs`).
//!
//! What stays here: [`asker_of`], the session the daemon bound a send to, never a `from` a
//! caller wrote (review B1 of #39055); and [`Hub::question_reply_deliver`], for a reply a
//! subagent left unread before this change (`lane_report_subagents.rs` sweeps it to its lead).

use super::lane_reports::Report;
use super::*;

/// The session that asked, as the daemon bound the send to it: the `fromSessionId` of a
/// verified `session_message` (the daemon writes that kind itself, `server/requests.rs`), or of a
/// verified provenance whose `from` names the same session. Never a `from` a caller wrote alone:
/// a forged `from: <victim>` would put the reply, and a turn, in the victim's chat (review B1 of
/// #39055).
pub(super) fn asker_of(provenance: Option<&Value>) -> Option<String> {
    let p = provenance?;
    if p.get(crate::prompt_provenance::VERIFIED).and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let bound = crate::prompt_provenance::sender_of(Some(p)).0.filter(|id| !id.is_empty())?;
    let daemons = p.get("kind").and_then(Value::as_str) == Some("session_message");
    let same = super::inbox::sender_session(Some(p)).as_deref() == Some(bound.as_str());
    (daemons || same).then_some(bound)
}

impl Hub {
    /// Hands `report` (of `from`'s turn) to `asker`'s chat: a reply its asking subagent left
    /// unread and that subagent has ended (`lane_report_subagents.rs`).
    pub(super) async fn question_reply_deliver(
        self: &Arc<Self>,
        asker: &str,
        from: &str,
        report: &Report,
    ) -> Result<(), RpcError> {
        let Some(p) = self.session_get(asker) else {
            tracing::debug!(asker, from, "question reply dropped: the asker is no session here");
            return Ok(());
        };
        if super::queue::closing(&p) {
            tracing::debug!(asker, from, "question reply dropped: the asker's chat is closing");
            return Ok(());
        }
        self.lane_report_to_parent(p, from, report).await
    }
}
