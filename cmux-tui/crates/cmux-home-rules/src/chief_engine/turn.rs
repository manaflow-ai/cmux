//! The transcript's stop and continue state (`HomeChiefTurnActions.swift`) and the answers of Start now and
//! Restart (`HomeChiefTurnControl.swift`). The daemon calls, the tasks and the transcript stay in Swift.

use crate::ops::{self, OpError};
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
struct UpdateRequest {
    /// The previous snapshot: its sequence, working flag, stopped flag, generation, and the Chief
    /// control it held (`None`: none).
    sequence: i64,
    working: bool,
    stopped: bool,
    generation: i64,
    had_control: bool,
    named: Option<String>,
    /// The new snapshot.
    is_chief: bool,
    is_hosted: bool,
    next_sequence: i64,
    next_working: bool,
    next_named: Option<String>,
    /// A stop or continue is in flight.
    in_flight: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct UpdateReply {
    generation: i64,
    stopped: bool,
    /// The Chief control the transcript keeps (this Chief's brain runs here).
    has_control: bool,
    named: Option<String>,
    sequence: i64,
    working: bool,
    /// Whether the transcript shows Continue.
    continue_available: bool,
}

/// Whether Continue shows: a control, a stopped turn, nothing working and no request in flight.
fn continue_available(has_control: bool, stopped: bool, working: bool, in_flight: bool) -> bool {
    has_control && stopped && !working && !in_flight
}

/// A new snapshot of the transcript: a new sequence, another named Chief, a control that came or went, or
/// work that began ends the stopped turn's generation, so an answer still on its way is dropped. With no
/// control held every update does.
fn update(request: UpdateRequest) -> UpdateReply {
    let available = request.is_chief && !request.is_hosted;
    let named_differs = !request.had_control || request.next_named != request.named;
    let changed = request.next_sequence != request.sequence
        || named_differs
        || available != request.had_control
        || (request.next_working && !request.working);
    let (generation, stopped) = if changed {
        (request.generation.saturating_add(1), false)
    } else {
        (request.generation, request.stopped)
    };
    UpdateReply {
        generation,
        stopped,
        has_control: available,
        named: if available { request.next_named } else { None },
        sequence: request.next_sequence,
        working: request.next_working,
        continue_available: continue_available(
            available,
            stopped,
            request.next_working,
            request.in_flight,
        ),
    }
}

#[derive(Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
struct OutcomeRequest {
    /// The generation the request began in, and the one now.
    began: i64,
    generation: i64,
    stopped: bool,
    /// `success`, `failure`, or (a stop) `success` with `flag`.
    failed: bool,
    /// A stop's `stopped`, a continue's `continued`.
    flag: Option<bool>,
    /// A continue's `reason`.
    reason: Option<String>,
    has_control: bool,
    working: bool,
    in_flight: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct OutcomeReply {
    stopped: bool,
    /// Tell the caller of a failed stop (a stale answer tells no one).
    report_failure: bool,
    continue_available: bool,
}

/// A stop's answer: `true` makes the turn stopped, `false` keeps what was, a failure is reported; an
/// answer from an earlier generation changes nothing.
fn stop_outcome(request: OutcomeRequest) -> OutcomeReply {
    let stale = request.began != request.generation;
    let stopped = request.stopped || (!stale && !request.failed && request.flag == Some(true));
    OutcomeReply {
        stopped,
        report_failure: !stale && request.failed,
        continue_available: continue_available(
            request.has_control,
            stopped,
            request.working,
            request.in_flight,
        ),
    }
}

/// A continue's answer: the turn stays stopped only when the brain was still busy (not yet settled); a
/// failed request leaves it stopped. An answer from an earlier generation changes nothing.
fn continue_outcome(request: OutcomeRequest) -> OutcomeReply {
    let stale = request.began != request.generation;
    let stopped = if stale {
        request.stopped
    } else if request.failed {
        true
    } else {
        request.flag != Some(true) && request.reason.as_deref() == Some("busy")
    };
    OutcomeReply {
        stopped,
        report_failure: false,
        continue_available: continue_available(
            request.has_control,
            stopped,
            request.working,
            request.in_flight,
        ),
    }
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct StartRequest {
    started: bool,
    note: Option<String>,
    name: String,
}

/// Start now's answer: `None` when it started, else the words of why not (the brain's note, or the
/// agent's name).
fn start_now(request: StartRequest) -> Option<String> {
    if request.started { None } else { Some(request.note.unwrap_or(request.name)) }
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct RestartRequest {
    errors: Vec<String>,
}

/// Restart's answer: `None` when every agent went on, else the errors joined.
fn restart(request: RestartRequest) -> Option<String> {
    (!request.errors.is_empty()).then(|| request.errors.join("; "))
}

pub(super) fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "turnUpdate" => ops::reply(&update(ops::parse(request)?)),
        "turnStopOutcome" => ops::reply(&stop_outcome(ops::parse(request)?)),
        "turnContinueOutcome" => ops::reply(&continue_outcome(ops::parse(request)?)),
        "turnStartNow" => ops::reply(&start_now(ops::parse(request)?)),
        "turnRestart" => ops::reply(&restart(ops::parse(request)?)),
        _ => Err(OpError::Unknown),
    }
}
