//! The computer-control lease rules of `ChiefComputerControlStore` and `ChiefComputerWiring`: who
//! holds a Chief's computer, when the person's lease ends, which calls are refused, and which
//! Cloud machine a Chief uses. Swift keeps the lease table, observers, tasks and localized text;
//! each step here takes a lease and returns the next one with its effects, in the order Swift ran
//! them.

use super::computer::Holder;
use crate::ops::Cost::{Constant, Derived};
use crate::ops::{self, OpError};
use crate::ops::{Op, op};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// `ChiefComputerControlStore.leaseIdleMs`: the person's lease ends this long after their last input.
pub const LEASE_IDLE_MS: i64 = 10 * 60_000;
/// `ChiefComputerControlStore.useWindowMs`: a machine automation touched this recently is in use.
pub const USE_WINDOW_MS: i64 = 60_000;

/// `HomeChiefComputerControlState`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ControlState {
    pub holder: Holder,
    #[serde(default)]
    pub since_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

impl ControlState {
    pub fn chief(since_ms: i64) -> Self {
        Self { holder: Holder::Chief, since_ms, reason: None }
    }
}

/// The store's `Lease`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Lease {
    pub state: ControlState,
    #[serde(default)]
    pub asked_by_chief: bool,
    #[serde(default)]
    pub last_human_ms: i64,
}

impl Lease {
    fn of(state: ControlState) -> Self {
        Self { state, asked_by_chief: false, last_human_ms: 0 }
    }
}

/// What Swift does after a step, in order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Effect {
    /// `onAskEnded?(machine)`.
    AskEnded,
    /// `onHumanRequested?(machine, state)`.
    HumanRequested,
    /// `notify(key)`.
    Notify,
}

/// `ChiefComputerControlStore.Action`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Action {
    Status,
    TakeOver,
    HandBack,
    RequestHuman,
}

impl Action {
    pub fn parse(raw: &str) -> Option<Self> {
        Some(match raw {
            "status" => Self::Status,
            "take_over" => Self::TakeOver,
            "hand_back" => Self::HandBack,
            "request_human" => Self::RequestHuman,
            _ => return None,
        })
    }
}

/// `ChiefComputerControlStore.Refusal` (Swift words each one).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Refusal {
    NoMachine,
    BadAction,
    NotHere,
    UserOriginRequired,
    HumanHasControl,
}

/// `machineKey`: the trimmed id, when it is 1 to 128 letters, digits, `-` or `_`.
pub fn machine_key(raw: &str) -> Option<String> {
    let id = raw.trim();
    let ok = !id.is_empty()
        && id.chars().count() <= 128
        && id.chars().all(|c| c.is_alphanumeric() || c == '-' || c == '_');
    ok.then(|| id.to_string())
}

/// `trimmedReason`: trimmed, at most 200 characters; empty reads as none.
pub fn trimmed_reason(raw: Option<&str>) -> Option<String> {
    let text = raw?.trim();
    (!text.is_empty()).then(|| text.chars().take(200).collect())
}

/// `current(key)`: a machine's human lease past its idle end goes back to the Chief at that end.
/// Agent leases (`machine` false) and Chief leases come back as they are.
pub fn current(lease: Option<Lease>, machine: bool, now_ms: i64) -> (Option<Lease>, Vec<Effect>) {
    let Some(lease) = lease else { return (None, vec![]) };
    if !machine || lease.state.holder != Holder::Human {
        return (Some(lease), vec![]);
    }
    let end = lease.state.since_ms.max(lease.last_human_ms).saturating_add(LEASE_IDLE_MS);
    if now_ms < end {
        return (Some(lease), vec![]);
    }
    let mut effects = vec![];
    if lease.asked_by_chief {
        effects.push(Effect::AskEnded);
    }
    effects.push(Effect::Notify);
    (Some(Lease::of(ControlState::chief(end))), effects)
}

/// `state(key)`: the current lease's state; an unknown machine is the Chief's, an unknown agent none.
pub fn state(lease: Option<&Lease>, machine: bool) -> Option<ControlState> {
    match lease {
        Some(lease) => Some(lease.state.clone()),
        None if machine => Some(ControlState::chief(0)),
        None => None,
    }
}

