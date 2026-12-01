//! Part of `Hub` (`hub/mod.rs`): the background-process registry
//! (`docs/background-processes.md`), listed and stopped via `server/processes.rs`.
//!
//! Rows come from Claude Code's `background_task_update` (`claude_stdio/inbound.rs`)
//! and Codex's bridge (`codex_app_server/background.rs`), logged as `process_update`.
//! Read from the log on first need and on host adoption (`hosts.rs`); rows still
//! running for a gone harness become `lost`. Ctrl-B is `_acpmux/process/background`.
//!
//! Daemon tasks (`bg_tasks.rs`, `bg_registry.rs`) are `daemonTask` rows; their folder
//! is the truth and they outlive the harness, so they stay out of `running`.
//!
//! `_acpmux/process/tail` reads `output_file` locally; `process_preview.rs` finds a
//! dev server's URL there as `preview`.

use super::*;
use serde::{Deserialize, Serialize};

/// The reason of a process that ended with its harness.
pub(super) const HARNESS_EXIT: &str = "harness_exit";

/// Kill and Ctrl-B wait (`stop_task`, terminate; `Hub::set_background_timeout`).
pub(super) const STOP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

/// What a tail without `maxBytes` reads: the last 64 KiB.
const TAIL_DEFAULT: u64 = 64 << 10;

/// The most one tail reads, whatever `maxBytes` asks.
const TAIL_MAX: u64 = 1 << 20;

/// Max `process/list` reply: [`REPLY_PAGE_BYTES`](crate::rpc::REPLY_PAGE_BYTES) less
/// framing; unpaged keeps the newest that fit ([`process_window_values`]), as a
/// 34 MB list was built only to be refused (2026-11-11).
const PROCESS_PAGE_BUDGET: usize = crate::rpc::REPLY_PAGE_BYTES - (16 << 10);

/// Where a process is in its life.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum ProcessState {
    Running,
    Exited,
    Failed,
    Killed,
    /// It ended without anyone seeing how (its harness exited).
    Lost,
}

/// A `process/list` / `process_update` row.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Process {
    /// `<sessionId>/<task id or tool call id>`.
    id: String,
    session_id: String,
    /// The subagent whose tool call started it, if one did.
    subagent_session_id: Option<String>,
    /// Claude `workflowAgentId`; workflow is `subagent_session_id`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    workflow_agent_id: Option<String>,
    tool_call_id: String,
    task_id: String,
    harness: String,
    command: String,
    /// Claude's Bash `description`; none from Codex.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    cwd: String,
    /// Unix ms.
    started_at: u64,
    ended_at: Option<u64>,
    state: ProcessState,
    /// Reported by Codex, not by Claude Code.
    exit_code: Option<i64>,
    signal: Option<String>,
    /// `person`, `agent` or `harness_exit`.
    reason: Option<String>,
    /// The harness's own words on its end (Claude's reason or summary).
    detail: Option<String>,
    /// `background`, `auto_backgrounded` or `user_backgrounded` (Ctrl-B).
    origin: String,
    /// Output file length when listed; null if none.
    output_bytes: Option<u64>,
    /// The file Claude Code writes its output to (`output_file`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    output_file: Option<String>,
    /// Live server found by `process_preview.rs`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    preview: Option<ProcessPreview>,
    /// A `bg_tasks.rs` task: `task_id` is its `bg` id; ends per `bg_registry.rs`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    daemon_task: bool,
    /// Its latest state is in a logged `process_update`.
    #[serde(skip)]
    logged: bool,
}

/// Printed URL a loopback connect confirmed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ProcessPreview {
    url: String,
    port: u16,
}

/// A session's processes, in the order they started.
#[derive(Debug, Default)]
pub(super) struct ProcessTable {
    /// Read from the session's log (`Hub::process_table`).
    loaded: bool,
    /// The last log record the table holds.
    through: u64,
    processes: Vec<Process>,
    /// Slots in `processes`, which never move.
    by_id: std::collections::HashMap<String, usize>,
    /// First process with a tool-call ID (the historical Vec::position behavior).
    by_tool: std::collections::HashMap<String, usize>,
    /// Live harness slots in append order, so idle checks skip old history; daemon tasks: `daemon_running`.
    running: std::collections::BTreeSet<usize>,
    /// Live daemon-task slots; `Hub::bg_reconcile` ends any its folder ended.
    daemon_running: std::collections::BTreeSet<usize>,
    /// Processes a person asked to stop: their end is the person's.
    stopping: std::collections::HashSet<String>,
    /// One `process_preview.rs` watch each.
    watching: std::collections::HashSet<String>,
    /// Rows [`ProcessTable::shrink`] dropped.
    dropped: Dropped,
    /// Read whole by [`Hub::whole_process_table`]; never shrunk again.
    held_whole: bool,
}

/// Above a page's `PROCESS_LIST_RECENT` (500, `session-info/processes.ts`).
const HELD_ENDED: usize = 1024;

/// A table shrinks once it holds this many ended processes.
const SHRINK_AT: usize = 2 * HELD_ENDED;

/// The seqs of the log [`Hub::fold_processes`] reads back at a time.
pub(in crate::hub) const FOLD_WINDOW: u64 = 1 << 16;

/// A log fold: shrunk per record like the live table (`Hub::note_process`), or whole.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(in crate::hub) enum As {
    /// Per record ([`ProcessTable::shrink`]): two whole 1 GB folds were 8.5+3.7 MB
    /// each of a 60 MB peak (`god_daemon` `chat_size_sweep`).
    Shrunk,
    /// `Hub::read_whole`, log-start fallbacks.
    Whole,
}

/// Past [`FOLD_WINDOW`], returns a whole-log read's freed heap: each adoption read (2.47 MB
/// checkpoint at 1G) frees into its blocking thread's glibc arena; a 1G restart held three
/// (10.0, 7.5, 4.0 MB), 1.21x the 1M peak RSS.
pub(in crate::hub) fn trim<T>(session: &Session, read: T) -> T {
    if session.seq.load(Ordering::SeqCst) > FOLD_WINDOW {
        crate::heap_return::return_freed();
    }
    read
}

/// Rows [`ProcessTable::shrink`] dropped; a hit reads the whole log. Leo, 2026-11-19:
/// "we need to be able to have infinite chats, infinitely long chats"; a 4 GB chat's
/// rows were 32 of 36 MB (cmux#51494).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Dropped {
    count: usize,
    /// Each ended before it.
    before: u64,
    /// Sorted [`key`]s of ids, tool ids; a collision just reads history.
    ids: Vec<u64>,
    tools: Vec<u64>,
}

impl Dropped {
    fn is_empty(&self) -> bool {
        self.count == 0
    }

    fn has_id(&self, id: &str) -> bool {
        self.ids.binary_search(&key(id)).is_ok()
    }

    fn has_tool(&self, tool: &str) -> bool {
        self.tools.binary_search(&key(tool)).is_ok()
    }
}

/// FNV-1a: stable across builds.
fn key(text: &str) -> u64 {
    text.bytes().fold(0xcbf2_9ce4_8422_2325_u64, |hash, byte| {
        (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3)
    })
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "processes_index_tests.rs"]
mod process_index_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "processes_active_tests.rs"]
mod process_active_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "processes_page_tests.rs"]
mod process_page_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "processes_shrink_tests.rs"]
mod process_shrink_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "processes_workflow_tests.rs"]
mod process_workflow_tests;

#[path = "process_preview.rs"]
mod preview;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "processes_preview_tests.rs"]
mod process_preview_tests;

/// Table through one record (`hosts/checkpoint.rs`). Leo, 2026-11-19: "we need to be able
/// to have infinite chats, infinitely long chats"; a 4 GB restart spent 712/900 ms here
/// (cmux#51494).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SavedProcesses {
    /// The last record folded.
    pub(super) through: u64,
    /// Start-ordered rows, each `logged`.
    rows: Vec<(Process, bool)>,
    /// The ended ones it no longer holds.
    #[serde(default)]
    dropped: Dropped,
}

impl ProcessTable {
    /// The table as of `saved.through`.
    fn restored(saved: SavedProcesses) -> Self {
        let mut table = ProcessTable { loaded: true, through: saved.through, ..Self::default() };
        table.processes = saved
            .rows
            .into_iter()
            .map(|(mut process, logged)| {
                process.logged = logged;
                process
            })
            .collect();
        table.dropped = saved.dropped;
        table.reindex();
        table
    }

    /// Rebuilds indexes; a dropped row's tool-call ID stays out of `by_tool`.
    fn reindex(&mut self) {
        // New maps: a cleared one keeps its capacity (4 MB in a 1 GB chat's daemon).
        self.by_id = std::collections::HashMap::with_capacity(self.processes.len());
        self.by_tool = std::collections::HashMap::with_capacity(self.processes.len());
        self.running.clear();
        self.daemon_running.clear();
        for (at, process) in self.processes.iter().enumerate() {
            self.by_id.insert(process.id.clone(), at);
            if !self.dropped.has_tool(&process.tool_call_id) {
                self.by_tool.entry(process.tool_call_id.clone()).or_insert(at);
            }
            if process.state == ProcessState::Running {
                let set =
                    if process.daemon_task { &mut self.daemon_running } else { &mut self.running };
                set.insert(at);
            }
        }
    }

