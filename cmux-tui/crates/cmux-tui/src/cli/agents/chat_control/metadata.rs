//! Translate a parsed chat start into acpmux session metadata.

use super::{CODEX_AGENT_CHAT_STOP_CONDITION, NewChat};
use serde_json::{Map, Value, json};

/// A workspace key in the dashed UUID form acpmux takes for
/// `CMUX_WORKSPACE_ID`.
fn uuid_form(key: &str) -> String {
    let hex: String = key.chars().filter(char::is_ascii_hexdigit).collect();
    if hex.len() != 32 {
        return key.to_owned();
    }
    let dashed = || {
        let (time_low, rest) = hex.split_at_checked(8)?;
        let (time_mid, rest) = rest.split_at_checked(4)?;
        let (time_high, rest) = rest.split_at_checked(4)?;
        let (clock, node) = rest.split_at_checked(4)?;
        Some([time_low, time_mid, time_high, clock, node].join("-"))
    };
    dashed().unwrap_or_else(|| key.to_owned())
}

/// The new chat's `_meta.acpmux`: its settings, and where it runs. A chat here carries its
/// workspace as `CMUX_WORKSPACE_ID` (`_meta.acpmux.env`), so `chat send|read` reach it. A chat on
/// a peer names the peer instead and carries no env: a peer takes a session env only from its own
/// unix socket (acpmux `remote_guard.rs`, `env.origin_refused`), so it would refuse the start.
pub(super) fn session_meta(chat: &NewChat, workspace_key: &str) -> Map<String, Value> {
    let mut meta = Map::new();
    for (name, value) in [
        ("harness", &chat.harness),
        ("model", &chat.model),
        ("effort", &chat.effort),
        ("serviceTier", &chat.service_tier),
        ("mode", &chat.mode),
        ("policy", &chat.policy),
        ("name", &chat.name),
        ("peer", &chat.peer),
        ("placedBy", &chat.placed_by),
    ] {
        if let Some(value) = value {
            meta.insert(name.into(), json!(value));
        }
    }
    if let Some(mode) = chat.inference_mode {
        meta.insert("inferenceMode".into(), json!(mode.as_str()));
    }
    if !chat.roles.is_empty() {
        meta.insert("roles".into(), json!(chat.roles));
    }
    if chat.peer.is_none() {
        meta.insert("env".into(), json!({"CMUX_WORKSPACE_ID": uuid_form(workspace_key)}));
        // It opens as one of the person's chats, the one New Agent Chat makes, so it starts as
        // theirs does: a warm spare, prompt suggestions, the person's class at the gateway
        // (acpmux `hub/host_level.rs`, cmux#74099). Its creator stays the caller.
        meta.insert("openedForPerson".into(), json!(true));
    } else if chat.name.is_some() {
        // On another machine it keeps its name: a taken one gets a `-N` suffix there, never the
        // agent's name (acpmux `NewRequest::suffix_taken_name`).
        meta.insert("ifNameTaken".into(), json!("suffix"));
    }
    if chat.harness.as_deref().is_some_and(is_codex_harness) && chat.prompt.is_some() {
        meta.insert("stopCondition".into(), json!(CODEX_AGENT_CHAT_STOP_CONDITION));
    }
    meta
}

fn is_codex_harness(harness: &str) -> bool {
    let lower = harness.trim().to_ascii_lowercase();
    lower == "codex" || lower.starts_with("codex/") || lower.starts_with("codex-")
}
