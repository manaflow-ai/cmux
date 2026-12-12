//! JSON-RPC 2.0 frame parsing & approval helpers for persistent `codex app-server` sessions.

use crate::adapter::{AgentEvent, TurnControl};
use cmuxd_proto::PermissionDecision;
use serde_json::{Value, json};

/// Outcome of handling one inbound `codex app-server` JSON-RPC message.
pub(crate) enum CodexMsgOutcome {
    Continue,
    ApprovalRequest {
        rpc_id: Value,
        request_id: String,
        kind: CodexApprovalKind,
        tool: String,
        summary: String,
        requested_permissions: Option<Value>,
    },
    TurnDone {
        summary: String,
        error: Option<String>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CodexApprovalKind {
    CommandOrFile,
    Permissions,
}

/// Build the JSON-RPC response sent back to `codex app-server` for an approval request.
pub(crate) fn approval_response_frame(
    rpc_id: Value,
    kind: CodexApprovalKind,
    decision: PermissionDecision,
    requested_permissions: Option<&Value>,
) -> Value {
    let result = match kind {
        CodexApprovalKind::CommandOrFile => {
            let dec = match decision {
                PermissionDecision::Allow => "accept",
                PermissionDecision::AllowSession => "acceptForSession",
                PermissionDecision::Deny => "decline",
            };
            json!({ "decision": dec })
        }
        CodexApprovalKind::Permissions => {
            if decision.is_allow() {
                let scope = if decision == PermissionDecision::AllowSession {
                    "session"
                } else {
                    "turn"
                };
                json!({
                    "permissions": requested_permissions.cloned().unwrap_or_else(|| json!({})),
                    "scope": scope,
                })
            } else {
                json!({ "permissions": {}, "scope": "turn" })
            }
        }
    };
    json!({
        "jsonrpc": "2.0",
        "id": rpc_id,
        "result": result,
    })
}

/// Map a `cmuxd` permission_mode string to Codex `approvalPolicy` + `sandbox` strings.
pub(crate) fn codex_policy_from_mode(mode: Option<&str>) -> (&'static str, &'static str) {
    match mode {
        Some("bypassPermissions") | Some("never") | Some("yolo") => ("never", "workspace-write"),
        Some("plan") | Some("read-only") => ("on-request", "read-only"),
        _ => ("on-request", "workspace-write"),
    }
}

/// Handle one inbound `codex app-server` notification or server-to-client approval request.
pub(crate) fn handle_codex_message(
    msg: &Value,
    turn_id: &str,
    ctrl: &TurnControl,
    last_text: &mut String,
) -> CodexMsgOutcome {
    let Some(method) = msg.get("method").and_then(Value::as_str) else {
        return CodexMsgOutcome::Continue;
    };
    let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));