    /// Drops the ended rows past the newest [`HELD_ENDED`] to end, once [`SHRINK_AT`] have ended
    /// (`at_once`: once more than `HELD_ENDED` have), whole ends at a time: every ended row held
    /// ended at or after every dropped one, so a chat's page reads only rows it holds
    /// ([`Self::answers_recent`]). Running rows stay, however old.
    ///
    /// At `SHRINK_AT`, not one past it: the rows' Vec, grown by doubling from the `HELD_ENDED` a
    /// shrink leaves, is full at `SHRINK_AT`, and one more push doubled it to `2 * SHRINK_AT`
    /// slots (1.87 MB of a 1 GB chat's daemon heap peak at that push, dhat; none at 1M) only for
    /// this shrink to cut it back.
    fn shrink(&mut self, at_once: bool) {
        let live = self.running.len() + self.daemon_running.len();
        let ended = self.processes.len().saturating_sub(live);
        if self.held_whole || if at_once { ended <= HELD_ENDED } else { ended < SHRINK_AT } {
            return;
        }
        let mut ends: Vec<u64> = self
            .processes
            .iter()
            .filter(|p| p.state != ProcessState::Running)
            .map(process_end)
            .collect();
        let at = ends.len() - HELD_ENDED;
        let cut = *ends.select_nth_unstable(at).1;
        let drop = |p: &Process| p.state != ProcessState::Running && process_end(p) < cut;
        if !self.processes.iter().any(drop) {
            return;
        }
        // In place: a partition into two new lists held the rows three times at once.
        let mut gone = 0;
        for process in self.processes.iter().filter(|p| drop(p)) {
            gone += 1;
            self.dropped.ids.push(key(&process.id));
            // Empty call ids stay out, or every callless row would read history.
            if !process.tool_call_id.is_empty() {
                self.dropped.tools.push(key(&process.tool_call_id));
            }
        }
        self.processes.retain(|p| !drop(p));
        self.processes.shrink_to_fit();
        self.dropped.count += gone;
        self.dropped.before = self.dropped.before.max(cut);
        for keys in [&mut self.dropped.ids, &mut self.dropped.tools] {
            keys.sort_unstable();
            keys.dedup();
        }
        self.reindex();
    }

    /// Whether a dropped row may own this update's tool call or id.
    fn fold_needs_history(&self, session: &Session, params: &Value) -> bool {
        if self.dropped.is_empty() {
            return false;
        }
        let text = |k: &str| {
            params
                .pointer(&format!("/update/{k}"))
                .and_then(Value::as_str)
                .filter(|v| !v.is_empty())
        };
        let Some(tool) = text("toolCallId") else { return false };
        if self.find_tool(tool).is_some() {
            return false;
        }
        let id = format!("{}/{}", session.id, text("taskId").unwrap_or(tool));
        self.dropped.has_tool(tool) || self.dropped.has_id(&id) || self.by_id.contains_key(&id)
    }

    /// Whether PROCESS may hit a dropped row.
    fn upsert_needs_history(&self, process: &Process) -> bool {
        if self.dropped.is_empty() {
            return false;
        }
        let tool = &process.tool_call_id;
        // No call is no dropped row's call (`shrink` keys none for it).
        let dropped_tool = |t: &str| !t.is_empty() && self.dropped.has_tool(t);
        match self.by_id.get(&process.id).and_then(|&at| self.processes.get(at)) {
            Some(slot) => {
                slot.tool_call_id != *tool
                    && (dropped_tool(&slot.tool_call_id) || dropped_tool(tool))
            }
            None => self.dropped.has_id(&process.id) || dropped_tool(tool),
        }
    }

    /// Whether `id` may be a dropped row's.
    fn id_needs_history(&self, id: &str) -> bool {
        !self.by_id.contains_key(id) && self.dropped.has_id(id)
    }

    /// Whether [`Self::recent_snapshot`] needs no dropped row.
    fn answers_recent(&self, recent: usize, ended_since: Option<u64>) -> bool {
        if self.dropped.is_empty() {
            return true;
        }
        let mut ends: Vec<u64> = self
            .processes
            .iter()
            .filter(|p| p.state != ProcessState::Running)
            .map(process_end)
            .collect();
        if ends.len() < recent {
            return false;
        }
        let newest = if ends.len() == recent {
            ends.iter().copied().min().unwrap_or(0)
        } else if recent == 0 {
            u64::MAX
        } else {
            let at = ends.len() - recent;
            *ends.select_nth_unstable(at).1
        };
        ended_since.map_or(newest, |since| newest.min(since)) >= self.dropped.before
    }

    /// No CALLS hit a dropped row.
    fn answers_calls(&self, calls: &[String]) -> bool {
        calls.iter().all(|call| !self.dropped.has_tool(call))
    }

    /// Moved out, not copied: a restart held two (cmux#51494).
    fn into_saved(self) -> SavedProcesses {
        let rows = self.processes.into_iter().map(|p| {
            let logged = p.logged;
            (p, logged)
        });
        SavedProcesses { through: self.through, rows: rows.collect(), dropped: self.dropped }
    }

    /// Every append, replays included.
    fn insert(&mut self, process: Process) -> usize {
        let at = self.processes.len();
        self.by_id.insert(process.id.clone(), at);
        if !self.dropped.has_tool(&process.tool_call_id) {
            self.by_tool.entry(process.tool_call_id.clone()).or_insert(at);
        }
        if process.state == ProcessState::Running {
            self.live_set(process.daemon_task).insert(at);
        }
        self.processes.push(process);
        at
    }

    /// `running` or `daemon_running`.
    fn live_set(&mut self, daemon_task: bool) -> &mut std::collections::BTreeSet<usize> {
        if daemon_task { &mut self.daemon_running } else { &mut self.running }
    }

    /// Upserts daemon task `process` from its folder (`bg_registry.rs`); returns it, logged, if
    /// changed. An end is logged once (a dead runner is `lost` once), except a written end
    /// replaces a `lost`.
    #[cfg(test)]
    pub(super) fn daemon_upsert(&mut self, process: Process) -> Option<Process> {
        let changed = self.daemon_change(process)?;
        self.daemon_apply(changed.clone());
        Some(changed)
    }

    /// [`Self::daemon_upsert`]'s change, unapplied: applied once logged
    /// ([`Self::daemon_apply`]) so it never says what no client heard.
    pub(super) fn daemon_change(&self, mut process: Process) -> Option<Process> {
        process.daemon_task = true;
        // Dropped rows had ended (`shrink`).
        if self.id_needs_history(&process.id) {
            return None;
        }
        if let Some(known) = self.find_id(&process.id) {
            process.logged = known.logged;
            // Only a written end replaces a `lost`.
            let corrects = known.state == ProcessState::Lost
                && process.state != ProcessState::Lost
                && process.state != ProcessState::Running;
            // A rollback daemon lost it with its harness; the folder says it runs.
            let revives = known.state == ProcessState::Lost
                && known.reason.as_deref() == Some(HARNESS_EXIT)
                && process.state == ProcessState::Running;
            if *known == process || (known.state != ProcessState::Running && !corrects && !revives)
            {
                return None;
            }
        }
        process.logged = true;
        Some(process)
    }

    /// Applies a logged [`Self::daemon_change`], then shrinks.
    pub(super) fn daemon_apply(&mut self, process: Process) {
        self.upsert(process);
        self.shrink(false);
    }

    /// Whether row `id` needs publishing: missing (undone start, failed read, older task) or
    /// lost by a rollback daemon. Dropped rows ended.
    pub(super) fn daemon_row_missing(&self, id: &str) -> bool {
        match self.find_id(id) {
            None => !self.id_needs_history(id),
            Some(p) => p.state == ProcessState::Lost && p.reason.as_deref() == Some(HARNESS_EXIT),
        }
    }

    /// Row `id` moved (`server/bg_rearm.rs`); a new task takes its call, so this row ends
    /// naming the move and drops the call.
    pub(super) fn daemon_moved_change(&self, id: &str) -> Option<Process> {
        let mut process = self.find_id(id).filter(|p| p.daemon_task)?.clone();
        // Or `lost` here before the move re-armed it.
        if !matches!(process.state, ProcessState::Running | ProcessState::Lost) {
            return None;
        }
        process.state = ProcessState::Killed;
        process.ended_at = Some(now_ms());
        process.reason = Some("moved".to_owned());
        process.detail = Some("moved with its chat".to_owned());
        process.tool_call_id = String::new();
        process.logged = true;
        Some(process)
    }

