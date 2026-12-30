//! Control-plane event broadcast bus and streaming-row classification helpers for `list_guard`.

#[cfg(test)]
use super::Events;
use crate::hub::{HubEvent, SharedSessionId};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use tokio::sync::broadcast;

/// Upper bound on the [`ControlBus`] broadcast ring buffer.
///
/// The raw event channel uses 8,192 slots to absorb multi-subagent streaming token bursts, whereas
/// [`ControlBus`] filters out streaming chunks and heavy inbound tool payloads. Matching the raw
/// 8,192-slot ring causes `tokio::sync::broadcast` to retain 8,192 multi-KB non-streaming
/// `EventRecord`s (tens of MB of unpacked `serde_json::Value` trees) in memory for hours until
/// overwritten; all control-plane subscribers are fast in-process tasks that also handle lag.
pub(crate) const CONTROL_BUS_CAPACITY: usize = 1024;

/// Control-plane broadcast channel carrying lifecycle/state [`HubEvent`]s
/// ([`is_control_event`]), isolating internal watchers from high-frequency streaming token
/// firehoses and heavy inbound tool-call payloads so they neither lag nor pin large event trees.
pub(crate) struct ControlBus(broadcast::Sender<HubEvent>);

impl ControlBus {
    pub(super) fn new(capacity: usize) -> Self {
        Self(broadcast::channel(capacity.clamp(1, CONTROL_BUS_CAPACITY)).0)
    }

    pub(super) fn publish(&self, event: &HubEvent) {
        if is_control_event(event) && self.0.receiver_count() > 0 {
            let _ = self.0.send(event.clone());
        }
    }

    pub(crate) fn subscribe(&self) -> broadcast::Receiver<HubEvent> {
        self.0.subscribe()
    }
}

/// Upper bound on the [`ActivityBus`] broadcast ring buffer.
pub(crate) const ACTIVITY_BUS_CAPACITY: usize = 512;

/// Compact parsed `status` field from a local inbound `tool_call` / `tool_call_update` record.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[cfg_attr(not(unix), allow(dead_code))]
pub(crate) enum ToolPhaseStatus {
    Pending,
    InProgress,
    Completed,
    Failed,
    /// Any unrecognized string status (distinguished from absent/`None`, which behaves as
    /// `Pending` on `tool_call`).
    Other,
}

impl ToolPhaseStatus {
    #[cfg_attr(not(unix), allow(dead_code))]
    pub(crate) fn parse(status: &str) -> Self {
        match status {
            "pending" => Self::Pending,
            "in_progress" => Self::InProgress,
            "completed" => Self::Completed,
            "failed" => Self::Failed,
            _ => Self::Other,
        }
    }
}

/// Lightweight local activity event published on [`ActivityBus`] so `daemon/cloud_activity.rs`
/// tracks turn and tool phases without subscribing to the raw 8,192-slot `Events.tx` firehose or
/// pinning multi-KB `EventRecord` JSON payloads in memory.
#[derive(Clone, Debug, PartialEq, Eq)]
#[cfg_attr(not(unix), allow(dead_code))]
pub(crate) enum ActivityEvent {
    /// A local `dir == "mux"` record (`action` is true for `turn_started`, `turn_result`, and
    /// `permission_request`; `turn_ended` is true for `turn_result`).
    LocalMux { session_id: SharedSessionId, at: u64, action: bool, turn_ended: bool },
    /// A local `dir == "in"` `tool_call` or `tool_call_update` record with only the phase fields
    /// extracted (no unpacked `serde_json::Value` payload retained).
    ToolPhase {
        session_id: SharedSessionId,
        at: u64,
        is_call: bool,
        tool_call_id: Option<String>,
        status: Option<ToolPhaseStatus>,
    },
}

