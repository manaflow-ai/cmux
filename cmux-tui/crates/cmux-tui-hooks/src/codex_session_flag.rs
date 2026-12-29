//! Pure Codex hook trust-hash and `-c` session-flag builders.
//!
//! Available without the `full` feature so callers such as `acpmux` can emit
//! trusted Codex session-flag hooks without pulling the filesystem/process
//! installer or `cmux-tui-platform`.

use std::fmt::Write as _;
use std::io;

use sha2::Digest as _;

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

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
struct BufferedSha256 {
    hasher: sha2::Sha256,
    buf: [u8; 512],
    len: usize,
}

impl BufferedSha256 {
    #[inline]
    fn new() -> Self {
        Self { hasher: sha2::Sha256::new(), buf: [0u8; 512], len: 0 }
    }

    #[inline]
    fn push_bytes(&mut self, bytes: &[u8]) {
        let end = self.len.saturating_add(bytes.len());
        if let Some(dst) = self.buf.get_mut(self.len..end) {
            dst.copy_from_slice(bytes);
            self.len = end;
            return;
        }
        if self.len > 0 {
            self.hasher.update(self.buf.get(..self.len).unwrap_or_default());
            self.len = 0;
        }
        self.hasher.update(bytes);
    }

    #[inline]
    fn push_json_str(&mut self, s: &str) {
        if !s.bytes().any(|b| b < 0x20 || b == b'"' || b == b'\\') {
            self.push_bytes(b"\"");
            self.push_bytes(s.as_bytes());
            self.push_bytes(b"\"");
        } else {
            let _ = serde_json::to_writer(self, s);
        }
    }

    #[inline]
    fn push_u64(&mut self, mut value: u64) {
        let mut digits = [0u8; 20];
        let mut pos = digits.len();
        loop {
            pos = pos.saturating_sub(1);
            if let Some(slot) = digits.get_mut(pos) {
                *slot = b'0'.saturating_add((value % 10) as u8);
            }
            value /= 10;
            if value == 0 {
                break;
            }
        }
        if let Some(slice) = digits.get(pos..) {
            self.push_bytes(slice);
        }
    }

    #[inline]
    fn finalize(mut self) -> [u8; 32] {
        if self.len > 0 {
            self.hasher.update(self.buf.get(..self.len).unwrap_or_default());
        }
        self.hasher.finalize().into()
    }
}

impl io::Write for BufferedSha256 {
    #[inline]
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.push_bytes(buf);
        Ok(buf.len())
    }

    #[inline]
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

