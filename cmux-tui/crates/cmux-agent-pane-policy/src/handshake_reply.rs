//! What a failed `ready` or `reconnect` tells the page (Swift CmuxNextAgentPane
//! `AgentPaneHandshakeReply`'s failure reply and `AgentPaneHostError.isTransient` /
//! `isPlannedRestart`). The Swift host keeps the awaits and the model's state; it sends the facts
//! of its error and applies the answer. Layer-ownership.md: Rust owns the rules (Lawrence: "new logic goes
//! in Rust, not in the UI layer"). No I/O, no clock, no state.
//!
//! The `handshake_reply` op takes `{"step": ...}`:
//! - `host_error` `{error}` ([`HostError`]): `{"transient", "planned_restart"}`;
//! - `failure` `{error|null, refusal, machine_name|null}`: `{"details": object|null,
//!   "restart_acpmux": bool}`, the failure reply's `error.details` ([`failure_details`]).

use serde_json::{Map, Value, json};

/// The start of a foreign-home refusal's `reason` (Swift `AgentPaneHostError.foreignHomeReason`),
/// so [`HostError::is_transient`] tells it from an unknown peer.
pub const FOREIGN_HOME_REASON: &str = "it serves the acpmux home ";

/// Why the host could not produce a handshake (Swift `AgentPaneHostError`), with only the parts
/// the rules read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HostError {
    AcpmuxNotFound,
    DaemonFailed(Cause),
    DaemonRestarting,
    DaemonStopped,
    ChiefStopped,
    ChiefStarting,
    /// `holder` and `owner` known, and the refusal's `reason`.
    DaemonRefused {
        holder: bool,
        owner: bool,
        reason: String,
    },
    TimedOut,
}

/// Why the daemon could not be started or reached (Swift `AcpmuxFailureCause`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Cause {
    ReplacedBundle,
    ForeignHome,
    PeerRefused,
    NoWebSocket,
    Exited,
    PersonRestart,
    Refused,
    Other,
}

impl Cause {
    fn parse(name: &str) -> Option<Cause> {
        Some(match name {
            "replacedBundle" => Cause::ReplacedBundle,
            "foreignHome" => Cause::ForeignHome,
            "peerRefused" => Cause::PeerRefused,
            "noWebSocket" => Cause::NoWebSocket,
            "exited" => Cause::Exited,
            "personRestart" => Cause::PersonRestart,
            "refused" => Cause::Refused,
            "other" => Cause::Other,
            _ => return None,
        })
    }
}

impl HostError {
    /// `{"case": NAME, "cause"?, "holder"?, "owner"?, "reason"?}`, the Swift case names.
    pub fn parse(value: &Value) -> Option<HostError> {
        let flag = |key: &str| value.get(key).and_then(Value::as_bool).unwrap_or(false);
        Some(match value.get("case")?.as_str()? {
            "acpmuxNotFound" => HostError::AcpmuxNotFound,
            "daemonFailed" => HostError::DaemonFailed(Cause::parse(value.get("cause")?.as_str()?)?),
            "daemonRestarting" => HostError::DaemonRestarting,
            "daemonStopped" => HostError::DaemonStopped,
            "chiefStopped" => HostError::ChiefStopped,
            "chiefStarting" => HostError::ChiefStarting,
            "daemonRefused" => HostError::DaemonRefused {
                holder: flag("holder"),
                owner: flag("owner"),
                reason: value.get("reason")?.as_str()?.to_owned(),
            },
            "timedOut" => HostError::TimedOut,
            _ => return None,
        })
    }

