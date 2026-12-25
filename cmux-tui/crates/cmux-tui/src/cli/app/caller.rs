//! The caller the CLI names on a call (`params.caller`): the agent chat,
//! terminal or Chief turn it runs in, and the agent it runs under
//! (`agent_claim`), so the app places its tabs beside it and keeps an agent's
//! browser out of the person's signed-in profiles.

use serde_json::{Value, json};

use super::page::takes_caller;
use cmux_json::JsonSet as _;

/// Methods that place a tab or report the caller: beside its chat
/// (`beside_caller`), else its session's workspace. `browser.open_link`,
/// `file.open`: agent shims run them terminal-less; without a caller they
/// opened in Home (user, 2026-11-18).
pub(super) const CALLER_METHODS: [&str; 6] = [
    "action.run",
    "browser.open_link",
    "browser.open_split",
    "file.open",
    "snapshot.get",
    "system.identify",
];

/// Caller from env: agent session (`CMUX_AGENT_SESSION`) and workspace
/// (`CMUX_WORKSPACE_ID`), else the terminal (`CMUX_TUI_TERMINAL_ID`).
pub(in crate::cli) fn caller_from(env: impl Fn(&str) -> Option<String>) -> Option<Value> {
    let set = |key: &str| env(key).filter(|value| !value.is_empty());
    // A Chief turn (`CMUX_CALLER_HOME_CHAT=1`) has no session the app
    // knows: name Home chat for its tabs.
    let home_chat = set("CMUX_CALLER_HOME_CHAT").as_deref() == Some("1");
    if let Some(session) = set("CMUX_AGENT_SESSION") {
        let mut caller = json!({ "agent_session": session });
        if home_chat {
            caller.set("home_chat", json!(true));
        } else if let Some(workspace) = set("CMUX_WORKSPACE_ID") {
            caller.set("workspace", json!(workspace));
        }
        return Some(caller);
    }
    if home_chat {
        return Some(json!({ "home_chat": true }));
    }
    set("CMUX_TUI_TERMINAL_ID").map(|terminal| json!({ "terminal_id": terminal }))
}

/// Caller from `env`, plus `agent` when the process runs under an agent
/// (`agent_claim`): even a process with no cmux terminal or session env
/// (`CMUX_TUI_TERMINAL_ID`, `CMUX_AGENT_SESSION`) still identifies itself as
/// an agent (`{"agent": "claude"}`) so `browser.agents.openSignedOut` covers it.
pub(in crate::cli) fn caller_with_agent(env: impl Fn(&str) -> Option<String>) -> Option<Value> {
    let agent = super::agent_claim::agent_claim(&env);
    match (caller_from(&env), agent) {
        (Some(mut caller), Some(agent)) => {
            caller.set("agent", json!(agent));
            Some(caller)
        }
        (Some(caller), None) => Some(caller),
        (None, Some(agent)) => Some(json!({ "agent": agent })),
        (None, None) => None,
    }
}

/// Adds a caller to [`CALLER_METHODS`] params lacking one (bool: added), with
/// the agent this process runs under (`caller.agent`, `agent_claim`);
/// `browser.open_split` gets only an agent one. `caller: null` means none
/// (frontend_browser.rs).
pub(super) fn with_caller(method: &str, mut params: Value) -> (Value, bool) {
    if let Some(object) = params.as_object_mut()
        && object.get("caller").is_some_and(Value::is_null)
    {
        object.remove("caller");
        return (params, false);
    }
    if !takes_caller(method) {
        return (params, false);
    }
    let Some(caller) = caller_with_agent(|key| std::env::var(key).ok()) else {
        return (params, false);
    };
    if method == "browser.open_split"
        && caller.get("agent_session").is_none()
        && caller.get("agent").is_none()
    {
        return (params, false);
    }
    let mut added = false;
    if let Some(object) = params.as_object_mut()
        && !object.contains_key("caller")
    {
        object.insert("caller".into(), caller);
        added = true;
    }
    (params, added)
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::caller_with_agent;

    fn env(pairs: &'static [(&'static str, &'static str)]) -> impl Fn(&str) -> Option<String> {
        move |key| pairs.iter().find(|(k, _)| *k == key).map(|(_, v)| (*v).to_owned())
    }

    /// An agent running outside a cmux terminal (no CMUX_TUI_TERMINAL_ID or
    /// CMUX_AGENT_SESSION) still sends `caller.agent`.
    #[test]
    fn agent_without_cmux_location_still_claims_agent() {
        assert_eq!(
            caller_with_agent(env(&[("CLAUDECODE", "1")])),
            Some(json!({"agent": "claude"}))
        );
        assert_eq!(
            caller_with_agent(env(&[("CMUX_TUI_TERMINAL_ID", "t1"), ("CLAUDECODE", "1")])),
            Some(json!({"terminal_id": "t1", "agent": "claude"}))
        );
        assert_eq!(caller_with_agent(env(&[])), None);
    }
}
