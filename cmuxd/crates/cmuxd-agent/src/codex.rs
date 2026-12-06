use crate::adapter::{AgentAdapter, AgentEvent, AgentStartSpec, BoxFuture, TurnControl};
use cmuxd_proto::AgentKind;
use serde_json::Value;
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;

/// Codex CLI NDJSON adapter (`codex exec --json <prompt>` / app-server JSON framing).
#[derive(Debug, Default)]
pub struct CodexAdapter;

impl AgentAdapter for CodexAdapter {
    fn kind(&self) -> AgentKind {
        AgentKind::Codex
    }

    fn run_turn(
        &self,
        spec: AgentStartSpec,
        turn_id: String,
        prompt: String,
        ctrl: TurnControl,
    ) -> BoxFuture<'static, Result<(), String>> {
        Box::pin(run_codex_turn(spec, turn_id, prompt, ctrl))
    }
}

async fn run_codex_turn(
    spec: AgentStartSpec,
    turn_id: String,
    prompt: String,
    mut ctrl: TurnControl,
) -> Result<(), String> {
    let program = spec.command.unwrap_or_else(|| "codex".to_string());
    let mut cmd = Command::new(&program);
    cmd.arg("exec").arg("--json");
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
        .map_err(|e| format!("failed to spawn Codex CLI `{program}`: {e}"))?;
    let stdout = child.stdout.take().ok_or("missing Codex stdout")?;
    let mut lines = BufReader::new(stdout).lines();

    let mut cancelled = false;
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
                        if let Ok(msg) = serde_json::from_str::<Value>(&line)
                            && let Some(text) = msg
                                .pointer("/item/text")
                                .or_else(|| msg.get("delta"))
                                .or_else(|| msg.get("text"))
                                .and_then(Value::as_str)
                            {
                                ctrl.emit(AgentEvent::TextDelta {
                                    turn_id: turn_id.clone(),
                                    text: text.to_string(),
                                });
                            }
                    }
                    Ok(None) => break,
                    Err(e) => return Err(format!("Codex stdout read failed: {e}")),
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
            summary: "codex turn complete".into(),
        });
    }
    Ok(())
}
