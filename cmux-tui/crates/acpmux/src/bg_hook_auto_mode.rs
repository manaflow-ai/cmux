//! The PreToolUse hook's Bash answers in Claude Code's auto mode (`bg_hook.rs` [`super::answer`]).

use super::{TaskCli, decide, denied_path, first_time, slow_foreground_on, slow_reason};
use serde_json::{Value, json};

/// Whether the call's chat runs in Claude Code's auto mode (the hook input's `permission_mode`).
pub(super) fn on(input: &Value) -> bool {
    input.get("permission_mode").and_then(Value::as_str) == Some("auto")
}

/// The hook's answer to a Bash call in auto mode: it changes no call's input.
///
/// Auto mode checks a call before its hooks run, and Claude Code (2.1.337) does not run a call
/// whose input a hook changed after that check: the check does not cover what would run. So every
/// rewrite here (a background shell moved into a daemon task, a subagent's mark, a parked wait,
/// the CI log cache, a run VM) refused the call, and an agent that did not send it again lost it;
/// a turn that then ended as an answer still read as failed (`claude_stdio/api_error.rs`
/// `soft_errors`; 2026-12-06, a chat's background wait for its build). A background shell runs as
/// Claude Code's own. A known-slow foreground command is turned away towards
/// `run_in_background: true`, as with no daemon route ([`decide`]): a refusal changes no
/// input, and the same call sent again runs as asked. The rest runs as asked. Ends when Claude Code's
/// auto mode checks the input a hook returns.
pub(super) fn answer(home: &std::path::Path, session: &str, input: &Value) -> Option<Value> {
    let command = input.pointer("/tool_input/command").and_then(Value::as_str)?;
    let background =
        input.pointer("/tool_input/run_in_background").and_then(Value::as_bool) == Some(true);
    if background || slow_reason(command).is_none() || !slow_foreground_on() {
        return None;
    }
    let what = json!([input.get("cwd"), input.get("tool_input")]);
    let cli = TaskCli {
        words: Vec::new(),
        denied: denied_path(&crate::agent_tools::mcp_config_path(home, session)),
        key: crate::sha256::sha256_hex(what.to_string().as_bytes()),
        run_vm: None,
        slow: true,
    };
    let answer = decide(input, None, &cli)?;
    first_time(&cli.denied, &cli.key).unwrap_or(false).then_some(answer)
}
