//! Refusals before the CLI writes an app request: a Chief write an agent may
//! not run, and an agent's page input whose tab lease refused it. Kept out of
//! app.rs for its line budget.

use std::os::unix::net::UnixStream;

use serde_json::{Value, json};

use super::{AppCommand, READ_TIMEOUT, page_lease};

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
/// refusal keeps the input off the page. A tab given by a prefix of its id,
/// or the browser nearest the caller (`page`), is named by the app first
/// (`browser.page.state`, a read), as the input itself would find it.
/// Without a browser host the input goes on as before.
pub(super) fn lease_refusal(
    stream: &mut UnixStream,
    method: &str,
    params: &Value,
) -> Option<Value> {
    let (given, agent) = page_lease::leased_input(method, params)?;
    // No browser host here: nothing to lease, and nothing to ask the app.
    let socket = page_lease::host_socket();
    if !socket.exists() {
        return None;
    }
    let tab = match given {
        Some(tab) if page_lease::is_whole_tab_id(tab) => tab.to_owned(),
        _ => {
            let state = given.map_or_else(|| json!({}), |tab| json!({"tab": tab}));
            let named =
                super::request(stream, "browser.page.state", state, READ_TIMEOUT).ok()?.ok()?;
            named
                .get("tab")
                .and_then(Value::as_str)
                .filter(|tab| page_lease::is_whole_tab_id(tab))?
                .to_owned()
        }
    };
    page_lease::take(&socket, &tab, agent).err()
}