    /// Running row `id` its folder no longer holds: `lost` at `at`.
    pub(super) fn daemon_lost(&self, id: &str, at: u64) -> Option<Process> {
        let mut process = self.find_id(id).filter(|p| p.daemon_task)?.clone();
        if process.state != ProcessState::Running {
            return None;
        }
        process.state = ProcessState::Lost;
        process.ended_at = Some(at);
        self.daemon_change(process)
    }

    /// The live daemon-task rows, as `(row id, task id)`.
    pub(super) fn daemon_live(&self) -> Vec<(String, String)> {
        self.daemon_running
            .iter()
            .filter_map(|&at| self.processes.get(at))
            .map(|p| (p.id.clone(), p.task_id.clone()))
            .collect()
    }

    /// Row `id`'s `bg` id, if a daemon task.
    pub(super) fn daemon_task_of(&self, id: &str) -> Option<String> {
        self.find_id(id).filter(|p| p.daemon_task).map(|p| p.task_id.clone())
    }

    fn find_tool(&self, tool: &str) -> Option<usize> {
        self.by_tool.get(tool).copied()
    }

    /// Tool `tool`'s harness row, skipping a daemon task (rare: scans).
    fn find_harness_tool(&self, tool: &str) -> Option<usize> {
        match self.find_tool(tool) {
            Some(i) if self.processes[i].daemon_task => {
                self.processes.iter().position(|p| p.tool_call_id == tool && !p.daemon_task)
            }
            found => found,
        }
    }

    fn find_id(&self, id: &str) -> Option<&Process> {
        self.by_id.get(id).and_then(|&at| self.processes.get(at))
    }

    /// Folds a `background_task_update` (+ `take_output_file`); returns a change. Ends are final.
    pub(super) fn fold(
        &mut self,
        session: &Session,
        params: &Value,
        at: u64,
        output: Option<&str>,
    ) -> Option<usize> {
        let update = params.get("update")?;
        let text = |k: &str| update.get(k).and_then(Value::as_str).filter(|v| !v.is_empty());
        let tool = text("toolCallId")?;
        // The translator's mark for a shell that ended with Claude Code.
        let with_harness =
            params.pointer("/_meta/acpmux/endedBy").and_then(Value::as_str) == Some(HARNESS_EXIT);
        let state = match text("state")? {
            "running" => ProcessState::Running,
            "completed" => ProcessState::Exited,
            "failed" => ProcessState::Failed,
            _ if with_harness => ProcessState::Lost,
            _ => ProcessState::Killed,
        };
        let found = self.find_harness_tool(tool);
        let i = match found {
            Some(i) => i,
            None => {
                let id =
                    self.unused_id(format!("{}/{}", session.id, text("taskId").unwrap_or(tool)));
                let meta = session.meta();
                let subagent = params.pointer("/_meta/acpmux/subagent").and_then(Value::as_str);
                let process = Process {
                    id,
                    session_id: session.id.clone(),
                    subagent_session_id: subagent.map(str::to_owned),
                    workflow_agent_id: text("workflowAgentId").map(str::to_owned),
                    tool_call_id: tool.to_owned(),
                    task_id: text("taskId").unwrap_or("").to_owned(),
                    harness: crate::web_modes::family_of(&meta),
                    command: text("command").unwrap_or("").to_owned(),
                    description: text("description").map(str::to_owned),
                    cwd: meta.cwd.to_string_lossy().into_owned(),
                    started_at: at,
                    ended_at: None,
                    state: ProcessState::Running,
                    exit_code: None,
                    signal: None,
                    reason: None,
                    detail: None,
                    origin: text("origin").unwrap_or("background").to_owned(),
                    output_bytes: None,
                    output_file: None,
                    preview: None,
                    daemon_task: false,
                    logged: false,
                };
                self.insert(process)
            }
        };
        // Claude may name it late; kept once, logged.
        let p = &mut self.processes[i];
        let named = match output.filter(|f| !f.is_empty()) {
            Some(file) if p.output_file.is_none() => {
                p.output_file = Some(file.to_owned());
                p.logged = false;
                true
            }
            _ => false,
        };
        // Owner may come late (`claude_stdio/background_shells.rs` `shell_owner`): first wins.
        let mut owned = false;
        if found.is_some() {
            let subagent = params.pointer("/_meta/acpmux/subagent").and_then(Value::as_str);
            if p.subagent_session_id.is_none()
                && let Some(subagent) = subagent
            {
                p.subagent_session_id = Some(subagent.to_owned());
                owned = true;
            }
            if p.workflow_agent_id.is_none()
                && let Some(agent) = text("workflowAgentId")
            {
                p.workflow_agent_id = Some(agent.to_owned());
                owned = true;
            }
            if owned {
                p.logged = false;
            }
        }
        // task_started may beat the command; it re-checks the description.
        let late_command = text("command").filter(|_| p.command.is_empty());
        if let Some(command) = late_command {
            p.command = command.to_owned();
            if let Some(description) = text("description") {
                p.description = Some(description.to_owned());
            } else if p.description.as_deref() == Some(command.trim()) {
                p.description = None;
            }
            p.logged = false;
        }
        let named = named || owned || late_command.is_some();
        if state == ProcessState::Running {
            return (found.is_none() || named).then_some(i);
        }
        if p.state != ProcessState::Running {
            return named.then_some(i);
        }
        let asked = self.stopping.remove(&p.id);
        p.state = state;
        p.ended_at = Some(at);
        // An ended server serves nothing.
        p.preview = None;
        p.reason = match state {
            ProcessState::Lost => Some(HARNESS_EXIT.into()),
            ProcessState::Killed if asked => Some("person".into()),
            ProcessState::Killed => Some("agent".into()),
            _ => None,
        };
        if state != ProcessState::Lost {
            p.detail = text("reason").or_else(|| text("summary")).map(str::to_owned);
            p.exit_code = update.get("exitCode").and_then(Value::as_i64);
        }
        p.logged = false;
        self.running.remove(&i);
        Some(i)
    }

    /// `id`, else `id-2`, `id-3`, ... (a reused task id).
    fn unused_id(&self, id: String) -> String {
        let taken = |id: &str| self.by_id.contains_key(id);
        if !taken(&id) {
            return id;
        }
        let mut n = 2;
        loop {
            let next = format!("{id}-{n}");
            if !taken(&next) {
                return next;
            }
            n += 1;
        }
    }

    /// Logged record wins; a changed tool ID keeps the first match indexed.
    fn upsert(&mut self, mut process: Process) {
        process.logged = true;
        if let Some(at) = self.by_id.get(&process.id).copied()
            && let Some(slot) = self.processes.get_mut(at)
        {
            let new_tool = process.tool_call_id.clone();
            let live = process.state == ProcessState::Running;
            let daemon_task = process.daemon_task;
            // A preview found here outlives a record that names none, while it runs.
            if !live {
                process.preview = None;
            } else if process.preview.is_none() {
                process.preview = slot.preview.clone();
            }
            let old_tool = std::mem::replace(slot, process).tool_call_id;
            // Both sets: an old daemon's harness row may become a daemon task.
            self.running.remove(&at);
            self.daemon_running.remove(&at);
            if live {
                self.live_set(daemon_task).insert(at);
            }
            if old_tool == new_tool {
                return;
            }
            if self.by_tool.get(&old_tool) == Some(&at) {
                // Tool ID corrected: repoint the old key (rare scan).
                match self.processes.iter().position(|p| p.tool_call_id == old_tool) {
                    Some(next) => {
                        self.by_tool.insert(old_tool, next);
                    }
                    None => {
                        self.by_tool.remove(&old_tool);
                    }
                }
            }
            self.by_tool
                .entry(new_tool)
                .and_modify(|first| *first = (*first).min(at))
                .or_insert(at);
        } else {
            self.insert(process);
        }
    }

    /// The process `i`, marked as logged: its `process_update` is written.
    fn log(&mut self, i: usize) -> Process {
        let p = &mut self.processes[i];
        p.logged = true;
        p.clone()
    }

    /// Under the lock; output metadata (slow FS) is read after release.
    pub(super) fn snapshot(&self) -> Vec<Process> {
        self.processes.clone()
    }