    /// Whether the page's own retries can outlast this failure, so the pane shows nothing while it
    /// lasts (`details.reconnecting`). Leo, 2026-10-29: "STOP SHOWING FUCKING BULLSHIT ON LOAD". A
    /// daemon starting, restarting, handed off by an update, still loading, losing the start's lock
    /// race, or stopped while the page keeps looking for it all end without the person. A refusal
    /// nothing retries away is said at once: acpmux missing, another build's daemon (holder or
    /// owner known), a daemon on another home, and a daemon that refused to start from where it is.
    pub fn is_transient(&self) -> bool {
        match self {
            HostError::TimedOut
            | HostError::DaemonRestarting
            | HostError::DaemonStopped
            | HostError::ChiefStarting
            | HostError::ChiefStopped => true,
            HostError::DaemonFailed(cause) => !matches!(cause, Cause::Refused | Cause::ForeignHome),
            // A daemon of another acpmux home refuses whether or not its holder is known.
            HostError::DaemonRefused { holder, owner, reason } => {
                !holder && !owner && !reason.starts_with(FOREIGN_HOME_REASON)
            }
            HostError::AcpmuxNotFound => false,
        }
    }

    /// Whether the host is carrying out a planned restart or start of acpmux (an update's handoff,
    /// a chief that is starting): the page's link is not down for it (`details.handoff`; Leo,
    /// 2026-11-22: "surely we can think of better fixes than random timing which can shift").
    pub fn is_planned_restart(&self) -> bool {
        matches!(self, HostError::DaemonRestarting | HostError::ChiefStarting)
    }
}

/// The failure reply's `error.details` and whether it offers Restart acpmux. `error`: the host's
/// own error, None for any other error; `refusal`: the error is a host's own refusal
/// (`AgentPaneHostRefusal`) with its `machine_name`.
pub fn failure_details(
    error: Option<&HostError>,
    refusal: bool,
    machine_name: Option<&str>,
) -> (Option<Map<String, Value>>, bool) {
    let mut details = Map::new();
    // An error nobody classified retries like a transient one (#45047).
    let unclassified = error.is_none() && !refusal;
    if error.is_some_and(HostError::is_transient) || unclassified {
        details.insert("reconnecting".into(), json!(true));
    }
    // A restart the host carries out: the page shows no chip (webviews hostRetry.ts `hostPlannedRestart`).
    if error.is_some_and(HostError::is_planned_restart) {
        details.insert("handoff".into(), json!(true));
    }
    // A refused chat of another machine still names that machine on its chip (cx-k21v).
    if refusal && let Some(machine) = machine_name {
        details.insert("machineName".into(), json!(machine));
    }
    // A daemon another binary runs holds this app's socket: the page offers Restart acpmux.
    let restart = matches!(error, Some(HostError::DaemonRefused { owner: true, .. }));
    if restart {
        details.insert("restartAcpmux".into(), json!(true));
    }
    ((!details.is_empty()).then_some(details), restart)
}

/// The `handshake_reply` op; None for a request it cannot read.
pub fn call(request: &Value) -> Option<Value> {
    match request.get("step")?.as_str()? {
        "host_error" => {
            let error = HostError::parse(request.get("error")?)?;
            Some(
                json!({"transient": error.is_transient(), "planned_restart": error.is_planned_restart()}),
            )
        }
        "failure" => {
            let error = match request.get("error") {
                None | Some(Value::Null) => None,
                Some(value) => Some(HostError::parse(value)?),
            };
            let refusal = request.get("refusal").map_or(Some(false), Value::as_bool)?;
            let machine = match request.get("machine_name") {
                None | Some(Value::Null) => None,
                Some(value) => Some(value.as_str()?),
            };
            let (details, restart) = failure_details(error.as_ref(), refusal, machine);
            Some(json!({"details": details.map(Value::Object), "restart_acpmux": restart}))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_foreign_home_refusal_is_said_at_once() {
        let error = HostError::DaemonRefused {
            holder: false,
            owner: false,
            reason: format!(
                "{FOREIGN_HOME_REASON}/Users/a/.acpmux, not /Users/a/.cmux-next/acpmux"
            ),
        };
        assert!(!error.is_transient());
        let unknown = HostError::DaemonRefused {
            holder: false,
            owner: false,
            reason: "the socket's peer process is unknown".into(),
        };
        assert!(unknown.is_transient());
    }
}