/// One `perform` on a machine's lease (already `current`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Performed {
    /// The lease to store; `None` leaves the table as it was (the op fills in the current one).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lease: Option<Lease>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub state: Option<ControlState>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub refusal: Option<Refusal>,
    pub effects: Vec<Effect>,
}

/// `perform(action, machine:, reason:, byPerson:)` on the machine's current lease.
pub fn perform(
    current: Option<&Lease>,
    action: Action,
    reason: Option<&str>,
    by_person: bool,
    now_ms: i64,
) -> Performed {
    let before = current.cloned().unwrap_or_else(|| Lease::of(ControlState::chief(0)));
    let unchanged = |state: &ControlState| Performed {
        lease: None,
        state: Some(state.clone()),
        refusal: None,
        effects: vec![],
    };
    let refused =
        |refusal| Performed { lease: None, state: None, refusal: Some(refusal), effects: vec![] };
    let mut lease = before.clone();
    match action {
        Action::Status => return unchanged(&lease.state),
        Action::TakeOver => {
            if !by_person {
                return refused(Refusal::UserOriginRequired);
            }
            // A take-over while the Chief's ask stands keeps its since_ms: the person already holds it.
            if lease.state.holder != Holder::Human {
                lease.state =
                    ControlState { holder: Holder::Human, since_ms: now_ms, reason: None };
            }
            lease.asked_by_chief = false;
            lease.state.reason = None;
            lease.last_human_ms = now_ms;
        }
        Action::HandBack => {
            if lease.state.holder != Holder::Human {
                return unchanged(&lease.state);
            }
            if !(by_person || lease.asked_by_chief) {
                return refused(Refusal::UserOriginRequired);
            }
            lease = Lease::of(ControlState::chief(now_ms));
        }
        Action::RequestHuman => {
            let reason = trimmed_reason(reason);
            if lease.state.holder == Holder::Human {
                // The person drives already: a Chief's later ask only updates the reason of its own ask.
                if !lease.asked_by_chief {
                    return unchanged(&lease.state);
                }
                lease.state.reason = reason;
            } else {
                lease = Lease {
                    state: ControlState { holder: Holder::Human, since_ms: now_ms, reason },
                    asked_by_chief: true,
                    last_human_ms: 0,
                };
            }
        }
    }
    let mut effects = vec![];
    if lease.asked_by_chief && !before.asked_by_chief {
        effects.push(Effect::HumanRequested);
    }
    if before.asked_by_chief && !lease.asked_by_chief {
        effects.push(Effect::AskEnded);
    }
    if lease.state != before.state {
        effects.push(Effect::Notify);
    }
    Performed { state: Some(lease.state.clone()), lease: Some(lease), refusal: None, effects }
}

/// `run`'s checks before `perform`, in order: the machine id, the action, this Mac, a known machine.
pub fn run_check(
    machine: Option<&str>,
    action: Option<&str>,
    from_another_client: bool,
    knows: bool,
) -> Result<(String, Action), Refusal> {
    let machine = machine.and_then(machine_key).ok_or(Refusal::NoMachine)?;
    let action = action.and_then(Action::parse).ok_or(Refusal::BadAction)?;
    if action != Action::Status && from_another_client {
        return Err(Refusal::NotHere);
    }
    if action == Action::RequestHuman && !knows {
        return Err(Refusal::NoMachine);
    }
    Ok((machine, action))
}

/// `checkNotHeld`: automation the person did not start is refused while they hold the machine.
pub fn not_held(by_person: bool, state: Option<&ControlState>) -> Result<(), Refusal> {
    match state {
        Some(state) if !by_person && state.holder == Holder::Human => Err(Refusal::HumanHasControl),
        _ => Ok(()),
    }
}

/// `isInUse`: automation touched the machine within the use window.
pub fn in_use(last_automated_ms: Option<i64>, now_ms: i64) -> bool {
    last_automated_ms.is_some_and(|last| now_ms.saturating_sub(last) < USE_WINDOW_MS)
}

