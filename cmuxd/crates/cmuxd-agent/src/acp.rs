//! Persistent multi-turn ACP stdio JSON-RPC 2.0 session driver with sequential handshake,
//! real agent `sessionId` capture, permission round-trips, and client `fs/*` callbacks.

use crate::acp_proto::{AcpStep, handle_acp_message};
use crate::adapter::{
    AgentAdapter, AgentEvent, AgentSessionDriver, AgentStartSpec, BoxFuture, TurnControl,
};
use crate::sandbox::ManagedAgentChild;
use cmuxd_proto::AgentKind;
use serde_json::{Value, json};
use std::time::Duration;

/// Persistent ACP stdio JSON-RPC 2.0 adapter (`initialize` -> `session/new|load` -> `session/prompt`).
#[derive(Debug, Default)]
pub struct AcpStdioAdapter;

impl AgentAdapter for AcpStdioAdapter {
    fn kind(&self) -> AgentKind {
        AgentKind::AcpStdio
    }

    fn create_session(&self, spec: AgentStartSpec) -> Box<dyn AgentSessionDriver> {
        Box::new(AcpSessionDriver {
            spec,
            child: None,
            agent_session_id: None,
            next_rpc_id: 1,
        })
    }
}

struct AcpSessionDriver {
    spec: AgentStartSpec,
    child: Option<ManagedAgentChild>,
    agent_session_id: Option<String>,
    next_rpc_id: u64,
}

