//! Refusals before the CLI writes an app request: a Chief write an agent may
//! not run, and an agent's page input whose tab lease refused it. Kept out of
//! app.rs for its line budget.

use serde_json::Value;

use super::{AppCommand, page_lease};

/// Chief writes (cx-ebm.60.9 layer 1): refused for agents pre-connect.
pub(super) fn chief_action_refusal(method: &str, params: &Value) -> Option<Value> {
    if method != "action.run" {
        return None;
    }
    let action = params.get("action").and_then(Value::as_str)?;
    super::super::chief::registry::agent_app_action_refusal(action)
}

/// [`chief_action_refusal`] of a command that calls one action.
pub(super) fn command_refusal(command: &AppCommand) -> Option<Value> {
    match command {
        AppCommand::Call { method, params, .. } => chief_action_refusal(method, params),
        _ => None,
    }
}

/// An agent's page input leases its tab first (`page_lease`); the lease's
/// refusal keeps the input off the page.
pub(super) fn lease_refusal(method: &str, params: &Value) -> Option<Value> {
    let (tab, agent) = page_lease::leased_input(method, params)?;
    page_lease::take(&page_lease::host_socket(), tab, agent).err()
}
