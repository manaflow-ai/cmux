//! Part of `Hub`; see `hub/mod.rs`. The background-process registry
//! (`docs/background-processes.md`): one record per command a harness runs
//! in the background (a dev server, a watcher), which clients list and stop
//! (`server/processes.rs`).
//!
//! Claude Code's shells come from the translator's `background_task_update`
//! (`claude_stdio/inbound.rs`): `running` when one goes to the background,
//! then how it ended. Codex's background terminals come the same way from
//! the bridge (`codex_app_server/background.rs`). Each change is logged as
//! a mux `process_update`. A session's table is read back from its log the
//! first time it is needed, and again when a daemon adopts a running host
//! (`hosts.rs`); a harness that exited or was replaced took its processes
//! with it, so those still running then are `lost`.
//!
//! `_acpmux/process/background` is Ctrl-B: Claude Code moves the chat's
//! foreground work to the background, which then arrives here as above.
//!
//! The daemon's own background tasks (`bg_tasks.rs`: what acpmux's Bash hook rewrites a
//! background shell into, and an agent's `bg_start`) are rows here too, marked `daemonTask`
//! (`bg_registry.rs`): their folder is the truth, and each start and end is logged as a
//! `process_update`, so every client lists them as it lists a harness's shells. They outlive the
//! harness and never keep a chat awake, so they stay out of `running`: a harness exit loses none
//! of them, and the idle checks never count them.
//!
//! Claude Code writes each shell's output to a file it names
//! (`output_file`), which `_acpmux/process/tail` reads. The agent host runs
//! on this machine, so the daemon reads the file itself. A running one's
//! file is also where a dev server prints its URL: `process_preview.rs`
//! finds it, and the record carries it as `preview`.

use super::*;
use serde::{Deserialize, Serialize};

/// The reason of a process that ended with its harness.
pub(super) const HARNESS_EXIT: &str = "harness_exit";

/// How long a kill waits for Claude Code's `stop_task` or Codex's terminate,
/// and Ctrl-B for Claude Code's `background_tasks` (`Hub::set_background_timeout`).
pub(super) const STOP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

/// What a tail without `maxBytes` reads: the last 64 KiB.
const TAIL_DEFAULT: u64 = 64 << 10;

/// The most one tail reads, whatever `maxBytes` asks.
const TAIL_MAX: u64 = 1 << 20;

/// The most one `_acpmux/process/list` reply holds, paged or not: a client path's reply bound
/// ([`REPLY_PAGE_BYTES`](crate::rpc::REPLY_PAGE_BYTES)) less room for JSON-RPC framing and a
/// long cursor. A page never constructs or sends the full completed-process history, and an
/// unpaged list keeps the newest processes that fit ([`process_window_values`]): a 34 MB
/// unpaged list was serialized whole only to be refused as too large (2026-11-11).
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

/// One background process, as `_acpmux/process/list` and
/// `_acpmux/process_update` carry it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Process {
    /// `<sessionId>/<harness task id>` (the tool call's id when the harness
    /// never named a task).
    id: String,
    session_id: String,
    /// The subagent whose tool call started it, if one did.
    subagent_session_id: Option<String>,
    /// The workflow agent whose Bash call started it, by Claude's agent id
    /// (`workflowAgentId`): its workflow is `subagent_session_id`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    workflow_agent_id: Option<String>,
    tool_call_id: String,
    task_id: String,
    harness: String,
    command: String,
    /// What the call that started it says it does (Claude's Bash
    /// `description`); none from Codex.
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
    /// Why it stopped: `person` (`_acpmux/process/kill`), `agent`, or
    /// `harness_exit`.
    reason: Option<String>,
    /// The harness's own words on its end (Claude's reason or summary).
    detail: Option<String>,
    /// `background` (started there), `auto_backgrounded` (Claude Code moved
    /// it there) or `user_backgrounded` (the person did, Ctrl-B).
    origin: String,
    /// The length of its output file when it was listed; null while
    /// Claude Code has named no file.
    output_bytes: Option<u64>,
    /// The file Claude Code writes its output to (`output_file`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    output_file: Option<String>,
    /// The loopback server it runs, found in its output (`process_preview.rs`);
    /// only while it runs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    preview: Option<ProcessPreview>,
    /// A task the daemon runs (`bg_tasks.rs`), not the harness: `task_id` is its `bg` id, and
    /// its folder, not the harness, says how it ends (`bg_registry.rs`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    daemon_task: bool,
    /// Its latest state is in a logged `process_update`.
    #[serde(skip)]
    logged: bool,
}

/// The local URL a running process serves, as its output printed it and a
/// loopback connect confirmed.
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
    /// Stable slots in `processes`: entries never move, even when an update replaces one.
    by_id: std::collections::HashMap<String, usize>,
    /// First process with a tool-call ID (the historical Vec::position behavior).
    by_tool: std::collections::HashMap<String, usize>,
    /// Only live process slots, ascending by append order. Completed history can grow
    /// without making idle checks or lost-process propagation scan every old task. The
    /// harness's own: a daemon task is in `daemon_running`.
    running: std::collections::BTreeSet<usize>,
    /// The live daemon-task slots (`Process::daemon_task`): a listing checks each against its
    /// folder (`Hub::bg_reconcile`), so an end no watch saw never stays `running`.
    daemon_running: std::collections::BTreeSet<usize>,
    /// Processes a person asked to stop: their end is the person's.
    stopping: std::collections::HashSet<String>,
    /// Processes whose output a preview watch reads (`process_preview.rs`): one each.
    watching: std::collections::HashSet<String>,
    /// The ended rows this table no longer holds ([`ProcessTable::shrink`]); none in a whole one.
    dropped: Dropped,
    /// A query read the whole history back ([`Hub::whole_process_table`]): it is held whole, not
    /// shrunk again while this daemon runs.
    held_whole: bool,
}

