//! The JSON ops of the C ABI (`cmux_update_handoff_call`): one op name and
//! one request object in, one reply object out.
//!
//! - `handoff.plan` [`crate::PlanInput`] -> `{beside, reason}`.
//! - `handoff.ready` `{daemon_loaded, restore, windows}` -> `{ready, reason}`;
//!   `restore` is `restoring`, `waiting_launch`, `restored` or `gave_up`.
//! - `handoff.deadlines` `{}` -> `{ready_ms, shown_ms, drawn_cap_ms, new_give_up_ms, argument}`.
//! - `new.drawn` `{panes: [{name, still, painted}], elapsed_ms}` -> `{verdict, pending?}`;
//!   verdicts `wait`, `show`, `show_on_timeout`.
//! - `old.next` `{state, event, elapsed_ms}` -> `{state, action, reason?}`;
//!   states `waiting_ready`, `waiting_shown`, `quitting`, `fell_back`; events
//!   `ready`, `shown`, `new_exited`, `tick`; actions `wait`, `post_leaving`,
//!   `hide_and_quit`, `fall_back`.
//! - `new.next` `{state, event, elapsed_ms}` -> `{state, action, reason?}`;
//!   states `restoring`, `ready_sent`, `shown`, `owner`, `gone`; events
//!   `ready`, `leaving`, `abort`, `old_exited`, `tick`; actions `wait`,
//!   `post_ready`, `show`, `claim`, `show_and_claim`, `exit`.

use crate::{
    ARGUMENT, DRAWN_CAP_MS, NEW_GIVE_UP_MS, NewEvent, NewState, OldEvent, OldState, PaneFact,
    PlanInput, READY_DEADLINE_MS, ReadyInput, SHOWN_DEADLINE_MS, drawn, new_next, old_next, plan,
    ready,
};
use serde::Deserialize;
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

/// Why an op gave no reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpError {
    /// The op is not one of these.
    Unknown,
    /// The request is not the object the op takes.
    Invalid,
}

fn de<T: DeserializeOwned>(request: &Value) -> Result<T, OpError> {
    serde_json::from_value(request.clone()).map_err(|_| OpError::Invalid)
}

#[derive(Deserialize)]
struct Step<S, E> {
    state: S,
    event: E,
    #[serde(default)]
    elapsed_ms: u64,
}

#[derive(Deserialize)]
struct DrawnRequest {
    #[serde(default)]
    panes: Vec<PaneFact>,
    #[serde(default)]
    elapsed_ms: u64,
}

/// `{state, action, reason?}`: the action's tag and fields beside the next state.
fn step_reply<S: Serialize, A: Serialize>(state: S, action: A) -> Result<Value, OpError> {
    let mut reply = serde_json::to_value(action).map_err(|_| OpError::Invalid)?;
    let state = serde_json::to_value(state).map_err(|_| OpError::Invalid)?;
    reply.as_object_mut().ok_or(OpError::Invalid)?.insert("state".into(), state);
    Ok(reply)
}

/// Runs one op.
pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    match op {
        "handoff.plan" => {
            let r: PlanInput = de(request)?;
            serde_json::to_value(plan(&r)).map_err(|_| OpError::Invalid)
        }
        "handoff.ready" => {
            let r: ReadyInput = de(request)?;
            serde_json::to_value(ready(&r)).map_err(|_| OpError::Invalid)
        }
        "handoff.deadlines" => Ok(json!({
            "ready_ms": READY_DEADLINE_MS,
            "shown_ms": SHOWN_DEADLINE_MS,
            "drawn_cap_ms": DRAWN_CAP_MS,
            "new_give_up_ms": NEW_GIVE_UP_MS,
            "argument": ARGUMENT,
        })),
        "old.next" => {
            let r: Step<OldState, OldEvent> = de(request)?;
            let (state, action) = old_next(r.state, r.event, r.elapsed_ms);
            step_reply(state, action)
        }
        "new.next" => {
            let r: Step<NewState, NewEvent> = de(request)?;
            let (state, action) = new_next(r.state, r.event, r.elapsed_ms);
            step_reply(state, action)
        }
        "new.drawn" => {
            let r: DrawnRequest = de(request)?;
            serde_json::to_value(drawn(&r.panes, r.elapsed_ms)).map_err(|_| OpError::Invalid)
        }
        _ => Err(OpError::Unknown),
    }
}
