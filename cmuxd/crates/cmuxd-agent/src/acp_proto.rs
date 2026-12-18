//! Inbound ACP JSON-RPC message handling (`session/update`, permissions, `fs/*` callbacks).

use crate::adapter::{AgentEvent, TurnControl};
use crate::sandbox::ManagedAgentChild;
use cmuxd_proto::PermissionDecision;
use serde_json::{Value, json};

pub(crate) enum AcpStep {
    Continue,
    Done(Option<String>),
    Cancelled,
}

pub(crate) async fn handle_acp_message(
    msg: &Value,
    prompt_rpc_id: u64,
    turn_id: &str,
    session_cwd: &str,
    child: &mut ManagedAgentChild,
    ctrl: &mut TurnControl,
    last_text: &mut String,
) -> Result<AcpStep, String> {
    if let Some(method) = msg.get("method").and_then(Value::as_str) {
        let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));
        match method {
            "session/update" => {
                handle_session_update(&params, turn_id, ctrl, last_text);
            }
            "session/request_permission" => {
                let rpc_id = msg.get("id").cloned().unwrap_or_else(|| json!("perm-1"));
                let req_id = rpc_id.to_string();
                let tool = params
                    .pointer("/toolCall/title")
                    .and_then(Value::as_str)
                    .unwrap_or("tool")
                    .to_string();
                ctrl.emit(AgentEvent::PermissionRequested {
                    turn_id: turn_id.to_string(),
                    request_id: req_id.clone(),
                    tool: tool.clone(),
                    summary: format!("Allow ACP tool `{tool}`?"),
                });
                let Some(decision) = ctrl.wait_permission(&req_id).await else {
                    let _ = child
                        .write_json_line(&json!({
                            "jsonrpc": "2.0",
                            "id": rpc_id,
                            "result": { "outcome": { "outcome": "cancelled" } },
                        }))
                        .await;
                    return Ok(AcpStep::Cancelled);
                };
                ctrl.emit(AgentEvent::PermissionResolved {
                    turn_id: turn_id.to_string(),
                    request_id: req_id,
                    decision,
                });
                let option_id = select_acp_permission_option(&params, decision);
                let outcome = match option_id {
                    Some(opt) => json!({ "outcome": "selected", "optionId": opt }),
                    None => json!({ "outcome": "cancelled" }),
                };
                child
                    .write_json_line(&json!({
                        "jsonrpc": "2.0",
                        "id": rpc_id,
                        "result": { "outcome": outcome },
                    }))
                    .await?;
            }
            "fs/read_text_file" => {
                let rpc_id = msg.get("id").cloned().unwrap_or(Value::Null);
                let (result, error) = handle_fs_read(&params, session_cwd);
                child
                    .write_json_line(&build_fs_reply(rpc_id, result, error))
                    .await?;
            }
            "fs/write_text_file" => {
                let rpc_id = msg.get("id").cloned().unwrap_or(Value::Null);
                let (result, error) = handle_fs_write(&params, session_cwd);
                child
                    .write_json_line(&build_fs_reply(rpc_id, result, error))
                    .await?;
            }
            _ => {}
        }
        return Ok(AcpStep::Continue);
    }

    if msg.get("id").and_then(Value::as_u64) == Some(prompt_rpc_id) {
        if let Some(err) = msg.get("error") {
            let m = err
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("ACP session/prompt failed");
            return Ok(AcpStep::Done(Some(m.to_string())));
        }
        if msg.pointer("/result/stopReason").and_then(Value::as_str) == Some("cancelled") {
            return Ok(AcpStep::Cancelled);
        }
        return Ok(AcpStep::Done(None));
    }
    Ok(AcpStep::Continue)
}

fn build_fs_reply(id: Value, result: Value, error: Value) -> Value {
    if !error.is_null() {
        json!({ "jsonrpc": "2.0", "id": id, "error": error })
    } else {
        json!({ "jsonrpc": "2.0", "id": id, "result": result })
    }
}

