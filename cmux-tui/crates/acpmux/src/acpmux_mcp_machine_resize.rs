//! The `acpmux` MCP server's `machine_resize` tool: `cmux machine resize` for an agent on a cmux
//! Cloud machine (cmux-tui `cli/machine_resize.rs`), as a tool call.
//!
//! Leo, 2026-12-03: "can the agent resize their own vm", then "they shuold be able to". And
//! 2026-12-01: "they can manually resize themselves if they want".
//!
//! The ask goes over this machine's agent socket as `{"machine_resize": {...}}`; cmux-host
//! (`cloud/machine_resize.rs`) reads what the machine uses, refuses a target that does not hold
//! it, and sends `cloud.vm.machine.resize` as the machine's own `vm` install, so the machine is
//! always this one. The answer is the new shape, `confirm_restart` (a shrink restarts processes:
//! ask again with `apply`), or a refusal in plain words. A change is shown in every chat on the
//! machine as one muted line ("Resized to L (...) by the agent: why", `host_notice`).

use super::error_result;
use super::machine_request::{ask_socket, result_for};
use cmux_host::cloud::machine_resize::{REQUEST_KEY, chat_line, check_ask};
use serde_json::{Value, json};
use std::sync::Arc;

pub(super) const NAME: &str = "machine_resize";

pub(super) fn tool() -> Value {
    json!({
        "name": NAME,
        "description": "Resize THIS cmux Cloud machine (`cmux machine resize`): size S/M/L/L+/XL/2XL or vcpu/mem_gib/disk_gib. A grow is live, in plan. A shrink restarts this chat: first answer confirm_restart, tell the person, then apply now or pause.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "size": {"type": "string"},
                "vcpu": {"type": "integer"},
                "mem_gib": {"type": "integer"},
                "disk_gib": {"type": "integer"},
                "apply": {"type": "string", "enum": ["now", "pause"]},
                "for": {"type": "string"}
            },
            "required": ["for"]
        }
    })
}

pub(super) async fn call(daemon: &Arc<super::Client>, args: &Value) -> Value {
    let ask = match check_ask(args) {
        Ok(ask) => ask,
        Err(message) => return error_result(message),
    };
    let Some(socket) = crate::hosted_mcp::cloud_socket() else {
        return error_result(
            "machine.unavailable: machine_resize runs on a cmux Cloud machine; this is not one"
                .to_owned(),
        );
    };
    let line = json!({ (REQUEST_KEY): args });
    let reply = match ask_socket(&socket, &line).await {
        Ok(reply) => reply,
        Err(message) => return error_result(format!("machine.unreachable: {message}")),
    };
    if let Some(text) = chat_line(&reply, &ask.why) {
        // The person sees it in the chat; a daemon that does not take it changes no answer.
        let _ = daemon.request("_acpmux/host_notice", json!({"text": text})).await;
    }
    result_for(&reply)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "acpmux_mcp_machine_resize_tests.rs"]
mod tests;
