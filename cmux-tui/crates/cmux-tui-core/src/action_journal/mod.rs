//! Lock-free, non-blocking user and agent action journal.
//!
//! Records workspace/tab/pane/window lifecycle actions, commands, clicks, and
//! privacy-safe typing presence (never typed text or secure input). Produces
//! append-only size-rotated JSONL files under `<session_dir>/action-journal/`
//! via a single demand-driven background writer thread (zero periodic wakeups).
//!
//! Also tracks every workspace, tab, and surface explicitly closed by the user
//! (`UserClosedIndex`) so daemon recovery, `closed.reopen`, Chief, and agents
//! never silently reopen something the user closed.

mod ring;
pub mod store;
#[cfg(test)]
mod tests;

use std::collections::{HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock};
use std::thread::{self, JoinHandle};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::panic_free::RecoverPoison;
use crate::workspace_registry::{Actor, WorkspaceMutation};

pub use ring::{LockFreeRing, RING_CAPACITY};
pub use store::{
    APP_FILE_STEM, DAEMON_FILE_STEM, DEFAULT_MAX_FILE_BYTES, DEFAULT_MAX_ROTATED_FILES,
    RotationConfig,
};

pub const JOURNAL_DIR_NAME: &str = "action-journal";
const IN_MEMORY_LIMIT: usize = 2048;

/// High-level action kind recorded in the journal.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ActionKind {
    Open,
    Close,
    Rename,
    Move,
    Focus,
    Split,
    Pin,
    Unpin,
    Command,
    Click,
    Typing,
    Reopen,
}

impl ActionKind {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Open => "open",
            Self::Close => "close",
            Self::Rename => "rename",
            Self::Move => "move",
            Self::Focus => "focus",
            Self::Split => "split",
            Self::Pin => "pin",
            Self::Unpin => "unpin",
            Self::Command => "command",
            Self::Click => "click",
            Self::Typing => "typing",
            Self::Reopen => "reopen",
        }
    }
}

/// High-level actor category.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ActorKind {
    User,
    Agent,
    Cli,
    Mcp,
    Script,
    Remote,
    Page,
    App,
    Daemon,
}

impl ActorKind {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::Agent => "agent",
            Self::Cli => "cli",
            Self::Mcp => "mcp",
            Self::Script => "script",
            Self::Remote => "remote",
            Self::Page => "page",
            Self::App => "app",
            Self::Daemon => "daemon",
        }
    }
}

/// One action journal entry (shared wire & on-disk schema between macOS app and daemon).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActionRecord {
    pub seq: u64,
    pub at_ms: u64,
    pub at: String,
    pub kind: String,
    pub target_kind: String,
    pub action_id: String,
    pub actor: String,
    pub actor_kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub entrypoint: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tab_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pane_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub surface_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub surface_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

impl ActionRecord {
    /// Enforces the privacy invariant: typing events never retain text, titles, or details.
    pub fn sanitized(mut self) -> Self {
        if self.kind == ActionKind::Typing.as_str() {
            self.title = None;
            self.detail = None;
        }
        self
    }

    pub fn is_user(&self) -> bool {
        self.actor_kind == ActorKind::User.as_str()
    }
}

/// Filter parameters for querying action history (`cmux history`, socket, MCP).
#[derive(Debug, Clone, Default)]
pub struct ActionQuery {
    pub since_ms: Option<u64>,
    pub kind: Option<String>,
    pub actor: Option<String>,
    pub target_kind: Option<String>,
    pub workspace_id: Option<String>,
    pub workspace_key: Option<String>,
    pub tab_id: Option<String>,
    pub limit: Option<usize>,
}