/// `noteInput`'s match: the human-held machine whose id equals `raw` ignoring case.
pub fn input_match<'a>(raw: &str, held: impl IntoIterator<Item = &'a str>) -> Option<&'a str> {
    held.into_iter().find(|machine| crate::compose::text::case_equal(machine, raw))
}

/// `apply(agent:state:)`: whether the Worker's answer replaces the known lease. Its since_ms only
/// grows; 0 is a lease the Worker reset (a new sandbox), which always lands.
pub fn apply_lands(known: Option<&ControlState>, state: &ControlState) -> bool {
    match known {
        Some(known) => {
            !(known == state || (state.since_ms != 0 && state.since_ms < known.since_ms))
        }
        None => true,
    }
}

/// `ChiefComputerWiring.machineName`: "Chief " and the conversation's last 8 characters.
pub fn machine_name(conversation: &str) -> String {
    let count = conversation.chars().count();
    let tail: String = conversation.chars().skip(count.saturating_sub(8)).collect();
    format!("Chief {tail}")
}

/// `ChiefComputerWiring.machineGone`: the card's pick (`machine:<id>` or a bare id) names a
/// Cloud machine (`vm_`) the loaded list no longer has; nothing is gone before the first list.
pub fn machine_gone(picked: &str, listed: bool, machines: &[String]) -> bool {
    if !listed {
        return false;
    }
    let id = picked.strip_prefix("machine:").unwrap_or(picked);
    id.starts_with("vm_") && !machines.iter().any(|machine| machine == id)
}

/// A Cloud machine record as `attachedMachine` reads it.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MachineRecord {
    pub id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub status: String,
}

/// `attachedMachine` for a Cloud Chief: the first live machine named after the conversation.
pub fn cloud_attached<'a>(conversation: &str, records: &'a [MachineRecord]) -> Option<&'a str> {
    let name = machine_name(conversation);
    records
        .iter()
        .find(|r| r.title == name && r.status != "destroyed" && r.status != "deleting")
        .map(|r| r.id.as_str())
}

/// `machineStatus`'s state word for a `CloudMachine.Status` raw value: a provisioning machine shows
/// running (the screen read is what tells), a pausing one suspending.
pub fn machine_status(status: &str) -> &str {
    match status {
        "provisioning" => "running",
        "pausing" => "suspending",
        other => other,
    }
}

/// `agentActs`: the machine is in use and the person does not hold it.
pub fn agent_acts(in_use: bool, holder: Option<Holder>) -> bool {
    in_use && holder != Some(Holder::Human)
}

