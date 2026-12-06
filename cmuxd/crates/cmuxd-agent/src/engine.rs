use crate::acp::AcpStdioAdapter;
use crate::adapter::{AgentAdapter, AgentStartSpec, TranscriptEntry};
use crate::claude::ClaudeCodeAdapter;
use crate::codex::CodexAdapter;
use crate::mock::MockAgentAdapter;
use crate::store::{AgentSessionRecord, AgentStore, ChatSearchHit};
use crate::worker::{
    QueuedTurn, SessionRuntime, WorkerMsg, lock_unpoison, now_ms, session_worker_loop,
    snapshot_status,
};
use cmuxd_proto::{AgentKind, AgentSessionId, PermissionDecision};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::{broadcast, mpsc};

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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub external_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    #[serde(default)]
    pub archived: bool,
    pub phase: SessionPhase,
    pub active_turn_id: Option<String>,
    pub pending_permission_id: Option<String>,
    pub queued_turns: usize,
    pub transcript_head_seq: u64,
    #[serde(default)]
    pub total_cost_usd: f64,
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    #[serde(default)]
    pub last_preview: String,
    #[serde(default)]
    pub created_at_ms: u64,
    #[serde(default)]
    pub updated_at_ms: u64,
}

struct SessionHandle {
    state: Arc<Mutex<SessionRuntime>>,
    queue_tx: mpsc::UnboundedSender<WorkerMsg>,
}