impl ActionQuery {
    pub fn matches(&self, record: &ActionRecord) -> bool {
        if let Some(since_ms) = self.since_ms
            && record.at_ms < since_ms
        {
            return false;
        }
        if let Some(kind) = self.kind.as_deref()
            && !record.kind.eq_ignore_ascii_case(kind)
        {
            return false;
        }
        if let Some(actor) = self.actor.as_deref()
            && !actor.eq_ignore_ascii_case("all")
        {
            let matches_kind = record.actor_kind.eq_ignore_ascii_case(actor);
            let matches_name = record.actor.eq_ignore_ascii_case(actor)
                || record
                    .actor
                    .to_ascii_lowercase()
                    .starts_with(&format!("{}:", actor.to_ascii_lowercase()));
            if !matches_kind && !matches_name {
                return false;
            }
        }
        if let Some(target_kind) = self.target_kind.as_deref()
            && !record.target_kind.eq_ignore_ascii_case(target_kind)
        {
            return false;
        }
        if let Some(ws) = self.workspace_id.as_deref()
            && record.workspace_id.as_deref() != Some(ws)
        {
            return false;
        }
        if let Some(key) = self.workspace_key.as_deref()
            && record.workspace_key.as_deref() != Some(key)
        {
            return false;
        }
        if let Some(tab) = self.tab_id.as_deref()
            && record.tab_id.as_deref() != Some(tab)
        {
            return false;
        }
        true
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct ActionQueryResponse {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dir: Option<String>,
    pub disk_bytes: u64,
    pub dropped: u64,
    pub total: usize,
    pub entries: Vec<ActionRecord>,
}

/// Fast index of workspaces, tabs, and surfaces closed by the user.
#[derive(Debug, Default)]
struct UserClosedIndex {
    workspace_ids: HashSet<String>,
    workspace_keys: HashSet<String>,
    tab_ids: HashSet<String>,
    surface_ids: HashSet<String>,
}

impl UserClosedIndex {
    fn apply(&mut self, record: &ActionRecord) {
        if !record.is_user() {
            return;
        }
        match record.kind.as_str() {
            "close" => {
                if record.target_kind == "workspace" {
                    if let Some(id) = record.workspace_id.as_deref() {
                        self.workspace_ids.insert(id.to_owned());
                    }
                    if let Some(key) = record.workspace_key.as_deref() {
                        self.workspace_keys.insert(key.to_owned());
                    }
                }
                if record.target_kind == "tab"
                    && let Some(tab) = record.tab_id.as_deref()
                {
                    self.tab_ids.insert(tab.to_owned());
                }
                if let Some(surface) = record.surface_id.as_deref() {
                    self.surface_ids.insert(surface.to_owned());
                }
            }
            "reopen" | "open" => {
                if record.target_kind == "workspace" {
                    if let Some(id) = record.workspace_id.as_deref() {
                        self.workspace_ids.remove(id);
                    }
                    if let Some(key) = record.workspace_key.as_deref() {
                        self.workspace_keys.remove(key);
                    }
                }
                if record.target_kind == "tab"
                    && let Some(tab) = record.tab_id.as_deref()
                {
                    self.tab_ids.remove(tab);
                }
                if let Some(surface) = record.surface_id.as_deref() {
                    self.surface_ids.remove(surface);
                }
            }
            _ => {}
        }
    }
}

struct WakeState {
    flush_requested: bool,
    flush_generation: u64,
    completed_generation: u64,
    shutdown: bool,
}

struct Shared {
    pub enabled: AtomicBool,
    ring: LockFreeRing<ActionRecord>,
    last_typing_ms: AtomicU64,
    last_typing_hash: AtomicU64,
    flush_pending: AtomicBool,
    wake_lock: Mutex<WakeState>,
    wake_cv: Condvar,
    flushed_cv: Condvar,
    closed_index: RwLock<UserClosedIndex>,
    app_tail: Mutex<store::AppTailState>,
    in_memory: Mutex<VecDeque<ActionRecord>>,
    dir: Option<PathBuf>,
    rotation: RotationConfig,
}

/// Lock-free action journal owned by `Mux`.
pub struct ActionJournal {
    shared: Arc<Shared>,
    next_seq: AtomicU64,
    writer: Mutex<Option<JoinHandle<()>>>,
}

impl ActionJournal {
    /// Opens an action journal backed by `<session_dir>/action-journal/`.
    /// If `session_dir` is `None`, keeps entries in memory only.
    pub fn open(session_dir: Option<&Path>) -> Self {
        Self::open_with_config(session_dir, RotationConfig::default())
    }

    pub fn open_with_config(session_dir: Option<&Path>, rotation: RotationConfig) -> Self {
        let dir = session_dir.map(|base| base.join(JOURNAL_DIR_NAME));
        let mut closed_index = UserClosedIndex::default();
        let mut next_seq = 1u64;
        let mut app_tail = store::AppTailState::default();
        if let Some(journal_dir) = dir.as_deref() {
            if let Some(snap) = store::read_user_closed_snapshot(journal_dir) {
                // O(1) startup: < 4 KiB snapshot instead of scanning up to 40 MiB of JSONL.
                closed_index.workspace_ids.extend(snap.workspace_ids);
                closed_index.workspace_keys.extend(snap.workspace_keys);
                closed_index.tab_ids.extend(snap.tab_ids);
                closed_index.surface_ids.extend(snap.surface_ids);
                next_seq = snap.max_seq.saturating_add(1).max(1);
                // Pick up any app-actions written after the snapshot.
                app_tail = store::init_app_tail_to_current(journal_dir);
            } else {
                let existing = store::read_all_from_dir(journal_dir, rotation.max_rotated_files);
                for record in &existing {
                    closed_index.apply(record);
                    if record.seq >= next_seq {
                        next_seq = record.seq.saturating_add(1);
                    }
                }
                app_tail = store::init_app_tail_to_current(journal_dir);
            }
        }
        let enabled =
            !matches!(std::env::var("CMUX_ACTION_JOURNAL").as_deref(), Ok("0" | "false" | "off"));
        let shared = Arc::new(Shared {
            enabled: AtomicBool::new(enabled),
            ring: LockFreeRing::new(),
            last_typing_ms: AtomicU64::new(0),
            last_typing_hash: AtomicU64::new(0),
            flush_pending: AtomicBool::new(false),
            wake_lock: Mutex::new(WakeState {
                flush_requested: false,
                flush_generation: 0,
                completed_generation: 0,
                shutdown: false,
            }),
            wake_cv: Condvar::new(),
            flushed_cv: Condvar::new(),
            closed_index: RwLock::new(closed_index),
            app_tail: Mutex::new(app_tail),
            in_memory: Mutex::new(VecDeque::new()),
            dir,
            rotation,
        });
        let writer = if shared.dir.is_some() {
            let writer_shared = Arc::clone(&shared);
            thread::Builder::new()
                .name("cmux-action-journal".to_owned())
                .spawn(move || writer_loop(writer_shared))
                .ok()
        } else {
            None
        };
        Self { shared, next_seq: AtomicU64::new(next_seq), writer: Mutex::new(writer) }
    }

    pub fn is_enabled(&self) -> bool {
        self.shared.enabled.load(Ordering::Relaxed)
    }

    pub fn set_enabled(&self, enabled: bool) {
        self.shared.enabled.store(enabled, Ordering::Relaxed);
    }

    /// Non-blocking enqueue into the lock-free ring buffer. Never performs file I/O
    /// and defers ISO-8601 string formatting to the background writer thread.
    pub fn record(&self, mut record: ActionRecord) -> bool {
        if !self.shared.enabled.load(Ordering::Relaxed) {
            return false;
        }
        record = record.sanitized();
        if record.at_ms == 0 {
            record.at_ms = now_unix_ms();
        }
        // Coalesce high-frequency daemon typing bursts per (actor, surface) to 1 event/sec.
        if record.kind == ActionKind::Typing.as_str() {
            let hash = fnv1a64_pair(&record.actor, record.surface_id.as_deref().unwrap_or(""));
            let prev_ms = self.shared.last_typing_ms.load(Ordering::Relaxed);
            let prev_hash = self.shared.last_typing_hash.load(Ordering::Relaxed);
            if prev_hash == hash && record.at_ms.saturating_sub(prev_ms) < 1_000 {
                return false;
            }
            self.shared.last_typing_ms.store(record.at_ms, Ordering::Relaxed);
            self.shared.last_typing_hash.store(hash, Ordering::Relaxed);
        }
        if record.seq == 0 {
            record.seq = self.next_seq.fetch_add(1, Ordering::Relaxed);
        }
        if record.source.is_none() {
            record.source = Some("daemon".to_owned());
        }
        if record.is_user()
            && matches!(record.kind.as_str(), "close" | "reopen" | "open")
            && let Ok(mut index) = self.shared.closed_index.write()
        {
            index.apply(&record);
        }
        if self.shared.dir.is_none() {
            if record.at.is_empty() {
                record.at = format_iso8601_utc_ms(record.at_ms);
            }
            let mut mem = self.shared.in_memory.lock().recover_poison();
            if mem.len() >= IN_MEMORY_LIMIT {
                mem.pop_front();
            }
            mem.push_back(record);
            return true;
        }
        let accepted = self.shared.ring.push(record);
        if accepted
            && self
                .shared
                .flush_pending
                .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
                .is_ok()
        {
            let mut wake = self.shared.wake_lock.lock().recover_poison();
            wake.flush_requested = true;
            self.shared.wake_cv.notify_one();
        }
        accepted
    }

    /// Convenience builder for daemon mutation records.
    #[allow(clippy::too_many_arguments)]
    pub fn record_mutation(
        &self,
        kind: ActionKind,
        target_kind: &str,
        action_id: &str,
        actor: &Actor,
        origin: &str,
        workspace_id: Option<String>,
        workspace_key: Option<String>,
        tab_id: Option<String>,
        pane_id: Option<String>,
        surface_id: Option<String>,
        title: Option<String>,
        detail: Option<String>,
    ) {
        let (actor_kind, actor_name) = classify_actor(actor, origin);
        let entrypoint = match actor_kind {
            ActorKind::User => Some("app".to_owned()),
            ActorKind::Agent => Some("agent".to_owned()),
            ActorKind::Cli => Some("cli".to_owned()),
            ActorKind::Mcp => Some("mcp".to_owned()),
            ActorKind::Daemon => Some("daemon".to_owned()),
            ActorKind::App => Some("app".to_owned()),
            ActorKind::Page => Some("page".to_owned()),
            ActorKind::Remote => Some("remote".to_owned()),
            ActorKind::Script => Some("script".to_owned()),
        };
        let _ = self.record(ActionRecord {
            seq: 0,
            at_ms: 0,
            at: String::new(),
            kind: kind.as_str().to_owned(),
            target_kind: target_kind.to_owned(),
            action_id: action_id.to_owned(),
            actor: actor_name,
            actor_kind: actor_kind.as_str().to_owned(),
            source: Some("daemon".to_owned()),
            entrypoint,
            workspace_id,
            workspace_key,
            tab_id,
            pane_id,
            window_id: None,
            surface_id,
            surface_kind: None,
            title,
            detail,
        });
    }

    /// Flushes all currently queued ring entries to disk on the writer thread.
    pub fn flush(&self) {
        if self.shared.dir.is_none() {
            return;
        }
        let mut wake = self.shared.wake_lock.lock().recover_poison();
        if wake.shutdown {
            return;
        }
        wake.flush_generation = wake.flush_generation.saturating_add(1);
        let target = wake.flush_generation;
        wake.flush_requested = true;
        self.shared.wake_cv.notify_one();
        while wake.completed_generation < target && !wake.shutdown {
            wake = self.shared.flushed_cv.wait(wake).recover_poison();
        }
    }

    /// Incrementally tails newly appended lines from `app-actions.jsonl` (written
    /// by the macOS app process) into `closed_index`. When `app-actions.jsonl` has
    /// not changed since the last check, this performs only a single `stat` with
    /// zero file reads, zero JSON parsing, and zero writer-thread flushing.
    pub fn sync_app_closes_incremental(&self) {
        let Some(dir) = self.shared.dir.as_deref() else {
            return;
        };
        let new_records = {
            let mut tail = self.shared.app_tail.lock().recover_poison();
            store::read_app_records_incremental(
                dir,
                &mut tail,
                self.shared.rotation.max_rotated_files,
            )
        };
        if new_records.is_empty() {
            return;
        }
        if let Ok(mut index) = self.shared.closed_index.write() {
            for record in &new_records {
                index.apply(record);
            }
        }
    }

    /// Returns whether the user closed this workspace (by public id or UUID key)
    /// and has not since reopened it.
    pub fn was_workspace_closed_by_user(
        &self,
        workspace_id: Option<&str>,
        workspace_key: Option<&str>,
    ) -> bool {
        let check_mem = || -> bool {
            let Ok(index) = self.shared.closed_index.read() else {
                return false;
            };
            workspace_id.is_some_and(|id| index.workspace_ids.contains(id))
                || workspace_key.is_some_and(|key| index.workspace_keys.contains(key))
        };
        if check_mem() {
            return true;
        }
        if self.shared.dir.is_some() {
            self.sync_app_closes_incremental();
            return check_mem();
        }
        false
    }

    /// Returns whether the user closed `tab_id` and has not since reopened it.
    pub fn was_tab_closed_by_user(&self, tab_id: &str) -> bool {
        let check_mem = || -> bool {
            let Ok(index) = self.shared.closed_index.read() else {
                return false;
            };
            index.tab_ids.contains(tab_id)
        };
        if check_mem() {
            return true;
        }
        if self.shared.dir.is_some() {
            self.sync_app_closes_incremental();
            return check_mem();
        }
        false
    }

    /// Returns whether the user closed `surface_id` (terminal public id or surface id).
    pub fn was_surface_closed_by_user(&self, surface_id: &str) -> bool {
        let check_mem = || -> bool {
            let Ok(index) = self.shared.closed_index.read() else {
                return false;
            };
            index.surface_ids.contains(surface_id)
        };
        if check_mem() {
            return true;
        }
        if self.shared.dir.is_some() {
            self.sync_app_closes_incremental();
            return check_mem();
        }
        false
    }

    /// Queries the journal (flushing any buffered daemon entries first and
    /// scanning app + daemon JSONL files newest-first with early termination).
    pub fn query(&self, query: &ActionQuery) -> ActionQueryResponse {
        self.flush();
        let (entries, total, disk_bytes, dir) = match self.shared.dir.as_deref() {
            Some(dir) => {
                let (entries, scanned) = store::query_dir_newest_first(
                    dir,
                    self.shared.rotation.max_rotated_files,
                    query,
                );
                let disk_bytes =
                    store::disk_bytes_in_dir(dir, self.shared.rotation.max_rotated_files);
                (entries, scanned, disk_bytes, Some(dir.display().to_string()))
            }
            None => {
                let mem = self.shared.in_memory.lock().recover_poison();
                let all: Vec<ActionRecord> = mem.iter().cloned().collect();
                let total = all.len();
                let entries = store::filter_records(all, query);
                (entries, total, 0, None)
            }
        };
        ActionQueryResponse { dir, disk_bytes, dropped: self.shared.ring.dropped(), total, entries }
    }

    pub fn directory(&self) -> Option<&Path> {
        self.shared.dir.as_deref()
    }

    pub fn dropped(&self) -> u64 {
        self.shared.ring.dropped()
    }

    pub fn shutdown(&self) {
        {
            let mut wake = self.shared.wake_lock.lock().recover_poison();
            wake.shutdown = true;
            wake.flush_requested = true;
            self.shared.wake_cv.notify_one();
            self.shared.flushed_cv.notify_all();
        }
        if let Some(handle) = self.writer.lock().recover_poison().take() {
            let _ = handle.join();
        }
    }
}

impl Drop for ActionJournal {
    fn drop(&mut self) {
        self.shutdown();
    }
}

fn writer_loop(shared: Arc<Shared>) {
    let mut batch = Vec::with_capacity(64);
    let mut writer = shared
        .dir
        .clone()
        .map(|dir| store::RotatingWriter::new(dir, DAEMON_FILE_STEM, shared.rotation));
    loop {
        let (generation, shutting_down) = {
            let mut wake = shared.wake_lock.lock().recover_poison();
            while !wake.flush_requested && !wake.shutdown && !shared.ring.has_pending() {
                wake = shared.wake_cv.wait(wake).recover_poison();
            }
            wake.flush_requested = false;
            (wake.flush_generation, wake.shutdown)
        };
        shared.flush_pending.store(false, Ordering::Release);

        let mut closed_dirty = false;
        let mut max_seq = 0u64;
        loop {
            batch.clear();
            let drained = shared.ring.drain_into(&mut batch);
            if drained == 0 {
                break;
            }
            for rec in &batch {
                if rec.seq > max_seq {
                    max_seq = rec.seq;
                }
                if rec.is_user() && matches!(rec.kind.as_str(), "close" | "reopen" | "open") {
                    closed_dirty = true;
                }
            }
            if let Some(writer) = writer.as_mut() {
                let _ = writer.append_batch(&mut batch);
            }
        }
        if closed_dirty
            && let Some(dir) = shared.dir.as_deref()
            && let Ok(index) = shared.closed_index.read()
        {
            let _ = store::write_user_closed_snapshot(
                dir,
                max_seq,
                &index.workspace_ids,
                &index.workspace_keys,
                &index.tab_ids,
                &index.surface_ids,
            );
        }

        let mut wake = shared.wake_lock.lock().recover_poison();
        if wake.completed_generation < generation {
            wake.completed_generation = generation;
        }
        shared.flushed_cv.notify_all();
        if shutting_down && !shared.ring.has_pending() {
            break;
        }
    }
}

/// Classifies a daemon mutation's actor + origin string into `(ActorKind, actor_name)`.
pub fn classify_actor(actor: &Actor, origin: &str) -> (ActorKind, String) {
    let lower = origin.trim().to_ascii_lowercase();
    if let Some(suffix) = lower.strip_prefix("cmux-next:") {
        return classify_origin_label(suffix);
    }
    match actor {
        Actor::AcpSession { id, agent: Some(agent) } => {
            (ActorKind::Agent, format!("agent:{agent}:{id}"))
        }
        Actor::AcpSession { id, agent: None } => (ActorKind::Agent, format!("agent:{id}")),
        Actor::Frontend { .. } => {
            if lower.is_empty() || lower == "cmux-next" || lower == "user" || lower == "app" {
                (ActorKind::User, "user".to_owned())
            } else {
                classify_origin_label(&lower)
            }
        }
        Actor::App { id } => (ActorKind::App, format!("app:{id}")),
        Actor::Daemon => (ActorKind::Daemon, "daemon".to_owned()),
        Actor::Peer { id } => (ActorKind::Remote, format!("peer:{id}")),
        Actor::Terminal { id } => {
            if lower.contains("optchat") || lower.contains("chief") {
                (ActorKind::Agent, "chief".to_owned())
            } else if lower == "mcp" {
                (ActorKind::Mcp, format!("mcp:{id}"))
            } else {
                (ActorKind::Cli, format!("terminal:{id}"))
            }
        }
        Actor::User { id } => {
            if lower.contains("optchat") || lower.contains("chief") {
                (ActorKind::Agent, "chief".to_owned())
            } else if lower == "mcp" {
                (ActorKind::Mcp, "mcp".to_owned())
            } else if lower == "agent" || lower.starts_with("agent:") {
                (ActorKind::Agent, if lower == "agent" { "agent".to_owned() } else { lower })
            } else if lower == "script" {
                (ActorKind::Script, "script".to_owned())
            } else if lower == "remote" {
                (ActorKind::Remote, "remote".to_owned())
            } else if lower == "page" {
                (ActorKind::Page, "page".to_owned())
            } else if lower == "cli" || lower == "cmux-cli" || lower == "client" {
                (ActorKind::Cli, "cli".to_owned())
            } else if lower == "user" || lower == "cmux-next" {
                (ActorKind::User, "user".to_owned())
            } else if id == "user_local" {
                (ActorKind::Cli, "cli".to_owned())
            } else {
                (ActorKind::User, format!("user:{id}"))
            }
        }
        Actor::Legacy => {
            if lower.is_empty() {
                (ActorKind::Cli, "cli".to_owned())
            } else {
                classify_origin_label(&lower)
            }
        }
    }
}

fn classify_origin_label(label: &str) -> (ActorKind, String) {
    if label == "user" {
        (ActorKind::User, "user".to_owned())
    } else if label.contains("optchat") || label.contains("chief") {
        (ActorKind::Agent, "chief".to_owned())
    } else if label == "mcp" || label.starts_with("mcp:") {
        (ActorKind::Mcp, label.to_owned())
    } else if label == "agent" || label.starts_with("agent:") {
        (ActorKind::Agent, label.to_owned())
    } else if label == "script" || label.starts_with("script:") {
        (ActorKind::Script, label.to_owned())
    } else if label == "remote" || label.starts_with("remote:") {
        (ActorKind::Remote, label.to_owned())
    } else if label == "page" || label.starts_with("page:") {
        (ActorKind::Page, label.to_owned())
    } else if label == "daemon" {
        (ActorKind::Daemon, "daemon".to_owned())
    } else if label == "app" || label.starts_with("app:") {
        (ActorKind::App, label.to_owned())
    } else {
        (ActorKind::Cli, if label.is_empty() { "cli".to_owned() } else { label.to_owned() })
    }
}

/// Returns true iff `mutation` was initiated by a real user (verified app without
/// a non-user relayed origin, or an explicit user origin).
pub fn is_user_mutation(mutation: &WorkspaceMutation) -> bool {
    classify_actor(&mutation.actor, &mutation.origin).0 == ActorKind::User
}

/// Parses `--since` durations like `30s`, `15m`, `1h`, `2d`, or bare seconds into
/// a cutoff unix timestamp in milliseconds relative to `now_ms`.
pub fn parse_since_ms(text: &str, now_ms: u64) -> Result<u64, String> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err("since must not be empty (expected e.g. 90s, 15m, 1h, 2d)".to_owned());
    }
    let (num_str, multiplier_ms): (&str, u64) =
        if let Some(s) = trimmed.strip_suffix('s').or_else(|| trimmed.strip_suffix('S')) {
            (s, 1_000)
        } else if let Some(s) = trimmed.strip_suffix('m').or_else(|| trimmed.strip_suffix('M')) {
            (s, 60_000)
        } else if let Some(s) = trimmed.strip_suffix('h').or_else(|| trimmed.strip_suffix('H')) {
            (s, 3_600_000)
        } else if let Some(s) = trimmed.strip_suffix('d').or_else(|| trimmed.strip_suffix('D')) {
            (s, 86_400_000)
        } else {
            (trimmed, 1_000)
        };
    let amount: u64 = num_str
        .parse()
        .map_err(|_| format!("invalid since duration `{text}` (expected e.g. 90s, 15m, 1h, 2d)"))?;
    let delta_ms = amount.saturating_mul(multiplier_ms);
    Ok(now_ms.saturating_sub(delta_ms))
}

