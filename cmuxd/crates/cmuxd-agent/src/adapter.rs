use cmuxd_proto::{AgentKind, AgentSessionId, PermissionDecision};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::future::Future;
use std::pin::Pin;
use tokio::sync::{mpsc, watch};

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// MCP server definition passed through to Claude Code / Codex / ACP agents.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct McpServerSpec {
    pub name: String,
    #[serde(default)]
    pub command: Option<String>,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub env: Vec<(String, String)>,
}

/// Launch configuration for an agent session.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentStartSpec {
    pub session_id: AgentSessionId,
    pub kind: AgentKind,
    pub title: String,
    pub cwd: String,
    #[serde(default)]
    pub command: Option<String>,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: Vec<(String, String)>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub effort: Option<String>,
    #[serde(default)]
    pub permission_mode: Option<String>,
    #[serde(default)]
    pub external_session_id: Option<String>,
    #[serde(default)]
    pub workspace_id: Option<String>,
    #[serde(default)]
    pub mcp_servers: Vec<McpServerSpec>,
    #[serde(default)]
    pub sandbox_enabled: bool,
}

impl AgentStartSpec {
    pub fn minimal(
        session_id: AgentSessionId,
        kind: AgentKind,
        title: impl Into<String>,
        cwd: impl Into<String>,
    ) -> Self {
        Self {
            session_id,
            kind,
            title: title.into(),
            cwd: cwd.into(),
            command: None,
            args: Vec::new(),
            env: Vec::new(),
            model: None,
            effort: None,
            permission_mode: None,
            external_session_id: None,
            workspace_id: None,
            mcp_servers: Vec::new(),
            sandbox_enabled: false,
        }
    }
}

/// Structured agent lifecycle & streaming output event (<= 16 variants).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum AgentEvent {
    TurnStarted {
        turn_id: String,
        prompt: String,
    },
    TextDelta {
        turn_id: String,
        text: String,
    },
    ThinkingDelta {
        turn_id: String,
        text: String,
    },
    ToolCallRequested {
        turn_id: String,
        call_id: String,
        tool: String,
        input: Value,
    },
    ToolCallFinished {
        turn_id: String,
        call_id: String,
        ok: bool,
        output: Value,
    },
    PermissionRequested {
        turn_id: String,
        request_id: String,
        tool: String,
        summary: String,
    },
    PermissionResolved {
        turn_id: String,
        request_id: String,
        decision: PermissionDecision,
    },
    UsageUpdated {
        turn_id: String,
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cost_usd: Option<f64>,
    },
    StderrLine {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn_id: Option<String>,
        text: String,
    },
    SessionMetaUpdated {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        external_session_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mode: Option<String>,
    },
    TurnCompleted {
        turn_id: String,
        summary: String,
    },
    TurnCancelled {
        turn_id: String,
    },
    SessionError {
        turn_id: Option<String>,
        message: String,
    },
}

/// Sequenced transcript entry stored per session for replay-after-seq streaming.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TranscriptEntry {
    pub seq: u64,
    pub ts_ms: u64,
    pub session_id: AgentSessionId,
    pub event: AgentEvent,
}

/// Runtime control channels supplied to an `AgentAdapter` during a turn.
pub struct TurnControl {
    pub events: mpsc::UnboundedSender<AgentEvent>,
    pub cancel: watch::Receiver<bool>,
    pub permissions: mpsc::UnboundedReceiver<(String, PermissionDecision)>,
}

impl TurnControl {
    pub fn emit(&self, event: AgentEvent) {
        let _ = self.events.send(event);
    }

    pub fn is_cancelled(&self) -> bool {
        *self.cancel.borrow()
    }

    /// Block until a matching permission decision arrives or the turn is cancelled.
    pub async fn wait_permission(&mut self, request_id: &str) -> Option<PermissionDecision> {
        loop {
            tokio::select! {
                _ = self.cancel.changed() => {
                    if *self.cancel.borrow() {
                        return None;
                    }
                }
                msg = self.permissions.recv() => {
                    match msg {
                        Some((id, decision)) if id == request_id => return Some(decision),
                        Some(_) => continue,
                        None => return None,
                    }
                }
            }
        }
    }
}

/// Persistent per-session driver kept alive across turns (Claude Code, Codex app-server, ACP stdio).
pub trait AgentSessionDriver: Send {
    fn run_turn<'a>(
        &'a mut self,
        turn_id: String,
        prompt: String,
        ctrl: TurnControl,
    ) -> BoxFuture<'a, Result<(), String>>;

    fn update_config<'a>(
        &'a mut self,
        _model: Option<String>,
        _effort: Option<String>,
        _permission_mode: Option<String>,
    ) -> BoxFuture<'a, Result<(), String>> {
        Box::pin(async { Ok(()) })
    }

    fn shutdown<'a>(&'a mut self) -> BoxFuture<'a, ()> {
        Box::pin(async {})
    }
}

/// Unified adapter trait implemented by ACP stdio, Claude Code, Codex, and Mock drivers.
pub trait AgentAdapter: Send + Sync {
    fn kind(&self) -> AgentKind;

    /// Construct a persistent multi-turn session driver for `spec`.
    fn create_session(&self, spec: AgentStartSpec) -> Box<dyn AgentSessionDriver>;

    /// One-shot convenience wrapper used by simple adapters/tests.
    fn run_turn(
        &self,
        spec: AgentStartSpec,
        turn_id: String,
        prompt: String,
        ctrl: TurnControl,
    ) -> BoxFuture<'static, Result<(), String>> {
        let mut driver = self.create_session(spec);
        Box::pin(async move {
            let res = driver.run_turn(turn_id, prompt, ctrl).await;
            driver.shutdown().await;
            res
        })
    }
}