impl AcpSessionDriver {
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
                return Err(format!("timed out waiting for ACP `{method}` response"));
            }
            let line = tokio::time::timeout(remaining, child.stdout_lines.next_line())
                .await
                .map_err(|_| format!("timed out waiting for ACP `{method}` response"))?
                .map_err(|e| format!("ACP stdout read failed: {e}"))?;
            let Some(line) = line else {
                return Err(format!("ACP agent exited during `{method}`"));
            };
            let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            if msg.get("id").and_then(Value::as_u64) == Some(id) && msg.get("method").is_none() {
                if let Some(err) = msg.get("error") {
                    let message = err
                        .get("message")
                        .and_then(Value::as_str)
                        .unwrap_or("ACP JSON-RPC error");
                    return Err(format!("ACP `{method}` error: {message}"));
                }
                return Ok(msg.get("result").cloned().unwrap_or(Value::Null));
            }
        }
    }

    async fn ensure_ready(&mut self, ctrl: &TurnControl) -> Result<(), String> {
        if self.child.is_some() && self.agent_session_id.is_some() {
            return Ok(());
        }

        let program = self
            .spec
            .command
            .clone()
            .unwrap_or_else(|| "acp-agent".to_string());
        let mut child = ManagedAgentChild::spawn(
            program,
            self.spec.args.clone(),
            &self.spec.cwd,
            &self.spec.env,
            self.spec.sandbox_enabled,
            Vec::new(),
        )?;

        // 1. Sequential `initialize` handshake
        let init_id = self.alloc_id();
        let init_res = Self::call_rpc(
            &mut child,
            init_id,
            "initialize",
            json!({
                "protocolVersion": 1,
                "clientInfo": { "name": "cmuxd", "version": "0.2.0" },
                "clientCapabilities": {
                    "fs": { "readTextFile": true, "writeTextFile": true },
                    "terminal": false,
                },
            }),
        )
        .await?;

        let supports_load = init_res
            .pointer("/agentCapabilities/loadSession")
            .and_then(Value::as_bool)
            .unwrap_or(false);

        let mcp_servers: Vec<Value> = self
            .spec
            .mcp_servers
            .iter()
            .map(|s| {
                json!({
                    "name": s.name,
                    "command": s.command,
                    "args": s.args,
                    "url": s.url,
                })
            })
            .collect();

        // 2. `session/load` if resuming and supported, else `session/new` capturing real `sessionId`
        let existing_sid = self
            .agent_session_id
            .clone()
            .or_else(|| self.spec.external_session_id.clone());

        let resolved_sid = if supports_load && let Some(ref sid) = existing_sid {
            let load_id = self.alloc_id();
            match Self::call_rpc(
                &mut child,
                load_id,
                "session/load",
                json!({ "sessionId": sid, "cwd": self.spec.cwd, "mcpServers": mcp_servers }),
            )
            .await
            {
                Ok(_) => sid.clone(),
                Err(_) => {
                    let new_id = self.alloc_id();
                    Self::create_new_session(&mut child, new_id, &self.spec.cwd, &mcp_servers)
                        .await?
                }
            }
        } else {
            let new_id = self.alloc_id();
            Self::create_new_session(&mut child, new_id, &self.spec.cwd, &mcp_servers).await?
        };

        self.agent_session_id = Some(resolved_sid.clone());
        self.spec.external_session_id = Some(resolved_sid.clone());
        ctrl.emit(AgentEvent::SessionMetaUpdated {
            external_session_id: Some(resolved_sid),
            model: self.spec.model.clone(),
            mode: self.spec.permission_mode.clone(),
        });
        self.child = Some(child);
        Ok(())
    }

    async fn create_new_session(
        child: &mut ManagedAgentChild,
        id: u64,
        cwd: &str,
        mcp_servers: &[Value],
    ) -> Result<String, String> {
        let res = Self::call_rpc(
            child,
            id,
            "session/new",
            json!({ "cwd": cwd, "mcpServers": mcp_servers }),
        )
        .await?;
        res.get("sessionId")
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .ok_or_else(|| "ACP session/new returned no sessionId".to_string())
    }

    async fn run_turn_inner(
        &mut self,
        turn_id: String,
        prompt: String,
        mut ctrl: TurnControl,
    ) -> Result<(), String> {
        self.ensure_ready(&ctrl).await?;
        let agent_sid = self
            .agent_session_id
            .clone()
            .ok_or_else(|| "missing ACP sessionId".to_string())?;
        let prompt_rpc_id = self.alloc_id();

        let child = self
            .child
            .as_mut()
            .ok_or_else(|| "ACP child missing".to_string())?;
        child.attach_stderr_sink(&turn_id, ctrl.events.clone());

        child
            .write_json_line(&json!({
                "jsonrpc": "2.0",
                "id": prompt_rpc_id,
                "method": "session/prompt",
                "params": {
                    "sessionId": agent_sid,
                    "prompt": [{ "type": "text", "text": prompt }],
                },
            }))
            .await?;

        let mut cancelled = false;
        let mut eof_hit = false;
        let mut last_text = String::new();
        let mut turn_error: Option<String> = None;

        loop {
            tokio::select! {
                _ = ctrl.cancel.changed() => {
                    if *ctrl.cancel.borrow() {
                        cancelled = true;
                        let _ = child.write_json_line(&json!({
                            "jsonrpc": "2.0",
                            "method": "session/cancel",
                            "params": { "sessionId": agent_sid },
                        })).await;
                        let grace = tokio::time::timeout(Duration::from_secs(2), async {
                            while let Ok(Some(line)) = child.stdout_lines.next_line().await {
                                if let Ok(msg) = serde_json::from_str::<Value>(&line)
                                    && msg.get("id").and_then(Value::as_u64) == Some(prompt_rpc_id)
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
                            match handle_acp_message(
                                &msg,
                                prompt_rpc_id,
                                &turn_id,
                                &self.spec.cwd,
                                child,
                                &mut ctrl,
                                &mut last_text,
                            ).await? {
                                AcpStep::Continue => {}
                                AcpStep::Done(err) => {
                                    turn_error = err;
                                    break;
                                }
                                AcpStep::Cancelled => {
                                    cancelled = true;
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
                            return Err(format!("ACP stdout read failed: {e}"));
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
        } else if let Some(err) = turn_error {
            ctrl.emit(AgentEvent::SessionError {
                turn_id: Some(turn_id),
                message: err,
            });
        } else {
            let summary = if last_text.is_empty() {
                "acp turn complete".to_string()
            } else {
                last_text
            };
            ctrl.emit(AgentEvent::TurnCompleted { turn_id, summary });
        }
        Ok(())
    }

    async fn drop_child(&mut self) {
        if let Some(c) = self.child.take() {
            c.shutdown().await;
        }
    }
}

impl AgentSessionDriver for AcpSessionDriver {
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
            if let Some(ref pm) = permission_mode {
                self.spec.permission_mode = Some(pm.clone());
                if let (Some(child), Some(sid)) =
                    (self.child.as_mut(), self.agent_session_id.clone())
                {
                    let id = self.next_rpc_id;
                    self.next_rpc_id += 1;
                    let _ = child
                        .write_json_line(&json!({
                            "jsonrpc": "2.0",
                            "id": id,
                            "method": "session/set_mode",
                            "params": { "sessionId": sid, "modeId": pm },
                        }))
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
