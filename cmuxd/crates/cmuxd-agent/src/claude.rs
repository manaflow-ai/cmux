//! Persistent multi-turn Claude Code `stream-json` driver with bidirectional permissions & cancel.

use crate::adapter::{
    AgentAdapter, AgentEvent, AgentSessionDriver, AgentStartSpec, BoxFuture, TurnControl,
};
use crate::claude_proto::{
    ClaudeFrameOutcome, build_mcp_config_json, control_request_frame, handle_claude_frame,
    permission_control_response, user_prompt_frame,
};
use crate::sandbox::{ManagedAgentChild, write_ephemeral_json};
use cmuxd_proto::{AgentKind, PermissionDecision};
use serde_json::{Value, json};
use std::time::Duration;

/// Persistent Claude Code CLI adapter using bidirectional NDJSON `stream-json`.
#[derive(Debug, Default)]
pub struct ClaudeCodeAdapter;

impl AgentAdapter for ClaudeCodeAdapter {
    fn kind(&self) -> AgentKind {
        AgentKind::ClaudeCode
    }

    fn create_session(&self, spec: AgentStartSpec) -> Box<dyn AgentSessionDriver> {
        Box::new(ClaudeSessionDriver {
            spec,
            child: None,
            next_ctrl_id: 1,
            captured_session_id: None,
        })
    }
}

struct ClaudeSessionDriver {
    spec: AgentStartSpec,
    child: Option<ManagedAgentChild>,
    next_ctrl_id: u64,
    captured_session_id: Option<String>,
}

impl ClaudeSessionDriver {
    fn next_req_id(&mut self, prefix: &str) -> String {
        let id = self.next_ctrl_id;
        self.next_ctrl_id += 1;
        format!("{prefix}-{id}")
    }

    async fn ensure_child(&mut self) -> Result<&mut ManagedAgentChild, String> {
        if self.child.is_some() {
            return self
                .child
                .as_mut()
                .ok_or_else(|| "claude child unavailable".to_string());
        }

        let program = self
            .spec
            .command
            .clone()
            .unwrap_or_else(|| "claude".to_string());
        let mut args = vec![
            "-p".to_string(),
            "--input-format".to_string(),
            "stream-json".to_string(),
            "--output-format".to_string(),
            "stream-json".to_string(),
            "--verbose".to_string(),
            "--include-partial-messages".to_string(),
            "--replay-user-messages".to_string(),
            "--permission-prompt-tool".to_string(),
            "stdio".to_string(),
        ];

        let resume_id = self
            .captured_session_id
            .clone()
            .or_else(|| self.spec.external_session_id.clone());
        if let Some(ref sid) = resume_id {
            args.push("--resume".to_string());
            args.push(sid.clone());
        }
        if let Some(ref model) = self.spec.model {
            args.push("--model".to_string());
            args.push(model.clone());
        }
        if let Some(ref effort) = self.spec.effort {
            args.push("--effort".to_string());
            args.push(effort.clone());
        }
        if let Some(ref pm) = self.spec.permission_mode {
            args.push("--permission-mode".to_string());
            args.push(pm.clone());
        }

        let mut temp_files = Vec::new();
        if !self.spec.mcp_servers.is_empty() {
            let mcp_json = build_mcp_config_json(&self.spec.mcp_servers);
            let path = write_ephemeral_json("cmuxd-claude-mcp", &mcp_json)?;
            args.push("--mcp-config".to_string());
            args.push(path.display().to_string());
            temp_files.push(path);
        }

        args.extend(self.spec.args.iter().cloned());

        let mut child = ManagedAgentChild::spawn(
            program,
            args,
            &self.spec.cwd,
            &self.spec.env,
            self.spec.sandbox_enabled,
            temp_files,
        )?;

        // Send bidirectional control handshake so Claude routes tool permissions over stdio.
        let init_id = self.next_req_id("init");
        child
            .write_json_line(&control_request_frame(
                &init_id,
                json!({
                    "subtype": "initialize",
                    "supportedDialogKinds": ["permission"],
                    "perTaskStopAffordance": true,
                }),
            ))
            .await?;

        self.child = Some(child);
        self.child
            .as_mut()
            .ok_or_else(|| "claude child disappeared".to_string())
    }

