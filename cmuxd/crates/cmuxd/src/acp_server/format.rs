//! Wire formatters mapping `cmuxd-agent` state & events to ACP / `_acpmux/*` JSON schemas.

use cmuxd_agent::{AgentEvent, AgentSessionStatus, SessionPhase, TranscriptEntry};
use cmuxd_proto::AgentKind;
use serde_json::{Value, json};
use std::path::Path;

pub(crate) fn harness_name(kind: AgentKind) -> &'static str {
    match kind {
        AgentKind::ClaudeCode => "claude",
        AgentKind::Codex => "codex",
        AgentKind::AcpStdio => "acp",
        AgentKind::Mock => "mock",
    }
}

pub(crate) fn parse_harness_kind(name: Option<&str>) -> AgentKind {
    match name.unwrap_or("claude").to_ascii_lowercase().as_str() {
        "claude" | "claude-code" | "claude_code" => AgentKind::ClaudeCode,
        "codex" => AgentKind::Codex,
        "mock" => AgentKind::Mock,
        _ => AgentKind::AcpStdio,
    }
}

/// Serialize one `AgentSessionStatus` into `AcpmuxChat`'s `chat_value` wire object.
pub(crate) fn format_chat_row(st: &AgentSessionStatus) -> Value {
    let harness = harness_name(st.kind);
    let attention = match st.phase {
        SessionPhase::AwaitingPermission => Some("needsInput"),
        SessionPhase::Errored => Some("failed"),
        _ => None,
    };
    json!({
        "key": st.session_id.as_str(),
        "sessionId": st.session_id.as_str(),
        "harness": harness,
        "brand": harness,
        "title": st.title,
        "cwd": st.cwd,
        "createdMs": st.created_at_ms,
        "updatedMs": st.updated_at_ms,
        "messageCount": st.transcript_head_seq,
        "accounts": [],
        "roots": [st.cwd],
        "attention": attention,
        "preview": if st.last_preview.is_empty() { Value::Null } else { json!(st.last_preview) },
        "archived": st.archived,
        "externalSessionId": st.external_session_id,
    })
}

/// Serialize one `AgentSessionStatus` into `_acpmux/sessions` & `_acpmux/info` wire object.
pub(crate) fn format_session_info(st: &AgentSessionStatus) -> Value {
    let harness = harness_name(st.kind);
    let busy = matches!(
        st.phase,
        SessionPhase::Running | SessionPhase::AwaitingPermission
    );
    let state_str = match st.phase {
        SessionPhase::Idle => "idle",
        SessionPhase::Running => "running",
        SessionPhase::AwaitingPermission => "needs_input",
        SessionPhase::Cancelled => "idle",
        SessionPhase::Errored => "error",
    };
    json!({
        "sessionId": st.session_id.as_str(),
        "id": st.session_id.as_str(),
        "harness": harness,
        "brand": harness,
        "title": st.title,
        "cwd": st.cwd,
        "model": st.model,
        "effort": st.effort,
        "mode": st.permission_mode,
        "externalSessionId": st.external_session_id,
        "busy": busy,
        "running": st.phase == SessionPhase::Running,
        "state": state_str,
        "activeTurnId": st.active_turn_id,
        "pendingPermissionId": st.pending_permission_id,
        "queuedTurns": st.queued_turns,
        "headSeq": st.transcript_head_seq,
        "totalCostUsd": st.total_cost_usd,
        "inputTokens": st.input_tokens,
        "outputTokens": st.output_tokens,
        "preview": st.last_preview,
        "archived": st.archived,
        "createdMs": st.created_at_ms,
        "updatedMs": st.updated_at_ms,
    })
}

