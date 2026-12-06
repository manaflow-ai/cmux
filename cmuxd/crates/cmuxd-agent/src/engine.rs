use crate::acp::AcpStdioAdapter;
use crate::adapter::{AgentAdapter, AgentEvent, AgentStartSpec, TranscriptEntry, TurnControl};
use crate::claude::ClaudeCodeAdapter;
use crate::codex::CodexAdapter;
use crate::mock::MockAgentAdapter;
use cmuxd_proto::{AgentKind, AgentSessionId, PermissionDecision};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::sync::{broadcast, mpsc, watch};

/// High-level lifecycle phase of an agent session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionPhase {
    Idle,
    Running,
    AwaitingPermission,
    Cancelled,
    Errored,
}

/// Public snapshot of an agent session's status.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSessionStatus {
    pub session_id: AgentSessionId,
    pub kind: AgentKind,
    pub title: String,
    pub cwd: String,
    pub phase: SessionPhase,
    pub active_turn_id: Option<String>,
    pub pending_permission_id: Option<String>,
    pub queued_turns: usize,
    pub transcript_head_seq: u64,
}

struct QueuedTurn {
    turn_id: String,
    prompt: String,
}

struct SessionRuntime {
    spec: AgentStartSpec,
    phase: SessionPhase,
    active_turn_id: Option<String>,
    pending_permission_id: Option<String>,
    queued_turns: usize,
    transcript: Vec<TranscriptEntry>,
    next_seq: u64,
    cancel_tx: Option<watch::Sender<bool>>,
    perm_tx: Option<mpsc::UnboundedSender<(String, PermissionDecision)>>,
}

struct SessionHandle {
    state: Arc<Mutex<SessionRuntime>>,
    queue_tx: mpsc::UnboundedSender<QueuedTurn>,
}

/// Unified agent session orchestrator managing turns, permissions, interrupts, and transcripts.
pub struct AgentEngine {
    adapters: HashMap<AgentKind, Arc<dyn AgentAdapter>>,
    sessions: Mutex<BTreeMap<AgentSessionId, SessionHandle>>,
    next_session: AtomicU64,
    next_turn: AtomicU64,
    broadcast: broadcast::Sender<TranscriptEntry>,
}

impl Default for AgentEngine {
    fn default() -> Self {
        Self::new()
    }
}

impl AgentEngine {
    pub fn new() -> Self {
        let mut adapters: HashMap<AgentKind, Arc<dyn AgentAdapter>> = HashMap::new();
        adapters.insert(AgentKind::AcpStdio, Arc::new(AcpStdioAdapter));
        adapters.insert(AgentKind::ClaudeCode, Arc::new(ClaudeCodeAdapter));
        adapters.insert(AgentKind::Codex, Arc::new(CodexAdapter));
        adapters.insert(AgentKind::Mock, Arc::new(MockAgentAdapter));
        let (broadcast, _) = broadcast::channel(512);
        Self {
            adapters,
            sessions: Mutex::new(BTreeMap::new()),
            next_session: AtomicU64::new(1),
            next_turn: AtomicU64::new(1),
            broadcast,
        }
    }

    pub fn register_adapter(&mut self, adapter: Arc<dyn AgentAdapter>) {
        self.adapters.insert(adapter.kind(), adapter);
    }

    pub fn subscribe(&self) -> broadcast::Receiver<TranscriptEntry> {
        self.broadcast.subscribe()
    }

