//! Wire-frame parsing & construction for Claude Code bidirectional NDJSON `stream-json` protocol.

use crate::adapter::{AgentEvent, McpServerSpec, TurnControl};
use cmuxd_proto::PermissionDecision;
use serde_json::{Value, json};

/// Build the `--mcp-config` JSON document passed via a `0600` temp file to Claude Code.
pub(crate) fn build_mcp_config_json(servers: &[McpServerSpec]) -> Value {
    let mut map = serde_json::Map::new();
    for s in servers {
        let mut entry = serde_json::Map::new();
        if let Some(ref url) = s.url {
            entry.insert("type".into(), json!("http"));
            entry.insert("url".into(), json!(url));
        } else if let Some(ref cmd) = s.command {
            entry.insert("command".into(), json!(cmd));
            if !s.args.is_empty() {
                entry.insert("args".into(), json!(s.args));
            }
            if !s.env.is_empty() {
                let env_map: serde_json::Map<String, Value> =
                    s.env.iter().map(|(k, v)| (k.clone(), json!(v))).collect();
                entry.insert("env".into(), Value::Object(env_map));
            }
        }
        map.insert(s.name.clone(), Value::Object(entry));
    }
    json!({ "mcpServers": map })
}

/// Build an outbound Claude Code `control_request` frame.
pub(crate) fn control_request_frame(request_id: &str, request: Value) -> Value {
    json!({
        "type": "control_request",
        "request_id": request_id,
        "request": request,
    })
}

/// Build an outbound Claude Code `user` prompt message frame.
pub(crate) fn user_prompt_frame(uuid: &str, prompt: &str) -> Value {
    json!({
        "type": "user",
        "uuid": uuid,
        "message": {
            "role": "user",
            "content": [{ "type": "text", "text": prompt }],
        },
    })
}

/// Build an outbound Claude Code `control_response` for a `can_use_tool` permission prompt.
pub(crate) fn permission_control_response(
    request_id: &str,
    decision: PermissionDecision,
    original_input: &Value,
    suggestions: Option<&Value>,
) -> Value {
    let response = if decision.is_allow() {
        let updated_input = if original_input.is_object() {
            original_input.clone()
        } else {
            json!({})
        };
        let mut inner = serde_json::Map::new();
        inner.insert("behavior".into(), json!("allow"));
        inner.insert("updatedInput".into(), updated_input);
        if decision == PermissionDecision::AllowSession
            && let Some(sug) = suggestions
            && sug.is_array()
        {
            inner.insert("updatedPermissions".into(), sug.clone());
        }
        json!({
            "subtype": "success",
            "request_id": request_id,
            "response": Value::Object(inner),
        })
    } else {
        json!({
            "subtype": "success",
            "request_id": request_id,
            "response": {
                "behavior": "deny",
                "message": "Denied by user",
                "interrupt": false,
            }
        })
    };
    json!({
        "type": "control_response",
        "response": response,
    })
}

/// Outcome of handling one inbound Claude NDJSON frame.
pub(crate) enum ClaudeFrameOutcome {
    Continue,
    PermissionPrompt {
        request_id: String,
        tool_name: String,
        input: Value,
        suggestions: Option<Value>,
    },
    TurnDone {
        summary: String,
        is_error: bool,
    },
}

