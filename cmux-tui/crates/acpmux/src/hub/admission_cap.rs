//! Refusal helper for `admission::holds_saturated` (kept separate from `admission.rs` to stay
//! under its file-size ceiling). Flat `lanes.max_lanes` session-count caps never refuse a create;
//! admission gates solely on measured RAM and CPU pressure (`admission_cost.rs`).

use super::*;
use crate::hub::{start_gate, subsession_guard};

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