    /// Create and register a new agent session with its dedicated FIFO turn worker.
    pub fn start_session(&self, mut spec: AgentStartSpec) -> Result<AgentSessionStatus, String> {
        let adapter = self
            .adapters
            .get(&spec.kind)
            .cloned()
            .ok_or_else(|| format!("no adapter registered for {:?}", spec.kind))?;

        if spec.session_id.as_str().is_empty() {
            let n = self.next_session.fetch_add(1, Ordering::Relaxed);
            spec.session_id = AgentSessionId::from_counter(n);
        }

        let state = Arc::new(Mutex::new(SessionRuntime {
            spec: spec.clone(),
            phase: SessionPhase::Idle,
            active_turn_id: None,
            pending_permission_id: None,
            queued_turns: 0,
            transcript: Vec::new(),
            next_seq: 0,
            cancel_tx: None,
            perm_tx: None,
        }));

        let (queue_tx, queue_rx) = mpsc::unbounded_channel();
        tokio::spawn(session_worker_loop(
            Arc::clone(&state),
            adapter,
            queue_rx,
            self.broadcast.clone(),
        ));

        let status = snapshot_status(&state.lock().unwrap());
        self.sessions
            .lock()
            .unwrap()
            .insert(spec.session_id, SessionHandle { state, queue_tx });
        Ok(status)
    }

    /// Queue a prompt turn onto an existing session and return its assigned `turn_id`.
    pub fn send_prompt(
        &self,
        session_id: &AgentSessionId,
        prompt: String,
    ) -> Result<String, String> {
        let (state, queue_tx) = self.session_handle(session_id)?;
        let turn_id = format!("turn-{}", self.next_turn.fetch_add(1, Ordering::Relaxed));
        state.lock().unwrap().queued_turns += 1;
        queue_tx
            .send(QueuedTurn {
                turn_id: turn_id.clone(),
                prompt,
            })
            .map_err(|_| format!("session {session_id} worker closed"))?;
        Ok(turn_id)
    }

    /// Approve or deny a pending tool permission request on a session.
    pub fn resolve_permission(
        &self,
        session_id: &AgentSessionId,
        request_id: String,
        decision: PermissionDecision,
    ) -> Result<(), String> {
        let (state, _) = self.session_handle(session_id)?;
        let perm_tx = state
            .lock()
            .unwrap()
            .perm_tx
            .clone()
            .ok_or_else(|| format!("session {session_id} has no active turn"))?;
        perm_tx
            .send((request_id, decision))
            .map_err(|_| "permission channel closed".to_string())
    }

    /// Gracefully interrupt the active turn on a session.
    pub fn cancel_turn(&self, session_id: &AgentSessionId) -> Result<bool, String> {
        let (state, _) = self.session_handle(session_id)?;
        let guard = state.lock().unwrap();
        if let Some(tx) = &guard.cancel_tx {
            let _ = tx.send(true);
            return Ok(true);
        }
        Ok(false)
    }

    pub fn status(&self, session_id: &AgentSessionId) -> Result<AgentSessionStatus, String> {
        let (state, _) = self.session_handle(session_id)?;
        let guard = state.lock().unwrap();
        Ok(snapshot_status(&guard))
    }

    pub fn list_sessions(&self) -> Vec<AgentSessionStatus> {
        let map = self.sessions.lock().unwrap();
        map.values()
            .map(|h| snapshot_status(&h.state.lock().unwrap()))
            .collect()
    }

    /// Return structured transcript entries with `seq > after_seq`.
    pub fn transcript_after(
        &self,
        session_id: &AgentSessionId,
        after_seq: u64,
    ) -> Result<Vec<TranscriptEntry>, String> {
        let (state, _) = self.session_handle(session_id)?;
        let guard = state.lock().unwrap();
        Ok(guard
            .transcript
            .iter()
            .filter(|e| e.seq > after_seq)
            .cloned()
            .collect())
    }

    fn session_handle(
        &self,
        session_id: &AgentSessionId,
    ) -> Result<
        (
            Arc<Mutex<SessionRuntime>>,
            mpsc::UnboundedSender<QueuedTurn>,
        ),
        String,
    > {
        let map = self.sessions.lock().unwrap();
        let h = map
            .get(session_id)
            .ok_or_else(|| format!("agent session {session_id} not found"))?;
        Ok((Arc::clone(&h.state), h.queue_tx.clone()))
    }
}

