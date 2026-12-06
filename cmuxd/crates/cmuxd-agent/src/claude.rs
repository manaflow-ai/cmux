use crate::adapter::{AgentAdapter, AgentEvent, AgentStartSpec, BoxFuture, TurnControl};
use cmuxd_proto::AgentKind;
use serde_json::Value;
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;

/// Claude Code CLI stream-json adapter (`claude --print --output-format stream-json --verbose`).
#[derive(Debug, Default)]
pub struct ClaudeCodeAdapter;

impl AgentAdapter for ClaudeCodeAdapter {
    fn kind(&self) -> AgentKind {
        AgentKind::ClaudeCode
    }

    fn run_turn(
        &self,
        spec: AgentStartSpec,
        turn_id: String,
        prompt: String,
        ctrl: TurnControl,
    ) -> BoxFuture<'static, Result<(), String>> {
        Box::pin(run_claude_turn(spec, turn_id, prompt, ctrl))
    }
}

async fn run_claude_turn(
    spec: AgentStartSpec,
    turn_id: String,
    prompt: String,
    mut ctrl: TurnControl,
) -> Result<(), String> {
    let program = spec.command.unwrap_or_else(|| "claude".to_string());
    let mut cmd = Command::new(&program);
    cmd.arg("--print")
        .arg("--output-format")
        .arg("stream-json")
        .arg("--verbose");
    if let Some(model) = &spec.model {
        cmd.arg("--model").arg(model);
    }
    cmd.args(&spec.args)
        .arg(&prompt)
        .current_dir(&spec.cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    for (k, v) in &spec.env {
        cmd.env(k, v);
    }

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("failed to spawn Claude CLI `{program}`: {e}"))?;
    let stdout = child.stdout.take().ok_or("missing Claude stdout")?;
    let mut lines = BufReader::new(stdout).lines();

    let mut cancelled = false;
    let mut final_summary = String::from("claude turn complete");

    loop {
        tokio::select! {
            _ = ctrl.cancel.changed() => {
                if *ctrl.cancel.borrow() {
                    cancelled = true;
                    let _ = child.kill().await;
                    break;
                }
            }
            line_res = lines.next_line() => {
                match line_res {
                    Ok(Some(line)) => {
                        if let Ok(msg) = serde_json::from_str::<Value>(&line) {
                            parse_claude_frame(&msg, &turn_id, &ctrl, &mut final_summary);
                        }
                    }
                    Ok(None) => break,
                    Err(e) => return Err(format!("Claude stdout read failed: {e}")),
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
            summary: final_summary,
        });
    }
    Ok(())
}

fn parse_claude_frame(msg: &Value, turn_id: &str, ctrl: &TurnControl, summary: &mut String) {
    match msg.get("type").and_then(Value::as_str) {
        Some("assistant") => {
            if let Some(blocks) = msg.pointer("/message/content").and_then(Value::as_array) {
                for block in blocks {
                    match block.get("type").and_then(Value::as_str) {
                        Some("text") => {
                            if let Some(text) = block.get("text").and_then(Value::as_str) {
                                ctrl.emit(AgentEvent::TextDelta {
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
        }
        Some("result") => {
            if let Some(res) = msg.get("result").and_then(Value::as_str) {
                *summary = res.to_string();
            }
        }
        _ => {}
    }
}