/// The fewest ended processes a shrunk table holds: more than a chat's page asks for
/// (`PROCESS_LIST_RECENT`, 500, in webviews' `session-info/processes.ts`).
const HELD_ENDED: usize = 1024;

/// A table shrinks once it holds this many ended processes.
const SHRINK_AT: usize = 2 * HELD_ENDED;

/// The seqs of the log [`Hub::fold_processes`] reads back at a time.
pub(in crate::hub) const FOLD_WINDOW: u64 = 1 << 16;

/// How a fold of the log holds the rows it reads: shrunk as it goes, as the live table is after
/// each record (`Hub::note_process`), or whole, for a query past what a shrunk one holds.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(in crate::hub) enum As {
    /// Shrunk after each record ([`ProcessTable::shrink`]): a 1 GB chat's fold held every
    /// process it ever ran until its end, two such folds at once its daemon's peak (8.5 MB of
    /// their strings and 3.7 MB rows apiece of a 60 MB heap peak, `god_daemon` `chat_size_sweep`).
    Shrunk,
    /// Every row: what `Hub::read_whole` and a fold's fallback from the log's start keep.
    Whole,
}

/// Gives back what a whole-log read freed once the chat's log is past [`FOLD_WINDOW`], then hands
/// on what it read. Each of an adoption's reads parses and saves the chat's checkpoint (2.47 MB at
/// 1G) on its own blocking thread, so glibc kept what each freed in that thread's arena: a 1G
/// restart held three such arenas (10.0, 7.5 and 4.0 MB, none at 1M), 1.21x the 1M chat's
/// restart peak RSS. Given back as each read ends, the next read reuses those pages.
pub(in crate::hub) fn trim<T>(session: &Session, read: T) -> T {
    if session.seq.load(Ordering::SeqCst) > FOLD_WINDOW {
        crate::heap_return::return_freed();
    }
    read
}

/// The ended processes a table dropped ([`ProcessTable::shrink`]): what tells a lookup, a fold or
/// a list that the answer may be in them, so it reads the whole history back from the log. Leo,
/// 2026-11-19: "we need to be able to have infinite chats, infinitely long chats". A 4 GB chat's
/// table held every process it ever ran, 32 of its adoption checkpoint's 36 MB, which each
/// restart parsed, folded and saved again (cmux#51494).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Dropped {
    count: usize,
    /// Each ended before it.
    before: u64,
    /// The [`key`]s of their ids and of their tool-call ids, sorted. A key two strings share
    /// only reads the history back when it did not need to.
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

/// A string's FNV-1a hash: the same in every build, as a saved checkpoint needs.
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

#[cfg(test)]
#[path = "processes_window_cache_tests.rs"]
mod process_window_cache_tests;

/// A session's process table through one record of its log, as an adoption checkpoint keeps it
/// (`hosts/checkpoint.rs`): a restart folds only the records after it into the table, never the
/// copies of every segment of the log. Leo, 2026-11-19: "we need to be able to have infinite
/// chats, infinitely long chats"; a 4 GB chat's restart spent 712 of its 900 ms adopting its
/// host here (cmux#51494).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SavedProcesses {
    /// The last record folded.
    pub(super) through: u64,
    /// The processes in the order they started, each with whether its state is logged.
    rows: Vec<(Process, bool)>,
    /// The ended ones it no longer holds.
    #[serde(default)]
    dropped: Dropped,
}

impl ProcessTable {
    /// The table `saved` holds, as a read of its log through `saved.through` gives it.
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

