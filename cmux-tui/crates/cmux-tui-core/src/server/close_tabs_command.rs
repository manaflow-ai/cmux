//! Raw `close-tabs`: many placements and the terminals they end close in
//! one durable commit (`batch-close-v1`). With `close-reason-v1` an optional
//! `reason`: `session_end` (a browser session closing the tabs it opened for
//! itself) commits the same way but leaves no closed-history record.

use super::{
    MAX_CLOSE_TABS_SURFACES, MutationRequest, Mux, TabRef, resolve_tab_refs,
    validate_client_transaction, workspace_mutation,
};
use crate::mux::CloseReason;
use crate::panic_free::JsonFields;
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
    close_sizing: Option<crate::CloseSizingPolicy>,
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
    let tab_snapshots: Vec<(Option<String>, Option<String>, Option<String>, Option<String>)> = mux
        .with_state(|state| {
            surfaces
                .iter()
                .map(|surface_id| {
                    let tab_id =
                        state.resource_indexes.tab_ids.get(surface_id).map(ToString::to_string);
                    let term_id = state
                        .surfaces
                        .get(surface_id)
                        .and_then(|s| s.terminal_public_id())
                        .map(|t| t.as_str().to_owned());
                    let ws_info = state
                        .pane_of(*surface_id)
                        .and_then(|pane| state.screen_of(pane))
                        .and_then(|(ws_idx, _)| state.workspaces.get(ws_idx))
                        .map(|ws| (ws.public_id.to_string(), ws.key.clone()));
                    let (ws_id, ws_key) = ws_info.unzip();
                    (ws_id, ws_key, tab_id, term_id)
                })
                .collect()
        });
    let outcome = mux.close_tabs_for_with_sizing(
        surfaces,
        end_terminals,
        reason,
        close_sizing,
        &workspace_mutation,
    )?;
    if !outcome.replayed {
        for (ws_id, ws_key, tab_id, term_id) in tab_snapshots {
            if tab_id.is_some() || term_id.is_some() {
                mux.action_journal.record_mutation(
                    crate::action_journal::ActionKind::Close,
                    "tab",
                    "tab.close",
                    &workspace_mutation.actor,
                    &workspace_mutation.origin,
                    ws_id,
                    ws_key,
                    tab_id,
                    None,
                    term_id,
                    None,
                    None,
                );
            }
        }
    }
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

pub(super) fn batch_close_terminals_json(outcome: &crate::mux::BatchCloseOutcome) -> Value {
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