    /// A chat's page (`_acpmux/process/list {recent}`): running rows, the `recent` last ended,
    /// those ended since `ended_since`, in start order; omitted count; `cutoff` ([`process_end`])
    /// splits kept/omitted, ties kept. Ends are final, so clients spot omitted rows by end
    /// (docs/background-processes.md).
    fn recent_snapshot(
        &self,
        recent: usize,
        ended_since: Option<u64>,
    ) -> (Vec<Process>, usize, u64) {
        let mut ends: Vec<u64> = self
            .processes
            .iter()
            .filter(|p| p.state != ProcessState::Running)
            .map(process_end)
            .collect();
        // Dropped rows ended before all held.
        let newest = if ends.len() + self.dropped.count <= recent {
            0
        } else if ends.len() <= recent {
            ends.iter().copied().min().unwrap_or(0)
        } else if recent == 0 {
            // No ended row is asked for; past every end keeps only the running ones.
            u64::MAX
        } else {
            let at = ends.len() - recent;
            *ends.select_nth_unstable(at).1
        };
        let cutoff = ended_since.map_or(newest, |since| newest.min(since));
        let mut older = self.dropped.count;
        let kept = self
            .processes
            .iter()
            .filter(|p| {
                let keep = p.state == ProcessState::Running || process_end(p) >= cutoff;
                older += usize::from(!keep);
                keep
            })
            .cloned()
            .collect();
        (kept, older, cutoff)
    }

    /// Rows of `calls` (`{calls}`): one list each, in order, with slots.
    fn call_snapshot(&self, calls: &[String]) -> Vec<Vec<(usize, Process)>> {
        let index: std::collections::HashMap<&str, usize> =
            calls.iter().enumerate().rev().map(|(at, call)| (call.as_str(), at)).collect();
        let mut found: Vec<Vec<(usize, Process)>> = vec![Vec::new(); calls.len()];
        for (slot, process) in self.processes.iter().enumerate() {
            if let Some(&at) = index.get(process.tool_call_id.as_str())
                && let Some(list) = found.get_mut(at)
            {
                list.push((slot, process.clone()));
            }
        }
        found
    }

    /// Append-order page; fixed slots keep id cursors valid.
    fn page_snapshot(
        &self,
        limit: usize,
        after: Option<&str>,
    ) -> Result<(Vec<Process>, bool), RpcError> {
        let start = match after {
            Some(id) => self
                .by_id
                .get(id)
                .copied()
                .ok_or_else(|| {
                    RpcError::invalid_params("cursor is not a process ID in this session")
                })?
                .saturating_add(1),
            None => 0,
        };
        let end = start.saturating_add(limit).min(self.processes.len());
        // start <= end <= len: in bounds.
        let window = self.processes.get(start..end).unwrap_or_default().to_vec();
        Ok((window, end < self.processes.len()))
    }

    /// Marks running `lost`; `logged`: update written now.
    fn lose_running(&mut self, at: u64, reason: &str, logged: bool) -> Vec<Process> {
        let mut lost = Vec::new();
        // The ordered slots retain the original oldest-first notification order.
        for index in std::mem::take(&mut self.running) {
            // Never missing (`insert`).
            let Some(p) = self.processes.get_mut(index) else { continue };
            self.stopping.remove(&p.id);
            p.state = ProcessState::Lost;
            p.ended_at = Some(at);
            p.preview = None;
            p.reason = Some(reason.to_owned());
            p.logged = logged;
            lost.push(p.clone());
        }
        lost
    }
}

/// The origin of a daemon task's row (`Process::origin`).
pub(super) const DAEMON_ORIGIN: &str = "daemon";

/// A daemon task's row from `bg_tasks::bg_view` (`None` without id), stable while running
/// ([`ProcessTable::daemon_upsert`]).
/// A harness process's own end that starts no turn, so the hub wakes its chat
/// (`harness_end_wake.rs`). Codex asks (`codex_app_server/background.rs` `END_WAKES`);
/// Claude Code never does (`background_turn.rs`).
#[derive(Debug, Clone, PartialEq)]
pub(super) struct HarnessEnd {
    /// The process's id (`<sessionId>/<task>`).
    pub(super) id: String,
    /// The harness's task id: the prompt id's last part.
    pub(super) task: String,
    pub(super) command: String,
    pub(super) exit_code: Option<i64>,
    /// It exited (with code 0, when the harness said one).
    pub(super) ok: bool,
    /// The last of its output, as the harness handed it over.
    pub(super) tail: Option<String>,
    /// The subagent whose call started it, if one did.
    pub(super) subagent: Option<String>,
}

impl HarnessEnd {
    /// PROCESS's end, if its harness asked.
    fn of(process: &Process, params: &Value) -> Option<Self> {
        let update = params.get("update")?;
        let asked = update
            .get(crate::codex_app_server::END_WAKES)
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let state = process.state;
        if !asked
            || process.daemon_task
            || !matches!(state, ProcessState::Exited | ProcessState::Failed)
        {
            return None;
        }
        let task =
            if process.task_id.is_empty() { &process.tool_call_id } else { &process.task_id };
        Some(Self {
            id: process.id.clone(),
            task: task.clone(),
            command: process.command.clone(),
            exit_code: process.exit_code,
            ok: state == ProcessState::Exited && process.exit_code.is_none_or(|c| c == 0),
            tail: update
                .get(crate::codex_app_server::OUTPUT_TAIL)
                .and_then(Value::as_str)
                .map(str::to_owned),
            subagent: process.subagent_session_id.clone(),
        })
    }
}

pub(super) fn daemon_process(session: &Session, view: &Value) -> Option<Process> {
    let text = |k: &str| view.get(k).and_then(Value::as_str).filter(|v| !v.is_empty());
    let task = text("id")?;
    let exit_code = view.get("exitCode").and_then(Value::as_i64);
    let state = match text("state").unwrap_or("lost") {
        "running" => ProcessState::Running,
        "exited" if exit_code.is_some_and(|c| c != 0) => ProcessState::Failed,
        "exited" => ProcessState::Exited,
        "stopped" | "killed" => ProcessState::Killed,
        _ => ProcessState::Lost,
    };
    let ended = state != ProcessState::Running;
    let now = now_ms();
    let started_at = view.get("startedAt").and_then(Value::as_u64).unwrap_or(now);
    Some(Process {
        id: format!("{}/{task}", session.id),
        session_id: session.id.clone(),
        subagent_session_id: None,
        workflow_agent_id: None,
        tool_call_id: text("toolCallId").unwrap_or("").to_owned(),
        task_id: task.to_owned(),
        harness: crate::web_modes::family_of(&session.meta()),
        command: text("command").unwrap_or("").to_owned(),
        description: text("description").map(str::to_owned),
        cwd: text("cwd").map_or_else(
            || session.read_meta(|m| m.cwd.clone()).to_string_lossy().into_owned(),
            str::to_owned,
        ),
        started_at,
        // A silent dead runner wrote no end: lost.
        ended_at: ended.then(|| view.get("endedAt").and_then(Value::as_u64).unwrap_or(now)),
        state,
        exit_code: exit_code.filter(|_| ended),
        signal: view.get("signal").and_then(Value::as_i64).filter(|_| ended).map(|s| s.to_string()),
        reason: None,
        detail: text("summary").filter(|_| ended).map(str::to_owned),
        origin: DAEMON_ORIGIN.to_owned(),
        output_bytes: None,
        output_file: None,
        preview: None,
        daemon_task: true,
        logged: false,
    })
}

/// Serializes outside the lock; outputBytes stays live after exit.
fn process_values(processes: Vec<Process>, length: impl Fn(&str) -> u64) -> Vec<Value> {
    processes
        .into_iter()
        .filter_map(|mut process| {
            process.output_bytes = process.output_file.as_deref().map(&length);
            serde_json::to_value(process).ok()
        })
        .collect()
}

/// End time for `recent`; unstamped ends count oldest.
fn process_end(process: &Process) -> u64 {
    process.ended_at.unwrap_or(0)
}

/// Row, live length; [`process_stub`] if too big; size.
fn reply_row(
    mut process: Process,
    budget: usize,
    length: &impl Fn(&str) -> u64,
) -> Option<(Value, usize)> {
    process.output_bytes = process.output_file.as_deref().map(length);
    let mut row = serde_json::to_value(process).ok()?;
    let mut bytes = row.to_string().len();
    if bytes.saturating_add(64) > budget {
        row = process_stub(&row, bytes);
        bytes = row.to_string().len();
    }
    Some((row, bytes))
}