    /// The indexes again, from the rows. A tool-call ID a dropped row has is left out of
    /// `by_tool`: its first row may be the dropped one, so a lookup of it reads the history.
    fn reindex(&mut self) {
        // New maps, not cleared ones: a cleared map keeps the room of every row it held, so a
        // shrunk long chat's held its whole history's (4 MB of a 1 GB chat's daemon).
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
            // A daemon task with no call has an empty one: kept out, so every later row with no
            // call is not taken for a dropped one's (a lookup of it would read the whole history).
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

    /// Whether folding the `background_task_update` PARAMS here may differ from folding it into
    /// the whole history: its tool call or the id it would get may be a dropped row's.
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

    /// Whether upserting the logged PROCESS here may differ from upserting it into the whole
    /// history.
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

    /// Whether [`Self::recent_snapshot`] here gives what it gives from the whole history: the
    /// rows it keeps all ended at or after every dropped one.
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

    /// Whether [`Self::call_snapshot`] of CALLS here gives what it gives from the whole history.
    fn answers_calls(&self, calls: &[String]) -> bool {
        calls.iter().all(|call| !self.dropped.has_tool(call))
    }

    /// The table as a checkpoint keeps it, moved out: a long chat's is its every process, which
    /// a copy held twice at a restart's peak (cmux#51494).
    fn into_saved(self) -> SavedProcesses {
        let rows = self.processes.into_iter().map(|p| {
            let logged = p.logged;
            (p, logged)
        });
        SavedProcesses { through: self.through, rows: rows.collect(), dropped: self.dropped }
    }

    /// All appends go here, including records replayed from a logged process update.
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

    /// The set a live row of this kind is in: the harness's `running`, or `daemon_running`.
    fn live_set(&mut self, daemon_task: bool) -> &mut std::collections::BTreeSet<usize> {
        if daemon_task { &mut self.daemon_running } else { &mut self.running }
    }

    /// Daemon task `process` as its folder says now (`bg_registry.rs`): in place of its row, or
    /// added. Returns it, marked logged, when it changed, for its `process_update`; `None` when
    /// the row already says the same, or already ended: a process ends once, so a runner that
    /// died (no end written, `lost` at the time it is read) is logged once, not at every look.
    /// The one exception: an end the runner wrote replaces a `lost`.
    #[cfg(test)]
    pub(super) fn daemon_upsert(&mut self, process: Process) -> Option<Process> {
        let changed = self.daemon_change(process)?;
        self.daemon_apply(changed.clone());
        Some(changed)
    }

    /// What [`Self::daemon_upsert`] would log for `process`, changing nothing: a publish logs it
    /// first and applies it only once the log took it ([`Self::daemon_apply`]), so a record the
    /// log refused never leaves the table saying what no client heard (`bg_registry.rs`).
    pub(super) fn daemon_change(&self, mut process: Process) -> Option<Process> {
        process.daemon_task = true;
        // A row the table dropped had ended (`shrink` keeps every running one): it stays ended.
        if self.id_needs_history(&process.id) {
            return None;
        }
        if let Some(known) = self.find_id(&process.id) {
            process.logged = known.logged;
            // A written end replaces a `lost` read before it (the runner writes its end, then
            // lets go of its lock); no other end ever changes.
            let corrects = known.state == ProcessState::Lost
                && process.state != ProcessState::Lost
                && process.state != ProcessState::Running;
            // A daemon that knew no daemon tasks (a rollback) read the row as a harness shell and
            // lost it with its harness: the task's own folder, which says it runs, wins.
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

    /// A daemon row change the log took ([`Self::daemon_change`]): in place, and the table shrunk
    /// as a harness shell's end shrinks it.
    pub(super) fn daemon_apply(&mut self, process: Process) {
        self.upsert(process);
        self.shrink(false);
    }

    /// Whether daemon task row `id` should be published from its folder: none holds it (a start a
    /// history reload undid, a launch whose record read failed, a task from before this daemon's
    /// rows), or a daemon that knew no daemon tasks lost it with its harness. A dropped row ended.
    pub(super) fn daemon_row_missing(&self, id: &str) -> bool {
        match self.find_id(id) {
            None => !self.id_needs_history(id),
            Some(p) => p.state == ProcessState::Lost && p.reason.as_deref() == Some(HARNESS_EXIT),
        }
    }

    /// Daemon task row `id` moved with its chat (`server/bg_rearm.rs`): the wait runs again here
    /// under a new task, which takes its call; this row ends, naming the move, and gives the call
    /// up, so the chat lists the call once.
    pub(super) fn daemon_moved_change(&self, id: &str) -> Option<Process> {
        let mut process = self.find_id(id).filter(|p| p.daemon_task)?.clone();
        // Running, or `lost` by a listing here before the move re-armed it (this machine has no
        // record of a task that ran on the other one).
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

    /// Daemon task row `id`, still `running` though its folder no longer holds the task (a
    /// purge, another generation): `lost` at `at`, for its `process_update`.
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

    /// The daemon task of row `id`, as its `bg` id; `None` for a harness's row or none.
    pub(super) fn daemon_task_of(&self, id: &str) -> Option<String> {
        self.find_id(id).filter(|p| p.daemon_task).map(|p| p.task_id.clone())
    }

    fn find_tool(&self, tool: &str) -> Option<usize> {
        self.by_tool.get(tool).copied()
    }

    /// The harness's own row of tool call `tool`: a daemon task listed under the same call is not
    /// the harness's shell (a rare case, so its scan is too).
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

    /// Folds in the params of one `background_task_update` record, and the
    /// output file the update named (`take_output_file`); returns the
    /// process when it changed. A process ends once: a later end or
    /// `running` is ignored.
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
        // The output file may be named late (Claude's notification): it is
        // kept once, and logged with the record.
        let p = &mut self.processes[i];
        let named = match output.filter(|f| !f.is_empty()) {
            Some(file) if p.output_file.is_none() => {
                p.output_file = Some(file.to_owned());
                p.logged = false;
                true
            }
            _ => false,
        };
        // A workflow agent's shell may be found to be its only after it was
        // announced (`claude_stdio/background_shells.rs` `shell_owner`): the first
        // update that names its workflow or agent fills them in.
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
        // Claude's task_started may precede its Bash input. The first update with
        // the actual command also tells whether the earlier description was its text.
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

    /// `id`, or `id-2`, `id-3`, ... when a process already has it (a task id
    /// a later harness used again).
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

    /// A logged `process_update`: the record as it was decided wins. A rare
    /// replacement with a changed tool ID keeps the *first* matching row in the index.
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
            // Out of both sets first: a row an older daemon logged as a harness shell may come
            // back as a daemon task (`daemon_change`), and is in the other set until then.
            self.running.remove(&at);
            self.daemon_running.remove(&at);
            if live {
                self.live_set(daemon_task).insert(at);
            }
            if old_tool == new_tool {
                return;
            }
            if self.by_tool.get(&old_tool) == Some(&at) {
                // A logged row can correct its tool-call ID. Repoint the old key to
                // its next occurrence, if any; this exceptional correction may scan.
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

    /// Snapshot the rows while the process table is locked. Output-file metadata may hit
    /// a slow filesystem, so it is read only after the caller releases that lock.
    pub(super) fn snapshot(&self) -> Vec<Process> {
        self.processes.clone()
    }

    /// The rows a chat's page holds (`_acpmux/process/list {recent}`): every process still running,
    /// the `recent` that ended last and every one that ended at or after `ended_since`, in the
    /// order they started; how many ended ones it left out; and the end that splits them
    /// (`cutoff`): every ended row kept ended at or after it, every one left out before it
    /// ([`process_end`]), ties kept together. A process ends once, so a client tells by its end
    /// alone whether a record it sees later was one left out (docs/background-processes.md). One
    /// pass over the chat's ends; nothing left out is cloned.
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
        // A shrunk table's dropped rows ended before every one it holds (`answers_recent`).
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

    /// The next older page of a recent read (`_acpmux/process/list {recent, endedBefore}`): of the
    /// processes that ended before `before` (a reply's `endedBefore`), the `recent` that ended last,
    /// in the order they started; how many of those it left out; and the new split, as
    /// [`Self::recent_snapshot`] gives them (ties kept together). Running processes are the first
    /// page's, never an older one's. A client pages back through a god chat's tens of thousands
    /// of shells one bounded reply at a time, only as far as a person scrolls.
    fn older_snapshot(&self, recent: usize, before: u64) -> (Vec<Process>, usize, u64) {
        let ended = |p: &&Process| p.state != ProcessState::Running && process_end(p) < before;
        let mut ends: Vec<u64> = self.processes.iter().filter(ended).map(process_end).collect();
        let cutoff = if ends.len() <= recent {
            0
        } else {
            let at = ends.len() - recent;
            *ends.select_nth_unstable(at).1
        };
        let mut older = 0_usize;
        let kept = self
            .processes
            .iter()
            .filter(ended)
            .filter(|p| {
                let keep = process_end(p) >= cutoff;
                older += usize::from(!keep);
                keep
            })
            .cloned()
            .collect();
        (kept, older, cutoff)
    }

    /// The processes the tool calls `calls` started (`_acpmux/process/list {calls}`): one list per
    /// call, in the order given, each process with its slot (the order they started).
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

    /// A narrow append-order window from the same table the full list reads.
    /// The id cursor survives status updates, because process slots never move.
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
        // start <= len (an ID's slot + 1) and start <= end <= len, so the range is always in bounds.
        let window = self.processes.get(start..end).unwrap_or_default().to_vec();
        Ok((window, end < self.processes.len()))
    }

    /// Every running process ends `lost` for `reason`; returns them.
    /// `logged`: their `process_update` is written now.
    fn lose_running(&mut self, at: u64, reason: &str, logged: bool) -> Vec<Process> {
        let mut lost = Vec::new();
        // The ordered slots retain the original oldest-first notification order.
        for index in std::mem::take(&mut self.running) {
            // A running slot always names a row (`insert`); a missing one has nothing to end.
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

/// The registry row of a daemon task of chat `session`, from its list view (`bg_tasks::bg_view`):
/// `None` for a view with no id. Running, it carries nothing that changes while it runs, so the
/// same task reads the same row until it ends ([`ProcessTable::daemon_upsert`]).
/// A harness's own background process that ended on its own (it exited or failed: not killed,
/// not lost with its harness) and whose harness starts no turn for that, so the hub brings the
/// end to its chat (`harness_end_wake.rs`). Codex asks for it on each such end
/// (`codex_app_server/background.rs` `END_WAKES`); Claude Code runs a turn of its own on its
/// shells' task notifications (`background_turn.rs`), so its ends never ask.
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
    /// The end of `process` that update `params` folded, when its harness asked to bring it.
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
        // A runner that died without a word wrote no end: it is lost by the time this is read.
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

/// Serialize a process-list snapshot after releasing the session's process-table mutex.
/// Keep outputBytes live, even for completed tasks whose output file changes after exit.
fn process_values(processes: Vec<Process>, length: impl Fn(&str) -> u64) -> Vec<Value> {
    processes
        .into_iter()
        .filter_map(|mut process| {
            process.output_bytes = process.output_file.as_deref().map(&length);
            serde_json::to_value(process).ok()
        })
        .collect()
}

/// When a process ended, for the `recent` window's split: an ended record with no end stamped
/// counts as the oldest.
fn process_end(process: &Process) -> u64 {
    process.ended_at.unwrap_or(0)
}

/// A process as a reply row with its output length read now, a row too large alone as its
/// [`process_stub`], and its size in bytes.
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

/// [`Hub::list_recent_processes`]'s reply: PROCESSES ([`ProcessTable::recent_snapshot`], start
/// order) while they fit BUDGET, in start order. A reply cut to its size drops the ended rows that
/// ended first, all rows of one end together, so the split stays one end: every ended row kept
/// ended at or after `endedBefore`, every one left out before it. A process still running is kept
/// before any ended one (a long-lived server is the oldest row of all). `omitted`: OLDER plus what
/// the budget left out; `endedBefore` is sent while an ended one is left out. When the running rows
/// alone cannot fit (or one cannot even as a stub), the recent read is refused (`too_large`), so the
/// client falls back to bounded history pages rather than miss a running process.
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

/// [`Hub::list_call_processes`]'s reply: the processes of the first calls of FOUND (one list per
/// call, [`ProcessTable::call_snapshot`]) whose rows fit BUDGET, in start order, and `answered`,
/// how many of the calls they answer: always at least one (a call has a few rows, each at most a
/// stub), so a client asking again for the rest always moves on.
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

/// A process row too large for a reply alone: its identity and state, with its size, as a
/// page's oversized row goes.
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

/// The newest of `processes` (in the order given, oldest first) whose rows fit in `budget`
/// bytes, oldest first, and `omitted`, how many older ones did not fit, when any. Walked from
/// the newest and stopped at the first that does not fit: an unpaged list costs one reply's
/// work, not the history's. A row too large alone goes as its [`process_stub`].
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

/// A byte-bounded process page. Resolve file sizes and serialize after releasing the
/// table mutex, stopping as soon as the page fills. An oversized command/detail becomes
/// an explicit identity-preserving stub; a cursor/identity too large even for a stub is
/// reported as an ordinary RPC error.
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

/// Takes the output file a shell's session update names
/// (`_meta.acpmux.outputFile`, `claude_stdio/inbound.rs`) off it, before it
/// is logged: the update reaches every client of the chat, a remote one
/// too, and the path is local state.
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

/// The length of an output file; a missing one, or one that is not a
/// regular file, is empty.
fn output_len(file: &str) -> u64 {
    std::fs::metadata(file).ok().filter(|m| m.is_file()).map_or(0, |m| m.len())
}

/// Up to `max` bytes of `file` from `from` (`None`: its last `max`), where
/// they start, and the file's length. A missing file is empty, and so is
/// anything but a regular file, which is never opened: a FIFO's open waits
/// for a writer.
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

/// Whether a record of `dir` and `kind` is one `Hub::read_processes` folds: each kind is in
/// `INDEXED_KINDS`, so the read takes the log's copies where they are good.
pub(super) fn folds_process(dir: &[u8], kind: &[u8]) -> bool {
    matches!(
        (dir, kind),
        (b"in", b"background_task_update")
            | (b"mux", b"process_update" | b"stopped" | b"exited" | b"host_started")
    )
}

/// A tag of a cached process window: the chat it was read from. `Processes` is invalidated by each
/// process record the chat logs, `Session` by each change of its state and by a host move that
/// reads its table again.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) enum InfoTag {
    Session(String),
    Processes(String),
}

/// A window snapshot: the rows, how many ended before them, and the split.
type WindowSnapshot = (Vec<Process>, usize, u64);

/// Session Info's process windows, cached (`cmux-tag-cache`): a chat's first page
/// (`_acpmux/process/list {recent}`) and each older page (`{recent, endedBefore}`), keyed by the
/// chat, `recent` and `endedBefore`, tagged with the chat. A read of a cached window is the page's
/// rows, not a walk of the whole history: a god chat with 28,408 shells answers its reopen without
/// counting them again. Each process record the chat logs invalidates its tag, one write whatever
/// is cached, so the next read takes the table again. Its output lengths are still read live
/// ([`recent_values`]).
pub(crate) struct WindowCache(
    std::sync::Mutex<
        cmux_tag_cache::TagCache<(String, usize, Option<u64>), Arc<WindowSnapshot>, InfoTag>,
    >,
);

/// How many windows are cached: a few open Session Info panels and the older pages scrolled.
const WINDOW_CACHE_ENTRIES: usize = 256;

impl Default for WindowCache {
    fn default() -> Self {
        Self(std::sync::Mutex::new(cmux_tag_cache::TagCache::new(WINDOW_CACHE_ENTRIES)))
    }
}

impl WindowCache {
    fn lock(
        &self,
    ) -> std::sync::MutexGuard<
        '_,
        cmux_tag_cache::TagCache<(String, usize, Option<u64>), Arc<WindowSnapshot>, InfoTag>,
    > {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Marks every window carrying `tag` stale.
    pub(crate) fn invalidate(&self, tag: InfoTag) {
        self.lock().invalidate(tag);
    }
}

/// A record `Hub::read_processes` folds, cut to what its fold reads.
enum Folded {
    /// A `background_task_update`: the params `ProcessTable::fold` reads, no more.
    Task { at: u64, params: Value },
    /// A `process_update`'s process: `None` when it reads as none, whose seq still counts.
    Update(Option<Box<Process>>),
    /// A harness that stopped or exited, or a new one.
    Harness { at: u64 },
}

impl Folded {
    /// The record's seq and what is folded of it; `None` for a record nothing folds.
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

/// The fields of a `background_task_update`'s params `ProcessTable::fold` reads.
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
    /// The window of `recent` rows that ended before `before` (none: the first page), from the
    /// cache while it is fresh, else read from the table and cached at the stamp taken before the
    /// read: a process record logged meanwhile leaves it stale ([`WindowCache`]).
    fn cached_window(
        &self,
        session: &Session,
        recent: usize,
        before: Option<u64>,
    ) -> Arc<WindowSnapshot> {
        let key = (session.id.clone(), recent, before);
        let stamp = {
            let cache = self.process_windows.lock();
            if let Some(hit) = cache.get(&key).fresh() {
                return Arc::clone(hit);
            }
            cache.stamp()
        };
        // The first page reads the shrunk table when it answers; an older page reaches past what a
        // shrunk table holds (`whole_process_table`).
        let window = match before {
            None => self.table_recent(session, recent, None),
            Some(before) => self.whole_process_table(session).older_snapshot(recent, before),
        };
        let window = Arc::new(window);
        let tags =
            vec![InfoTag::Session(session.id.clone()), InfoTag::Processes(session.id.clone())];
        self.process_windows.lock().insert_at(key, Arc::clone(&window), tags, stamp);
        window
    }

    /// [`ProcessTable::recent_snapshot`] of the table when it answers as the whole history would
    /// ([`ProcessTable::answers_recent`]), else of the whole history read back.
    fn table_recent(&self, session: &Session, recent: usize, since: Option<u64>) -> WindowSnapshot {
        let table = self.process_table(session);
        if table.answers_recent(recent, since) {
            table.recent_snapshot(recent, since)
        } else {
            drop(table);
            self.whole_process_table(session).recent_snapshot(recent, since)
        }
    }

    /// The session's table, read from its log's copies the first time, then shrunk: it holds its
    /// running processes and the last to end ([`ProcessTable::shrink`]).
    ///
    /// The log is read with the table's lock let go: `running_processes_read` and
    /// `running_heavy_read` take that lock for every chat on each `daemon status` and row list
    /// (`host_load.rs`, `idle.rs`) and promise never to wait on a log scan. On the coordinator Mac,
    /// 2026-11-27 02:43Z to 03:20Z: a first read here waited in the store's fork view behind a cold
    /// archive commit, which waited behind a whole-log pack at background priority; it held this
    /// lock all the while, 15 of 32 tokio workers parked on it, and every acpmux delivery on the
    /// host timed out (`tools/acpmux_delivery_probe.py`, 10 missed probes). Two first reads may
    /// race: the first table put in wins and the other is dropped, and a record logged after a
    /// read is folded by its `note_process` (its seq is past the table's `through`).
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
            // The preview watches started meanwhile stay the only ones (`rebuild_processes`).
            read.watching = std::mem::take(&mut table.watching);
            *table = read;
            table.shrink(true);
        }
        table
    }

    /// The session's table holding its whole history: a shrunk one is read back from the log
    /// whole (once: it is held whole after), for a query that reaches past what it holds.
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

    /// The session's table holding the process `id`, read whole when it may be a dropped one.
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

    /// Replaces `table` with the session's whole history from its log, keeping what only this
    /// daemon knows: the stops a person asked for and the preview watches running.
    fn read_whole(&self, session: &Session, table: &mut ProcessTable) {
        let mut whole = self.read_processes(session);
        whole.watching = std::mem::take(&mut table.watching);
        whole.stopping = std::mem::take(&mut table.stopping);
        whole.held_whole = table.held_whole;
        *table = whole;
    }

    /// The session's processes as its log says: each shell's updates, then
    /// the `process_update` records, which win. A harness that stopped or
    /// exited, or a new one, outlived none of the processes before it (a
    /// power loss logs no end).
    fn read_processes(&self, session: &Session) -> ProcessTable {
        self.read_processes_from(session, None, As::Whole)
    }

    /// `read_processes`, from the table `saved` holds (its log's records through
    /// `saved.through`) when there is one: only the records after it are read.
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
        // The log's last whole record, read from its end: a head alone could be a line a crash
        // cut short, which a whole-record read skips. Read first, so a record logged meanwhile
        // that the scan below does not fold is never counted as folded.
        let mut last = 0;
        let _ = self.store.scan_back(&session.id, 0, u64::MAX, &|_, _| false, &mut |e| {
            last = e.seq;
            false
        });
        table.through = table.through.max(last);
        if !self.fold_processes(session, &mut table, after, u64::MAX, held) {
            // A record reached past what the saved or shrunk table holds: the whole log, whole.
            table = ProcessTable { loaded: true, through: last, ..ProcessTable::default() };
            self.fold_processes(session, &mut table, 0, u64::MAX, As::Whole);
        }
        table
    }

    /// Folds `session`'s records after `after` and before `before` into `table`. The kinds folded
    /// here only, from the log's copies of them (`store/kind_index.rs`): the idle sweep and a
    /// chat's first process read come here, and a long chat's log is a million records. Read
    /// back, newest first, to `after`, then folded in order: a segment with no copy yet gets one
    /// made by its lines' heads, never parsed whole (`scan_kinds` makes one by parsing every
    /// line, which an adoption of many hosted chats paid for each: `hosts_tests.rs`
    /// `adoption_reads_parse_only_the_records_they_fold`). Each record is cut to what the fold
    /// reads as it is read: a record kept whole holds its command and every other field, so a
    /// long chat's restart held every process record it ever logged, parsed (63 MB of a 1 GB
    /// chat's, `god_daemon` `chat_size_sweep`).
    /// False when a record may change a row `table` dropped ([`ProcessTable::shrink`]): it is
    /// left part folded, for the caller to fold the whole log instead (never from a whole one).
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

    /// `fold_processes`, `window` seqs of the log at a time, oldest first: what is held read back
    /// and not yet folded is one window's records, not the whole history's (a 1 GB chat's fold
    /// held 29 MB of them at its peak, `god_daemon` `chat_size_sweep`). The records are folded
    /// in the same order, so the table is the same.
    fn fold_processes_by(
        &self,
        session: &Session,
        table: &mut ProcessTable,
        after: u64,
        before: u64,
        window: u64,
        held: As,
    ) -> bool {
        // The log's last record now: the windows end at it, and the last one at `before`, so a
        // record logged meanwhile is folded as one read would fold it.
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
        // A fold of more than one window freed what it read: give those pages back once.
        if windows > 1 {
            crate::heap_return::return_freed();
        }
        whole
    }

    /// The records after `after` and before `before`, read back and folded in order.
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
            // As the live table after each record (`note_process`): a row a later record needs
            // back says so (`fold_needs_history`), and the caller folds the log whole instead.
            if held == As::Shrunk {
                table.shrink(false);
            }
        }
        true
    }

    /// `session`'s processes through record `through` (whole: no append is under way before
    /// it), from `saved` when it holds an earlier record: what an adoption checkpoint keeps.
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

    /// Reads the session's processes from its log again: a daemon that adopted a running host
    /// lists them again (`hosts.rs`). From the table `saved` holds (an adoption checkpoint's),
    /// only the records after it are read.
    pub(super) fn rebuild_processes_from(&self, session: &Session, saved: Option<SavedProcesses>) {
        let mut table = self.read_processes_from(session, saved, As::Shrunk);
        table.shrink(true);
        let mut slot = session.processes.lock().unwrap_or_else(|e| e.into_inner());
        // The preview watches still run: they stay the only ones.
        table.watching = std::mem::take(&mut slot.watching);
        *slot = table;
        drop(slot);
        self.process_windows.invalidate(InfoTag::Session(session.id.clone()));
    }

    /// A logged `background_task_update` (`tap.rs`), the session's own or a
    /// subagent's, with the output file taken off it: a change is logged as
    /// `process_update`.
    ///
    /// Answers the end it folded when the harness asked for it to be brought to the chat
    /// ([`HarnessEnd`]); a record the table had folded already (a log read back) answers none.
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
                // A row it ended may take the table past what it holds; its update is logged
                // first (`log` below reads the row by its slot).
                let changed = i.map(|i| table.log(i));
                ended = changed.as_ref().and_then(|p| HarnessEnd::of(p, params));
                table.shrink(false);
                changed
            } else {
                // The first read of the log folded this record already: its
                // change is logged here, once. The log has no output file,
                // so it is kept here.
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

    /// How many of the session's background processes run (reading its log once if this
    /// daemon has not yet).
    pub(super) fn running_processes(&self, session: &Session) -> usize {
        self.process_table(session).running.len()
    }

    /// The session's running background processes as a move would interrupt them
    /// (`move_interrupts.rs`): `(command, description, cwd, started_at, preview port)`.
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

    /// How many of the session's background processes run, from a table this
    /// daemon has read already: never a log scan (`host_load.rs` asks for every chat).
    pub(super) fn running_processes_read(&self, session: &Session) -> usize {
        let table = session.processes.lock().unwrap_or_else(|e| e.into_inner());
        table.running.len()
    }

    /// The heaviest known build or test the session's running background processes run
    /// (`host_load::classify_command`), from a table this daemon has read already, as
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

    /// `_acpmux/process/list`: the session's processes; without one, those of
    /// every chat whose processes this daemon has read (any chat that ran one
    /// since it started, or that it adopted).
    pub fn list_processes(&self, session: Option<&Session>) -> Value {
        if let Some(session) = session {
            self.bg_reconcile(session);
        }
        // Taking the snapshot is the only operation that needs the process-table lock.
        // File metadata reads and JSON conversion must not hold it: process updates
        // from a running harness need to acquire the same mutex.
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

    /// `_acpmux/process/list` with no page (`limit`), as a client reads it: [`Self::list_processes`]
    /// cut to the newest processes that fit one reply ([`PROCESS_PAGE_BUDGET`]), in the order they
    /// started, with `omitted`, how many older ones it left out, when any. Across every chat
    /// (no `session`) the newest are by start. Only the rows it keeps have their output file's
    /// size read and are serialized: its cost is the reply's, however long the history.
    pub(crate) fn list_processes_reply(&self, session: Option<&Session>) -> Value {
        match session {
            Some(session) => self.bg_reconcile(session),
            // Every chat whose table this daemon read: a chat with no live daemon row reads nothing.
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

    /// `_acpmux/process/list {sessionId, recent, endedWithin?}`, what a chat's page holds: every
    /// process still running, the `recent` that ended last and every one that ended in the last
    /// `endedWithin` ms ([`ProcessTable::recent_snapshot`]), cut to one reply by [`recent_values`],
    /// with `omitted` counting every one left out, `endedBefore` the end that splits them, and
    /// `recent` echoed, so a client knows this acpmux read it (an older one ignores the key and
    /// answers its unpaged list). A god chat's tens of thousands of ended shells stay in the
    /// daemon, not in the page's heap.
    pub(crate) fn list_recent_processes(
        &self,
        session: &Session,
        recent: usize,
        ended_within: Option<u64>,
    ) -> Result<Value, RpcError> {
        self.bg_reconcile(session);
        let since = ended_within.map(|within| now_ms().saturating_sub(within));
        // The cached window splits at the `recent` newest ends; one that ended within `endedWithin`
        // past that split widens it, a read the cache does not hold (a burst of over `recent` ends
        // in the window's minute).
        let window = self.cached_window(session, recent, None);
        let (processes, older, cutoff) = match since {
            Some(since) if since < window.2 => self.table_recent(session, recent, Some(since)),
            _ => (*window).clone(),
        };
        recent_values(processes, older, cutoff, recent, PROCESS_PAGE_BUDGET, output_len)
    }

    /// `_acpmux/process/list {sessionId, recent, endedBefore}`: the next older page of a recent
    /// read ([`ProcessTable::older_snapshot`]), as [`Self::list_recent_processes`] replies: `omitted`
    /// how many ended before this page, `endedBefore` the end that splits them (absent once none
    /// is left). Session Info's finished list reads it as it scrolls to its end.
    pub(crate) fn list_older_processes(
        &self,
        session: &Session,
        recent: usize,
        before: u64,
    ) -> Result<Value, RpcError> {
        let (processes, older, cutoff) =
            (*self.cached_window(session, recent, Some(before))).clone();
        recent_values(processes, older, cutoff, recent, PROCESS_PAGE_BUDGET, output_len)
    }

    /// `_acpmux/process/list {sessionId, calls}`: the processes those tool calls started, however
    /// old ([`call_values`]). The agent pane holds only the recent ones and reads these for the
    /// calls its transcript shows, so a shell the transcript names is the registry's record there
    /// and its counts stay the whole history's.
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

    /// Optional byte-bounded process-list pages, scoped to one session. The caller
    /// passes the last id it received, never a numeric offset that can shift.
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

    /// `_acpmux/process/tail`: up to `max` bytes (at most 1 MiB; default
    /// 64 KiB) of the process's output from byte `from` (default: its last
    /// `max`). `eof`: the process ended and this read reached the end of
    /// its output. A file Claude Code has not named or written yet reads
    /// empty. A Codex process is refused: its output is not kept yet.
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

    /// `_acpmux/process/kill`: asks Claude Code to stop the process
    /// (`stop_task`), or Codex (`thread/backgroundTerminals/terminate`); its
    /// end arrives as a `process_update`. One that already ended is left
    /// alone. Never starts a harness: with none running, the
    /// process ended with it and is `lost`.
    pub async fn kill_process(&self, id: &str) -> Result<Value, RpcError> {
        let unknown = || unknown_process(id);
        let session = self.process_session(id)?;
        // A daemon task stops through its runner, whatever the harness (`bg_registry.rs`).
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
        // Codex: the app-server's terminate (`codex_app_server/background.rs`),
        // on the thread that runs it (a subagent's session is its thread).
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

    /// How long Ctrl-B waits for Claude Code's `background_tasks` answer
    /// (`STOP_TIMEOUT` until set; tests shorten it).
    pub fn set_background_timeout(&self, timeout: std::time::Duration) {
        *self.background_timeout.lock().unwrap_or_else(|e| e.into_inner()) = timeout;
    }

    /// `_acpmux/process/background` (Ctrl-B): asks Claude Code to move the
    /// chat's running work to the background (`background_tasks`): the task
    /// tool call `tool` started, or every foreground task. What moved
    /// arrives as `process_update`s with origin `user_backgrounded`. Codex
    /// moves long commands there itself, and other agents have no such
    /// request: refused. With no turn running, nothing runs in the
    /// foreground: `backgrounded: false`, and Claude Code is not asked.
    pub async fn background_work(&self, key: &str, tool: Option<&str>) -> Result<Value, RpcError> {
        self.background_session(&self.resolve(key)?, tool, false).await
    }

    /// [`Self::background_work`] for `session`. `auto`: acpmux moves it on its own
    /// (`auto_background.rs`), not the person, so what moves keeps origin `auto_backgrounded`.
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
                // Logged, so an answer that comes later shows as Claude Code's delay, not
                // hidden behind this wait (bg-8 of Leo's chat: 10 s here, 195.9 s to answer).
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

/// Whether `_acpmux/process/background` moves the foreground work of a
/// chat whose harness started as `kind`: Claude Code (claude-stdio), whatever
/// its profile's name (the `cmux` model router's too). Decided at each start
/// (`Session::backgrounds_work`), so a config write or reload never flips it;
/// every session summary says it (`backgroundsWork`), so a client offers
/// Ctrl-B exactly where this takes it.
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
