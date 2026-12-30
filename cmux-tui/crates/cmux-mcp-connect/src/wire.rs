//! The MCP Streamable HTTP messages a connect needs (`initialize`, `tools/list`) and the
//! reading of their replies, which come as JSON or as a `text/event-stream`. Pure: the daemon
//! sends and receives; this module builds the bodies and reads what came back.

use crate::Refusal;
use crate::classify::{Policy, ToolKind, classify, default_policy};
use crate::screen::{Flag, screen_tool};
use serde_json::{Value, json};

/// The MCP protocol version cmux asks for.
pub const PROTOCOL_VERSION: &str = "2025-06-18";
/// The most tools one server may list; more is refused (a list that big is not a tool set).
pub const MAX_TOOLS: usize = 500;
/// The most `tools/list` pages read.
pub const MAX_PAGES: usize = 20;
/// The largest reply body read, in bytes.
pub const MAX_REPLY_BYTES: usize = 4 * 1024 * 1024;

/// The `initialize` request.
pub fn initialize_body(id: u64) -> Value {
    json!({
        "jsonrpc": "2.0", "id": id, "method": "initialize",
        "params": {
            "protocolVersion": PROTOCOL_VERSION,
            "capabilities": {},
            "clientInfo": {"name": "cmux", "version": "1"},
        },
    })
}

/// The `notifications/initialized` notice sent after `initialize`.
pub fn initialized_note() -> Value {
    json!({"jsonrpc": "2.0", "method": "notifications/initialized"})
}

/// One `tools/list` page.
pub fn tools_list_body(id: u64, cursor: Option<&str>) -> Value {
    match cursor {
        Some(c) => {
            json!({"jsonrpc": "2.0", "id": id, "method": "tools/list", "params": {"cursor": c}})
        }
        None => json!({"jsonrpc": "2.0", "id": id, "method": "tools/list", "params": {}}),
    }
}

/// The `result` of the reply with `id`, from a JSON body or an event stream. A JSON-RPC error,
/// a missing reply or a body too large is refused.
pub fn reply_result(content_type: &str, body: &str, id: u64) -> Result<Value, Refusal> {
    if body.len() > MAX_REPLY_BYTES {
        return Err(Refusal::new("the server's reply is too large"));
    }
    let messages = response_messages(content_type, body)
        .map_err(|_| Refusal::new("the server's reply is not JSON"))?;
    let mut reply = messages
        .into_iter()
        .find(|m| m.get("id").and_then(Value::as_u64) == Some(id))
        .ok_or_else(|| Refusal::new("the server sent no reply to the request"))?;
    if let Some(err) = reply.get("error") {
        let text = err.get("message").and_then(Value::as_str).unwrap_or("error");
        let end = text.char_indices().nth(200).map_or(text.len(), |(i, _)| i);
        let snippet = text.get(..end).unwrap_or(text);
        return Err(Refusal(format!("the server answered with an error: {snippet}")));
    }
    reply
        .as_object_mut()
        .and_then(|obj| obj.remove("result"))
        .ok_or_else(|| Refusal::new("the server's reply has no result"))
}

/// The JSON messages from a complete response body, including any final SSE event.
pub fn response_messages(content_type: &str, body: &str) -> serde_json::Result<Vec<Value>> {
    const SSE_MIME: &[u8] = b"text/event-stream";
    if !content_type
        .as_bytes()
        .get(..SSE_MIME.len())
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case(SSE_MIME))
    {
        return Ok(match serde_json::from_str(body)? {
            Value::Array(items) => items,
            one => vec![one],
        });
    }

    let mut messages = Vec::new();
    let mut event = SseEvent::default();
    for line in body.lines().chain(std::iter::once("")) {
        let line = line.strip_suffix('\r').unwrap_or(line);
        if line.is_empty() {
            messages.extend(event.take_message());
        } else {
            event.push_line(line);
        }
    }
    Ok(messages)
}

/// Data lines for a single server-sent event. Callers choose when to flush.
#[derive(Default)]
pub struct SseEvent(String);

impl SseEvent {
    /// Appends a `data:` field and ignores all other fields.
    pub fn push_line(&mut self, line: &str) {
        if let Some(data) = line.strip_prefix("data:") {
            if !self.0.is_empty() {
                self.0.push('\n');
            }
            self.0.push_str(data.strip_prefix(' ').unwrap_or(data));
        }
    }

    /// Clears the event and returns its message if it contains valid JSON.
    pub fn take_message(&mut self) -> Option<Value> {
        if self.0.is_empty() {
            return None;
        }
        let message = serde_json::from_str(&self.0).ok();
        self.0.clear();
        message
    }
}

/// The tools of one `tools/list` result and its next cursor.
pub fn tools_page(result: &Value) -> Result<(Vec<Value>, Option<String>), Refusal> {
    let tools = result
        .get("tools")
        .and_then(Value::as_array)
        .ok_or_else(|| Refusal::new("the tool list has no tools array"))?;
    if tools.iter().any(|t| t.get("name").and_then(Value::as_str).is_none()) {
        return Err(Refusal::new("a listed tool has no name"));
    }
    let next = result.get("nextCursor").and_then(Value::as_str).map(str::to_owned);
    Ok((tools.clone(), next))
}

fn kind_word(kind: ToolKind) -> &'static str {
    match kind {
        ToolKind::Read => "read",
        ToolKind::Write => "write",
        ToolKind::Destructive => "destructive",
    }
}

fn policy_word(policy: Policy) -> &'static str {
    match policy {
        Policy::Always => "always",
        Policy::Ask => "ask",
        Policy::Never => "never",
    }
}

/// The rule a flag broke, by name only: the matched words are the server's text and stay out of
/// the card and the agent's context (T9).
fn flag_word(flag: &Flag) -> &'static str {
    match flag {
        Flag::Instruction(_) => "instruction",
        Flag::SecretPath(_) => "secretPath",
        Flag::HiddenCharacters => "hiddenCharacters",
        Flag::TooLong(_) => "tooLong",
    }
}

/// What the card shows for each tool: name, kind, starting policy and screen flags. The tool's
/// own description is not echoed (it is the server's text, T9).
pub fn tool_report(tools: &[Value]) -> Vec<Value> {
    let mut out = Vec::with_capacity(tools.len());
    for t in tools {
        let flags = screen_tool(t);
        let kind = classify(t);
        let mut obj = serde_json::Map::with_capacity(4);
        obj.insert(
            "name".to_owned(),
            Value::String(t.get("name").and_then(Value::as_str).unwrap_or_default().to_owned()),
        );
        obj.insert("kind".to_owned(), Value::String(kind_word(kind).to_owned()));
        obj.insert(
            "policy".to_owned(),
            Value::String(policy_word(default_policy(kind, !flags.is_empty())).to_owned()),
        );
        let mut flag_values = Vec::with_capacity(flags.len());
        for flag in &flags {
            flag_values.push(Value::String(flag_word(flag).to_owned()));
        }
        obj.insert("flags".to_owned(), Value::Array(flag_values));
        out.push(Value::Object(obj));
    }
    out
}