/// Redacts likely secret assignments (`TOKEN=...`, `KEY=...`, `SECRET=...`,
/// `PASSWORD=...`, `AUTH=...`, Bearer tokens) and clips long shell command lines
/// before storing them in the action journal.
pub fn scrub_command_for_journal(raw: &str) -> String {
    const MAX_LEN: usize = 200;
    let mut tokens = Vec::new();
    let mut redact_next = false;
    for part in raw.split_whitespace() {
        if redact_next {
            tokens.push("[REDACTED]".to_owned());
            redact_next = false;
            continue;
        }
        let upper = part.to_ascii_uppercase();
        if upper == "BEARER" || upper == "--TOKEN" || upper == "--PASSWORD" || upper == "--API-KEY"
        {
            tokens.push(part.to_owned());
            redact_next = true;
            continue;
        }
        if let Some((lhs, _)) = part.split_once('=') {
            let lhs_up = lhs.to_ascii_uppercase();
            if lhs_up.contains("TOKEN")
                || lhs_up.contains("SECRET")
                || lhs_up.contains("PASSWORD")
                || lhs_up.contains("PASSWD")
                || lhs_up.contains("API_KEY")
                || lhs_up.contains("APIKEY")
                || lhs_up.ends_with("_KEY")
                || lhs_up == "KEY"
                || lhs_up.contains("AUTH")
            {
                tokens.push(format!("{lhs}=[REDACTED]"));
                continue;
            }
        }
        tokens.push(part.to_owned());
    }
    let joined = tokens.join(" ");
    if joined.len() <= MAX_LEN {
        joined
    } else {
        let mut end = MAX_LEN;
        while end > 0 && !joined.is_char_boundary(end) {
            end -= 1;
        }
        let prefix = joined.get(..end).unwrap_or("");
        format!("{prefix}...")
    }
}

pub fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|d| u64::try_from(d.as_millis()).ok())
        .unwrap_or(0)
}

fn fnv1a64_pair(a: &str, b: &str) -> u64 {
    let mut hash: u64 = 14_695_981_039_346_656_037;
    for byte in a.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(1_099_511_628_211);
    }
    hash ^= 0xff;
    hash = hash.wrapping_mul(1_099_511_628_211);
    for byte in b.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(1_099_511_628_211);
    }
    hash
}

/// Formats unix epoch milliseconds as RFC 3339 / ISO 8601 UTC (`YYYY-MM-DDTHH:MM:SS.mmmZ`)
/// without external date crates.
pub fn format_iso8601_utc_ms(unix_ms: u64) -> String {
    let total_secs = unix_ms / 1000;
    let millis = unix_ms % 1000;
    let days = (total_secs / 86_400) as i64;
    let sec_of_day = total_secs % 86_400;
    let hour = sec_of_day / 3600;
    let minute = (sec_of_day % 3600) / 60;
    let second = sec_of_day % 60;
    let (year, month, day) = civil_from_days(days);
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z")
}

/// Howard Hinnant's civil-from-days algorithm (days since 1970-01-01).
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    (year, m as u32, d as u32)
}