fn snapshot_status(rt: &SessionRuntime) -> AgentSessionStatus {
    AgentSessionStatus {
        session_id: rt.spec.session_id.clone(),
        kind: rt.spec.kind,
        title: rt.spec.title.clone(),
        cwd: rt.spec.cwd.clone(),
        phase: rt.phase.clone(),
        active_turn_id: rt.active_turn_id.clone(),
        pending_permission_id: rt.pending_permission_id.clone(),
        queued_turns: rt.queued_turns,
        transcript_head_seq: rt.next_seq,
    }
}

fn record_event(
    state: &Arc<Mutex<SessionRuntime>>,
    broadcast: &broadcast::Sender<TranscriptEntry>,
    event: AgentEvent,
) {
    let entry = {
        let mut rt = state.lock().unwrap();
        match &event {
            AgentEvent::PermissionRequested { request_id, .. } => {
                rt.phase = SessionPhase::AwaitingPermission;
                rt.pending_permission_id = Some(request_id.clone());
            }
            AgentEvent::PermissionResolved { .. } => {
                rt.phase = SessionPhase::Running;
                rt.pending_permission_id = None;
            }
            AgentEvent::TurnCancelled { .. } => {
                rt.phase = SessionPhase::Cancelled;
                rt.pending_permission_id = None;
            }
            AgentEvent::SessionError { .. } => {
                rt.phase = SessionPhase::Errored;
                rt.pending_permission_id = None;
            }
            _ => {}
        }
        rt.next_seq += 1;
        let entry = TranscriptEntry {
            seq: rt.next_seq,
            ts_ms: now_ms(),
            session_id: rt.spec.session_id.clone(),
            event,
        };
        rt.transcript.push(entry.clone());
        entry
    };
    let _ = broadcast.send(entry);
}

async fn session_worker_loop(
    state: Arc<Mutex<SessionRuntime>>,
    adapter: Arc<dyn AgentAdapter>,
    mut queue_rx: mpsc::UnboundedReceiver<QueuedTurn>,
    broadcast: broadcast::Sender<TranscriptEntry>,
) {
    while let Some(turn) = queue_rx.recv().await {
        let (spec, cancel_rx, perm_rx) = {
            let mut rt = state.lock().unwrap();
            let (cancel_tx, cancel_rx) = watch::channel(false);
            let (perm_tx, perm_rx) = mpsc::unbounded_channel();
            rt.queued_turns = rt.queued_turns.saturating_sub(1);
            rt.phase = SessionPhase::Running;
            rt.active_turn_id = Some(turn.turn_id.clone());
            rt.pending_permission_id = None;
            rt.cancel_tx = Some(cancel_tx);
            rt.perm_tx = Some(perm_tx);
            (rt.spec.clone(), cancel_rx, perm_rx)
        };

        record_event(
            &state,
            &broadcast,
            AgentEvent::TurnStarted {
                turn_id: turn.turn_id.clone(),
                prompt: turn.prompt.clone(),
            },
        );

        let (ev_tx, mut ev_rx) = mpsc::unbounded_channel();
        let ctrl = TurnControl {
            events: ev_tx,
            cancel: cancel_rx,
            permissions: perm_rx,
        };

        let fwd_state = Arc::clone(&state);
        let fwd_bcast = broadcast.clone();
        let fwd = tokio::spawn(async move {
            while let Some(ev) = ev_rx.recv().await {
                record_event(&fwd_state, &fwd_bcast, ev);
            }
        });

        let res = adapter
            .run_turn(spec, turn.turn_id.clone(), turn.prompt, ctrl)
            .await;
        let _ = fwd.await;

        if let Err(err) = res {
            record_event(
                &state,
                &broadcast,
                AgentEvent::SessionError {
                    turn_id: Some(turn.turn_id),
                    message: err,
                },
            );
        }

        let mut rt = state.lock().unwrap();
        rt.active_turn_id = None;
        rt.pending_permission_id = None;
        rt.cancel_tx = None;
        rt.perm_tx = None;
        if rt.phase == SessionPhase::Running {
            rt.phase = SessionPhase::Idle;
        }
    }
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}