/// [`Hub::list_recent_processes`]'s reply: PROCESSES in start order while within BUDGET. A cut
/// drops earliest-ended rows by whole end, so `endedBefore` splits kept from omitted; running
/// rows go first. `omitted`: OLDER plus cut. If running rows (even as stubs) can't fit, it is
/// `too_large`, so the client uses bounded history pages, never missing a running one.
fn recent_values(
    processes: Vec<Process>,
    older: usize,
    cutoff: u64,
    recent: usize,
    budget: usize,
    length: impl Fn(&str) -> u64,
) -> Result<Value, RpcError> {
    let total = processes.len();
    // (running, end, row, bytes)
    let mut rows: Vec<(bool, u64, Value, usize)> = Vec::with_capacity(total);
    for process in processes {
        let running = process.state == ProcessState::Running;
        let end = process_end(&process);
        let Some((row, bytes)) = reply_row(process, budget, &length) else { continue };
        if running && bytes.saturating_add(97) > budget {
            return Err(RpcError::too_large(bytes.saturating_add(97)));
        }
        rows.push((running, end, row, bytes));
    }
    let mut keep = vec![true; rows.len()];
    let mut used =
        rows.iter().fold(96_usize, |used, row| used.saturating_add(row.3).saturating_add(1));
    let mut cutoff = cutoff;
    let mut cut_ended = older > 0;
    if used > budget {
        // The ended rows, the first to end first: whole ends go until the rest fits.
        let mut ended: Vec<(u64, usize)> = rows
            .iter()
            .enumerate()
            .filter(|(_, row)| !row.0)
            .map(|(at, row)| (row.1, at))
            .collect();
        ended.sort_by_key(|&(end, _)| end);
        let mut ended = ended.into_iter().peekable();
        while used > budget {
            let Some((end, at)) = ended.next() else { break };
            let mut group = vec![at];
            while let Some((_, at)) = ended.next_if(|&(next, _)| next == end) {
                group.push(at);
            }
            for at in group {
                let (Some(flag), Some(row)) = (keep.get_mut(at), rows.get(at)) else { continue };
                *flag = false;
                used = used.saturating_sub(row.3.saturating_add(1));
            }
            cutoff = cutoff.max(end.saturating_add(1));
            cut_ended = true;
        }
        // Running rows past the budget on their own: refused, never cut.
        if used > budget {
            return Err(RpcError::too_large(used));
        }
    }
    let kept: Vec<Value> = rows
        .into_iter()
        .zip(keep)
        .filter_map(|((_, _, row, _), keep)| keep.then_some(row))
        .collect();
    let omitted = older.saturating_add(total.saturating_sub(kept.len()));
    let mut reply = serde_json::Map::new();
    reply.insert("processes".to_owned(), Value::Array(kept));
    reply.insert("recent".to_owned(), json!(recent));
    if omitted > 0 {
        reply.insert("omitted".to_owned(), json!(omitted));
    }
    if cut_ended {
        reply.insert("endedBefore".to_owned(), json!(cutoff));
    }
    Ok(Value::Object(reply))
}

/// [`Hub::list_call_processes`]'s reply: rows of FOUND's first calls within BUDGET, in start
/// order, and `answered` (at least one, so a re-ask moves on).
fn call_values(
    found: Vec<Vec<(usize, Process)>>,
    budget: usize,
    length: impl Fn(&str) -> u64,
) -> Value {
    let mut used = 96_usize;
    let mut answered = 0_usize;
    let mut kept: Vec<(usize, Value)> = Vec::new();
    for list in found {
        let mut rows = Vec::with_capacity(list.len());
        let mut bytes = 0_usize;
        for (slot, process) in list {
            let Some((row, size)) = reply_row(process, budget, &length) else { continue };
            bytes = bytes.saturating_add(size).saturating_add(1);
            rows.push((slot, row));
        }
        if answered > 0 && used.saturating_add(bytes) > budget {
            break;
        }
        used = used.saturating_add(bytes);
        kept.extend(rows);
        answered += 1;
    }
    // In the order they started, as the whole list holds them.
    kept.sort_by_key(|row| row.0);
    let processes: Vec<Value> = kept.into_iter().map(|(_, row)| row).collect();
    json!({"processes": processes, "answered": answered})
}

/// Oversized row: identity, state and size.
fn process_stub(row: &Value, full_bytes: usize) -> Value {
    // `get` serializes a missing field as null, as an index did.
    json!({
        "id": row.get("id"), "sessionId": row.get("sessionId"),
        "toolCallId": row.get("toolCallId"), "taskId": row.get("taskId"),
        "harness": row.get("harness"), "command": "",
        "startedAt": row.get("startedAt"), "endedAt": row.get("endedAt"),
        "state": row.get("state"), "origin": row.get("origin"),
        "omitted": {"reason": "too_large", "bytes": full_bytes}
    })
}

/// Newest `processes` fitting `budget` bytes, oldest first, plus `omitted`. Stops at the
/// first misfit: one reply's work. A row too big alone is its [`process_stub`].
fn process_window_values(
    processes: Vec<Process>,
    budget: usize,
    length: impl Fn(&str) -> u64,
) -> Value {
    let total = processes.len();
    let (mut rows, mut used) = (Vec::new(), 64_usize);
    for mut process in processes.into_iter().rev() {
        process.output_bytes = process.output_file.as_deref().map(&length);
        let Ok(mut row) = serde_json::to_value(process) else { continue };
        let mut bytes = row.to_string().len();
        if bytes.saturating_add(64) > budget {
            row = process_stub(&row, bytes);
            bytes = row.to_string().len();
        }
        if used.saturating_add(bytes).saturating_add(1) > budget {
            break;
        }
        used = used.saturating_add(bytes).saturating_add(1);
        rows.push(row);
    }
    let omitted = total.saturating_sub(rows.len());
    rows.reverse();
    let mut reply = serde_json::Map::new();
    reply.insert("processes".to_owned(), Value::Array(rows));
    if omitted > 0 {
        reply.insert("omitted".to_owned(), json!(omitted));
    }
    Value::Object(reply)
}

/// Byte-bounded page, built off the table mutex, stopping when full. Oversized rows become
/// identity stubs; too big even so: an RPC error.
fn process_page_values(
    processes: Vec<Process>,
    has_more: bool,
    budget: usize,
) -> Result<Value, RpcError> {
    let mut rows = Vec::new();
    let (mut used, mut last_id, mut next) = (64_usize, None::<String>, has_more);
    for mut process in processes {
        let id = process.id.clone();
        let cursor_bytes = serde_json::to_string(&id)
            .map_err(|e| RpcError::internal(format!("cannot encode process cursor: {e}")))?
            .len();
        process.output_bytes = process.output_file.as_deref().map(output_len);
        let mut row = serde_json::to_value(process)
            .map_err(|e| RpcError::internal(format!("cannot encode process row: {e}")))?;
        let mut bytes = row.to_string().len();
        if bytes.saturating_add(cursor_bytes).saturating_add(64) > budget {
            let full_bytes = bytes;
            row = process_stub(&row, full_bytes);
            bytes = row.to_string().len();
            if bytes.saturating_add(cursor_bytes).saturating_add(64) > budget {
                return Err(RpcError::too_large(full_bytes));
            }
        }
        if !rows.is_empty() && used.saturating_add(bytes).saturating_add(cursor_bytes) > budget {
            next = true;
            break;
        }
        used = used.saturating_add(bytes).saturating_add(1);
        last_id = Some(id);
        rows.push(row);
    }
    Ok(json!({"processes": rows, "nextCursor": if next { last_id } else { None }}))
}

/// Takes `_meta.acpmux.outputFile` (`claude_stdio/inbound.rs`) off before logging: a local
/// path remotes would get.
pub(super) fn take_output_file(msg: &mut Value) -> Option<String> {
    let meta = msg.pointer_mut("/params/_meta")?.as_object_mut()?;
    let acpmux = meta.get_mut("acpmux")?.as_object_mut()?;
    let file = acpmux.remove("outputFile")?;
    if acpmux.is_empty() {
        meta.remove("acpmux");
    }
    if meta.is_empty()
        && let Some(params) = msg.get_mut("params").and_then(Value::as_object_mut)
    {
        params.remove("_meta");
    }
    file.as_str().map(str::to_owned)
}

/// Missing or non-regular files are empty.
fn output_len(file: &str) -> u64 {
    std::fs::metadata(file).ok().filter(|m| m.is_file()).map_or(0, |m| m.len())
}

