//! The `acpmux` MCP server's `machine_keep_warm` tool: `cmux machine keep-warm` for an agent on a
//! cmux Cloud machine (cmux-tui `cli/machine_keep_warm.rs`), as a tool call.
//!
//! Leo, 2026-11-29: "i hope we keep hill climbing the speed and reliability and the agent being
//! able to know it can just not care about the size of the machine it uses by default, but that it
//! has a few break in case of glass type things if it needs".
//!
//! The ask goes over this machine's agent socket as `{"machine_keep_warm": {...}}`; cmux-host
//! (`cloud/keep_warm.rs`) sends `cloud.vm.machine.keep_warm` as the machine's own `vm` install,
//! the same route as `machine_request`. The platform answers kept, ended or refused, with the end
//! and the $/h, and writes one break-glass audit row.

use super::error_result;
use super::machine_request::{ask_socket, result_for};
use cmux_host::cloud::keep_warm::{REQUEST_KEY, check_ask};
use serde_json::{Value, json};

pub(super) const NAME: &str = "machine_keep_warm";

pub(super) fn tool() -> Value {
    json!({
        "name": NAME,
        "description": "Keep THIS cmux Cloud machine awake N hours (max 24; 0 ends it): no idle pause, billed at its size (the answer says $/h). A person's pause still pauses it.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "hours": {"type": "number", "minimum": 0, "maximum": 24},
                "for": {"type": "string", "description": "What must keep running."}
            },
            "required": ["hours", "for"]
        }
    })
}

pub(super) async fn call(args: &Value) -> Value {
    let ask = match check_ask(args) {
        Ok(ask) => ask,
        Err(message) => return error_result(message),
    };
    let Some(socket) = crate::hosted_mcp::cloud_socket() else {
        return error_result(
            "machine.unavailable: machine_keep_warm runs on a cmux Cloud machine; this is not one"
                .to_owned(),
        );
    };
    let line = json!({ (REQUEST_KEY): Value::Object(ask.0) });
    match ask_socket(&socket, &line).await {
        Ok(reply) => result_for(&reply),
        Err(message) => error_result(format!("machine.unreachable: {message}")),
    }
}

#[cfg(test)]
#[path = "acpmux_mcp_keep_warm_tests.rs"]
mod tests;
