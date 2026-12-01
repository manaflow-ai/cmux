//! Which prompts a closing session refuses, and whether its close has begun (`queue.rs` re-exports
//! these; split out of it to keep it under the god-file budget).

use super::super::*;
use super::Slot;
use std::sync::atomic::Ordering;

/// Whether the prompt is one a closing session refuses: a lane's report.
pub(in super::super) fn refuses_closing(p: &Slot<'_>) -> bool {
    is_lane_report(p.provenance)
}

pub(in super::super) fn is_lane_report(provenance: Option<&Value>) -> bool {
    provenance.and_then(|v| v.get("kind")).and_then(Value::as_str)
        == Some(super::lane_reports::KIND)
}

/// Whether a dequeued prompt with `provenance` is a lane's report to `session`, closing now.
pub(in super::super) fn refuses_closing_run(session: &Session, provenance: Option<&Value>) -> bool {
    is_lane_report(provenance) && closing(session)
}

/// Whether `session`'s close has begun (`kill` marks it before anything else) or it is closed.
pub(in super::super) fn closing(session: &Session) -> bool {
    session.closing.load(Ordering::SeqCst) || session.status() == SessionStatus::Closed
}

/// The refusal of a lane's report to a session whose close has begun.
pub(in super::super) fn closing_error() -> RpcError {
    RpcError::invalid_params("the session is closing or closed: it takes no prompt")
        .with_data(json!({"reason": "session.closing", "closing": true}))
}
