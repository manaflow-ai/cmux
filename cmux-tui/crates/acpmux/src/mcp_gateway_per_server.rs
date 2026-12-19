//! What the gateway does to one message for one of a chat's MCP servers: name the server in
//! it ([`for_server`]) and time its `initialize` or `tools/list` ([`Asked`]). Claude Code's
//! `system/init` waits for every server's `tools/list`, so the slowest `mcp_listed` record
//! (`hub/mcp_connect/mcp_listed.rs`) names the server a slow chat start waited on.

use serde_json::{Value, json};
use std::time::Instant;

/// `message` for server `name` of a chat's tool servers: its params' `_meta` names it
/// ([`crate::tools_mcp::SERVER_META`]) as the `cmux` server's request would, whatever the
/// harness put there.
pub(crate) fn for_server(message: &mut Value, name: &str) {
    let Some(fields) = message.as_object_mut() else { return };
    let params = fields.entry("params").or_insert_with(|| json!({}));
    if !params.is_object() {
        *params = json!({});
    }
    let Some(params) = params.as_object_mut() else { return };
    let meta = params.entry("_meta").or_insert_with(|| json!({}));
    if !meta.is_object() {
        *meta = json!({});
    }
    if let Some(meta) = meta.as_object_mut() {
        meta.insert(crate::tools_mcp::SERVER_META.to_owned(), json!(name));
    }
}

/// A harness's request as the gateway got it: its method and when it was asked.
pub(super) struct Asked {
    method: String,
    at: Instant,
}

impl Asked {
    pub(super) fn new(message: &Value) -> Self {
        let method = message.get("method").and_then(Value::as_str).unwrap_or("").to_owned();
        Self { method, at: Instant::now() }
    }

    /// One `mcp_listed` record on chat `chat` for an `initialize` or `tools/list` to server
    /// `name` (other methods record nothing): `from` is `kept` (a kept or shared answer) or
    /// `live` (the server's own); `answer` is its JSON-RPC answer or result, none when it
    /// failed. Nothing without the daemon's hub (a plain CLI run, or off unix).
    #[cfg(unix)]
    pub(super) fn note(&self, chat: &str, name: &str, from: &str, answer: Option<&Value>) {
        if !super::answered_from_kept(&self.method) {
            return;
        }
        if !crate::daemon_parts::mcp_listed_sink::attached() {
            return;
        }
        let ms = u64::try_from(self.at.elapsed().as_millis()).unwrap_or(u64::MAX);
        let ok = answer.is_some_and(|a| a.get("error").is_none());
        let msg = json!({"server": name, "method": self.method, "ms": ms, "from": from, "ok": ok});
        crate::daemon_parts::mcp_listed_sink::note(chat, msg);
    }
    #[cfg(not(unix))]
    pub(super) fn note(&self, _chat: &str, _name: &str, _from: &str, _answer: Option<&Value>) {}
}
