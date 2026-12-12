//! Persistent multi-turn Codex `codex app-server` JSON-RPC 2.0 session driver.

use crate::adapter::{
    AgentAdapter, AgentEvent, AgentSessionDriver, AgentStartSpec, BoxFuture, TurnControl,
};
use crate::codex_proto::{
    CodexMsgOutcome, approval_response_frame, codex_policy_from_mode, handle_codex_message,
};
use crate::sandbox::ManagedAgentChild;
use cmuxd_proto::{AgentKind, PermissionDecision};
use serde_json::{Value, json};
use std::time::Duration;

/// Persistent Codex CLI adapter talking JSON-RPC 2.0 to `codex app-server`.
#[derive(Debug, Default)]
pub struct CodexAdapter;

impl AgentAdapter for CodexAdapter {
    fn kind(&self) -> AgentKind {
        AgentKind::Codex
    }

    fn create_session(&self, spec: AgentStartSpec) -> Box<dyn AgentSessionDriver> {
        Box::new(CodexSessionDriver {
            spec,
            child: None,
            thread_id: None,
            next_rpc_id: 1,
        })
    }
}

struct CodexSessionDriver {
    spec: AgentStartSpec,
    child: Option<ManagedAgentChild>,
    thread_id: Option<String>,
    next_rpc_id: u64,
}

impl CodexSessionDriver {
    fn alloc_id(&mut self) -> u64 {
        let id = self.next_rpc_id;
        self.next_rpc_id += 1;
        id
    }

