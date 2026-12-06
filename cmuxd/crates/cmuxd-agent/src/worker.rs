use crate::adapter::{
    AgentAdapter, AgentEvent, AgentSessionDriver, AgentStartSpec, TranscriptEntry, TurnControl,
};
use crate::engine::{AgentSessionStatus, SessionPhase};
use crate::store::{AgentSessionRecord, AgentStore};
use cmuxd_proto::PermissionDecision;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::sync::{broadcast, mpsc, watch};

pub(crate) enum WorkerMsg {
    Turn(QueuedTurn),
    UpdateConfig {
        model: Option<String>,
        effort: Option<String>,
        permission_mode: Option<String>,
    },
    Shutdown,
}

pub(crate) struct QueuedTurn {
    pub turn_id: String,
    pub prompt: String,
}

pub(crate) struct SessionRuntime {
    pub spec: AgentStartSpec,
    pub record: AgentSessionRecord,
    pub phase: SessionPhase,
    pub active_turn_id: Option<String>,
    pub pending_permission_id: Option<String>,
    pub queued_turns: usize,
    pub transcript: Vec<TranscriptEntry>,
    pub next_seq: u64,
    pub cancel_tx: Option<watch::Sender<bool>>,
    pub perm_tx: Option<mpsc::UnboundedSender<(String, PermissionDecision)>>,
}

pub(crate) fn lock_unpoison<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

pub(crate) fn snapshot_status(rt: &SessionRuntime) -> AgentSessionStatus {
    AgentSessionStatus {
        session_id: rt.spec.session_id.clone(),
        kind: rt.spec.kind,
        title: rt.record.title.clone(),
        cwd: rt.record.cwd.clone(),
        model: rt.record.model.clone(),
        effort: rt.record.effort.clone(),
        permission_mode: rt.record.permission_mode.clone(),
        external_session_id: rt.record.external_session_id.clone(),
        workspace_id: rt.record.workspace_id.clone(),
        archived: rt.record.archived,
        phase: rt.phase.clone(),
        active_turn_id: rt.active_turn_id.clone(),
        pending_permission_id: rt.pending_permission_id.clone(),
        queued_turns: rt.queued_turns,
        transcript_head_seq: rt.next_seq,
        total_cost_usd: rt.record.total_cost_usd,
        input_tokens: rt.record.input_tokens,
        output_tokens: rt.record.output_tokens,
        last_preview: rt.record.last_preview.clone(),
        created_at_ms: rt.record.created_at_ms,
        updated_at_ms: rt.record.updated_at_ms,
    }
}

pub(crate) fn record_event(
    state: &Arc<Mutex<SessionRuntime>>,
    store: &Arc<Mutex<AgentStore>>,
    broadcast: &broadcast::Sender<TranscriptEntry>,
    event: AgentEvent,
) {
    let (entry, updated_record) = {
        let mut rt = lock_unpoison(state);
        let now = now_ms();
        let meta_dirty = apply_event_metadata(&mut rt, &event);
        rt.next_seq += 1;
        rt.record.transcript_head_seq = rt.next_seq;
        rt.record.updated_at_ms = now;
        let entry = TranscriptEntry {
            seq: rt.next_seq,
            ts_ms: now,
            session_id: rt.spec.session_id.clone(),
            event,
        };
        rt.transcript.push(entry.clone());
        let rec = if meta_dirty {
            Some(rt.record.clone())
        } else {
            None
        };
        (entry, rec)
    };
    {
        let mut st = lock_unpoison(store);
        let _ = st.append_transcript(&entry);
        if let Some(rec) = updated_record {
            let _ = st.upsert_session(rec);
        }
    }
    let _ = broadcast.send(entry);
}

