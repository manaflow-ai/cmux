//! Who stopped a turn. Leo, 2026-12-01, on a coordinator chat whose row read "You stopped after
//! 4m 39s" over a turn he never stopped: "what stop? i never told you to stop. wtf?" and "this is
//! false stop attribution".
//!
//! Many things stop a turn besides the person's Stop: another agent's message sent to interrupt
//! (`agent_pairs.rs`, the queue's interrupt steer), a route switch applied now (`route_switch.rs`),
//! a policy the agent cannot keep (`policy_mode.rs`), a filler chat freed for a new start
//! (`admission_redirect.rs`), a turn handed on (`auto_give.rs`), a plan built elsewhere
//! (`plan_build.rs`), another agent's `stop_session` (`subsessions.rs`), a `session/cancel` from a connection that is not the person's
//! (`server/requests/person_stop.rs`), and the forced ends acpmux makes itself: the stall watchdog
//! (`stalled_turn.rs`) and an agent's retries cut short (`turn_retry.rs`). Each reached the agent
//! as Claude Code's own interrupt text ("The user doesn't want to proceed ... STOP what you are
//! doing and wait for the user"), and each ended the turn `cancelled`, which every client draws as
//! "You stopped after".
//!
//! Now each of them names its [`StopOrigin`] before it stops the turn ([`record`]); `Hub::cancel`
//! takes one, so a new caller cannot leave it out. The turn's `turn_result` carries it as
//! `stoppedBy` (`{kind, label}`, `turns/finish.rs`), so a client draws "Stopped by acpmux" with
//! the reason and keeps "You stopped" for the person's Stop. And the agent's next prompt opens
//! with [`note`]: the person did not stop it, no one asked it to wait. A person's Stop always
//! wins over an origin recorded earlier for the same turn: if both happened, the person stopped
//! it. A Stop recorded for one turn says nothing about the next one.

use super::*;

/// Who stopped a turn. Only [`StopOrigin::Person`] is the person's.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StopOrigin {
    /// The person's Stop (`Hub::person_stop`).
    Person,
    /// Another agent's message sent with `interrupt` (`agent_pairs.rs`, `queue.rs`).
    AgentMessage,
    /// A model route switched now (`route_switch.rs`).
    RouteSwitch,
    /// The permission policy the turn began in can no longer hold (`policy_mode.rs`).
    Policy,
    /// A filler chat stopped to free its room for a new start (`admission_redirect.rs`).
    FreeFiller,
    /// The turn handed on to another chat (`auto_give.rs`).
    HandedOn,
    /// A plan whose build went elsewhere (`plan_build.rs`).
    PlanBuilt,
    /// Another agent's `stop_session` of this chat (`subsessions.rs`).
    AgentStop,
    /// A `session/cancel` from a connection that is not the person's: another agent, a script, the
    /// CLI (`server/requests/person_stop.rs`).
    OtherCaller,
    /// The stall watchdog: the agent said nothing for too long (`stalled_turn.rs`).
    Stalled,
    /// The model API refused the agent's sign-in on retry after retry (`turn_retry.rs`).
    SignInRefused,
    /// The agent's model route never answered (`turn_retry.rs`).
    RouteUnanswered,
}

impl StopOrigin {
    /// The `stoppedBy.kind` a client reads.
    pub(crate) fn kind(self) -> &'static str {
        match self {
            Self::Person => "person",
            Self::AgentMessage => "agent_message",
            Self::RouteSwitch => "route_switch",
            Self::Policy => "policy",
            Self::FreeFiller => "free_filler",
            Self::HandedOn => "handed_on",
            Self::PlanBuilt => "plan_built",
            Self::AgentStop => "agent_stop",
            Self::OtherCaller => "other_caller",
            Self::Stalled => "stalled",
            Self::SignInRefused => "sign_in_refused",
            Self::RouteUnanswered => "route_unanswered",
        }
    }

    /// Why, in a few words, after "Stopped by acpmux: ".
    pub(crate) fn label(self) -> &'static str {
        match self {
            Self::Person => "the person's Stop",
            Self::AgentMessage => "another agent's message sent to interrupt",
            Self::RouteSwitch => "a model route switch",
            Self::Policy => "a permission policy change",
            Self::FreeFiller => "room freed for a new chat",
            Self::HandedOn => "the turn handed on",
            Self::PlanBuilt => "the plan built elsewhere",
            Self::AgentStop => "another agent's stop_session",
            Self::OtherCaller => "a cancel from another agent or tool",
            Self::Stalled => "the stall watchdog",
            Self::SignInRefused => "the model API refusing the sign-in",
            Self::RouteUnanswered => "the model route not answering",
        }
    }

    pub(crate) fn is_person(self) -> bool {
        self == Self::Person
    }

    /// `stoppedBy` in a `turn_result` and a `stopping` record.
    pub(crate) fn json(self) -> Value {
        json!({"kind": self.kind(), "label": self.label()})
    }
}

