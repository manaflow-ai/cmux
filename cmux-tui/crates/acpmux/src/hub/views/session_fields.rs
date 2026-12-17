//! Only the selected inference mode and terminal placement belong in a session summary.

use crate::session_env::inference;
use serde_json::{Value, json};
use std::collections::BTreeMap;

pub(super) fn append(env: &BTreeMap<String, String>, extras: &mut Vec<(&'static str, Value)>) {
    if let Some(mode) = inference::stored(env) {
        extras.push((inference::FIELD, json!(mode)));
    }
    // Peers need the placement to list terminal chats. Do not export any
    // other session environment, or mistake a terminal ID for a tab ID.
    if let Some(workspace) = env.get("CMUX_WORKSPACE_ID") {
        extras.push(("workspaceId", json!(workspace)));
    }
    if let Some(tab) = env.get("CMUX_TAB_ID")
        && let Some(link) = crate::workspace_roster::tab_link(tab)
    {
        extras.push(("tab_link", Value::String(link)));
    }
}
