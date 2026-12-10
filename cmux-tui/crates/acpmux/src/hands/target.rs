//! The answering side of a remote hands call (`hands/link.rs` asks): one `hands.*` call from
//! another of the person's machines, run here in the daemon.
//!
//! A call is translated to the hand's own action ([`to_files_call`]) and then meets exactly the
//! gate and policy of every other machine call (`machine_call_service.rs`, `machine_files.rs`):
//! the person here granted control for their other machines (read again per call), or a read
//! grant covers a read; the hand's policy for a person's machine decides each call; a call that
//! touches credentials is the owner's to allow here. Nothing about a hands call widens that.
//!
//! `hands.bash` runs `/bin/bash -c COMMAND` in the named folder (default: the home folder here),
//! and each output stream past `hand::exec::SPILL_INLINE` bytes is kept whole in a file under
//! [`spill_dir`] on this machine: the answer carries its head, its tail and the file's path, so
//! a big output's bytes stay here.

use std::path::PathBuf;

use serde_json::{Map, Value, json};

use crate::rpc::RpcError;

/// Every `hands.*` action and the hand action it runs as.
pub const ACTIONS: &[(&str, &str)] = &[
    ("hands.bash", "exec"),
    ("hands.read", "fs.read"),
    ("hands.write", "fs.write"),
    ("hands.edit", "fs.edit"),
    ("hands.list", "fs.list"),
    ("hands.glob", "fs.glob"),
    ("hands.grep", "fs.grep"),
    ("hands.patch", "fs.patch"),
];

/// The shell `hands.bash` runs a command line with.
pub const SHELL: &str = "/bin/bash";

/// The hand action `action` runs as, if it is a `hands.*` action.
pub fn files_action(action: &str) -> Option<&'static str> {
    ACTIONS.iter().find(|(a, _)| *a == action).map(|(_, f)| *f)
}

/// The folder big outputs of `hands.bash` are kept in, on the machine that ran it (inside the
/// temp folders, so the hand's policy lets the caller read them back with `hands.read`).
pub fn spill_dir() -> PathBuf {
    std::env::temp_dir().join("acpmux-hands")
}

fn refused(code: &str, message: impl Into<String>) -> RpcError {
    RpcError::invalid_params(message).with_data(json!({"code": code}))
}

/// `{"action": "hands.X", "params": {..}}` as the machine-call service's files call
/// `{"action": A, "params": {..}}`. `hands.bash` takes `{command, cwd?, timeout_ms?}`; the
/// others take the hand's own params unchanged (`hand/requests.rs`). The policy's own inputs
/// (any `_` key) stay refused, by `machine_files::parse`.
pub fn to_files_call(call: &Value) -> Result<Value, RpcError> {
    let action = call.get("action").and_then(Value::as_str).unwrap_or_default();
    let Some(files) = files_action(action) else {
        return Err(refused("unknown_action", format!("unknown hands action {action:?}")));
    };
    let mut params = match call.get("params") {
        None | Some(Value::Null) => Map::new(),
        Some(Value::Object(map)) => map.clone(),
        Some(_) => return Err(refused("invalid_arguments", "params must be an object")),
    };
    if files == "exec" {
        if params.contains_key("argv") || params.contains_key("spill") {
            return Err(refused("invalid_arguments", "hands.bash takes a command line, not argv"));
        }
        let command = match params.remove("command") {
            Some(Value::String(c)) if !c.trim().is_empty() => c,
            _ => return Err(refused("invalid_arguments", "hands.bash needs a command")),
        };
        if command.contains('\0') {
            return Err(refused("invalid_arguments", "the command has a NUL byte"));
        }
        params.insert("argv".into(), json!([SHELL, "-c", command]));
        params.insert("spill".into(), Value::Bool(true));
        if !params.contains_key("cwd") {
            if let Some(home) = dirs::home_dir() {
                params.insert("cwd".into(), Value::String(home.display().to_string()));
            }
        }
    } else if params.contains_key("spill") {
        return Err(refused("invalid_arguments", "spill is hands.bash's own"));
    }
    Ok(json!({"action": files, "params": params}))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "target_tests.rs"]
mod tests;