/// `max` bytes at `from` (`None`: tail), offset, length. Missing or non-regular: empty,
/// never opened (FIFOs block).
async fn read_output(
    file: Option<&str>,
    from: Option<u64>,
    max: u64,
) -> std::io::Result<(Vec<u8>, u64, u64)> {
    use tokio::io::{AsyncReadExt, AsyncSeekExt};
    let Some(file) = file else { return Ok((Vec::new(), 0, 0)) };
    match tokio::fs::metadata(file).await {
        Ok(m) if m.is_file() => {}
        Ok(_) => return Ok((Vec::new(), 0, 0)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((Vec::new(), 0, 0)),
        Err(e) => return Err(e),
    }
    let opened = tokio::fs::File::open(file).await;
    let mut f = match opened {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((Vec::new(), 0, 0)),
        Err(e) => return Err(e),
    };
    let len = f.metadata().await?.len();
    let start = from.map_or(len.saturating_sub(max), |from| from.min(len));
    f.seek(std::io::SeekFrom::Start(start)).await?;
    let mut data = Vec::new();
    f.take(max).read_to_end(&mut data).await?;
    Ok((data, start, len))
}

/// A record `Hub::read_processes` folds; each kind is in `INDEXED_KINDS`.
fn folds_process(dir: &[u8], kind: &[u8]) -> bool {
    matches!(
        (dir, kind),
        (b"in", b"background_task_update")
            | (b"mux", b"process_update" | b"stopped" | b"exited" | b"host_started")
    )
}

/// A record `Hub::read_processes` folds, cut to what its fold reads.
enum Folded {
    /// A `background_task_update`: the params `ProcessTable::fold` reads, no more.
    Task { at: u64, params: Value },
    /// `None` reads as none; its seq counts.
    Update(Option<Box<Process>>),
    /// A harness that stopped or exited, or a new one.
    Harness { at: u64 },
}

impl Folded {
    /// Seq and fold; `None`: nothing folds.
    fn of(mut e: EventRecord) -> Option<(u64, Self)> {
        let f = match (e.dir.as_str(), e.kind.as_str()) {
            ("in", "background_task_update") => {
                Self::Task { at: e.at, params: task_params(e.msg.get_mut("params")) }
            }
            ("mux", "process_update") => {
                let process = e.msg.get_mut("process").map_or(Value::Null, Value::take);
                Self::Update(serde_json::from_value(process).ok().map(Box::new))
            }
            ("mux", "stopped" | "exited" | "host_started") => Self::Harness { at: e.at },
            _ => return None,
        };
        Some((e.seq, f))
    }
}

/// Params `ProcessTable::fold` reads.
fn task_params(params: Option<&mut Value>) -> Value {
    const UPDATE: [&str; 10] = [
        "toolCallId",
        "state",
        "taskId",
        "command",
        "description",
        "workflowAgentId",
        "origin",
        "reason",
        "summary",
        "exitCode",
    ];
    let Some(params) = params else { return Value::Null };
    let mut out = serde_json::Map::new();
    if let Some(update) = params.get_mut("update").and_then(Value::as_object_mut) {
        let kept: serde_json::Map<String, Value> =
            UPDATE.iter().filter_map(|&k| Some((k.to_owned(), update.remove(k)?))).collect();
        out.insert("update".into(), Value::Object(kept));
    }
    if let Some(acpmux) = params.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
        let kept: serde_json::Map<String, Value> = ["endedBy", "subagent"]
            .iter()
            .filter_map(|&k| Some((k.to_owned(), acpmux.remove(k)?)))
            .collect();
        out.insert("_meta".into(), json!({ "acpmux": kept }));
    }
    Value::Object(out)
}

