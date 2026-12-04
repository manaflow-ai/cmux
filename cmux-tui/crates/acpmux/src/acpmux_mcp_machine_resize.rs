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
        "description": "Resize THIS cmux Cloud machine (`cmux machine resize`): size S, M, L, L+, XL, 2XL (sm 2 vCPU/4 GiB/16 GiB disk, md 4/8/32, lg 8/16/64, lgx 12/24/96, xl 16/32/128, 2xl 32/64/128) or vcpu/mem_gib/disk_gib. A grow is live within the person's plan and spending cap. A shrink restarts this machine's processes, this chat's too: without apply it answers confirm_restart and changes nothing; tell the person, then ask again with apply now, or apply pause to shrink at the next pause. A target smaller than what runs or is stored now is refused.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "size": {"type": "string", "description": "S, M, L, L+, XL, 2XL (or sm, md, lg, lgx, xl, 2xl)."},
                "vcpu": {"type": "integer", "minimum": 1, "maximum": 32},
                "mem_gib": {"type": "integer", "minimum": 1, "maximum": 64},
                "disk_gib": {"type": "integer", "minimum": 4, "maximum": 256},
                "apply": {"type": "string", "enum": ["now", "pause"], "description": "For a shrink: now (restarts) or at the next pause."},
                "for": {"type": "string", "description": "Why this size; the chat shows it."}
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
