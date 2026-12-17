//! The `acpmux` MCP server's `machine_request` tool: `cmux machine request` for an agent on a
//! cmux Cloud machine (cmux-tui `cli/machine_request.rs`), as a tool call.
//!
//! Leo, 2026-11-25: "but what if we want even more than the 32vcpu machines? how can an agent
//! know/ask for more capacity?" and "when they're on the vm that is". cmuxterm-hq RFD draft
//! `docs/rfd/drafts/agent-work-placement.md`, sections 9 and 13.
//!
//! The ask goes over this machine's agent socket as `{"machine_request": {...}}`; cmux-host
//! (`cloud/machine_request.rs`) sends `cloud.vm.machine.request` as the machine's own `vm`
//! install, so no person's token is involved and the machine is always this one. The answer is
//! at once: fits, grow, over_plan, fanout, unavailable, or a refusal with its code.

use super::error_result;
use cmux_host::cloud::machine_request::{REQUEST_KEY, check_ask};
use serde_json::{Value, json};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

pub(super) const NAME: &str = "machine_request";

/// The agent's own bound is one platform op; above it, the answer is lost.
const ASK_BOUND: Duration = Duration::from_secs(90);
const MAX_REPLY: u64 = 1 << 20;

pub(super) fn tool() -> Value {
    json!({
        "name": NAME,
        "description": "Grow THIS cmux Cloud machine in place (`cmux machine request`); answers at once: fits, grow (now, in plan), over_plan (the plan's largest; nothing changes), fanout (past 32 vCPU: K machines) or unavailable.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "vcpu": {"type": "integer", "minimum": 1},
                "mem_gib": {"type": "integer", "minimum": 1, "description": "Default 2 per vCPU."},
                "fanout": {"type": "integer", "minimum": 1, "maximum": 64},
                "kind": {"type": "string", "enum": ["linux", "mac", "gpu"]},
                "for": {"type": "string"},
                "until": {"type": "string", "description": "DONE (default) or a duration: 30m, 2h, 1d."}
            },
            "required": ["vcpu", "for"]
        }
    })
}

/// The tool result for a reply line from the agent socket.
pub(super) fn result_for(reply: &Value) -> Value {
    if reply.get("ok") != Some(&json!(true)) {
        let code =
            reply.pointer("/error/code").and_then(Value::as_str).unwrap_or("machine.unavailable");
        let message = reply
            .pointer("/error/message")
            .and_then(Value::as_str)
            .unwrap_or("this machine's cmux Cloud agent refused the machine request");
        return error_result(format!("{code}: {message}"));
    }
    let mut structured = reply.clone();
    if let Some(map) = structured.as_object_mut() {
        map.remove("ok");
    }
    let outcome = reply.get("outcome").and_then(Value::as_str).unwrap_or("");
    let message = reply.get("message").and_then(Value::as_str).unwrap_or("");
    super::ok(format!("{outcome}: {message}"), structured)
}

pub(super) async fn call(args: &Value) -> Value {
    let ask = match check_ask(args) {
        Ok(ask) => ask,
        Err(message) => return error_result(message),
    };
    let Some(socket) = crate::hosted_mcp::cloud_socket() else {
        return error_result(
            "machine.unavailable: machine_request runs on a cmux Cloud machine; this is not one"
                .to_owned(),
        );
    };
    let line = json!({ (REQUEST_KEY): Value::Object(ask.0) });
    match ask_socket(&socket, &line).await {
        Ok(reply) => result_for(&reply),
        Err(message) => error_result(format!("machine.unreachable: {message}")),
    }
}

/// `machine_info`: this machine's numbers, and on a Cloud machine its own Cloud record.
pub(super) async fn machine_info(daemon: &std::sync::Arc<super::Client>, session: &str) -> Value {
    let params = json!({"sessionId": session});
    match daemon.request(super::method::MUX_MACHINE_INFO, params).await {
        Ok(mut result) => {
            add_cloud_record(&mut result).await;
            let text = serde_json::to_string_pretty(&result).unwrap_or_else(|_| result.to_string());
            super::ok(text, result)
        }
        Err(error) => super::refusal(error),
    }
}

/// `machine_info` on a Cloud machine: its own Cloud record too (name, size, state, idle pause),
/// read by the machine itself (`crate::machine_self`); nothing off a Cloud machine.
pub(super) async fn add_cloud_record(result: &mut Value) {
    let Some(socket) = crate::hosted_mcp::cloud_socket() else { return };
    let reply = ask_socket(&socket, &crate::machine_self::ask_line()).await.unwrap_or_else(
        |why| json!({"ok": false, "error": {"code": "machine.unreachable", "message": why}}),
    );
    if let Some(map) = result.as_object_mut() {
        map.insert("cloud".to_owned(), crate::machine_self::part(&reply));
    }
}

pub(super) async fn ask_socket(socket: &std::path::Path, line: &Value) -> Result<Value, String> {
    let unreachable = || "this machine's cmux Cloud agent is not reachable".to_owned();
    let exchange = async {
        #[cfg(unix)]
        let mut stream =
            tokio::net::UnixStream::connect(socket).await.map_err(|_| unreachable())?;
        // The Cloud agent's socket is a unix socket, on a Cloud machine: none elsewhere.
        #[cfg(not(unix))]
        let mut stream: tokio::io::DuplexStream = {
            let _ = socket;
            return Err(unreachable());
        };
        let mut text = line.to_string();
        text.push('\n');
        stream.write_all(text.as_bytes()).await.map_err(|_| unreachable())?;
        let mut reply = String::new();
        BufReader::new(stream)
            .take(MAX_REPLY)
            .read_line(&mut reply)
            .await
            .map_err(|_| unreachable())?;
        serde_json::from_str::<Value>(&reply)
            .map_err(|_| "this machine's cmux Cloud agent sent no answer".to_owned())
    };
    tokio::time::timeout(ASK_BOUND, exchange)
        .await
        .map_err(|_| "no answer from this machine's cmux Cloud agent in 90 s".to_owned())?
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "acpmux_mcp_machine_request_tests.rs"]
mod tests;
