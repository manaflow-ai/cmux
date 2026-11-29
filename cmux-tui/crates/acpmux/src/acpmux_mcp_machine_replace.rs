//! The `acpmux` MCP server's `machine_replace` tool: `cmux machine replace` for an agent on a
//! wedged cmux Cloud machine (cmux-tui `cli/machine_replace.rs`), as a tool call.
//!
//! Leo, 2026-11-29: "i hope we keep hill climbing the speed and reliability and the agent being
//! able to know it can just not care about the size of the machine it uses by default, but that
//! it has a few break in case of glass type things if it needs". RFD 0214 sections 9 and 13.
//!
//! The ask goes over this machine's agent socket as `{"machine_replace": {"for"}}`; cmux-host
//! (`cloud/machine_replace.rs`) sends `cloud.vm.machine.replace` as the machine's own `vm`
//! install. The platform makes a fresh VM from this disk at the same size and stops this one.

use super::error_result;
use cmux_host::cloud::machine_replace::{REQUEST_KEY, check_ask};
use serde_json::{Value, json};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

pub(super) const NAME: &str = "machine_replace";

/// A snapshot plus a create in one platform op; above it, the answer is lost.
const ASK_BOUND: Duration = Duration::from_secs(180);
const MAX_REPLY: u64 = 1 << 20;

pub(super) fn tool() -> Value {
    json!({
        "name": NAME,
        "description": "Break glass: replace THIS wedged cmux Cloud machine (`cmux machine replace`). A fresh one from this disk, same size; this one is stopped, kept. Files come along, processes and this session do not. Answers the new machine id. Cloud only.",
        "inputSchema": {
            "type": "object",
            "properties": {"for": {"type": "string", "description": "What is wedged."}},
            "required": ["for"]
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
            .unwrap_or("this machine's cmux Cloud agent refused the machine replace");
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
            "machine.unavailable: machine_replace runs on a cmux Cloud machine; this is not one"
                .to_owned(),
        );
    };
    let line = json!({ (REQUEST_KEY): Value::Object(ask.0) });
    match ask_socket(&socket, &line).await {
        Ok(reply) => result_for(&reply),
        Err(message) => error_result(format!("machine.unreachable: {message}")),
    }
}

async fn ask_socket(socket: &std::path::Path, line: &Value) -> Result<Value, String> {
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
        .map_err(|_| "the machine replace had no answer in 180 s".to_owned())?
}

#[cfg(test)]
#[path = "acpmux_mcp_machine_replace_tests.rs"]
mod tests;