    async fn call_rpc(
        child: &mut ManagedAgentChild,
        id: u64,
        method: &str,
        params: Value,
    ) -> Result<Value, String> {
        child
            .write_json_line(&json!({
                "jsonrpc": "2.0",
                "id": id,
                "method": method,
                "params": params,
            }))
            .await?;

        let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                return Err(format!("timed out waiting for codex `{method}` response"));
            }
            let line = tokio::time::timeout(remaining, child.stdout_lines.next_line())
                .await
                .map_err(|_| format!("timed out waiting for codex `{method}` response"))?
                .map_err(|e| format!("codex stdout read failed: {e}"))?;
            let Some(line) = line else {
                return Err(format!("codex app-server exited during `{method}`"));
            };
            let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            if msg.get("id").and_then(Value::as_u64) == Some(id) && msg.get("method").is_none() {
                if let Some(err) = msg.get("error") {
                    let message = err
                        .get("message")
                        .and_then(Value::as_str)
                        .unwrap_or("codex JSON-RPC error");
                    return Err(format!("codex `{method}` error: {message}"));
                }
                return Ok(msg.get("result").cloned().unwrap_or(Value::Null));
            }
        }
    }

    async fn ensure_ready(&mut self, ctrl: &TurnControl) -> Result<(), String> {
        if self.child.is_some() && self.thread_id.is_some() {
            return Ok(());
        }

        let program = self
            .spec
            .command
            .clone()
            .unwrap_or_else(|| "codex".to_string());
        let mut args = if self.spec.args.is_empty() {
            vec!["app-server".to_string()]
        } else {
            self.spec.args.clone()
        };
        let _ = &mut args;

        let mut child = ManagedAgentChild::spawn(
            program,
            args,
            &self.spec.cwd,
            &self.spec.env,
            self.spec.sandbox_enabled,
            Vec::new(),
        )?;

        // 1. Handshake: initialize -> initialized
        let init_id = self.alloc_id();
        Self::call_rpc(
            &mut child,
            init_id,
            "initialize",
            json!({
                "clientInfo": { "name": "cmuxd", "title": "cmuxd", "version": "0.2.0" },
                "capabilities": { "experimentalApi": true },
            }),
        )
        .await?;
        child
            .write_json_line(&json!({ "jsonrpc": "2.0", "method": "initialized" }))
            .await?;

        // 2. Thread resume or start
        let (approval_policy, sandbox) =
            codex_policy_from_mode(self.spec.permission_mode.as_deref());
        let existing_tid = self
            .thread_id
            .clone()
            .or_else(|| self.spec.external_session_id.clone());

        let thread_result = if let Some(ref tid) = existing_tid {
            let rid = self.alloc_id();
            let mut params = json!({
                "threadId": tid,
                "cwd": self.spec.cwd,
                "approvalPolicy": approval_policy,
                "sandbox": sandbox,
            });
            if let Some(ref m) = self.spec.model
                && let Some(obj) = params.as_object_mut()
            {
                obj.insert("model".into(), json!(m));
            }
            match Self::call_rpc(&mut child, rid, "thread/resume", params).await {
                Ok(res) => res,
                Err(_) => {
                    let sid = self.alloc_id();
                    Self::start_new_thread(&mut child, sid, &self.spec, approval_policy, sandbox)
                        .await?
                }
            }
        } else {
            let sid = self.alloc_id();
            Self::start_new_thread(&mut child, sid, &self.spec, approval_policy, sandbox).await?
        };

        let resolved_tid = thread_result
            .pointer("/thread/id")
            .or_else(|| thread_result.get("threadId"))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or(existing_tid)
            .ok_or_else(|| "codex thread/start returned no thread.id".to_string())?;

        self.thread_id = Some(resolved_tid.clone());
        self.spec.external_session_id = Some(resolved_tid.clone());
        ctrl.emit(AgentEvent::SessionMetaUpdated {
            external_session_id: Some(resolved_tid),
            model: thread_result
                .get("model")
                .and_then(Value::as_str)
                .map(ToOwned::to_owned),
            mode: self.spec.permission_mode.clone(),
        });
        self.child = Some(child);
        Ok(())
    }

    async fn start_new_thread(
        child: &mut ManagedAgentChild,
        id: u64,
        spec: &AgentStartSpec,
        approval_policy: &str,
        sandbox: &str,
    ) -> Result<Value, String> {
        let mut params = json!({
            "cwd": spec.cwd,
            "approvalPolicy": approval_policy,
            "sandbox": sandbox,
        });
        if let Some(ref m) = spec.model
            && let Some(obj) = params.as_object_mut()
        {
            obj.insert("model".into(), json!(m));
        }
        Self::call_rpc(child, id, "thread/start", params).await
    }

    fn build_turn_params(&self, thread_id: &str, prompt: &str) -> Value {
        let (approval_policy, _) = codex_policy_from_mode(self.spec.permission_mode.as_deref());
        let mut turn_params = json!({
            "threadId": thread_id,
            "input": [{ "type": "text", "text": prompt, "text_elements": [] }],
            "approvalPolicy": approval_policy,
        });
        if let Some(ref m) = self.spec.model
            && let Some(obj) = turn_params.as_object_mut()
        {
            obj.insert("model".into(), json!(m));
        }
        if let Some(ref e) = self.spec.effort
            && let Some(obj) = turn_params.as_object_mut()
        {
            obj.insert("effort".into(), json!(e));
        }
        turn_params
    }

    async fn run_turn_inner(
        &mut self,
        turn_id: String,
        prompt: String,
        mut ctrl: TurnControl,
    ) -> Result<(), String> {
        self.ensure_ready(&ctrl).await?;
        let thread_id = self
            .thread_id
            .clone()
            .ok_or_else(|| "missing codex thread_id".to_string())?;
        let start_rpc_id = self.alloc_id();
        let interrupt_rpc_id = self.alloc_id();
        let turn_params = self.build_turn_params(&thread_id, &prompt);

        let child = self
            .child
            .as_mut()
            .ok_or_else(|| "codex child missing".to_string())?;
        child.attach_stderr_sink(&turn_id, ctrl.events.clone());

        let start_res = Self::call_rpc(child, start_rpc_id, "turn/start", turn_params).await?;
        let server_turn_id = start_res
            .pointer("/turn/id")
            .and_then(Value::as_str)
            .unwrap_or(&turn_id)
            .to_string();

        let mut last_text = String::new();
        let mut cancelled = false;
        let mut final_summary = String::from("codex turn complete");
        let mut turn_error: Option<String> = None;
        let mut eof_hit = false;

        loop {
            tokio::select! {
                _ = ctrl.cancel.changed() => {
                    if *ctrl.cancel.borrow() {
                        cancelled = true;
                        let _ = child.write_json_line(&json!({
                            "jsonrpc": "2.0",
                            "id": interrupt_rpc_id,
                            "method": "turn/interrupt",
                            "params": { "threadId": thread_id, "turnId": server_turn_id },
                        })).await;
                        let grace = tokio::time::timeout(Duration::from_secs(2), async {
                            while let Ok(Some(line)) = child.stdout_lines.next_line().await {
                                if let Ok(msg) = serde_json::from_str::<Value>(&line)
                                    && msg.get("method").and_then(Value::as_str) == Some("turn/completed")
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
                            match handle_codex_message(&msg, &turn_id, &ctrl, &mut last_text) {
                                CodexMsgOutcome::Continue => {}
                                CodexMsgOutcome::ApprovalRequest {
                                    rpc_id,
                                    request_id,
                                    kind,
                                    tool,
                                    summary,
                                    requested_permissions,
                                } => {
                                    ctrl.emit(AgentEvent::PermissionRequested {
                                        turn_id: turn_id.clone(),
                                        request_id: request_id.clone(),
                                        tool,
                                        summary,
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
                                    let resp = approval_response_frame(
                                        rpc_id,
                                        kind,
                                        decision,
                                        requested_permissions.as_ref(),
                                    );
                                    child.write_json_line(&resp).await?;
                                    if cancelled {
                                        break;
                                    }
                                }
                                CodexMsgOutcome::TurnDone { summary, error } => {
                                    final_summary = summary;
                                    turn_error = error;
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
                            return Err(format!("codex stdout read failed: {e}"));
                        }
                    }
                }
            }
        }

        child.detach_stderr_sink();
        if eof_hit {
            self.drop_child().await;
        }

        if cancelled {
            ctrl.emit(AgentEvent::TurnCancelled { turn_id });
        } else if let Some(err_msg) = turn_error {
            ctrl.emit(AgentEvent::SessionError {
                turn_id: Some(turn_id),
                message: err_msg,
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

impl AgentSessionDriver for CodexSessionDriver {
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
            if let Some(m) = model {
                self.spec.model = Some(m);
            }
            if let Some(e) = effort {
                self.spec.effort = Some(e);
            }
            if let Some(pm) = permission_mode {
                self.spec.permission_mode = Some(pm);
            }
            Ok(())
        })
    }

    fn shutdown<'a>(&'a mut self) -> BoxFuture<'a, ()> {
        Box::pin(self.drop_child())
    }
}
