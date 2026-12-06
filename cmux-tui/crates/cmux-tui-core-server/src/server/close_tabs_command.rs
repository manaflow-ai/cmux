//! Raw `close-tabs`: many placements and the terminals they end close in
//! one durable commit (`batch-close-v1`). With `close-reason-v1` an optional
//! `reason`: `session_end` (a browser session closing the tabs it opened for
//! itself) commits the same way but leaves no closed-history record.

use super::{
    MAX_CLOSE_TABS_SURFACES, MutationRequest, Mux, TabRef, resolve_tab_refs,
    validate_client_transaction, workspace_mutation,
};
use cmux_tui_core::mux::CloseReason;
use cmux_tui_core::panic_free::JsonFields;
use serde_json::{Value, json};

pub(crate) const CLOSE_REASON_CAPABILITY: &str = "close-reason-v1";

#[allow(clippy::too_many_arguments)]
pub(super) fn run(
    mux: &Mux,
    client: u64,
    surfaces: &[TabRef],
    end_terminals: bool,
    transaction: Option<String>,
    reason: Option<CloseReason>,
    close_sizing: Option<cmux_tui_core::CloseSizingPolicy>,
    mutation: &MutationRequest,
) -> anyhow::Result<Value> {
    validate_client_transaction(transaction.as_deref())?;
    let workspace_mutation = workspace_mutation(mux, client, mutation)?;
    anyhow::ensure!(
        mutation.expected_generation.is_none() && mutation.expected_revision.is_none(),
        "close-tabs does not take expected_generation or expected_revision"
    );
    anyhow::ensure!(
        surfaces.len() <= MAX_CLOSE_TABS_SURFACES,
        "close-tabs takes at most {MAX_CLOSE_TABS_SURFACES} surfaces"
    );
    let surfaces = resolve_tab_refs(mux, surfaces)?;
    let outcome = mux.close_tabs_for_with_sizing(
        surfaces,
        end_terminals,
        reason,
        close_sizing,
        &workspace_mutation,
    )?;
    let mut reply = json!({
        "closed": outcome.closed(),
        "terminals": batch_close_terminals_json(&outcome),
        "resource_revision": outcome.resource_revision,
        "replayed": outcome.replayed,
    });
    // The closed groups this close stored (absent on a replay of a close
    // committed before they were reported).
    if let Some(ids) = outcome.result.get("closed_ids") {
        reply.insert("closed_ids", ids.clone());
    }
    if let Some(transaction) = transaction {
        reply.insert("transaction", json!(transaction));
    }
    Ok(reply)
}

pub(super) fn batch_close_terminals_json(outcome: &cmux_tui_core::mux::BatchCloseOutcome) -> Value {
    Value::Array(
        outcome
            .terminals()
            .into_iter()
            .map(|terminal| {
                json!({
                    "terminal_id": terminal.terminal_id,
                    "terminal_incarnation": terminal.terminal_incarnation,
                })
            })
            .collect(),
    )
}

#[cfg(test)]
#[path = "close_reason_tests.rs"]
mod tests;