    async fn run_turn_inner(
        &mut self,
        turn_id: String,
        prompt: String,
        mut ctrl: TurnControl,
    ) -> Result<(), String> {
        let prompt_uuid = self.next_req_id("msg");
        let interrupt_id = self.next_req_id("int");
        let mut captured_sid = self.captured_session_id.clone();

        let child = self.ensure_child().await?;
        child.attach_stderr_sink(&turn_id, ctrl.events.clone());
        child
            .write_json_line(&user_prompt_frame(&prompt_uuid, &prompt))
            .await?;

        let mut saw_stream_text = false;
        let mut cancelled = false;
        let mut final_summary = String::from("claude turn complete");
        let mut is_error = false;
        let mut eof_hit = false;

        loop {
            tokio::select! {
                _ = ctrl.cancel.changed() => {
                    if *ctrl.cancel.borrow() {
                        cancelled = true;
                        let _ = child.write_json_line(&control_request_frame(
                            &interrupt_id,
                            json!({ "subtype": "interrupt" }),
                        )).await;
                        // Give Claude up to 2s to emit a clean interrupted result before killing child.
                        let grace = tokio::time::timeout(Duration::from_secs(2), async {
                            while let Ok(Some(line)) = child.stdout_lines.next_line().await {
                                if let Ok(msg) = serde_json::from_str::<Value>(&line)
                                    && msg.get("type").and_then(Value::as_str) == Some("result")
                                {
                                    return true;
                                }
                            }
                            false
                        }).await;
                        if grace != Ok(true) {
                            eof_hit = true;
                        }
                        break;
                    }
                }
                line_res = child.stdout_lines.next_line() => {
                    match line_res {
                        Ok(Some(line)) => {
                            let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                                continue;
                            };
                            match handle_claude_frame(
                                &msg,
                                &turn_id,
                                &ctrl,
                                &mut saw_stream_text,
                                &mut captured_sid,
                            ) {
                                ClaudeFrameOutcome::Continue => {}
                                ClaudeFrameOutcome::PermissionPrompt {
                                    request_id,
                                    tool_name,
                                    input,
                                    suggestions,
                                } => {
                                    ctrl.emit(AgentEvent::PermissionRequested {
                                        turn_id: turn_id.clone(),
                                        request_id: request_id.clone(),
                                        tool: tool_name.clone(),
                                        summary: format!("Allow Claude tool `{tool_name}`?"),
                                    });
                                    let decision = match ctrl.wait_permission(&request_id).await {
                                        Some(d) => d,
                                        None => {
                                            cancelled = true;
                                            PermissionDecision::Deny
                                        }
                                    };
                                    ctrl.emit(AgentEvent::PermissionResolved {
                                        turn_id: turn_id.clone(),
                                        request_id: request_id.clone(),
                                        decision,
                                    });
                                    let resp = permission_control_response(
                                        &request_id,
                                        decision,
                                        &input,
                                        suggestions.as_ref(),
                                    );
                                    child.write_json_line(&resp).await?;
                                    if cancelled {
                                        let _ = child.write_json_line(&control_request_frame(
                                            &interrupt_id,
                                            json!({ "subtype": "interrupt" }),
                                        )).await;
                                        break;
                                    }
                                }
                                ClaudeFrameOutcome::TurnDone { summary, is_error: err } => {
                                    final_summary = summary;
                                    is_error = err;
                                    break;
                                }
                            }
                        }
                        Ok(None) => {
                            eof_hit = true;
                            break;
                        }
                        Err(e) => {
                            child.detach_stderr_sink();
                            self.drop_child().await;
                            return Err(format!("Claude stdout read failed: {e}"));
                        }
                    }
                }
            }
        }

        child.detach_stderr_sink();
        if let Some(sid) = captured_sid {
            self.captured_session_id = Some(sid.clone());
            self.spec.external_session_id = Some(sid);
        }

        if eof_hit {
            self.drop_child().await;
        }

        if cancelled {
            ctrl.emit(AgentEvent::TurnCancelled { turn_id });
        } else if is_error {
            ctrl.emit(AgentEvent::SessionError {
                turn_id: Some(turn_id),
                message: final_summary,
            });
        } else {
            ctrl.emit(AgentEvent::TurnCompleted {
                turn_id,
                summary: final_summary,
            });
        }
        Ok(())
    }

    async fn drop_child(&mut self) {
        if let Some(c) = self.child.take() {
            c.shutdown().await;
        }
    }
}

impl AgentSessionDriver for ClaudeSessionDriver {
    fn run_turn<'a>(
        &'a mut self,
        turn_id: String,
        prompt: String,
        ctrl: TurnControl,
    ) -> BoxFuture<'a, Result<(), String>> {
        Box::pin(self.run_turn_inner(turn_id, prompt, ctrl))
    }

    fn update_config<'a>(
        &'a mut self,
        model: Option<String>,
        effort: Option<String>,
        permission_mode: Option<String>,
    ) -> BoxFuture<'a, Result<(), String>> {
        Box::pin(async move {
            if let Some(ref m) = model {
                self.spec.model = Some(m.clone());
            }
            if let Some(ref e) = effort {
                self.spec.effort = Some(e.clone());
            }
            if let Some(ref pm) = permission_mode {
                self.spec.permission_mode = Some(pm.clone());
            }
            let model_req = model.as_ref().map(|m| {
                (
                    self.next_req_id("cfg"),
                    json!({ "subtype": "set_model", "model": m }),
                )
            });
            let mode_req = permission_mode.as_ref().map(|pm| {
                (
                    self.next_req_id("cfg"),
                    json!({ "subtype": "set_permission_mode", "mode": pm }),
                )
            });
            if let Some(child) = self.child.as_mut() {
                if let Some((rid, body)) = model_req {
                    let _ = child
                        .write_json_line(&control_request_frame(&rid, body))
                        .await;
                }
                if let Some((rid, body)) = mode_req {
                    let _ = child
                        .write_json_line(&control_request_frame(&rid, body))
                        .await;
                }
            }
            Ok(())
        })
    }

    fn shutdown<'a>(&'a mut self) -> BoxFuture<'a, ()> {
        Box::pin(self.drop_child())
    }
}