/// Lightweight broadcast channel carrying local `mux` lifecycle signals and compact inbound
/// tool-phase summaries for `daemon/cloud_activity.rs`.
///
/// Costs a single atomic `receiver_count()` check when unused (e.g. macOS or tests without
/// `cloud_activity`), keeping `Events.tx` at zero steady-state daemon subscribers.
pub(crate) struct ActivityBus(broadcast::Sender<ActivityEvent>);

impl ActivityBus {
    pub(super) fn new(capacity: usize) -> Self {
        Self(broadcast::channel(capacity.clamp(1, ACTIVITY_BUS_CAPACITY)).0)
    }

    pub(super) fn publish(&self, event: &HubEvent) {
        if self.0.receiver_count() == 0 || event.remote.is_some() {
            return;
        }
        let (dir, kind) = (event.record.dir.as_str(), event.record.kind.as_str());
        let out = match dir {
            "mux" => ActivityEvent::LocalMux {
                session_id: event.session_id.clone(),
                at: event.record.at,
                action: matches!(kind, "turn_started" | "turn_result" | "permission_request"),
                turn_ended: kind == "turn_result",
            },
            "in" if matches!(kind, "tool_call" | "tool_call_update") => {
                let msg = &event.record.msg;
                let update = msg.pointer("/params/update").unwrap_or(msg);
                let tool_call_id =
                    update.get("toolCallId").and_then(Value::as_str).map(str::to_owned);
                let status =
                    update.get("status").and_then(Value::as_str).map(ToolPhaseStatus::parse);
                ActivityEvent::ToolPhase {
                    session_id: event.session_id.clone(),
                    at: event.record.at,
                    is_call: kind == "tool_call",
                    tool_call_id,
                    status,
                }
            }
            _ => return,
        };
        let _ = self.0.send(out);
    }

    #[cfg_attr(not(unix), allow(dead_code))]
    pub(crate) fn subscribe(&self) -> broadcast::Receiver<ActivityEvent> {
        self.0.subscribe()
    }
}

/// Whether `ev` belongs on the control-plane broadcast channel ([`ControlBus`]).
///
/// Excludes high-frequency local streaming delta chunks (`agent_message_chunk`,
/// `agent_thought_chunk`, `user_message_chunk`, `claude.system.thinking_tokens`,
/// `claude.stream_event`) and heavy inbound tool/protocol payloads that no control-plane
/// subscriber consumes (`tool_call`, `tool_call_update`, `available_commands_update`,
/// `claude.control_response`, `session/request_permission` — permission state is observed via
/// `mux` `permission_request` / `permission_decision` records), plus their `.replay` variants.
pub(crate) fn is_control_event(ev: &HubEvent) -> bool {
    if ev.remote.is_some() || ev.record.dir != "in" {
        return true;
    }
    let kind = ev.record.kind.as_str();
    let base = kind.strip_suffix(".replay").unwrap_or(kind);
    !matches!(
        base,
        "agent_message_chunk"
            | "agent_thought_chunk"
            | "user_message_chunk"
            | "claude.system.thinking_tokens"
            | "claude.stream_event"
            | "tool_call"
            | "tool_call_update"
            | "available_commands_update"
            | "claude.control_response"
            | "session/request_permission"
    )
}

/// How often, at most, a row its agent's stream changed is told to the watchers.
///
/// A row only its stream changed is told at the next list read, not at each chunk. On a busy
/// daemon something reads the list several times a second (pages, `acpmux ls`, peers, tools),
/// and each read sent every streaming chat's whole row (4 to 6 KB) to every watching connection:
/// the app's and the iPhone host's, with nobody using either (Leo's Mac, 2026-11-19: 312 MB in
/// 90 s from acpmux, 45 MB of it to the iPhone host). What a watcher hears now is bounded by the
/// chats that stream, not by how often anything reads. The stream's end (`turn_result`, `status`)
/// is a record watchers hear at once, with the row as it is then.
pub(crate) const STREAM_TELL_EVERY: std::time::Duration = std::time::Duration::from_secs(5);