    // Server-to-client bidirectional approval requests carry BOTH `id` and `method`.
    if let Some(rpc_id) = msg.get("id").cloned() {
        let req_id = params
            .get("itemId")
            .or_else(|| params.get("approvalId"))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| rpc_id.to_string());
        return match method {
            "item/commandExecution/requestApproval" => {
                let cmd = params
                    .get("command")
                    .and_then(Value::as_str)
                    .unwrap_or("shell command");
                CodexMsgOutcome::ApprovalRequest {
                    rpc_id,
                    request_id: req_id,
                    kind: CodexApprovalKind::CommandOrFile,
                    tool: "commandExecution".to_string(),
                    summary: format!("Run `{cmd}`?"),
                    requested_permissions: None,
                }
            }
            "item/fileChange/requestApproval" => {
                let reason = params
                    .get("reason")
                    .and_then(Value::as_str)
                    .unwrap_or("Apply file changes?");
                CodexMsgOutcome::ApprovalRequest {
                    rpc_id,
                    request_id: req_id,
                    kind: CodexApprovalKind::CommandOrFile,
                    tool: "fileChange".to_string(),
                    summary: reason.to_string(),
                    requested_permissions: None,
                }
            }
            "item/permissions/requestApproval" => CodexMsgOutcome::ApprovalRequest {
                rpc_id,
                request_id: req_id,
                kind: CodexApprovalKind::Permissions,
                tool: "permissions".to_string(),
                summary: params
                    .get("reason")
                    .and_then(Value::as_str)
                    .unwrap_or("Grant additional sandbox permissions?")
                    .to_string(),
                requested_permissions: params.get("permissions").cloned(),
            },
            _ => CodexMsgOutcome::Continue,
        };
    }

    match method {
        "item/agentMessage/delta" => {
            if let Some(delta) = params.get("delta").and_then(Value::as_str) {
                last_text.push_str(delta);
                ctrl.emit(AgentEvent::TextDelta {
                    turn_id: turn_id.to_string(),
                    text: delta.to_string(),
                });
            }
            CodexMsgOutcome::Continue
        }
        "item/reasoning/summaryTextDelta" | "item/reasoning/textDelta" => {
            if let Some(delta) = params.get("delta").and_then(Value::as_str) {
                ctrl.emit(AgentEvent::ThinkingDelta {
                    turn_id: turn_id.to_string(),
                    text: delta.to_string(),
                });
            }
            CodexMsgOutcome::Continue
        }
        "item/started" => {
            if let Some(item) = params.get("item") {
                let kind = item.get("type").and_then(Value::as_str).unwrap_or("");
                if matches!(kind, "commandExecution" | "fileChange" | "mcpToolCall") {
                    let call_id = item
                        .get("id")
                        .and_then(Value::as_str)
                        .unwrap_or("item")
                        .to_string();
                    let tool = item
                        .get("tool")
                        .and_then(Value::as_str)
                        .unwrap_or(kind)
                        .to_string();
                    ctrl.emit(AgentEvent::ToolCallRequested {
                        turn_id: turn_id.to_string(),
                        call_id,
                        tool,
                        input: item.clone(),
                    });
                }
            }
            CodexMsgOutcome::Continue
        }
        "item/completed" => {
            if let Some(item) = params.get("item") {
                let kind = item.get("type").and_then(Value::as_str).unwrap_or("");
                if matches!(kind, "commandExecution" | "fileChange" | "mcpToolCall") {
                    let call_id = item
                        .get("id")
                        .and_then(Value::as_str)
                        .unwrap_or("item")
                        .to_string();
                    let status = item
                        .get("status")
                        .and_then(Value::as_str)
                        .unwrap_or("completed");
                    let ok = !matches!(status, "failed" | "declined" | "error");
                    ctrl.emit(AgentEvent::ToolCallFinished {
                        turn_id: turn_id.to_string(),
                        call_id,
                        ok,
                        output: item.clone(),
                    });
                } else if kind == "agentMessage"
                    && last_text.is_empty()
                    && let Some(text) = item.get("text").and_then(Value::as_str)
                    && !text.is_empty()
                {
                    last_text.push_str(text);
                    ctrl.emit(AgentEvent::TextDelta {
                        turn_id: turn_id.to_string(),
                        text: text.to_string(),
                    });
                }
            }
            CodexMsgOutcome::Continue
        }
        "thread/tokenUsage/updated" => {
            if let Some(u) = params
                .pointer("/tokenUsage/last")
                .or_else(|| params.get("tokenUsage"))
            {
                let input_tokens = u.get("inputTokens").and_then(Value::as_u64).unwrap_or(0);
                let output_tokens = u.get("outputTokens").and_then(Value::as_u64).unwrap_or(0);
                let cache_read_tokens = u
                    .get("cachedInputTokens")
                    .and_then(Value::as_u64)
                    .unwrap_or(0);
                ctrl.emit(AgentEvent::UsageUpdated {
                    turn_id: turn_id.to_string(),
                    input_tokens,
                    output_tokens,
                    cache_read_tokens,
                    cost_usd: None,
                });
            }
            CodexMsgOutcome::Continue
        }
        "turn/completed" => {
            let status = params
                .pointer("/turn/status")
                .and_then(Value::as_str)
                .unwrap_or("completed");
            let error = if status == "failed" {
                Some(
                    params
                        .pointer("/turn/error/message")
                        .and_then(Value::as_str)
                        .unwrap_or("codex turn failed")
                        .to_string(),
                )
            } else {
                None
            };
            let summary = if last_text.is_empty() {
                "codex turn complete".to_string()
            } else {
                last_text.clone()
            };
            CodexMsgOutcome::TurnDone { summary, error }
        }
        _ => CodexMsgOutcome::Continue,
    }
}
