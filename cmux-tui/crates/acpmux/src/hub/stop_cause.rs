//! Why a turn ended stopped, named on its `turn_result` as `stopCause`, so a chat says "You
//! stopped after 9m 58s" only when the person pressed Stop or Escape (Leo, 2026-12-08: "it
//! shouldnt really say "you stopped""). Before, every cancelled turn read so, whatever ended it:
//! a turn acpmux interrupted to hand its agent another agent's message (`steer_unread_stepped`,
//! carried into the next turn) read "You stopped after 9m 58s" in Leo's NIGHTLY that night.
//!
//! - `person`: the person's own Stop (`server/requests/person_stop.rs`, a connection that proved
//!   the person key or a peer daemon forwarding its person's Stop).
//! - `requested`: a Stop from anyone else: another agent, a CLI, a client without the person key.
//! - `message`: the turn's agent was interrupted to read a message, and the work goes on in the
//!   next turn (`carried_turn.rs`).
//! - `moved`: a move of the chat cut it (`transfer_out.rs`).
//! - `quit`: Quit Everything ended it (`shutdown.rs` `write_cancelled`).
//! - `restart`: the daemon restarted under it (an update or a crash; `log_load.rs`
//!   `settle_open_turn`, or a harness that ended the turn while the daemon was stopping).
//! - `agent`: none of those: its harness ended the turn as cancelled on its own.
//!
//! The person's word stands: a later Stop by someone else of the same turn keeps `person`.

use super::{Hub, Session};

/// What stopped a turn (see the module docs).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum StopCause {
    Person,
    Requested,
    /// An explicit Stop replayed from the open turn's journal.
    RestoredStop,
    /// Also "requested" on the wire. Only this variant leaves a refused
    /// correction eligible for replay after a host handoff.
    TextYield,
    Message,
    Moved,
    Quit,
    Restart,
    Agent,
}

impl StopCause {
    /// The `stopCause` a `turn_result` carries.
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            StopCause::Person => "person",
            StopCause::Requested | StopCause::RestoredStop | StopCause::TextYield => "requested",
            StopCause::Message => "message",
            StopCause::Moved => "moved",
            StopCause::Quit => "quit",
            StopCause::Restart => "restart",
            StopCause::Agent => "agent",
        }
    }
}

/// What a turn's noted cause becomes when `cause` is noted for turn `turn_id`: the person's
/// Stop of the same turn is never replaced. A yield never overwrites
/// any Stop, even when its earlier outbound marker is replayed late.
pub(super) fn noted(
    current: Option<(String, StopCause)>,
    turn_id: &str,
    cause: StopCause,
) -> (String, StopCause) {
    match current {
        Some((turn, prior))
            if turn == turn_id && (prior == StopCause::Person || cause == StopCause::TextYield) =>
        {
            (turn, prior)
        }
        _ => (turn_id.to_owned(), cause),
    }
}

/// The cause turn `turn_id`'s cancelled end names: what was noted for it, else a carried turn's
/// message, else a stopping daemon's restart, else its agent's own end.
pub(super) fn resolved(
    noted: Option<(String, StopCause)>,
    turn_id: &str,
    carried: bool,
    shutting_down: bool,
) -> StopCause {
    match noted {
        Some((turn, cause)) if turn == turn_id => cause,
        _ if carried => StopCause::Message,
        _ if shutting_down => StopCause::Restart,
        _ => StopCause::Agent,
    }
}

/// A hosted yield may also arrive during replay after a reconnect. Record
/// it only for its original prompt, preserving a person's explicit Stop.
pub(super) fn note_interrupt(session: &Session, turn_id: &str, cause: StopCause) {
    if cause == StopCause::TextYield
        && let Some(gap) =
            session.restoring_tools.lock().unwrap_or_else(|e| e.into_inner()).as_mut()
    {
        gap.record_yield(turn_id);
        return;
    }
    note_installed(session, turn_id, cause);
}

/// Called directly under the installation lock for journal receipts.
pub(super) fn note_installed(session: &Session, turn_id: &str, cause: StopCause) {
    let turn = session.turn.lock().unwrap_or_else(|e| e.into_inner());
    if turn.as_ref().is_none_or(|t| t.turn_id != turn_id) {
        return;
    }
    note_locked(session, turn_id, cause);
}