impl Hub {
    /// Read from the log's copies once, then shrunk ([`ProcessTable::shrink`]).
    ///
    /// Read without the lock: `running_processes_read`/`running_heavy_read` take it per chat on
    /// each `daemon status` (`host_load.rs`, `idle.rs`). 2026-11-27, coordinator Mac: a first
    /// read holding it waited on a cold archive commit; 15 of 32 tokio workers parked, every
    /// acpmux delivery timed out (`tools/acpmux_delivery_probe.py`). Racing reads: first in
    /// wins; later records fold via `note_process`.
    pub(super) fn process_table<'a>(
        &self,
        session: &'a Session,
    ) -> std::sync::MutexGuard<'a, ProcessTable> {
        let table = session.processes.lock().unwrap_or_else(|e| e.into_inner());
        if table.loaded {
            return table;
        }
        drop(table);
        let mut read = self.read_processes_from(session, None, As::Shrunk);
        let mut table = session.processes.lock().unwrap_or_else(|e| e.into_inner());
        if !table.loaded {
            // Keeps watches started meanwhile.
            read.watching = std::mem::take(&mut table.watching);
            *table = read;
            table.shrink(true);
        }
        table
    }

    /// The table with whole history: a shrunk one is reread whole once, then kept whole.
    fn whole_process_table<'a>(
        &self,
        session: &'a Session,
    ) -> std::sync::MutexGuard<'a, ProcessTable> {
        let mut table = self.process_table(session);
        if !table.dropped.is_empty() {
            self.read_whole(session, &mut table);
            table.held_whole = true;
        }
        table
    }

    /// Read whole when `id` may be dropped.
    fn process_table_for<'a>(
        &self,
        session: &'a Session,
        id: &str,
    ) -> std::sync::MutexGuard<'a, ProcessTable> {
        let table = self.process_table(session);
        if !table.id_needs_history(id) {
            return table;
        }
        drop(table);
        self.whole_process_table(session)
    }

    /// Rereads the whole log, keeping daemon-only state: asked stops, running watches.
    fn read_whole(&self, session: &Session, table: &mut ProcessTable) {
        let mut whole = self.read_processes(session);
        whole.watching = std::mem::take(&mut table.watching);
        whole.stopping = std::mem::take(&mut table.stopping);
        whole.held_whole = table.held_whole;
        *table = whole;
    }

    /// Shell updates, then winning `process_update`s. A harness exit/start ends all
    /// before it: power loss logs no end.
    fn read_processes(&self, session: &Session) -> ProcessTable {
        self.read_processes_from(session, None, As::Whole)
    }

    /// From `saved` if any: reads only records after `saved.through`.
    fn read_processes_from(
        &self,
        session: &Session,
        saved: Option<SavedProcesses>,
        held: As,
    ) -> ProcessTable {
        let mut table = match saved {
            Some(saved) => ProcessTable::restored(saved),
            None => ProcessTable { loaded: true, ..ProcessTable::default() },
        };
        let after = table.through;
        // Last whole record, from the end (a crash can cut a head). First, so a later record
        // never counts as folded.
        let mut last = 0;
        let _ = self.store.scan_back(&session.id, 0, u64::MAX, &|_, _| false, &mut |e| {
            last = e.seq;
            false
        });
        table.through = table.through.max(last);
        if !self.fold_processes(session, &mut table, after, u64::MAX, held) {
            // Past what's held: fold the whole log.
            table = ProcessTable { loaded: true, through: last, ..ProcessTable::default() };
            self.fold_processes(session, &mut table, 0, u64::MAX, As::Whole);
        }
        table
    }

    /// Folds records in (`after`, `before`) from the log's kind copies
    /// (`store/kind_index.rs`); long chats log a million. Reads newest first, folds in order;
    /// a copyless segment gets one from line heads, not full parses
    /// (`hosts_tests.rs` `adoption_reads_parse_only_the_records_they_fold`). Records are cut
    /// to fold fields: whole, they held 63 MB of a 1 GB chat (`god_daemon` `chat_size_sweep`).
    /// False if a record may change a row [`ProcessTable::shrink`] dropped: the caller folds
    /// the whole log.
    fn fold_processes(
        &self,
        session: &Session,
        table: &mut ProcessTable,
        after: u64,
        before: u64,
        held: As,
    ) -> bool {
        self.fold_processes_by(session, table, after, before, FOLD_WINDOW, held)
    }

    /// `fold_processes`, `window` seqs at a time, oldest first: only one window's records are
    /// held (a 1 GB chat peaked at 29 MB, `god_daemon` `chat_size_sweep`). Same order, same table.
    fn fold_processes_by(
        &self,
        session: &Session,
        table: &mut ProcessTable,
        after: u64,
        before: u64,
        window: u64,
        held: As,
    ) -> bool {
        // Windows end at the current last record, the final at `before`, like one read.
        let mut last = after;
        if before == u64::MAX {
            let _ = self.store.scan_back(&session.id, after, before, &|_, _| false, &mut |e| {
                last = e.seq;
                false
            });
        } else {
            last = before.saturating_sub(1).max(after);
        }
        let window = window.max(1);
        let mut from = after;
        let mut windows = 0u64;
        let whole = loop {
            let to = from.saturating_add(window);
            let end = if to >= last { before } else { to.saturating_add(1) };
            windows += 1;
            if !self.fold_processes_in(session, table, from, end, held) {
                break false;
            }
            if end == before {
                break true;
            }
            from = to;
        };
        // Return pages several windows freed.
        if windows > 1 {
            crate::heap_return::return_freed();
        }
        whole
    }

    /// Reads back, folds in order.
    fn fold_processes_in(
        &self,
        session: &Session,
        table: &mut ProcessTable,
        after: u64,
        before: u64,
        held: As,
    ) -> bool {
        let mut folded = Vec::new();
        let _ = self.store.scan_back_indexed(
            &session.id,
            after,
            before,
            &|dir, kind| !folds_process(dir, kind),
            &mut |e| {
                if let Some(f) = Folded::of(e) {
                    folded.push(f);
                }
                true
            },
        );
        for (seq, f) in folded.into_iter().rev() {
            table.through = table.through.max(seq);
            match f {
                Folded::Task { at, params } => {
                    if table.fold_needs_history(session, &params) {
                        return false;
                    }
                    table.fold(session, &params, at, None);
                }
                Folded::Update(process) => {
                    if let Some(process) = process {
                        if table.upsert_needs_history(&process) {
                            return false;
                        }
                        table.upsert(*process);
                    }
                }
                Folded::Harness { at } => {
                    table.lose_running(at, HARNESS_EXIT, false);
                }
            }
            // Like `note_process`: a needed dropped row trips `fold_needs_history`.
            if held == As::Shrunk {
                table.shrink(false);
            }
        }
        true
    }

    /// Processes through `through` (whole), from `saved`: an adoption checkpoint.
    pub(super) fn processes_through(
        &self,
        session: &Session,
        saved: Option<SavedProcesses>,
        through: u64,
    ) -> SavedProcesses {
        let mut table = match saved.filter(|s| s.through <= through) {
            Some(saved) => ProcessTable::restored(saved),
            None => ProcessTable { loaded: true, ..ProcessTable::default() },
        };
        let after = table.through;
        if !self.fold_processes(session, &mut table, after, through.saturating_add(1), As::Shrunk) {
            table = ProcessTable { loaded: true, ..ProcessTable::default() };
            self.fold_processes(session, &mut table, 0, through.saturating_add(1), As::Whole);
        }
        table.through = through;
        table.shrink(true);
        table.into_saved()
    }

    /// Rereads processes after adopting a running host (`hosts.rs`), past `saved`'s checkpoint.
    pub(super) fn rebuild_processes_from(&self, session: &Session, saved: Option<SavedProcesses>) {
        let mut table = self.read_processes_from(session, saved, As::Shrunk);
        table.shrink(true);
        let mut slot = session.processes.lock().unwrap_or_else(|e| e.into_inner());
        // The preview watches still run: they stay the only ones.
        table.watching = std::mem::take(&mut slot.watching);
        *slot = table;
    }

    /// A `background_task_update` (`tap.rs`), subagents' too; logs changes as `process_update`.
    /// Returns a chat-bound [`HarnessEnd`]; none for a refolded record.
    pub(super) fn note_process(
        &self,
        session: &Session,
        rec: &EventRecord,
        output: Option<&str>,
    ) -> Option<HarnessEnd> {
        let params = rec.msg.get("params").unwrap_or(&Value::Null);
        let mut ended = None;
        let changed = {
            let mut table = self.process_table(session);
            if rec.seq > table.through {
                if table.fold_needs_history(session, params) {
                    self.read_whole(session, &mut table);
                }
                table.through = table.through.max(rec.seq);
                let i = table.fold(session, params, rec.at, output);
                // Log before shrinking: `log` reads by slot.
                let changed = i.map(|i| table.log(i));
                ended = changed.as_ref().and_then(|p| HarnessEnd::of(p, params));
                table.shrink(false);
                changed
            } else {
                // Folded by the first read: log once, keep the output file.
                let tool = params.pointer("/update/toolCallId").and_then(Value::as_str);
                if tool.is_some_and(|t| table.find_tool(t).is_none() && table.dropped.has_tool(t)) {
                    self.read_whole(session, &mut table);
                }
                let i = tool.and_then(|tool| table.find_harness_tool(tool));
                let p = i.and_then(|i| table.processes.get_mut(i));
                if let (Some(p), Some(file)) = (p, output.filter(|f| !f.is_empty()))
                    && p.output_file.is_none()
                {
                    p.output_file = Some(file.to_owned());
                    p.logged = false;
                }
                i.filter(|&i| table.processes.get(i).is_some_and(|p| !p.logged))
                    .map(|i| table.log(i))
            }
        };
        if let Some(process) = changed {
            self.append(session, "mux", "process_update", json!({"process": process}));
        }
        ended
    }

    /// The harness is gone: every process still running is `lost`.
    pub(super) fn processes_lost(&self, session: &Session, reason: &str) {
        let lost = self.process_table(session).lose_running(now_ms(), reason, true);
        for process in lost {
            self.append(session, "mux", "process_update", json!({"process": process}));
        }
    }

    /// A new host started for `session`: its `host_started` record, after the old host's shells
    /// still running end `lost`. A read of the log folds `host_started` as the old harness's end
    /// (`Folded::Harness`); the live table did not, so a shell whose host died with no `exited`
    /// record (a daemon restart, a host gone unseen) ran on in the tray for days until the daemon
    /// read the log again (Leo, 2026-11-30: "timings all got messed up", 86h and 114h shells).
    pub(super) fn append_host_started(&self, session: &Session, started: Value) {
        self.processes_lost(session, HARNESS_EXIT);
        self.append(session, "mux", "host_started", started);
    }

    /// A process still runs in the background: the chat is not idle
    /// (`idle.rs`).
    pub(super) fn any_process_running(&self, session: &Session) -> bool {
        self.running_processes(session) > 0
    }

    /// Running count; reads the log once if unread.
    pub(super) fn running_processes(&self, session: &Session) -> usize {
        self.process_table(session).running.len()
    }

    /// `move_interrupts.rs`: `(command, description, cwd, started_at, preview port)`.
    pub(super) fn running_for_move(
        &self,
        session: &Session,
    ) -> Vec<(String, Option<String>, String, u64, Option<u16>)> {
        let table = self.process_table(session);
        table
            .running
            .iter()
            .filter_map(|&at| table.processes.get(at))
            .map(|p| {
                let port = p.preview.as_ref().map(|v| v.port);
                (p.command.clone(), p.description.clone(), p.cwd.clone(), p.started_at, port)
            })
            .collect()
    }

    /// Running count, never scanning (`host_load.rs` asks every chat).
    pub(super) fn running_processes_read(&self, session: &Session) -> usize {
        let table = session.processes.lock().unwrap_or_else(|e| e.into_inner());
        table.running.len()
    }

    /// Heaviest running build/test (`host_load::classify_command`), as
    /// [`Self::running_processes_read`].
    pub(super) fn running_heavy_read(&self, session: &Session) -> Option<crate::host_load::Heavy> {
        let table = session.processes.lock().unwrap_or_else(|e| e.into_inner());
        table.running.iter().filter_map(|&at| table.processes.get(at)).fold(None, |best, p| {
            match crate::host_load::classify_command(&p.command) {
                Some(heavy) => crate::host_load::heavier(best, heavy),
                None => best,
            }
        })
    }

    /// `_acpmux/process/list`: the session's; with none, every chat this daemon has read.
    pub fn list_processes(&self, session: Option<&Session>) -> Value {
        if let Some(session) = session {
            self.bg_reconcile(session);
        }
        // Only the snapshot holds the lock; metadata and JSON don't: harness updates need it.
        let processes: Vec<Process> = match session {
            Some(session) => self.whole_process_table(session).snapshot(),
            None => self
                .sessions()
                .iter()
                .flat_map(|s| {
                    let table = s.processes.lock().unwrap_or_else(|e| e.into_inner());
                    if table.loaded { table.snapshot() } else { Vec::new() }
                })
                .collect(),
        };
        json!({"processes": process_values(processes, output_len)})
    }

    /// Unpaged `_acpmux/process/list`: newest processes fitting [`PROCESS_PAGE_BUDGET`], by
    /// start, with `omitted`. Only kept rows are sized and serialized: costs one reply.
    pub(crate) fn list_processes_reply(&self, session: Option<&Session>) -> Value {
        match session {
            Some(session) => self.bg_reconcile(session),
            // Only chats whose table was read.
            None => {
                for s in self.sessions() {
                    let loaded = s.processes.lock().unwrap_or_else(|e| e.into_inner()).loaded;
                    if loaded {
                        self.bg_reconcile(&s);
                    }
                }
            }
        }
        let mut processes: Vec<Process> = match session {
            Some(session) => self.whole_process_table(session).snapshot(),
            None => self
                .sessions()
                .iter()
                .flat_map(|s| {
                    let table = s.processes.lock().unwrap_or_else(|e| e.into_inner());
                    if table.loaded { table.snapshot() } else { Vec::new() }
                })
                .collect(),
        };
        if session.is_none() {
            // Stable: one chat's processes keep their order.
            processes.sort_by_key(|p| p.started_at);
        }
        process_window_values(processes, PROCESS_PAGE_BUDGET, output_len)
    }

    /// `_acpmux/process/list {sessionId, recent, endedWithin?}`: running, the `recent` last
    /// ended, all ended in `endedWithin` ms ([`ProcessTable::recent_snapshot`]), cut by
    /// [`recent_values`]; `omitted`, `endedBefore` split, `recent` echoed (older acpmux ignore it).
    pub(crate) fn list_recent_processes(
        &self,
        session: &Session,
        recent: usize,
        ended_within: Option<u64>,
    ) -> Result<Value, RpcError> {
        self.bg_reconcile(session);
        let since = ended_within.map(|within| now_ms().saturating_sub(within));
        let (processes, older, cutoff) = {
            let table = self.process_table(session);
            if table.answers_recent(recent, since) {
                table.recent_snapshot(recent, since)
            } else {
                drop(table);
                self.whole_process_table(session).recent_snapshot(recent, since)
            }
        };
        recent_values(processes, older, cutoff, recent, PROCESS_PAGE_BUDGET, output_len)
    }

    /// `_acpmux/process/list {sessionId, calls}`: those calls' processes, however old
    /// ([`call_values`]), for the agent pane's transcript; counts stay whole-history.
    pub(crate) fn list_call_processes(&self, session: &Session, calls: &[String]) -> Value {
        self.bg_reconcile(session);
        let found = {
            let table = self.process_table(session);
            if table.answers_calls(calls) {
                table.call_snapshot(calls)
            } else {
                drop(table);
                self.whole_process_table(session).call_snapshot(calls)
            }
        };
        call_values(found, PROCESS_PAGE_BUDGET, output_len)
    }

    /// Session byte-bounded pages, cursor is the last id, not an offset.
    pub(crate) fn list_processes_page(
        &self,
        session: &Session,
        limit: usize,
        after: Option<&str>,
    ) -> Result<Value, RpcError> {
        self.bg_reconcile(session);
        let (window, has_more) = self.whole_process_table(session).page_snapshot(limit, after)?;
        process_page_values(window, has_more, PROCESS_PAGE_BUDGET)
    }

    /// The session of the process `id` (`<sessionId>/<taskId>`).
    fn process_session(&self, id: &str) -> Result<Arc<Session>, RpcError> {
        let (sid, _) = id
            .split_once('/')
            .filter(|(sid, task)| !sid.is_empty() && !task.is_empty())
            .ok_or_else(|| RpcError::invalid_params("processId must be <sessionId>/<taskId>"))?;
        self.resolve(sid).ok().filter(|s| s.id == sid).ok_or_else(|| unknown_process(id))
    }

    /// `_acpmux/process/tail`: `max` bytes (≤1 MiB, 64 KiB default) from `from` (else tail);
    /// `eof`: ended, fully read. Unnamed file: empty; Codex: refused.
    pub async fn tail_process(
        &self,
        id: &str,
        from: Option<u64>,
        max: Option<u64>,
    ) -> Result<Value, RpcError> {
        use base64::Engine;
        let session = self.process_session(id)?;
        let daemon_task = self.process_table_for(&session, id).daemon_task_of(id);
        if let Some(task) = daemon_task {
            return self.bg_tail(&session, &task, from, max);
        }
        let (file, running) = {
            let table = self.process_table_for(&session, id);
            let p = table.find_id(id).ok_or_else(|| unknown_process(id))?;
            if p.harness == "codex" {
                return Err(RpcError::invalid_params("tail is Claude Code only for now"));
            }
            (p.output_file.clone(), p.state == ProcessState::Running)
        };
        let max = max.unwrap_or(TAIL_DEFAULT).min(TAIL_MAX);
        let (data, start, len) = read_output(file.as_deref(), from, max)
            .await
            .map_err(|e| RpcError::internal(format!("cannot read the process's output: {e}")))?;
        let next = start + data.len() as u64;
        Ok(json!({
            "data": base64::engine::general_purpose::STANDARD.encode(&data),
            "fromByte": start,
            "nextByte": next,
            "eof": !running && next >= len,
        }))
    }

    /// `_acpmux/process/kill`: `stop_task` or `thread/backgroundTerminals/terminate`
    /// (Codex). Never starts a harness: none means `lost`.
    pub async fn kill_process(&self, id: &str) -> Result<Value, RpcError> {
        let unknown = || unknown_process(id);
        let session = self.process_session(id)?;
        // Via its runner (`bg_registry.rs`).
        let daemon_task = self.process_table_for(&session, id).daemon_task_of(id);
        if let Some(task) = daemon_task {
            return self.bg_kill(&session, &task).await;
        }
        let harness = session.read_meta(|m| m.harness.clone());
        let (claude, codex) = match self.config.read().await.profile(&harness) {
            Some(p) => (
                p.kind == crate::config::HarnessKind::ClaudeStdio,
                p.kind == crate::config::HarnessKind::Acp
                    && crate::codex_app_server::is_profile_launch(&p.argv),
            ),
            None => (false, false),
        };
        if !claude && !codex {
            return Err(RpcError::invalid_params(
                "only Claude Code's and Codex's background processes can be stopped",
            ));
        }
        let (task, running, subagent) = {
            let table = self.process_table_for(&session, id);
            let p = table.find_id(id).ok_or_else(unknown)?;
            (p.task_id.clone(), p.state == ProcessState::Running, p.subagent_session_id.clone())
        };
        if !running {
            return Ok(json!({}));
        }
        let child = session.child.lock().await.clone();
        let alive = match &child {
            Some(child) => child.is_alive().await,
            None => false,
        };
        let Some(child) = child.filter(|_| alive) else {
            self.processes_lost(&session, HARNESS_EXIT);
            return Ok(json!({}));
        };
        if task.is_empty() {
            return Err(RpcError::invalid_params("Claude Code has not named this process's task"));
        }
        let inserted = self.process_table(&session).stopping.insert(id.to_owned());
        let agent_session = session.read_meta(|m| m.agent_session_id.clone());
        // Codex terminate (`codex_app_server/background.rs`) on its thread.
        let (stop, params, harness) = if codex {
            let thread = subagent.or(agent_session);
            let params = json!({"threadId": thread, "processId": task});
            (crate::codex_app_server::TERMINATE, params, "Codex")
        } else {
            let params = json!({"sessionId": agent_session, "taskId": task});
            (crate::claude_stdio::STOP_TASK, params, "Claude Code")
        };
        let asked = tokio::time::timeout(STOP_TIMEOUT, child.request(stop, params)).await;
        let refused = match asked {
            Ok(Ok(_)) => return Ok(json!({})),
            Ok(Err(e)) => e,
            Err(_) => RpcError::internal(format!("{harness} did not answer {stop} in time")),
        };
        // Another kill of this process may still wait on its own stop_task.
        if inserted {
            self.process_table(&session).stopping.remove(id);
        }
        Err(refused)
    }

    /// Ctrl-B's answer wait (`STOP_TIMEOUT` default).
    pub fn set_background_timeout(&self, timeout: std::time::Duration) {
        *self.background_timeout.lock().unwrap_or_else(|e| e.into_inner()) = timeout;
    }

    /// `_acpmux/process/background` (Ctrl-B): `background_tasks` for `tool`'s task or all
    /// foreground; moved ones are `user_backgrounded` `process_update`s. Non-Claude: refused.
    /// No turn: `backgrounded: false`.
    pub async fn background_work(&self, key: &str, tool: Option<&str>) -> Result<Value, RpcError> {
        self.background_session(&self.resolve(key)?, tool, false).await
    }

    /// For `session`; `auto` (`auto_background.rs`) gives origin `auto_backgrounded`.
    pub(super) async fn background_session(
        &self,
        session: &Arc<Session>,
        tool: Option<&str>,
        auto: bool,
    ) -> Result<Value, RpcError> {
        if !session.backgrounds_work.load(Ordering::SeqCst) {
            return Err(RpcError::invalid_params(
                "only Claude Code can move running work to the background",
            ));
        }
        let nothing = json!({"backgrounded": false});
        if session.turn().is_none() {
            return Ok(nothing);
        }
        let child = session.child.lock().await.clone();
        let alive = match &child {
            Some(child) => child.is_alive().await,
            None => false,
        };
        let Some(child) = child.filter(|_| alive) else { return Ok(nothing) };
        let timeout = *self.background_timeout.lock().unwrap_or_else(|e| e.into_inner());
        // The translator drops the request's marks when this wait ends (`timeoutMs`).
        let params = json!({
            "sessionId": session.read_meta(|m| m.agent_session_id.clone()),
            "toolCallId": tool,
            "timeoutMs": u64::try_from(timeout.as_millis()).unwrap_or(u64::MAX),
            "auto": auto,
        });
        let ask = child.request(crate::claude_stdio::BACKGROUND_TASKS, params.clone());
        match tokio::time::timeout(timeout, ask).await {
            Ok(Ok(answer)) => {
                let moved = answer.get("backgrounded").and_then(Value::as_bool).unwrap_or(true);
                Ok(json!({"backgrounded": moved}))
            }
            Ok(Err(e)) => Err(e),
            Err(_) => {
                // Logged: a late answer shows as Claude's delay (bg-8: 10 s, 195.9 s).
                self.append(
                    session,
                    "mux",
                    "background_wait_ended",
                    json!({"toolCallId": tool, "timeoutMs": params.get("timeoutMs"), "auto": auto}),
                );
                Err(RpcError::internal("Claude Code did not answer background_tasks in time"))
            }
        }
    }
}

/// Claude Code (claude-stdio) only, any profile (`cmux` router too). Fixed at start
/// (`Session::backgrounds_work`); `backgroundsWork` tells clients where to offer Ctrl-B.
pub(super) fn backgrounds_work(kind: crate::config::HarnessKind) -> bool {
    kind == crate::config::HarnessKind::ClaudeStdio
}

/// No process has the id.
fn unknown_process(id: &str) -> RpcError {
    RpcError::not_found(format!("no background process {id:?}"))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "processes_process_list_snapshot_tests.rs"]
mod process_list_snapshot_tests;
