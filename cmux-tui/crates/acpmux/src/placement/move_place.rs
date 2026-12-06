//! Where a move to Cloud goes, asked of the daemon like every other placement
//! (`_acpmux/place` with `"to": "cloud"`, `server/place.rs`): broker step 2.
//!
//! Leo, 2026-12-03: "move to cloud and back i want to see what paths we're using cuz i dont think
//! we're properly doing a broker?"
//!
//! `cmux move --to cloud` (`cmux-tui` `cli/agent_move_cloud.rs`) and the app's Move to Cloud
//! (`CloudMove.swift`) picked their machine themselves and asked nothing of the placement rules
//! the rest of the fleet obeys. Now both ask here first, and the move goes only on `go: true`:
//!
//! - holds: a named machine a registry hold, a drain or the placement hold holds is refused
//!   (`placement::held`, the same rule as `_acpmux/place` and `session move`);
//! - plan caps: with `autocloud.tierCaps` on (`tier_gate.rs`), a move that starts a machine (a new
//!   one, or a paused one it resumes) goes through `cmux_tier_caps::decide` as a run VM's fork
//!   does. A move onto a machine already running adds no RAM and is admitted. A plan or list that
//!   was not read lets the move go, as the gate does for a fork;
//! - admission: the answer is logged as the shadow admission line (`shadow_admission.rs`), site
//!   `move-cloud`, in the log every other placement writes.
//!
//! Pure: the caller hands in the hold rule and whether the caps are on.

use cmux_tier_caps::{Decision, Request};
use serde_json::{Value, json};

use super::tier_gate;

/// The answer's `to`: a caller that finds no `to` here talks to an older daemon, which placed a
/// fleet host instead, and keeps its own pick.
pub const TO_CLOUD: &str = "cloud";

/// The `_acpmux/place` params of a move to Cloud: `machine` (the id the move names; none for a
/// new machine), `title` (its name), `machines` (a `cloud.machine.list` value), `plan` (a
/// `cloud.plan.get` value), `ramMb` (a new machine's size).
#[derive(Debug, Default, Clone, PartialEq)]
pub struct Ask {
    pub machine: Option<String>,
    pub title: Option<String>,
    pub machines: Option<Value>,
    pub plan: Option<Value>,
    pub ram_mb: Option<u64>,
}

impl Ask {
    pub fn of(params: &Value) -> Self {
        let text = |k: &str| {
            params.get(k).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
        };
        let machine = text("machine").map(|m| m.strip_prefix("machine:").unwrap_or(m).to_owned());
        Self {
            machine,
            title: text("title").map(str::to_owned),
            machines: params.get("machines").filter(|v| !v.is_null()).cloned(),
            plan: params.get("plan").filter(|v| !v.is_null()).cloned(),
            ram_mb: params.get("ramMb").and_then(Value::as_u64),
        }
    }
}

/// Whether `params` asks for a move to Cloud.
pub fn asked(params: &Value) -> bool {
    params.get("to").and_then(Value::as_str) == Some(TO_CLOUD)
}

/// The named machine's row of a `cloud.machine.list` value, by id or title.
fn row<'a>(list: &'a Value, id: &str) -> Option<&'a Value> {
    list.get("machines")?.as_array()?.iter().find(|r| {
        let field = |k: &str| r.get(k).and_then(Value::as_str);
        field("id") == Some(id) || field("machine_id") == Some(id) || field("title") == Some(id)
    })
}