/// The caller holds the turn lock and has matched this turn.
pub(super) fn note_locked(session: &Session, turn_id: &str, cause: StopCause) {
    let mut slot = session.stop_cause.lock().unwrap_or_else(|e| e.into_inner());
    // Publish the continuation note under the same fences as the cause.
    // A later Stop must be able to clear it permanently (cancel.rs).
    if cause != StopCause::TextYield {
        if slot.as_ref().is_none_or(|(id, prior)| {
            id != turn_id
                || *prior == StopCause::TextYield
                || (*prior == StopCause::Requested && cause == StopCause::RestoredStop)
        }) {
            *slot = Some((turn_id.to_owned(), cause));
        }
        let mut cut = session.cut_cause.lock().unwrap_or_else(|e| e.into_inner());
        if cut.as_deref() == Some(super::cut_cause::CLIENT_YIELD) {
            *cut = None;
        }
    } else {
        let next = noted(slot.take(), turn_id, StopCause::TextYield);
        if next.1 == StopCause::TextYield {
            *session.last_text_yield.lock().unwrap_or_else(|e| e.into_inner()) =
                Some(turn_id.to_owned());
            super::cut_cause::set(session, super::cut_cause::CLIENT_YIELD);
        }
        *slot = Some(next);
    }
}

/// A delivered text interrupt and an adopted explicit Stop both
/// settle this prompt. A raw internal cancel still allows recovery.
pub(super) fn settles(session: &Session, turn_id: &str) -> bool {
    let slot = session.stop_cause.lock().unwrap_or_else(|e| e.into_inner());
    slot.as_ref().is_some_and(|(id, cause)| {
        id == turn_id && matches!(cause, StopCause::TextYield | StopCause::RestoredStop)
    })
}

pub(super) fn yielded(session: &Session, turn: &str) -> bool {
    session.last_text_yield.lock().unwrap_or_else(|e| e.into_inner()).as_deref() == Some(turn)
}

impl Hub {
    /// Notes who asked to stop `session`'s running turn; nothing with no turn running.
    pub(crate) fn note_stop_cause(&self, session: &Session, cause: StopCause) {
        let Some(turn) = session.turn().map(|t| t.turn_id) else { return };
        let mut slot = session.stop_cause.lock().unwrap_or_else(|e| e.into_inner());
        *slot = Some(noted(slot.take(), &turn, cause));
    }

    /// The cause turn `turn_id`'s cancelled `turn_result` names, taken so that no later turn
    /// reads it. `carried`: its agent runs on in the next turn (`carried_turn.rs`).
    pub(super) fn take_stop_cause(
        &self,
        session: &Session,
        turn_id: &str,
        carried: bool,
    ) -> StopCause {
        let taken = {
            let mut slot = session.stop_cause.lock().unwrap_or_else(|e| e.into_inner());
            match slot.take() {
                Some((turn, cause)) if turn != turn_id => {
                    // Another turn's note (a Stop that raced the turn's start) stays for it.
                    *slot = Some((turn, cause));
                    None
                }
                other => other,
            }
        };
        resolved(taken, turn_id, carried, self.shutting_down())
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "stop_cause_tests.rs"]
mod tests;

/// The journal kind the replay filters request from the store.
pub(super) const CANCEL_RECEIPT: &str = crate::rpc::method::SESSION_CANCEL;

/// Classify a recorded notification without producing a cancellation.
/// Both the live tap and journal replay must recognize the same frames.
pub(super) fn is_session_cancel(method: &str) -> bool {
    method == CANCEL_RECEIPT
}

/// A request to yield is only conclusive when its host recorded the
/// actual outbound cancel for this turn.
pub(super) fn yielded_turn(event: &crate::store::EventRecord) -> Option<&str> {
    (event.dir == "out" && event.host_seq.is_some() && is_session_cancel(&event.kind))
        .then(|| {
            event
                .msg
                .pointer("/params/_meta/acpmux/yieldedTurn")
                .and_then(serde_json::Value::as_str)
        })
        .flatten()
}
