//! Pure Codex hook trust-hash and `-c` session-flag builders.
//!
//! Available without the `full` feature so callers such as `acpmux` can emit
//! trusted Codex session-flag hooks without pulling the filesystem/process
//! installer or `cmux-tui-platform`.

use serde_json::{Map, Value};
use sha2::Digest as _;

/// Hook-state event label used in codex's persisted trust keys
/// (codex-rs/hooks/src/lib.rs `hook_event_key_label`).
pub(crate) fn codex_event_state_label(event: &str) -> anyhow::Result<&'static str> {
    Ok(match event {
        "PreToolUse" => "pre_tool_use",
        "PermissionRequest" => "permission_request",
        "PostToolUse" => "post_tool_use",
        "PreCompact" => "pre_compact",
        "PostCompact" => "post_compact",
        "SessionStart" => "session_start",
        "SessionEnd" => "session_end",
        "UserPromptSubmit" => "user_prompt_submit",
        "SubagentStart" => "subagent_start",
        "SubagentStop" => "subagent_stop",
        "Stop" => "stop",
        other => anyhow::bail!("codex hook event {other:?} has no trust-state label"),
    })
}

/// Codex's `hooks.state` event label for `event` (`PreToolUse` ->
/// `pre_tool_use`), for tools that list and edit Codex hooks
/// (cmux-agent-customize).
pub fn codex_hook_state_label(event: &str) -> anyhow::Result<&'static str> {
    codex_event_state_label(event)
}

/// codex clamps SessionEnd timeouts (default 1s, cap 3s) and floors all other
/// timeouts (default 600s) before hashing, so the trusted hash must cover the
/// normalized value, not the configured one
/// (codex-rs/hooks/src/engine/discovery.rs `normalize_command_hook`).
pub(crate) fn codex_normalized_timeout(state_label: &str, timeout: Option<u64>) -> u64 {
    if state_label == "session_end" {
        timeout.unwrap_or(1).clamp(1, 3)
    } else {
        timeout.unwrap_or(600).max(1)
    }
}

/// codex forces the matcher to None for events that do not support one
/// (codex-rs/hooks/src/events/common.rs `matcher_pattern_for_event`).
fn codex_normalized_matcher<'a>(state_label: &str, matcher: Option<&'a str>) -> Option<&'a str> {
    match state_label {
        "user_prompt_submit" | "stop" => None,
        _ => matcher,
    }
}

/// codex keeps `additionalContextLimit` only for events that can emit
/// additional context, and drops the explicit default before hashing
/// (codex-rs/hooks/src/engine/discovery.rs, DEFAULT_HOOK_OUTPUT_TOKEN_LIMIT
/// in codex-rs/hooks/src/output_spill.rs).
fn codex_normalized_context_limit(state_label: &str, limit: Option<u64>) -> Option<u64> {
    const DEFAULT_HOOK_OUTPUT_TOKEN_LIMIT: u64 = 2_500;
    match state_label {
        "pre_tool_use" | "post_tool_use" | "session_start" | "user_prompt_submit"
        | "subagent_start" => limit.filter(|limit| *limit != DEFAULT_HOOK_OUTPUT_TOKEN_LIMIT),
        _ => None,
    }
}

/// Reproduces codex's per-hook trust hash: sha256 over sorted-key compact JSON
/// of the normalized hook identity (codex-rs/hooks/src/engine/discovery.rs
/// `hook_hash` plus codex-rs/config/src/fingerprint.rs `version_for_toml`).
/// Absent optional fields (matcher, commandWindows, statusMessage,
/// additionalContextLimit) are omitted, exactly as codex's TOML round trip
/// omits them. Keys are inserted in sorted order to match the canonical form.
pub(crate) fn codex_identity_trust_hash(
    state_label: &str,
    matcher: Option<&str>,
    command: &str,
    timeout: Option<u64>,
    asynchronous: bool,
    status_message: Option<&str>,
    additional_context_limit: Option<u64>,
) -> String {
    let mut handler = Map::new();
    if let Some(limit) = codex_normalized_context_limit(state_label, additional_context_limit) {
        handler.insert("additionalContextLimit".into(), Value::from(limit));
    }
    handler.insert("async".into(), Value::Bool(asynchronous));
    handler.insert("command".into(), Value::String(command.into()));
    if let Some(message) = status_message {
        handler.insert("statusMessage".into(), Value::String(message.into()));
    }
    handler.insert("timeout".into(), Value::from(codex_normalized_timeout(state_label, timeout)));
    handler.insert("type".into(), Value::String("command".into()));
    let mut identity = Map::new();
    identity.insert("event_name".into(), Value::String(state_label.into()));
    identity.insert("hooks".into(), Value::Array(vec![Value::Object(handler)]));
    if let Some(matcher) = codex_normalized_matcher(state_label, matcher) {
        identity.insert("matcher".into(), Value::String(matcher.into()));
    }
    let encoded = serde_json::to_vec(&Value::Object(identity)).unwrap_or_default();
    format!("sha256:{:x}", sha2::Sha256::digest(encoded))
}