/// The plan caps' verdict on `ask`: `(gate, refusal)`. `gate` is the answer's `gate`
/// (`off`, `unread`, `running`, or the decision), `refusal` why the move may not start now.
fn caps(ask: &Ask, caps_on: bool) -> (Value, Option<String>) {
    if !caps_on {
        return (json!({"state": "off"}), None);
    }
    let (Some(plan), Some(list)) = (&ask.plan, &ask.machines) else {
        return (
            json!({"state": "unread", "why": "plan or machine list not given; the move goes"}),
            None,
        );
    };
    let machines = tier_gate::machines_of(list);
    let named = ask.machine.as_deref().and_then(|id| row(list, id));
    let status = named.and_then(|r| r.get("status")).and_then(Value::as_str);
    if matches!(status, Some("running" | "pausing" | "provisioning" | "starting")) {
        return (
            json!({"state": "running", "why": "the machine runs: the move adds no RAM"}),
            None,
        );
    }
    let req = match named {
        // A paused machine the move resumes: its own size, as the crate counts it.
        Some(r) => {
            let id = r.get("id").or_else(|| r.get("machine_id")).and_then(Value::as_str);
            let mut req = tier_gate::request(
                id.unwrap_or_default(),
                ask.ram_mb,
                tier_gate::tier_of(plan),
                &machines,
            );
            if let Some(m) = machines.iter().find(|m| Some(m.id.as_str()) == id) {
                req.ram_mb = if m.ram_mb > 0 { m.ram_mb } else { req.ram_mb };
                req.disk_mb = 0; // its disk is held already
            }
            req.id = format!("resume-{}", id.unwrap_or_default());
            req
        }
        None => Request {
            id: "move-new".to_owned(),
            disk_mb: 0,
            ..tier_gate::request("", ask.ram_mb, tier_gate::tier_of(plan), &machines)
        },
    };
    let decision = cmux_tier_caps::decide(&req, &machines, tier_gate::pool_of(plan));
    let refusal = match &decision {
        Decision::Queue { reason, .. } => Some(format!(
            "no room on the plan now: {reason}; move again once a machine stops or pauses"
        )),
        Decision::Refuse { reason } => Some(format!("the plan cannot hold this machine: {reason}")),
        _ => None,
    };
    (
        json!({"state": state_word(&decision), "ramMb": req.ram_mb, "why": decision_why(&decision)}),
        refusal,
    )
}

fn state_word(d: &Decision) -> &'static str {
    match d {
        Decision::Admit => "admit",
        Decision::Burst { .. } => "burst",
        Decision::Reclaim { .. } => "reclaim",
        Decision::Queue { .. } => "queue",
        Decision::Refuse { .. } => "refuse",
    }
}

fn decision_why(d: &Decision) -> String {
    match d {
        Decision::Admit => "under the plan's cap".to_owned(),
        Decision::Burst { over_mb } => format!("{over_mb} MB past the cap on pool slack"),
        Decision::Reclaim { pause } => format!("after pausing {}", pause.join(", ")),
        Decision::Queue { reason, .. } | Decision::Refuse { reason } => reason.clone(),
    }
}

/// The answer to a move to Cloud: `{to, pick, new, go, refused, why, gate}`. `held` is the
/// hold rule for a machine name (`placement::held` with this machine's registry); `caps_on`
/// whether the plan caps are on (`tier_gate::on`).
pub fn decide(ask: &Ask, held: impl Fn(&str) -> Option<String>, caps_on: bool) -> Value {
    let new = ask.machine.is_none();
    let names = [ask.title.as_deref(), ask.machine.as_deref()];
    let hold = names.into_iter().flatten().find_map(|n| held(n).map(|why| format!("{n}: {why}")));
    let (gate, cap_refusal) = caps(ask, caps_on);
    let refused = hold.map(|why| format!("held: {why}")).or(cap_refusal);
    let go = refused.is_none();
    let why = match (&refused, new) {
        (Some(why), _) => why.clone(),
        (None, true) => "a new machine; no hold and the plan has room".to_owned(),
        (None, false) => "no hold on the machine and the plan has room".to_owned(),
    };
    json!({
        "to": TO_CLOUD,
        "pick": if go { ask.machine.clone().map(Value::String).unwrap_or(Value::Null) } else { Value::Null },
        "new": new,
        "go": go,
        "refused": refused,
        "why": why,
        "gate": gate,
    })
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "move_place_tests.rs"]
mod tests;
