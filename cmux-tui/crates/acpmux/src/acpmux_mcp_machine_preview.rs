//! The `acpmux` MCP server's `machine_preview` tool: `cmux machine preview PORT` for an agent on
//! a cmux Cloud machine (cmux-tui `cli/machine_preview.rs`), as a tool call.
//!
//! The ask goes over this machine's agent socket as `{"machine_preview": {"port"}}`; cmux-host
//! (`cloud/machine_preview.rs`) asks the platform, as the machine's own `vm` install, for a
//! one-day link to that port of this machine only.

use super::error_result;
use super::machine_request::{ask_socket, result_for};
use cmux_host::cloud::machine_preview::{REQUEST_KEY, check_ask};
use serde_json::{Value, json};

pub(super) const NAME: &str = "machine_preview";

pub(super) fn tool() -> Value {
    json!({
        "name": NAME,
        "description": "One-day share link to PORT on THIS cmux Cloud machine.",
        "inputSchema": {
            "type": "object",
            "properties": {"port": {"type": "integer", "minimum": 1, "maximum": 65535}},
            "required": ["port"]
        }
    })
}

pub(super) async fn call(args: &Value) -> Value {
    let port = match check_ask(args) {
        Ok(port) => port,
        Err(message) => return error_result(message),
    };
    let Some(socket) = crate::hosted_mcp::cloud_socket() else {
        return error_result(
            "machine.unavailable: machine_preview runs on a cmux Cloud machine; this is not one"
                .to_owned(),
        );
    };
    match ask_socket(&socket, &json!({ (REQUEST_KEY): {"port": port} })).await {
        Ok(reply) => result_for(&reply),
        Err(message) => error_result(format!("machine.unreachable: {message}")),
    }
}