/// Parse one inbound Claude `stream-json` line, emitting `AgentEvent`s and returning control action.
pub(crate) fn handle_claude_frame(
    msg: &Value,
    turn_id: &str,
    ctrl: &TurnControl,
    saw_stream_text: &mut bool,
    captured_session_id: &mut Option<String>,
) -> ClaudeFrameOutcome {
    match msg.get("type").and_then(Value::as_str) {
        Some("system") => {
            if msg.get("subtype").and_then(Value::as_str) == Some("init") {
                let sid = msg
                    .get("session_id")
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned);
                let model = msg
                    .get("model")
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned);
                let mode = msg
                    .get("permissionMode")
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned);
                if let Some(ref s) = sid {
                    *captured_session_id = Some(s.clone());
                }
                if sid.is_some() || model.is_some() || mode.is_some() {
                    ctrl.emit(AgentEvent::SessionMetaUpdated {
                        external_session_id: sid,
                        model,
                        mode,
                    });
                }
            }
            ClaudeFrameOutcome::Continue
        }
        Some("stream_event") => {
            if let Some(ev) = msg.get("event") {
                handle_stream_event(ev, turn_id, ctrl, saw_stream_text);
            }
            ClaudeFrameOutcome::Continue
        }
        Some("assistant") => {
            if let Some(blocks) = msg.pointer("/message/content").and_then(Value::as_array) {
                for block in blocks {
                    match block.get("type").and_then(Value::as_str) {
                        Some("text") if !*saw_stream_text => {
                            if let Some(text) = block.get("text").and_then(Value::as_str)
                                && !text.is_empty()
                            {
                                ctrl.emit(AgentEvent::TextDelta {
                                    turn_id: turn_id.to_string(),
                                    text: text.to_string(),
                                });
                            }
                        }
                        Some("thinking") if !*saw_stream_text => {
                            if let Some(text) = block.get("thinking").and_then(Value::as_str)
                                && !text.is_empty()
                            {
                                ctrl.emit(AgentEvent::ThinkingDelta {
                                    turn_id: turn_id.to_string(),
                                    text: text.to_string(),
                                });
                            }
                        }
                        Some("tool_use") => {
                            ctrl.emit(AgentEvent::ToolCallRequested {
                                turn_id: turn_id.to_string(),
                                call_id: block
                                    .get("id")
                                    .and_then(Value::as_str)
                                    .unwrap_or("tool")
                                    .to_string(),
                                tool: block
                                    .get("name")
                                    .and_then(Value::as_str)
                                    .unwrap_or("unknown")
                                    .to_string(),
                                input: block.get("input").cloned().unwrap_or(Value::Null),
                            });
                        }
                        _ => {}
                    }
                }
            }
            ClaudeFrameOutcome::Continue
        }
        Some("user") => {
            if let Some(blocks) = msg.pointer("/message/content").and_then(Value::as_array) {
                for block in blocks {
                    if block.get("type").and_then(Value::as_str) == Some("tool_result") {
                        let call_id = block
                            .get("tool_use_id")
                            .and_then(Value::as_str)
                            .unwrap_or("tool")
                            .to_string();
                        let is_err = block
                            .get("is_error")
                            .and_then(Value::as_bool)
                            .unwrap_or(false);
                        ctrl.emit(AgentEvent::ToolCallFinished {
                            turn_id: turn_id.to_string(),
                            call_id,
                            ok: !is_err,
                            output: block.get("content").cloned().unwrap_or(Value::Null),
                        });
                    }
                }
            }
            ClaudeFrameOutcome::Continue
        }
        Some("control_request") => {
            let req_id = msg
                .get("request_id")
                .and_then(Value::as_str)
                .unwrap_or("perm-1")
                .to_string();
            if let Some(req) = msg.get("request")
                && req.get("subtype").and_then(Value::as_str) == Some("can_use_tool")
            {
                let tool_name = req
                    .get("tool_name")
                    .and_then(Value::as_str)
                    .unwrap_or("tool")
                    .to_string();
                let input = req.get("input").cloned().unwrap_or_else(|| json!({}));
                let suggestions = req.get("permission_suggestions").cloned();
                return ClaudeFrameOutcome::PermissionPrompt {
                    request_id: req_id,
                    tool_name,
                    input,
                    suggestions,
                };
            }
            ClaudeFrameOutcome::Continue
        }
        Some("result") => {
            if let Some(sid) = msg.get("session_id").and_then(Value::as_str)
                && captured_session_id.as_deref() != Some(sid)
            {
                *captured_session_id = Some(sid.to_string());
                ctrl.emit(AgentEvent::SessionMetaUpdated {
                    external_session_id: Some(sid.to_string()),
                    model: None,
                    mode: None,
                });
            }
            emit_usage_if_present(msg, turn_id, ctrl);
            let is_error = msg
                .get("is_error")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let summary = msg
                .get("result")
                .and_then(Value::as_str)
                .unwrap_or("claude turn complete")
                .to_string();
            ClaudeFrameOutcome::TurnDone { summary, is_error }
        }
        _ => ClaudeFrameOutcome::Continue,
    }
}

fn handle_stream_event(ev: &Value, turn_id: &str, ctrl: &TurnControl, saw_stream_text: &mut bool) {
    match ev.get("type").and_then(Value::as_str) {
        Some("content_block_delta") => {
            if let Some(delta) = ev.get("delta") {
                match delta.get("type").and_then(Value::as_str) {
                    Some("text_delta") => {
                        if let Some(text) = delta.get("text").and_then(Value::as_str) {
                            *saw_stream_text = true;
                            ctrl.emit(AgentEvent::TextDelta {
                                turn_id: turn_id.to_string(),
                                text: text.to_string(),
                            });
                        }
                    }
                    Some("thinking_delta") => {
                        if let Some(text) = delta.get("thinking").and_then(Value::as_str) {
                            *saw_stream_text = true;
                            ctrl.emit(AgentEvent::ThinkingDelta {
                                turn_id: turn_id.to_string(),
                                text: text.to_string(),
                            });
                        }
                    }
                    _ => {}
                }
            }
        }
        Some("message_delta") => {
            emit_usage_if_present(ev, turn_id, ctrl);
        }
        _ => {}
    }
}

fn emit_usage_if_present(msg: &Value, turn_id: &str, ctrl: &TurnControl) {
    let usage = msg.get("usage");
    let cost = msg.get("total_cost_usd").and_then(Value::as_f64);
    if usage.is_none() && cost.is_none() {
        return;
    }
    let input_tokens = usage
        .and_then(|u| u.get("input_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let output_tokens = usage
        .and_then(|u| u.get("output_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cache_read_tokens = usage
        .and_then(|u| u.get("cache_read_input_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    if input_tokens > 0 || output_tokens > 0 || cache_read_tokens > 0 || cost.is_some() {
        ctrl.emit(AgentEvent::UsageUpdated {
            turn_id: turn_id.to_string(),
            input_tokens,
            output_tokens,
            cache_read_tokens,
            cost_usd: cost,
        });
    }
}