/// Convert a `TranscriptEntry` into the JSON-RPC notification(s) expected by `webviews/src/agent-session`
/// and `CmuxNextAgentPane`.
pub(crate) fn transcript_entry_to_notifications(entry: &TranscriptEntry) -> Vec<Value> {
    let sid = entry.session_id.as_str();
    let mut out = Vec::new();

    match &entry.event {
        AgentEvent::TextDelta { text, .. } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": { "type": "text", "text": text },
                    }
                }
            }));
        }
        AgentEvent::ThinkingDelta { text, .. } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "update": {
                        "sessionUpdate": "agent_thought_chunk",
                        "content": { "type": "text", "text": text },
                    }
                }
            }));
        }
        AgentEvent::ToolCallRequested {
            call_id,
            tool,
            input,
            ..
        } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "update": {
                        "sessionUpdate": "tool_call",
                        "toolCallId": call_id,
                        "title": tool,
                        "status": "in_progress",
                        "rawInput": input,
                    }
                }
            }));
        }
        AgentEvent::ToolCallFinished {
            call_id,
            ok,
            output,
            ..
        } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "update": {
                        "sessionUpdate": "tool_call_update",
                        "toolCallId": call_id,
                        "status": if *ok { "completed" } else { "failed" },
                        "rawOutput": output,
                    }
                }
            }));
        }
        AgentEvent::PermissionRequested {
            request_id,
            tool,
            summary,
            ..
        } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "_acpmux/permission_pending",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "requestId": request_id,
                    "tool": tool,
                    "title": tool,
                    "summary": summary,
                    "options": [
                        { "optionId": "allow_once", "kind": "allow_once", "name": "Allow once" },
                        { "optionId": "allow_session", "kind": "allow_always", "name": "Allow for session" },
                        { "optionId": "deny", "kind": "reject_once", "name": "Deny" },
                    ]
                }
            }));
        }
        AgentEvent::TurnStarted { turn_id, prompt } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "_acpmux/event",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "type": "turn_started",
                    "turnId": turn_id,
                    "prompt": prompt,
                }
            }));
        }
        AgentEvent::TurnCompleted { turn_id, summary } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "_acpmux/event",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "type": "turn_completed",
                    "turnId": turn_id,
                    "summary": summary,
                }
            }));
        }
        AgentEvent::TurnCancelled { turn_id } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "_acpmux/event",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "type": "turn_cancelled",
                    "turnId": turn_id,
                }
            }));
        }
        AgentEvent::UsageUpdated {
            input_tokens,
            output_tokens,
            cache_read_tokens,
            cost_usd,
            ..
        } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "_acpmux/event",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "type": "usage",
                    "inputTokens": input_tokens,
                    "outputTokens": output_tokens,
                    "cacheReadTokens": cache_read_tokens,
                    "costUsd": cost_usd,
                }
            }));
        }
        AgentEvent::StderrLine { text, .. } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "_acpmux/event",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "type": "stderr",
                    "text": text,
                }
            }));
        }
        AgentEvent::SessionError { message, .. } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "_acpmux/event",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "type": "error",
                    "message": message,
                }
            }));
        }
        AgentEvent::PermissionResolved { .. } | AgentEvent::SessionMetaUpdated { .. } => {
            out.push(json!({
                "jsonrpc": "2.0",
                "method": "_acpmux/event",
                "params": {
                    "sessionId": sid,
                    "seq": entry.seq,
                    "type": "meta_updated",
                }
            }));
        }
    }
    out
}

/// Detect installed local agent harnesses (`claude`, `codex`) for `_acpmux/harnesses`.
pub(crate) fn discover_harnesses() -> Vec<Value> {
    let claude_path = find_executable("claude");
    let codex_path = find_executable("codex");
    vec![
        json!({
            "id": "claude",
            "name": "Claude Code",
            "brand": "claude",
            "installed": claude_path.is_some(),
            "path": claude_path,
            "defaultModel": "claude-sonnet-4-6",
        }),
        json!({
            "id": "codex",
            "name": "Codex",
            "brand": "codex",
            "installed": codex_path.is_some(),
            "path": codex_path,
            "defaultModel": "gpt-5.3-codex",
        }),
    ]
}

fn find_executable(name: &str) -> Option<String> {
    let mut dirs: Vec<String> = std::env::var("PATH")
        .unwrap_or_default()
        .split(if cfg!(windows) { ';' } else { ':' })
        .map(ToOwned::to_owned)
        .collect();
    if let Ok(home) = std::env::var("HOME") {
        dirs.push(format!("{home}/.local/bin"));
        dirs.push(format!("{home}/.cargo/bin"));
    }
    dirs.push("/opt/homebrew/bin".to_string());
    dirs.push("/usr/local/bin".to_string());

    for dir in dirs {
        if dir.is_empty() {
            continue;
        }
        let candidate = Path::new(&dir).join(name);
        if candidate.is_file() {
            return Some(candidate.display().to_string());
        }
    }
    None
}
