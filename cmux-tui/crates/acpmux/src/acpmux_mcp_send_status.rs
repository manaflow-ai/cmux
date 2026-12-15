//! The `acpmux` MCP server's `send_status` tool: a send's receipt. `send` answers with a
//! `deliveryId` while this daemon's outbox still owes the message (`hub/outbox.rs`); this reads
//! where it is by that id, or lists this chat's sent messages, as `acpmux send --status [ID]`
//! does (`cli/run/send_async.rs`), with the CLI's text.

use super::{arg, error_result, ok, refusal};
use crate::client::Client;
use crate::rpc::method;
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;

pub(super) const NAME: &str = "send_status";

/// How many of this chat's sent messages the list shows.
const LIST_LIMIT: u64 = 20;
/// Match the one-shot client's default read bound, below the harness's tool deadline.
const READ_TIMEOUT: Duration = crate::client_deadline::DEFAULT;

pub(super) fn tool() -> Value {
    json!({
        "name": NAME,
        "description": "Where a message you sent is (queued, delivering, delivered or failed), its attempts and last error. Pass the deliveryId send returned; with none, lists this chat's sent messages, newest first. Use it instead of resending.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "deliveryId": {"type": "string", "description": "The deliveryId from send (default: list this chat's sent messages)."}
            }
        }
    })
}

/// The request for a call from the chat `session`, or the refusal the agent reads.
pub(super) fn request(session: &str, args: &Value) -> Result<Value, String> {
    if let Some(id) = arg(args, "deliveryId") {
        return Ok(json!({"deliveryId": id}));
    }
    if session.is_empty() {
        return Err("deliveryId is required: this server runs in no acpmux chat to list".to_owned());
    }
    Ok(json!({"list": true, "caller": session, "limit": LIST_LIMIT}))
}

pub(super) async fn call(daemon: &Arc<Client>, session: &str, args: &Value) -> Value {
    call_with(session, args, |params| daemon.request(method::MUX_SEND_STATUS, params)).await
}

async fn call_with<F, Fut>(session: &str, args: &Value, read: F) -> Value
where
    F: FnOnce(Value) -> Fut,
    Fut: std::future::Future<Output = anyhow::Result<Value>>,
{
    let params = match request(session, args) {
        Ok(p) => p,
        Err(e) => return error_result(e),
    };
    let listing = params.get("list").is_some();
    match tokio::time::timeout(READ_TIMEOUT, read(params)).await {
        Ok(Ok(reply)) if listing => {
            let lines = crate::cli::run::sent_list_lines(&reply, crate::store::now_ms());
            ok(lines.join("\n"), reply)
        }
        Ok(Ok(reply)) => ok(crate::cli::run::sent_status_line(&reply), reply),
        Ok(Err(e)) => refusal(e),
        Err(_) => {
            let target = arg(args, "deliveryId")
                .map_or_else(|| "the sent-message list".to_owned(), |id| format!("delivery {id}"));
            error_result(format!(
                "send_status timed out after {}s reading {target}; delivery state is unknown. \
                 Retry the status check before resending.",
                READ_TIMEOUT.as_secs()
            ))
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "acpmux_mcp_send_status_tests.rs"]
mod tests;
