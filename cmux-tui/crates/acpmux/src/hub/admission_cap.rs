//! The lane cap a create meets at the daemon: at or past `lanes.max_lanes`, a create that is
//! no person's, not forced, not the Chief's and that no peer took waits for a slot in the
//! admission queue, then is refused, unless the host measures as not slowing down
//! ([`held_why`]). It is the rule cmux-infra's `lane_admission.verdict` and `cap_lifted` apply
//! to the shim's starts, with the same registry fields (`lanes.max_lanes`,
//! `lanes.max_cpu_fraction`), so a start sent straight to the daemon (`acpmux new`, JSON-RPC)
//! meets the same cap: an agent host with a cap of 12 ran 23 live lanes, its swap nearly full,
//! on 2026-12-16. On for every registry machine with a cap; off where this machine's
//! `lanes.hold_saturated` is `false` or `ACPMUX_SATURATED_HOLD` is `0` ([`hold_on`]).

use super::*;
use crate::hub::{start_gate, subsession_guard};

/// Load per core at which a host counts as slowing down (cmux-infra
/// `measured_capacity.SLOW_LOAD_PER_CORE`).
pub(crate) const SLOW_LOAD_PER_CORE: f64 = 2.0;

/// The `data` field that marks this refusal, which the slot queue waits on.
pub(crate) const FIELD: &str = "overCap";

/// Whether a create at or past this host's `lanes.max_lanes` may be held ([`held_why`]): on,
/// unless this machine's own `lanes.hold_saturated` is `false` or `SATURATED_HOLD_ENV` is `0`.
pub(crate) fn hold_on(
    registry: Option<&Value>,
    machine: Option<&str>,
    env: impl Fn(&str) -> Option<String>,
) -> bool {
    if env(SATURATED_HOLD_ENV).as_deref().map(str::trim) == Some("0") {
        return false;
    }
    let own = machine.and_then(|m| {
        registry?.get("machines")?.get(m)?.pointer("/lanes/hold_saturated")?.as_bool()
    });
    own != Some(false)
}

/// [`hold_on`] with this process's environment, for a create the hold may apply to (`holdable`).
pub(crate) fn on_here(registry: Option<&Value>, machine: Option<&str>, holdable: bool) -> bool {
    holdable && hold_on(registry, machine, |k| std::env::var(k).ok())
}

/// This machine's registry `lanes`, where [`held_why`] reads `max_cpu_fraction`.
pub(crate) fn lanes<'a>(registry: Option<&'a Value>, machine: Option<&str>) -> Option<&'a Value> {
    registry?.get("machines")?.get(machine?)?.get("lanes")
}

/// Why a host at or past its `lanes.max_lanes` takes no more now, or `None` when it measures as
/// not slowing down (the cap lifts), as cmux-infra's `lane_admission.cap_lifted` judges a shim
/// start: its load per core was read and is under `lanes.max_cpu_fraction` (at most
/// [`SLOW_LOAD_PER_CORE`]), the host budget does not read it saturated (`busy`), and one more
/// session fits its measured room (`fits`, `admission_cost::fits`). Unread load holds the cap.
/// `lanes`: this machine's registry `lanes`; `health`: its reading (`Room::of`'s fields).
pub(crate) fn held_why(
    lanes: Option<&Value>,
    health: &Value,
    busy: bool,
    fits: bool,
) -> Option<String> {
    let num = |p: &str| health.pointer(p).and_then(Value::as_f64).filter(|v| v.is_finite());
    let cores = num("/pressure/cores").or_else(|| num("/cpus")).filter(|c| *c > 0.0);
    let Some((load, cores)) = num("/pressure/load1").zip(cores) else {
        return Some("its load could not be read".into());
    };
    if busy {
        return Some("the host budget reads it saturated".into());
    }
    let declared = lanes
        .and_then(|l| l.get("max_cpu_fraction"))
        .and_then(Value::as_f64)
        .filter(|f| f.is_finite() && *f > 0.0);
    let share = declared.map_or(SLOW_LOAD_PER_CORE, |f| f.min(SLOW_LOAD_PER_CORE));
    let per_core = load / cores;
    if per_core >= share {
        return Some(format!("its load is {per_core:.2} a core, at or over {share}"));
    }
    (!fits).then(|| "one more session does not fit its measured room".into())
}

/// The refusal of a create at or past `lanes.max_lanes` whose cap did not lift ([`held_why`]).
pub(crate) fn refusal(
    live: usize,
    max: u64,
    why: &str,
    suggested: Option<&str>,
    scaling: bool,
) -> RpcError {
    let host = start_gate::host_label();
    let next = match suggested {
        Some(peer) => format!(
            "Next: start it on {peer} (`acpmux new --machine {peer}`), or `--machine auto`."
        ),
        None if scaling => {
            "Next: a machine is being added; start it with `--machine auto` once it joins.".into()
        }
        None => "Next: start it with `--machine auto` once a host has room.".into(),
    };
    let message = format!(
        "new session refused: {host} has {live} live sessions, at or past its cap of {max} (lanes.max_lanes), and {why}. {next} Override: acpmux new --force-admit, or {SATURATED_HOLD_ENV}=0 on this host.",
    );
    let data = json!({"live": live, "max": max, FIELD: why, "suggestedHost": suggested});
    subsession_guard::refusal(REASON, message, data)
}

/// What the slot queue's note says the start waits on: the cap (`over` set) or the saturated hold.
pub(crate) fn waits_on(over: &Value) -> &'static str {
    if over.is_null() {
        "is saturated and this session does not fit its room"
    } else {
        "is at its lane cap (lanes.max_lanes) and not measured as idle enough for one more"
    }
}

/// The refusal of `admission::holds_saturated`, naming where to start instead. `cost`: what the new
/// session costs against the host's room (`admission_cost::describe`).
pub(crate) fn saturated_refusal(
    live: usize,
    cost: &str,
    why: &str,
    suggested: Option<&str>,
    scaling: bool,
) -> RpcError {
    let host = start_gate::host_label();
    let next = match suggested {
        Some(peer) => format!(
            "Next: start it on {peer} (`acpmux new --machine {peer}`), or `--machine auto`."
        ),
        None if scaling => {
            "Next: a machine is being added; start it with `--machine auto` once it joins.".into()
        }
        None => {
            "Next: no connected host has room; start it with `--machine auto` once one does.".into()
        }
    };
    let message = format!(
        "new session refused: {host} is saturated ({why}) and {cost}, so it does not fit ({live} live sessions); a session here would slow the ones it has. {next} Override: acpmux new --force-admit, or {SATURATED_HOLD_ENV}=0 on this host.",
    );
    let data = json!({"live": live, "cost": cost, "saturated": why, "suggestedHost": suggested});
    subsession_guard::refusal(REASON, message, data)
}