fn apply_event_metadata(rt: &mut SessionRuntime, event: &AgentEvent) -> bool {
    match event {
        AgentEvent::PermissionRequested { request_id, .. } => {
            rt.phase = SessionPhase::AwaitingPermission;
            rt.pending_permission_id = Some(request_id.clone());
            false
        }
        AgentEvent::PermissionResolved { .. } => {
            rt.phase = SessionPhase::Running;
            rt.pending_permission_id = None;
            false
        }
        AgentEvent::TurnCancelled { .. } => {
            rt.phase = SessionPhase::Cancelled;
            rt.pending_permission_id = None;
            true
        }
        AgentEvent::SessionError { .. } => {
            rt.phase = SessionPhase::Errored;
            rt.pending_permission_id = None;
            true
        }
        AgentEvent::TurnStarted { prompt, .. } => {
            rt.record.last_preview = truncate_preview(prompt);
            true
        }
        AgentEvent::TurnCompleted { summary, .. } => {
            if !summary.is_empty() {
                rt.record.last_preview = truncate_preview(summary);
            }
            true
        }
        AgentEvent::UsageUpdated {
            input_tokens,
            output_tokens,
            cost_usd,
            ..
        } => {
            rt.record.input_tokens += *input_tokens;
            rt.record.output_tokens += *output_tokens;
            if let Some(c) = cost_usd {
                rt.record.total_cost_usd += *c;
            }
            true
        }
        AgentEvent::SessionMetaUpdated {
            external_session_id,
            model,
            mode,
        } => {
            if let Some(ext) = external_session_id {
                rt.spec.external_session_id = Some(ext.clone());
                rt.record.external_session_id = Some(ext.clone());
            }
            if let Some(m) = model {
                rt.spec.model = Some(m.clone());
                rt.record.model = Some(m.clone());
            }
            if let Some(pm) = mode {
                rt.spec.permission_mode = Some(pm.clone());
                rt.record.permission_mode = Some(pm.clone());
            }
            true
        }
        _ => false,
    }
}

pub(crate) async fn session_worker_loop(
    state: Arc<Mutex<SessionRuntime>>,
    store: Arc<Mutex<AgentStore>>,
    adapter: Arc<dyn AgentAdapter>,
    mut queue_rx: mpsc::UnboundedReceiver<WorkerMsg>,
    broadcast: broadcast::Sender<TranscriptEntry>,
) {
    let mut driver: Option<Box<dyn AgentSessionDriver>> = None;

    while let Some(msg) = queue_rx.recv().await {
        match msg {
            WorkerMsg::Shutdown => {
                if let Some(mut d) = driver.take() {
                    d.shutdown().await;
                }
                break;
            }
            WorkerMsg::UpdateConfig {
                model,
                effort,
                permission_mode,
            } => {
                if let Some(d) = driver.as_mut() {
                    let _ = d.update_config(model, effort, permission_mode).await;
                }
            }
            WorkerMsg::Turn(turn) => {
                let (spec, cancel_rx, perm_rx) = {
                    let mut rt = lock_unpoison(&state);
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
                    &store,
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
                let fwd_store = Arc::clone(&store);
                let fwd_bcast = broadcast.clone();
                let fwd = tokio::spawn(async move {
                    while let Some(ev) = ev_rx.recv().await {
                        record_event(&fwd_state, &fwd_store, &fwd_bcast, ev);
                    }
                });

                let drv = driver.get_or_insert_with(|| adapter.create_session(spec));
                let res = drv.run_turn(turn.turn_id.clone(), turn.prompt, ctrl).await;
                let _ = fwd.await;

                if let Err(err) = res {
                    // Drop unhealthy driver so next turn respawns & resumes via persisted external_session_id.
                    if let Some(mut old) = driver.take() {
                        old.shutdown().await;
                    }
                    record_event(
                        &state,
                        &store,
                        &broadcast,
                        AgentEvent::SessionError {
                            turn_id: Some(turn.turn_id),
                            message: err,
                        },
                    );
                }

                let mut rt = lock_unpoison(&state);
                rt.active_turn_id = None;
                rt.pending_permission_id = None;
                rt.cancel_tx = None;
                rt.perm_tx = None;
                if rt.phase == SessionPhase::Running {
                    rt.phase = SessionPhase::Idle;
                }
            }
        }
    }

    if let Some(mut d) = driver.take() {
        d.shutdown().await;
    }
}

pub(crate) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn truncate_preview(s: &str) -> String {
    let trimmed = s.trim().replace('\n', " ");
    if trimmed.len() <= 160 {
        trimmed
    } else {
        let end = trimmed.floor_char_boundary(160);
        format!("{}…", &trimmed[..end])
    }
}