fn handle_session_update(
    params: &Value,
    turn_id: &str,
    ctrl: &TurnControl,
    last_text: &mut String,
) {
    let update = params.get("update").unwrap_or(params);
    let kind = update
        .get("sessionUpdate")
        .and_then(Value::as_str)
        .unwrap_or("");
    match kind {
        "agent_thought_chunk" => {
            if let Some(t) = update.pointer("/content/text").and_then(Value::as_str) {
                ctrl.emit(AgentEvent::ThinkingDelta {
                    turn_id: turn_id.to_string(),
                    text: t.to_string(),
                });
            }
        }
        "tool_call" => {
            ctrl.emit(AgentEvent::ToolCallRequested {
                turn_id: turn_id.to_string(),
                call_id: update
                    .get("toolCallId")
                    .and_then(Value::as_str)
                    .unwrap_or("tool")
                    .to_string(),
                tool: update
                    .get("title")
                    .and_then(Value::as_str)
                    .unwrap_or("tool")
                    .to_string(),
                input: update.get("rawInput").cloned().unwrap_or(Value::Null),
            });
        }
        "tool_call_update" => {
            let status = update.get("status").and_then(Value::as_str).unwrap_or("");
            if matches!(status, "completed" | "failed") {
                ctrl.emit(AgentEvent::ToolCallFinished {
                    turn_id: turn_id.to_string(),
                    call_id: update
                        .get("toolCallId")
                        .and_then(Value::as_str)
                        .unwrap_or("tool")
                        .to_string(),
                    ok: status == "completed",
                    output: update.get("rawOutput").cloned().unwrap_or(Value::Null),
                });
            }
        }
        "current_mode_update" => {
            if let Some(m) = update.get("currentModeId").and_then(Value::as_str) {
                ctrl.emit(AgentEvent::SessionMetaUpdated {
                    external_session_id: None,
                    model: None,
                    mode: Some(m.to_string()),
                });
            }
        }
        _ => {
            if let Some(t) = update
                .pointer("/content/text")
                .or_else(|| params.get("text"))
                .and_then(Value::as_str)
            {
                last_text.push_str(t);
                ctrl.emit(AgentEvent::TextDelta {
                    turn_id: turn_id.to_string(),
                    text: t.to_string(),
                });
            }
        }
    }
}

fn select_acp_permission_option(params: &Value, decision: PermissionDecision) -> Option<String> {
    let options = params.get("options").and_then(Value::as_array)?;
    let preferred: &[&str] = match decision {
        PermissionDecision::Allow => &["allow_once", "allow_always"],
        PermissionDecision::AllowSession => &["allow_always", "allow_once"],
        PermissionDecision::Deny => &["reject_once", "reject_always"],
    };
    for want in preferred {
        for opt in options {
            if opt.get("kind").and_then(Value::as_str) == Some(*want)
                && let Some(id) = opt.get("optionId").and_then(Value::as_str)
            {
                return Some(id.to_string());
            }
        }
    }
    if decision.is_allow() {
        options
            .first()
            .and_then(|o| o.get("optionId"))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
    } else {
        None
    }
}

fn handle_fs_read(params: &Value, session_cwd: &str) -> (Value, Value) {
    let Some(path_str) = params.get("path").and_then(Value::as_str) else {
        return (
            Value::Null,
            json!({ "code": -32602, "message": "missing path" }),
        );
    };
    let path = resolve_fs_path(path_str, session_cwd);
    match std::fs::read_to_string(&path) {
        Ok(content) => (json!({ "content": content }), Value::Null),
        Err(e) => (
            Value::Null,
            json!({ "code": -32000, "message": format!("read {}: {e}", path.display()) }),
        ),
    }
}

fn handle_fs_write(params: &Value, session_cwd: &str) -> (Value, Value) {
    let Some(path_str) = params.get("path").and_then(Value::as_str) else {
        return (
            Value::Null,
            json!({ "code": -32602, "message": "missing path" }),
        );
    };
    let content = params.get("content").and_then(Value::as_str).unwrap_or("");
    let path = resolve_fs_path(path_str, session_cwd);
    match std::fs::write(&path, content) {
        Ok(()) => (json!({}), Value::Null),
        Err(e) => (
            Value::Null,
            json!({ "code": -32000, "message": format!("write {}: {e}", path.display()) }),
        ),
    }
}

fn resolve_fs_path(raw: &str, cwd: &str) -> std::path::PathBuf {
    let p = std::path::Path::new(raw);
    if p.is_absolute() {
        p.to_path_buf()
    } else {
        std::path::Path::new(cwd).join(p)
    }
}