/// `origin` is stopping the turn running now in `session`, if one runs. The person's Stop
/// replaces whatever was recorded for that turn; another origin only fills an empty slot or one
/// left from an earlier turn.
pub(crate) fn record(session: &Session, origin: StopOrigin) {
    let Some(turn) = session.turn() else { return };
    record_for(session, &turn.turn_id, origin);
}

/// [`record`] for turn `turn_id`, which may already have been replaced as the running turn.
pub(crate) fn record_for(session: &Session, turn_id: &str, origin: StopOrigin) {
    let mut slot = session.stop_origin.lock().unwrap_or_else(|e| e.into_inner());
    let keep = matches!(&*slot, Some((t, o)) if t == turn_id && o.is_person());
    if !keep {
        *slot = Some((turn_id.to_owned(), origin));
    }
}

/// Who is stopping turn `turn_id`, while it has not ended.
pub(crate) fn of(session: &Session, turn_id: &str) -> Option<StopOrigin> {
    let slot = session.stop_origin.lock().unwrap_or_else(|e| e.into_inner());
    slot.as_ref().filter(|(t, _)| t == turn_id).map(|(_, o)| *o)
}

/// Turn `turn_id` ended: who stopped it, taken. When it ended stopped or failed (`interrupted`),
/// one that was not the person leaves [`note`] owed to the agent's next prompt; a turn its agent
/// finished before the stop reached it owes none.
pub(crate) fn ended(session: &Session, turn_id: &str, interrupted: bool) -> Option<StopOrigin> {
    let origin = {
        let mut slot = session.stop_origin.lock().unwrap_or_else(|e| e.into_inner());
        match &*slot {
            Some((t, o)) if t == turn_id => {
                let o = *o;
                *slot = None;
                Some(o)
            }
            _ => None,
        }
    }?;
    if interrupted {
        *session.stop_note_owed.lock().unwrap_or_else(|e| e.into_inner()) =
            (!origin.is_person()).then_some(origin);
    }
    interrupted.then_some(origin)
}

/// What the agent reads first in the prompt after a turn something other than the person stopped.
/// Claude Code told it "The user doesn't want to proceed ... STOP what you are doing and wait for
/// the user", and agents took that for the person's order and held for hours.
pub(crate) fn note(origin: StopOrigin) -> String {
    format!(
        "[acpmux] Your previous turn was stopped by acpmux ({}), not by the person: no one asked \
         you to stop or to wait for the user. Any \"[Request interrupted by user]\" or \"The user \
         doesn't want to proceed\" just before this message came from that stop. Go on with this \
         message.",
        origin.label()
    )
}

/// The owed [`note`] goes first in `blocks`, once.
pub(super) fn prepend_owed(session: &Session, blocks: &mut Vec<Value>) {
    let owed = session.stop_note_owed.lock().unwrap_or_else(|e| e.into_inner()).take();
    if let Some(origin) = owed {
        blocks.insert(0, json!({"type": "text", "text": note(origin)}));
    }
}

/// A person's prompt clears an owed note only by being sent with it; a person's Stop clears it
/// (the person stopped the agent after that, so it is the person's stop now).
pub(crate) fn clear_owed(session: &Session) {
    session.stop_note_owed.lock().unwrap_or_else(|e| e.into_inner()).take();
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "stop_origin_tests.rs"]
mod tests;