/// Unified agent session orchestrator managing turns, permissions, interrupts, durable storage & transcripts.
pub struct AgentEngine {
    adapters: HashMap<AgentKind, Arc<dyn AgentAdapter>>,
    sessions: Mutex<BTreeMap<AgentSessionId, SessionHandle>>,
    store: Arc<Mutex<AgentStore>>,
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
        Self::from_store(AgentStore::in_memory(), BTreeMap::new())
    }

    /// Open `AgentEngine` backed by crash-safe durable storage under `state_dir`.
    pub fn open(state_dir: Option<&Path>) -> std::io::Result<Self> {
        let Some(dir) = state_dir else {
            return Ok(Self::new());
        };
        let (store, transcripts) = AgentStore::open(dir)?;
        Ok(Self::from_store(store, transcripts))
    }

    fn from_store(
        store: AgentStore,
        mut transcripts: BTreeMap<AgentSessionId, Vec<TranscriptEntry>>,
    ) -> Self {
        let mut adapters: HashMap<AgentKind, Arc<dyn AgentAdapter>> = HashMap::new();
        adapters.insert(AgentKind::AcpStdio, Arc::new(AcpStdioAdapter));
        adapters.insert(AgentKind::ClaudeCode, Arc::new(ClaudeCodeAdapter));
        adapters.insert(AgentKind::Codex, Arc::new(CodexAdapter));
        adapters.insert(AgentKind::Mock, Arc::new(MockAgentAdapter));
        let (broadcast, _) = broadcast::channel(1024);

        let max_counter = store
            .sessions()
            .keys()
            .filter_map(|id| id.as_str().rsplit('-').next()?.parse::<u64>().ok())
            .max()
            .unwrap_or(0);
        let initial_records: Vec<AgentSessionRecord> = store.sessions().values().cloned().collect();
        let shared_store = Arc::new(Mutex::new(store));

        let engine = Self {
            adapters,
            sessions: Mutex::new(BTreeMap::new()),
            store: shared_store,
            next_session: AtomicU64::new(max_counter + 1),
            next_turn: AtomicU64::new(1),
            broadcast,
        };

        for rec in initial_records {
            let entries = transcripts.remove(&rec.session_id).unwrap_or_default();
            engine.hydrate_session(rec, entries);
        }
        engine
    }

    fn hydrate_session(&self, rec: AgentSessionRecord, entries: Vec<TranscriptEntry>) {
        let Some(adapter) = self.adapters.get(&rec.kind).cloned() else {
            return;
        };
        let next_seq = entries
            .last()
            .map(|e| e.seq)
            .unwrap_or(rec.transcript_head_seq);
        let spec = rec.to_start_spec();
        let sid = rec.session_id.clone();
        let state = Arc::new(Mutex::new(SessionRuntime {
            spec,
            record: rec,
            phase: SessionPhase::Idle,
            active_turn_id: None,
            pending_permission_id: None,
            queued_turns: 0,
            transcript: entries,
            next_seq,
            cancel_tx: None,
            perm_tx: None,
        }));
        let (queue_tx, queue_rx) = mpsc::unbounded_channel();
        if tokio::runtime::Handle::try_current().is_ok() {
            tokio::spawn(session_worker_loop(
                Arc::clone(&state),
                Arc::clone(&self.store),
                adapter,
                queue_rx,
                self.broadcast.clone(),
            ));
        } else {
            let st = Arc::clone(&state);
            let store = Arc::clone(&self.store);
            let bcast = self.broadcast.clone();
            std::thread::spawn(move || {
                if let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                {
                    rt.block_on(session_worker_loop(st, store, adapter, queue_rx, bcast));
                }
            });
        }
        lock_unpoison(&self.sessions).insert(sid, SessionHandle { state, queue_tx });
    }

    pub fn register_adapter(&mut self, adapter: Arc<dyn AgentAdapter>) {
        self.adapters.insert(adapter.kind(), adapter);
    }

    pub fn subscribe(&self) -> broadcast::Receiver<TranscriptEntry> {
        self.broadcast.subscribe()
    }

    /// Create and durably register a new agent session with its dedicated FIFO turn worker.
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

        let now = now_ms();
        let record = AgentSessionRecord::from_spec(&spec, now);
        let _ = lock_unpoison(&self.store).upsert_session(record.clone());

        let state = Arc::new(Mutex::new(SessionRuntime {
            spec: spec.clone(),
            record,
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
            Arc::clone(&self.store),
            adapter,
            queue_rx,
            self.broadcast.clone(),
        ));

        let status = snapshot_status(&lock_unpoison(&state));
        lock_unpoison(&self.sessions).insert(spec.session_id, SessionHandle { state, queue_tx });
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
        lock_unpoison(&state).queued_turns += 1;
        queue_tx
            .send(WorkerMsg::Turn(QueuedTurn {
                turn_id: turn_id.clone(),
                prompt,
            }))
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
        let perm_tx = lock_unpoison(&state)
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
        let guard = lock_unpoison(&state);
        if let Some(tx) = &guard.cancel_tx {
            let _ = tx.send(true);
            return Ok(true);
        }
        Ok(false)
    }

    /// Rename a session and durably persist the updated title.
    pub fn rename_session(
        &self,
        session_id: &AgentSessionId,
        title: String,
    ) -> Result<AgentSessionStatus, String> {
        let (state, _) = self.session_handle(session_id)?;
        let (status, rec) = {
            let mut rt = lock_unpoison(&state);
            rt.spec.title = title.clone();
            rt.record.title = title;
            rt.record.updated_at_ms = now_ms();
            (snapshot_status(&rt), rt.record.clone())
        };
        let _ = lock_unpoison(&self.store).upsert_session(rec);
        Ok(status)
    }

    /// Update model, effort, or permission mode on a session and durably persist it.
    pub fn update_config(
        &self,
        session_id: &AgentSessionId,
        model: Option<String>,
        effort: Option<String>,
        permission_mode: Option<String>,
    ) -> Result<AgentSessionStatus, String> {
        let (state, queue_tx) = self.session_handle(session_id)?;
        let (status, rec) = {
            let mut rt = lock_unpoison(&state);
            if let Some(ref m) = model {
                rt.spec.model = Some(m.clone());
                rt.record.model = Some(m.clone());
            }
            if let Some(ref e) = effort {
                rt.spec.effort = Some(e.clone());
                rt.record.effort = Some(e.clone());
            }
            if let Some(ref pm) = permission_mode {
                rt.spec.permission_mode = Some(pm.clone());
                rt.record.permission_mode = Some(pm.clone());
            }
            rt.record.updated_at_ms = now_ms();
            (snapshot_status(&rt), rt.record.clone())
        };
        let _ = lock_unpoison(&self.store).upsert_session(rec);
        let _ = queue_tx.send(WorkerMsg::UpdateConfig {
            model,
            effort,
            permission_mode,
        });
        Ok(status)
    }

    /// Archive or unarchive a session durably.
    pub fn set_archived(
        &self,
        session_id: &AgentSessionId,
        archived: bool,
    ) -> Result<AgentSessionStatus, String> {
        let (state, _) = self.session_handle(session_id)?;
        let (status, rec) = {
            let mut rt = lock_unpoison(&state);
            rt.record.archived = archived;
            rt.record.updated_at_ms = now_ms();
            (snapshot_status(&rt), rt.record.clone())
        };
        let _ = lock_unpoison(&self.store).upsert_session(rec);
        Ok(status)
    }

    /// Terminate and remove a session (optionally purging durable history).
    pub fn delete_session(&self, session_id: &AgentSessionId, purge: bool) -> Result<bool, String> {
        let removed = lock_unpoison(&self.sessions).remove(session_id);
        let Some(handle) = removed else {
            return Ok(false);
        };
        if let Some(tx) = &lock_unpoison(&handle.state).cancel_tx {
            let _ = tx.send(true);
        }
        let _ = handle.queue_tx.send(WorkerMsg::Shutdown);
        if purge {
            let _ = lock_unpoison(&self.store).delete_session(session_id);
        }
        Ok(true)
    }

    /// Gracefully shut down all running persistent agent drivers (called on daemon exit).
    pub fn shutdown_all(&self) {
        let handles: Vec<SessionHandle> = lock_unpoison(&self.sessions)
            .values()
            .map(|h| SessionHandle {
                state: Arc::clone(&h.state),
                queue_tx: h.queue_tx.clone(),
            })
            .collect();
        for h in handles {
            if let Some(tx) = &lock_unpoison(&h.state).cancel_tx {
                let _ = tx.send(true);
            }
            let _ = h.queue_tx.send(WorkerMsg::Shutdown);
        }
    }

    pub fn status(&self, session_id: &AgentSessionId) -> Result<AgentSessionStatus, String> {
        let (state, _) = self.session_handle(session_id)?;
        let guard = lock_unpoison(&state);
        Ok(snapshot_status(&guard))
    }

    pub fn list_sessions(&self) -> Vec<AgentSessionStatus> {
        let map = lock_unpoison(&self.sessions);
        let mut out: Vec<AgentSessionStatus> = map
            .values()
            .map(|h| snapshot_status(&lock_unpoison(&h.state)))
            .collect();
        out.sort_by_key(|b| std::cmp::Reverse(b.updated_at_ms));
        out
    }

    /// Full-text search over all persisted chat titles, cwds, and transcript contents.
    pub fn search_sessions(&self, query: &str, limit: usize) -> Vec<ChatSearchHit> {
        lock_unpoison(&self.store).search(query, limit)
    }

    /// Compact durable metadata snapshot cleanly (called on graceful shutdown).
    pub fn compact_store(&self) -> std::io::Result<()> {
        lock_unpoison(&self.store).compact()
    }

    /// Return structured transcript entries with `seq > after_seq`.
    pub fn transcript_after(
        &self,
        session_id: &AgentSessionId,
        after_seq: u64,
    ) -> Result<Vec<TranscriptEntry>, String> {
        let (state, _) = self.session_handle(session_id)?;
        let guard = lock_unpoison(&state);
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
    ) -> Result<(Arc<Mutex<SessionRuntime>>, mpsc::UnboundedSender<WorkerMsg>), String> {
        let map = lock_unpoison(&self.sessions);
        let h = map
            .get(session_id)
            .ok_or_else(|| format!("agent session {session_id} not found"))?;
        Ok((Arc::clone(&h.state), h.queue_tx.clone()))
    }
}