// MARK: ops

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct LeaseRequest {
    lease: Option<Lease>,
    machine: bool,
    now_ms: i64,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct PerformRequest {
    lease: Option<Lease>,
    action: Option<String>,
    reason: Option<String>,
    by_person: bool,
    now_ms: i64,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct RunRequest {
    machine: Option<String>,
    action: Option<String>,
    from_another_client: bool,
    knows: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct HeldRequest {
    by_person: bool,
    state: Option<ControlState>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct InUseRequest {
    last_automated_ms: Option<i64>,
    now_ms: i64,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct InputRequest {
    raw: String,
    held: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ApplyRequest {
    #[serde(default)]
    known: Option<ControlState>,
    state: ControlState,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct RawRequest {
    raw: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct GoneRequest {
    picked: String,
    listed: bool,
    machines: Vec<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct AttachedRequest {
    conversation: String,
    records: Vec<MachineRecord>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct ActsRequest {
    in_use: bool,
    holder: Option<Holder>,
}

/// This module's op names.
pub const OPS: &[Op] = &[
    op("computerLeaseCurrent", Derived),
    op("computerLeasePerform", Derived),
    op("computerLeaseRun", Constant),
    op("computerLeaseNotHeld", Derived),
    op("computerLeaseInUse", Constant),
    op("computerLeaseInput", Derived),
    op("computerLeaseApply", Derived),
    op("computerMachineKey", Constant),
    op("computerTrimmedReason", Constant),
    op("computerMachineName", Derived),
    op("computerMachineGone", Derived),
    op("computerAttached", Derived),
    op("computerMachineStatus", Constant),
    op("computerAgentActs", Constant),
];

fn object(request: &Value) -> Value {
    if request.is_null() { json!({}) } else { request.clone() }
}

pub(super) fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    let request = &object(request);
    match name {
        "computerLeaseCurrent" => {
            let r: LeaseRequest = ops::parse(request)?;
            let (lease, effects) = current(r.lease, r.machine, r.now_ms);
            let state = state(lease.as_ref(), r.machine);
            Ok(json!({ "lease": lease, "state": state, "effects": effects }))
        }
        "computerLeasePerform" => {
            let r: PerformRequest = ops::parse(request)?;
            let Some(action) = r.action.as_deref().and_then(Action::parse) else {
                return Ok(json!({ "refusal": Refusal::BadAction, "effects": [] }));
            };
            // `perform` reads the lease through `current` first: its effects go before perform's,
            // and a lease that only expired is stored even when the action changes nothing.
            let (lease, mut effects) = current(r.lease, true, r.now_ms);
            let mut done =
                perform(lease.as_ref(), action, r.reason.as_deref(), r.by_person, r.now_ms);
            effects.append(&mut done.effects);
            done.effects = effects;
            if done.lease.is_none() {
                done.lease = lease;
            }
            ops::reply(&done)
        }
        "computerLeaseRun" => {
            let r: RunRequest = ops::parse(request)?;
            Ok(
                match run_check(
                    r.machine.as_deref(),
                    r.action.as_deref(),
                    r.from_another_client,
                    r.knows,
                ) {
                    Ok((machine, action)) => json!({ "machine": machine, "action": action }),
                    Err(refusal) => json!({ "refusal": refusal }),
                },
            )
        }
        "computerLeaseNotHeld" => {
            let r: HeldRequest = ops::parse(request)?;
            Ok(json!({ "refusal": not_held(r.by_person, r.state.as_ref()).err() }))
        }
        "computerLeaseInUse" => {
            let r: InUseRequest = ops::parse(request)?;
            Ok(json!({ "inUse": in_use(r.last_automated_ms, r.now_ms) }))
        }
        "computerLeaseInput" => {
            let r: InputRequest = ops::parse(request)?;
            Ok(json!({ "machine": input_match(&r.raw, r.held.iter().map(String::as_str)) }))
        }
        "computerLeaseApply" => {
            let r: ApplyRequest = ops::parse(request)?;
            Ok(json!({ "lands": apply_lands(r.known.as_ref(), &r.state) }))
        }
        "computerMachineKey" => {
            let r: RawRequest = ops::parse(request)?;
            Ok(json!({ "machine": r.raw.as_deref().and_then(machine_key) }))
        }
        "computerTrimmedReason" => {
            let r: RawRequest = ops::parse(request)?;
            Ok(json!({ "reason": trimmed_reason(r.raw.as_deref()) }))
        }
        "computerMachineName" => {
            let r: AttachedRequest = ops::parse(request)?;
            Ok(json!({ "name": machine_name(&r.conversation) }))
        }
        "computerMachineGone" => {
            let r: GoneRequest = ops::parse(request)?;
            Ok(json!({ "gone": machine_gone(&r.picked, r.listed, &r.machines) }))
        }
        "computerAttached" => {
            let r: AttachedRequest = ops::parse(request)?;
            Ok(json!({ "machine": cloud_attached(&r.conversation, &r.records) }))
        }
        "computerMachineStatus" => {
            let r: RawRequest = ops::parse(request)?;
            Ok(json!({ "state": r.raw.as_deref().map(machine_status) }))
        }
        "computerAgentActs" => {
            let r: ActsRequest = ops::parse(request)?;
            Ok(json!({ "acts": agent_acts(r.in_use, r.holder) }))
        }
        _ => Err(OpError::Unknown),
    }
}