pub(crate) fn codex_identity_trust_hash(
    state_label: &str,
    matcher: Option<&str>,
    command: &str,
    timeout: Option<u64>,
    asynchronous: bool,
    status_message: Option<&str>,
    additional_context_limit: Option<u64>,
) -> String {
    let mut w = BufferedSha256::new();
    w.push_bytes(br#"{"event_name":"#);
    w.push_json_str(state_label);
    w.push_bytes(br#","hooks":[{"#);
    if let Some(limit) = codex_normalized_context_limit(state_label, additional_context_limit) {
        w.push_bytes(br#""additionalContextLimit":"#);
        w.push_u64(limit);
        w.push_bytes(b",");
    }
    w.push_bytes(if asynchronous {
        br#""async":true,"command":"#.as_slice()
    } else {
        br#""async":false,"command":"#.as_slice()
    });
    w.push_json_str(command);
    if let Some(message) = status_message {
        w.push_bytes(br#","statusMessage":"#);
        w.push_json_str(message);
    }
    w.push_bytes(br#","timeout":"#);
    w.push_u64(codex_normalized_timeout(state_label, timeout));
    w.push_bytes(br#","type":"command"}]"#);
    if let Some(matcher) = codex_normalized_matcher(state_label, matcher) {
        w.push_bytes(br#","matcher":"#);
        w.push_json_str(matcher);
    }
    w.push_bytes(b"}");

    let digest = w.finalize();
    let mut out = [b'0'; 71];
    if let Some(prefix) = out.get_mut(..7) {
        prefix.copy_from_slice(b"sha256:");
    }
    if let Some(hex_dst) = out.get_mut(7..) {
        for (pair, &b) in hex_dst.chunks_exact_mut(2).zip(digest.iter()) {
            if let [hi, lo] = pair {
                *hi = HEX_LOWER.get(usize::from(b >> 4)).copied().unwrap_or(b'0');
                *lo = HEX_LOWER.get(usize::from(b & 0x0f)).copied().unwrap_or(b'0');
            }
        }
    }
    std::str::from_utf8(&out).unwrap_or_default().to_owned()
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
    let mut events: Vec<(&str, usize, String)> = Vec::with_capacity(hooks.len());
    let mut state = toml_edit::InlineTable::new();
    let mut key_buf = String::with_capacity(64);
    for &(event, command, timeout) in hooks {
        let label = codex_event_state_label(event)?;
        let slot = if let Some(pos) = events.iter().position(|(e, _, _)| *e == event) {
            pos
        } else {
            let mut setting =
                String::with_capacity(event.len().saturating_add(command.len()).saturating_add(64));
            setting.push_str("hooks.");
            setting.push_str(event);
            setting.push_str("=[");
            let idx = events.len();
            events.push((event, 0, setting));
            idx
        };
        let Some((_, count, setting)) = events.get_mut(slot) else {
            anyhow::bail!("Codex hook event {event} was not recorded");
        };
        let mut entry = toml_edit::InlineTable::new();
        entry.insert("trusted_hash", codex_trust_hash(label, command, timeout).into());
        key_buf.clear();
        let _ = write!(&mut key_buf, "/<session-flags>/config.toml:{label}:{count}:0");
        state.insert(&key_buf, entry.into());
        if *count > 0 {
            setting.push(',');
        }
        let _ = write!(
            setting,
            "{{hooks=[{{type=\"command\",command={},timeout={timeout}}}]}}",
            toml_edit::Value::from(command),
        );
        *count = count.saturating_add(1);
    }
    let mut out = Vec::with_capacity(events.len().saturating_add(1));
    for (_, _, mut setting) in events {
        setting.push(']');
        out.push(setting);
    }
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

    #[test]
    fn codex_identity_trust_hash_matches_dom_reference() {
        use serde_json::{Map, Value};
        let ref_hash = |state_label: &str,
                        matcher: Option<&str>,
                        command: &str,
                        timeout: Option<u64>,
                        asynchronous: bool,
                        status_message: Option<&str>,
                        additional_context_limit: Option<u64>| {
            let mut handler = Map::new();
            if let Some(limit) =
                codex_normalized_context_limit(state_label, additional_context_limit)
            {
                handler.insert("additionalContextLimit".into(), Value::from(limit));
            }
            handler.insert("async".into(), Value::Bool(asynchronous));
            handler.insert("command".into(), Value::String(command.into()));
            if let Some(message) = status_message {
                handler.insert("statusMessage".into(), Value::String(message.into()));
            }
            handler.insert(
                "timeout".into(),
                Value::from(codex_normalized_timeout(state_label, timeout)),
            );
            handler.insert("type".into(), Value::String("command".into()));
            let mut identity = Map::new();
            identity.insert("event_name".into(), Value::String(state_label.into()));
            identity.insert("hooks".into(), Value::Array(vec![Value::Object(handler)]));
            if let Some(matcher) = codex_normalized_matcher(state_label, matcher) {
                identity.insert("matcher".into(), Value::String(matcher.into()));
            }
            let encoded = serde_json::to_vec(&Value::Object(identity)).unwrap();
            format!("sha256:{:x}", sha2::Sha256::digest(encoded))
        };

        let events = [
            "pre_tool_use",
            "post_tool_use",
            "session_start",
            "session_end",
            "user_prompt_submit",
            "stop",
            "subagent_start",
        ];
        let commands = ["cmux-gate", r#"sh -c "echo \"hi\"\n\t\\end""#, "echo café 🚀"];
        for label in events {
            for cmd in commands {
                for matcher in [None, Some("Bash|Edit"), Some("a\"b\\c")] {
                    for timeout in [None, Some(0), Some(2), Some(5), Some(600)] {
                        for asynchronous in [false, true] {
                            for status in [None, Some("running"), Some("line1\nline2")] {
                                for limit in [None, Some(2_500), Some(4_096)] {
                                    assert_eq!(
                                        codex_identity_trust_hash(
                                            label,
                                            matcher,
                                            cmd,
                                            timeout,
                                            asynchronous,
                                            status,
                                            limit
                                        ),
                                        ref_hash(
                                            label,
                                            matcher,
                                            cmd,
                                            timeout,
                                            asynchronous,
                                            status,
                                            limit
                                        )
                                    );
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