/// The rows waiting to be told for their agent's stream, and when each row was last told.
pub(crate) struct StreamedRows {
    pub(super) waiting: HashSet<String>,
    /// Last tell of each row; dropped once the row is quiet past `every` so closed chats do not
    /// stay here.
    told_at: HashMap<String, std::time::Instant>,
    pub(super) every: std::time::Duration,
    /// When set by a test (`Events::freeze_stream_clock`), `now()` reads this instead of the wall
    /// clock.
    pub(super) frozen: Option<std::time::Instant>,
}

impl StreamedRows {
    pub(super) fn new(every: std::time::Duration) -> Self {
        Self { waiting: HashSet::new(), told_at: HashMap::new(), every, frozen: None }
    }

    pub(super) fn now(&self) -> std::time::Instant {
        self.frozen.unwrap_or_else(std::time::Instant::now)
    }

    /// Takes the waiting rows whose tell window passed (none already in `telling`, which are
    /// told at once for a real change); rows still inside their window wait for a later read, and
    /// stale `told_at` entries go.
    pub(super) fn due(
        &mut self,
        telling: &HashSet<String>,
        now: std::time::Instant,
    ) -> Vec<String> {
        let mut due = Vec::new();
        self.waiting.retain(|id| {
            if telling.contains(id) {
                self.told_at.insert(id.clone(), now);
                return false;
            }
            let ready = self
                .told_at
                .get(id)
                .is_none_or(|at| now.saturating_duration_since(*at) >= self.every);
            if ready {
                self.told_at.insert(id.clone(), now);
                due.push(id.clone());
                false
            } else {
                true
            }
        });
        for id in telling {
            self.told_at.insert(id.clone(), now);
        }
        self.told_at.retain(|id, at| {
            self.waiting.contains(id) || now.saturating_duration_since(*at) < self.every
        });
        due
    }
}

/// A streamed text chunk from the agent: what [`Events::send_live_stream`] sends for a live chat.
pub(crate) fn streamed_chunk(dir: &str, kind: &str) -> bool {
    dir == "in"
        && matches!(kind, "agent_message_chunk" | "agent_thought_chunk" | "user_message_chunk")
}

/// Whether a record may change another session's row: `tags` (a parent's `archived` and
/// `spawnedBy` tags decide whether its children fold under it, `Hub::spawned_by`), and a session
/// that comes or goes (a child names it as its parent). Every other record of a session changes
/// its own row only; a child's count in its parent follows its status
/// (`subsession_index::Index::generation`).
pub(crate) fn reaches_other_rows(dir: &str, kind: &str) -> bool {
    dir == "mux" && matches!(kind, "tags" | "created" | "purged" | "reopened")
}

#[cfg(test)]
impl Events {
    /// Tells a streamed row at most once per `every` (a test's short window).
    pub(super) fn set_stream_tell_every(&self, every: std::time::Duration) {
        self.streamed.lock().unwrap_or_else(|e| e.into_inner()).every = every;
    }

    /// Stops the window's clock at now: from here only [`Self::advance_stream_clock`] moves it,
    /// so a test's window passes when the test says, never because the runner was slow.
    pub(super) fn freeze_stream_clock(&self) {
        self.streamed.lock().unwrap_or_else(|e| e.into_inner()).frozen =
            Some(std::time::Instant::now());
    }

    /// Moves the window's clock on by `by`, from now when it was not frozen, and stops it there.
    pub(super) fn advance_stream_clock(&self, by: std::time::Duration) {
        let mut streamed = self.streamed.lock().unwrap_or_else(|e| e.into_inner());
        let at = streamed.frozen.unwrap_or_else(std::time::Instant::now);
        streamed.frozen = Some(at + by);
    }

    /// Whether `session`'s row waits to be told for its agent's stream.
    pub(super) fn stream_untold(&self, session: &str) -> bool {
        self.streamed.lock().unwrap_or_else(|e| e.into_inner()).waiting.contains(session)
    }
}
