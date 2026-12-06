use crate::adapter::{AgentAdapter, AgentEvent, AgentStartSpec, BoxFuture, TurnControl};
use cmuxd_proto::AgentKind;
use serde_json::{Value, json};
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{ChildStdin, Command};

/// ACP stdio JSON-RPC 2.0 adapter (`initialize`, `session/new`, `session/prompt`, `session/cancel`).
#[derive(Debug, Default)]
pub struct AcpStdioAdapter;

impl AgentAdapter for AcpStdioAdapter {
    fn kind(&self) -> AgentKind {
        AgentKind::AcpStdio
    }

    fn run_turn(
        &self,
        spec: AgentStartSpec,
        turn_id: String,
        prompt: String,
        ctrl: TurnControl,
    ) -> BoxFuture<'static, Result<(), String>> {
        Box::pin(run_acp_stdio_turn(spec, turn_id, prompt, ctrl))
    }
}

async fn write_rpc_line(stdin: &mut ChildStdin, msg: &Value) -> Result<(), String> {
    let mut bytes = serde_json::to_vec(msg).map_err(|e| e.to_string())?;
    bytes.push(b'\n');
    stdin.write_all(&bytes).await.map_err(|e| e.to_string())?;
    stdin.flush().await.map_err(|e| e.to_string())
}

async fn run_acp_stdio_turn(
    spec: AgentStartSpec,
    turn_id: String,
    prompt: String,
    mut ctrl: TurnControl,
) -> Result<(), String> {
    let program = spec.command.unwrap_or_else(|| "acp-agent".to_string());
    let mut cmd = Command::new(&program);
    cmd.args(&spec.args)
        .current_dir(&spec.cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    for (k, v) in &spec.env {
        cmd.env(k, v);
    }

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("failed to spawn ACP agent `{program}`: {e}"))?;
    let mut stdin = child.stdin.take().ok_or("missing ACP stdin")?;
    let stdout = child.stdout.take().ok_or("missing ACP stdout")?;
    let mut lines = BufReader::new(stdout).lines();

    write_rpc_line(
        &mut stdin,
        &json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": { "protocolVersion": 1, "clientInfo": { "name": "cmuxd", "version": "0.2.0" } }
        }),
    )
    .await?;

    write_rpc_line(
        &mut stdin,
        &json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/new",
            "params": { "cwd": spec.cwd }
        }),
    )
    .await?;

    write_rpc_line(
        &mut stdin,
        &json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "session/prompt",
            "params": {
                "sessionId": spec.session_id.as_str(),
                "prompt": [{ "type": "text", "text": prompt }]
            }
        }),
    )
    .await?;

    let mut cancelled = false;
    loop {
        tokio::select! {
            _ = ctrl.cancel.changed() => {
                if *ctrl.cancel.borrow() {
                    cancelled = true;
                    let _ = write_rpc_line(&mut stdin, &json!({
                        "jsonrpc": "2.0",
                        "method": "session/cancel",
                        "params": { "sessionId": spec.session_id.as_str() }
                    })).await;
                    let _ = child.kill().await;
                    break;
                }
            }
            line_res = lines.next_line() => {
                match line_res {
                    Ok(Some(line)) => {
                        if let Ok(msg) = serde_json::from_str::<Value>(&line)
                            && handle_acp_message(&msg, &turn_id, &mut stdin, &mut ctrl).await? {
                                break;
                            }
                    }
                    Ok(None) => break,
                    Err(e) => return Err(format!("ACP stdout read failed: {e}")),
                }
            }
        }
    }

    let _ = child.wait().await;
    if cancelled {
        ctrl.emit(AgentEvent::TurnCancelled { turn_id });
    } else {
        ctrl.emit(AgentEvent::TurnCompleted {
            turn_id,
            summary: "acp turn complete".into(),
        });
    }
    Ok(())
}

async fn handle_acp_message(
    msg: &Value,
    turn_id: &str,
    stdin: &mut ChildStdin,
    ctrl: &mut TurnControl,
) -> Result<bool, String> {
    if let Some(method) = msg.get("method").and_then(Value::as_str) {
        if method == "session/update" {
            let text = msg
                .pointer("/params/update/content/text")
                .or_else(|| msg.pointer("/params/text"))
                .and_then(Value::as_str);
            if let Some(t) = text {
                ctrl.emit(AgentEvent::TextDelta {
                    turn_id: turn_id.to_string(),
                    text: t.to_string(),
                });
            }
        } else if method == "session/request_permission" {
            let req_id = msg
                .get("id")
                .map(ToString::to_string)
                .unwrap_or_else(|| "perm-1".to_string());
            let tool = msg
                .pointer("/params/toolCall/title")
                .and_then(Value::as_str)
                .unwrap_or("tool")
                .to_string();
            ctrl.emit(AgentEvent::PermissionRequested {
                turn_id: turn_id.to_string(),
                request_id: req_id.clone(),
                tool,
                summary: "ACP permission requested".into(),
            });
            if let Some(decision) = ctrl.wait_permission(&req_id).await {
                ctrl.emit(AgentEvent::PermissionResolved {
                    turn_id: turn_id.to_string(),
                    request_id: req_id.clone(),
                    decision,
                });
                let _ = write_rpc_line(
                    stdin,
                    &json!({
                        "jsonrpc": "2.0",
                        "id": msg.get("id").cloned().unwrap_or(json!(req_id)),
                        "result": { "outcome": format!("{decision:?}").to_lowercase() }
                    }),
                )
                .await;
            }
        }
    } else if msg.get("id") == Some(&json!(3)) {
        return Ok(true);
    }
    Ok(false)
}
