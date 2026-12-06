use cmuxd_proto::{AgentKind, AgentSessionId, PermissionDecision};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::future::Future;
use std::pin::Pin;
use tokio::sync::{mpsc, watch};

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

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
}

/// Structured agent lifecycle & streaming output event.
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

/// Unified adapter trait implemented by ACP stdio, Claude Code, Codex, and Mock drivers.
pub trait AgentAdapter: Send + Sync {
    fn kind(&self) -> AgentKind;
    fn run_turn(
        &self,
        spec: AgentStartSpec,
        turn_id: String,
        prompt: String,
        ctrl: TurnControl,
    ) -> BoxFuture<'static, Result<(), String>>;
}