/// Trust hash of the canonical hook shape the installer writes.
pub(crate) fn codex_trust_hash(state_label: &str, command: &str, timeout: u64) -> String {
    codex_identity_trust_hash(state_label, None, command, Some(timeout), false, None, None)
}

/// One command hook in a Codex launch's session-flag layer (`-c` values): the hook itself, and
/// the trust-state key and hash Codex runs it under without a review prompt.
pub struct CodexSessionFlagHook {
    /// `hooks.<Event>=[{hooks=[{type="command",command=...,timeout=N}]}]`.
    pub setting: String,
    /// `/<session-flags>/config.toml:<event label>:0:0`.
    pub state_key: String,
    /// Codex's hash of the hook's normalized identity (`codex_session_flag.rs`).
    pub trusted_hash: String,
}

/// [`CodexSessionFlagHook`] for `command` on `event`, the only hook of that event in the
/// session-flag layer (group 0, handler 0).
pub fn codex_session_flag_hook(
    event: &str,
    command: &str,
    timeout: u64,
) -> anyhow::Result<CodexSessionFlagHook> {
    let label = codex_event_state_label(event)?;
    Ok(CodexSessionFlagHook {
        setting: format!(
            "hooks.{event}=[{{hooks=[{{type=\"command\",command={},timeout={timeout}}}]}}]",
            toml_edit::Value::from(command),
        ),
        state_key: format!("/<session-flags>/config.toml:{label}:0:0"),
        trusted_hash: codex_trust_hash(label, command, timeout),
    })
}

/// The `-c` values that run `command` as Codex's only session-flag hook for `event`, trusted:
/// the hook and a `hooks.state` holding its trust entry alone, which Codex merges with the
/// persisted state key by key (the user's own hooks keep their trust).
pub fn codex_session_flag_hook_settings(
    event: &str,
    command: &str,
    timeout: u64,
) -> anyhow::Result<[String; 2]> {
    let flag = codex_session_flag_hook(event, command, timeout)?;
    let mut entry = toml_edit::InlineTable::new();
    entry.insert("trusted_hash", flag.trusted_hash.into());
    let mut state = toml_edit::InlineTable::new();
    state.insert(&flag.state_key, entry.into());
    Ok([flag.setting, format!("hooks.state={state}")])
}

/// The `-c` values that run several commands as Codex session-flag hooks, trusted: one
/// `hooks.<Event>=[...]` per event, each command its own group in the order given (group `i`,
/// handler 0), and one `hooks.state` holding every trust entry. Two hooks on one event (the
/// repository gate and the dedupe, both PreToolUse) need this: a second `hooks.PreToolUse=`
/// would replace the first.
pub fn codex_session_flag_hooks_settings(
    hooks: &[(&str, &str, u64)],
) -> anyhow::Result<Vec<String>> {
    let mut events: Vec<(&str, Vec<String>)> = Vec::new();
    let mut state = toml_edit::InlineTable::new();
    for &(event, command, timeout) in hooks {
        let label = codex_event_state_label(event)?;
        if !events.iter().any(|(e, _)| *e == event) {
            events.push((event, Vec::new()));
        }
        let Some((_, group)) = events.iter_mut().find(|(e, _)| *e == event) else {
            anyhow::bail!("Codex hook event {event} was not recorded");
        };
        let mut entry = toml_edit::InlineTable::new();
        entry.insert("trusted_hash", codex_trust_hash(label, command, timeout).into());
        let key = format!("/<session-flags>/config.toml:{label}:{}:0", group.len());
        state.insert(&key, entry.into());
        group.push(format!(
            "{{hooks=[{{type=\"command\",command={},timeout={timeout}}}]}}",
            toml_edit::Value::from(command),
        ));
    }
    let mut out: Vec<String> = events
        .into_iter()
        .map(|(event, groups)| format!("hooks.{event}=[{}]", groups.join(",")))
        .collect();
    out.push(format!("hooks.state={state}"));
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codex_session_flag_settings_work_without_full_feature() {
        let [hook, state] = codex_session_flag_hook_settings("PreToolUse", "cmux-gate", 5).unwrap();
        assert!(hook.starts_with("hooks.PreToolUse=["));
        assert!(state.contains("/<session-flags>/config.toml:pre_tool_use:0:0"));
        assert!(state.contains(r#"trusted_hash = "sha256:"#));

        let multi = codex_session_flag_hooks_settings(&[
            ("PreToolUse", "cmux-gate", 5),
            ("PreToolUse", "cmux-dedupe", 5),
        ])
        .unwrap();
        assert_eq!(multi.len(), 2);
        assert!(multi[1].contains("pre_tool_use:0:0"));
        assert!(multi[1].contains("pre_tool_use:1:0"));
    }
}
