//! A host's own end once no daemon controls it (`OrphanExit`, `SpawnSpec::orphan_exit`): hosts
//! outlive their daemon on purpose, but one whose daemon never comes back ran forever. Part of
//! the host's event loop (`host.rs`): after every event `orphan_follow` starts or ends the wait;
//! its end and the census's answer come back as `Event::Orphan` through `orphan_look`.

use super::*;
use crate::antigravity_transcript::{ChildState, TranscriptTail};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

/// Cap on remembered Antigravity subagents (`conv_id -> (toolCallId, log_path, tail)`) so a
/// follow-up `send_message` can re-activate a previously settled child without unbounded growth.
const MAX_AGY_KNOWN: usize = 256;
/// Cap on pending Antigravity `manage_subagents` inputs awaiting their completion update.
const MAX_AGY_PENDING_MANAGE: usize = 64;

/// The harness group's time between SIGTERM and SIGKILL when a host ends on its own
/// ([`OrphanExit`]), as at the daemon's shutdown (`hub/shutdown.rs` `SHUTDOWN_GRACE`).
const ORPHAN_END_GRACE: std::time::Duration = std::time::Duration::from_secs(2);

/// How long an ended host waits for a connection that has not said hello yet: a controller's
/// own wait for the answer (`link::connect`).
const HELLO_LINGER: std::time::Duration = std::time::Duration::from_secs(5);

/// How long the end of the harness group waits for a blocking thread to read the process tree
/// before it reads it on the event loop itself ([`blocking_or_inline`]).
// timeout: a blocking thread that never comes (a pids cap at its spawn) must not wedge the host.
const TREE_READ_WAIT: std::time::Duration = std::time::Duration::from_secs(1);

/// `work` on a blocking thread, or inline on the caller's task once `wait` passed with no thread
/// taking it. A host's runtime has one thread of its own: its one blocking thread waits on the
/// harness for its whole life (`wait_exit_unreaped`), so any other blocking work needs a new one.
/// When that thread cannot be made (EAGAIN under a cgroup's `pids.max`), tokio queues the work
/// until a thread is free, which here is never: the event loop stopped for good, and every daemon
/// that connected after waited on a hello no one read.
pub(super) async fn blocking_or_inline<T, F>(wait: std::time::Duration, work: F) -> T
where
    T: Send + 'static,
    F: Fn() -> T + Send + Sync + 'static,
{
    let work = Arc::new(work);
    let queued = work.clone();
    match tokio::time::timeout(wait, tokio::task::spawn_blocking(move || queued())).await {
        Ok(Ok(value)) => value,
        // A panic, or no thread in time: the queued copy, if it ever runs, only reads.
        Ok(Err(_)) | Err(_) => {
            tracing::warn!("no blocking thread within {wait:?}; reading on the event loop");
            work()
        }
    }
}

/// What a host with no controller still holds for a next daemon ([`OrphanExit`]).
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
struct Pending {
    /// Requests the controller sent the harness with no answer yet: a turn in flight among them.
    requests: usize,
    /// Fenced lines queued for the harness whose receipt is not logged yet.
    unwritten: usize,
    /// Entries no controller logged that a next daemon needs (`needs_a_daemon`).
    unlogged: usize,
    /// Claude Code runs a subagent or a background shell, or a carry holds its output.
    translator: bool,
    /// Live in-process non-Claude subagents tracked from ACP updates and Antigravity tool calls.
    subagents: usize,
    /// Connections that have not said hello yet: a next daemon's, perhaps.
    connections: usize,
}

impl Pending {
    fn none(&self) -> bool {
        *self == Self::default()
    }
}

/// What a host with no controller does next ([`OrphanExit`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum OrphanStep {
    /// Look again after this long.
    Wait(std::time::Duration),
    /// The wait is over and nothing is pending: list what runs under the harness, then end.
    Census,
}

/// The policy ([`OrphanExit`]): `alone` is how long no controller has been connected, `wait`
/// the host's wait. A busy agent is looked at again a whole wait later.
fn orphan_step(
    wait: std::time::Duration,
    alone: std::time::Duration,
    pending: Pending,
) -> OrphanStep {
    if alone < wait {
        OrphanStep::Wait(wait.saturating_sub(alone))
    } else if !pending.none() {
        OrphanStep::Wait(wait)
    } else {
        OrphanStep::Census
    }
}

/// Whether a next daemon needs `entry` in its log: all but stderr lines, the harness's raw lines
/// kept beside their translation (`Tap` `in`), and its exit, which a daemon that finds no host
/// learns anyway (it loads the chat idle).
pub(super) fn needs_a_daemon(entry: &Entry) -> bool {
    !matches!(entry, Entry::Err { .. } | Entry::Exit { .. } | Entry::Tap { dir: TapDir::In, .. })
}

/// Whether a hello that came while the host ends its harness still waits (one rule, for
/// holding a new hello and for answering the held ones):
/// - until the exit entry is in the log (`exit_in`): the waiter task marks the leader reaped
///   before the main loop logs the exit (which also waits for the harness's output to close), so
///   a reaped leader is not yet an exit a daemon can read;
/// - not once the end stopped waiting for the exit (`given_up`, `end_by`): no daemon is left
///   unanswered;
/// - not once the leader is reaped while its output is held back by the buffer cap
///   (`reaped_and_held_back`): only a daemon draining that output lets the exit entry come.
pub(super) fn hello_waits(exit_in: bool, given_up: bool, reaped_and_held_back: bool) -> bool {
    !exit_in && !given_up && !reaped_and_held_back
}

/// One active Antigravity (`agy acp`) subagent tracked in `Orphan` so an orphaned host does not
/// kill its harness while an in-process child conversation is still running.
#[derive(Debug, Clone)]
struct AgySubagent {
    conv_id: Option<String>,
    log_path: Option<PathBuf>,
    tail: TranscriptTail,
}

/// A host's own end ([`OrphanExit`]), and what it tracks for it.
#[derive(Default)]
pub(super) struct Orphan {
    /// Since when no controller is connected.
    since: Option<std::time::Instant>,
    /// The generation of the wait or census running: a controller's hello moves it on.
    generation: u64,
    /// The end began.
    ending: bool,
    /// The entry count when the census started: a line that came while it ran keeps the host.
    census_at: u64,
    /// The census said clear, and its answer went round the event queue once more, so every
    /// event any task sent before it (a line, a connection) is handled before the end.
    confirming: bool,
    /// Hellos that came while the harness ends, answered once its exit entry is in: no daemon
    /// starts a turn on a harness that is ending, and each reads the exit.
    held: Vec<(u64, ControllerFrame)>,
    /// When the end gives up waiting for the harness's exit entry (output held back by the
    /// buffer cap with no daemon to drain it can keep it out for good).
    end_by: Option<std::time::Instant>,
    /// Once the exit is in: until when the host waits for a daemon to log what is left.
    linger_until: Option<std::time::Instant>,
    /// Requests the controller sent the harness with no answer yet, by id (its JSON text).
    open: HashSet<String>,
    /// Open `session/load`, `session/resume`, or `session/fork` request ids: `session/update`
    /// notifications arriving while any of these is open are replayed history, not live subagents.
    replaying: HashSet<String>,
    /// Live non-Claude native ACP subagents (`subagent_spawned` / `subagent_progress` until a
    /// terminal `subagent_state_update`), by `subagentSessionId`.
    active_subagents: HashSet<String>,
    /// Live Antigravity (`agy acp`) subagents (`invoke_subagent`), keyed by spawning `toolCallId`.
    agy_subagents: HashMap<String, AgySubagent>,
    /// Previously seen Antigravity subagents (`conv_id -> (toolCallId, log_path, tail)`) so a
    /// follow-up `send_message` targeting `conv_id` re-activates them without re-reading old lines.
    agy_known: HashMap<String, (String, Option<PathBuf>, TranscriptTail)>,
    /// Pending `manage_subagents` tool inputs (`toolCallId -> input`) for follow-up completions.
    agy_pending_manage: HashMap<String, Value>,
    /// Fenced lines queued for the harness whose receipt is not logged yet.
    pub(super) unwritten: usize,
    /// The ACP `mcpServers` the controller last opened a session with: the census counts them as
    /// the harness's own.
    pub(super) given_servers: Option<Value>,
}

impl Orphan {
    /// Holds connection `id`'s hello `frame` while the harness ends and its exit entry is not in
    /// the log yet ([`hello_waits`]): true when it is held, to be answered once it no longer waits.
    pub(super) fn hold_hello(&mut self, id: u64, frame: &ControllerFrame, waits: bool) -> bool {
        let held = self.ending && waits;
        if held {
            self.held.push((id, frame.clone()));
        }
        held
    }

    /// A line from the controller: a request waits for its answer, and a session opened with
    /// MCP servers names them.
    pub(super) fn note_request(&mut self, message: &Message) {
        let Message::Request { id, method, params } = message else { return };
        let key = id.to_string();
        self.open.insert(key.clone());
        if matches!(method.as_str(), "session/load" | "session/resume" | "session/fork") {
            self.replaying.insert(key);
        }
        if matches!(
            method.as_str(),
            "session/new" | "session/load" | "session/resume" | "session/fork"
        ) && let Some(servers) = params.as_ref().and_then(|p| p.get("mcpServers"))
        {
            self.given_servers = Some(servers.clone());
        }
    }

    /// An entry for the controller: an answer from the harness settles its request, and for
    /// non-Claude harnesses (`track_subagents == true`) ACP subagent notifications and Antigravity
    /// subagent tool calls update the live in-process subagent set.
    pub(super) fn note_entry(&mut self, entry: &Entry, track_subagents: bool) {
        // In-process children cannot outlive the harness. Even a missing transcript or
        // lost final state must not strand this host waiting for a controller after exit.
        if matches!(entry, Entry::Exit { .. }) {
            self.active_subagents.clear();
            self.agy_subagents.clear();
            return;
        }
        let Entry::In { msg } = entry else { return };
        if msg.get("method").is_none()
            && let Some(id) = msg.get("id")
        {
            let key = id.to_string();
            self.open.remove(&key);
            self.replaying.remove(&key);
            if self.open.is_empty() {
                // Foreground `invoke_subagent` calls without a child `conversationId` end with
                // the parent turn (`subagents_antigravity.rs`).
                self.agy_subagents.retain(|_, sub| sub.conv_id.is_some());
            }
            return;
        }
        if !track_subagents || !self.replaying.is_empty() {
            return;
        }
        if msg.get("method").and_then(Value::as_str) != Some("session/update") {
            return;
        }
        let Some(update) = msg.pointer("/params/update") else { return };
        match update.get("sessionUpdate").and_then(Value::as_str) {
            Some("subagent_spawned" | "subagent_progress") => {
                if let Some(id) = update
                    .get("subagentSessionId")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    self.active_subagents.insert(id.to_owned());
                }
            }
            Some("subagent_state_update") => {
                if let Some(id) = update
                    .get("subagentSessionId")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    let state = update.get("state").and_then(Value::as_str).unwrap_or("completed");
                    if matches!(state, "completed" | "failed" | "cancelled" | "canceled") {
                        self.active_subagents.remove(id);
                    } else if matches!(state, "running" | "in_progress" | "pending") {
                        self.active_subagents.insert(id.to_owned());
                    }
                }
            }
            Some("tool_call" | "tool_call_update") => self.note_agy_tool(update),
            _ => {}
        }
    }

    /// Number of tracked live non-Claude in-process subagents.
    pub(super) fn active_subagent_count(&self) -> usize {
        self.active_subagents.len() + self.agy_subagents.len()
    }

    fn note_agy_tool(&mut self, update: &Value) {
        let name = update.get("name").and_then(Value::as_str);
        let call = update.get("toolCallId").and_then(Value::as_str);
        match name {
            Some("invoke_subagent") => self.note_agy_invoke(update),
            Some("send_message") => self.note_agy_send_message(update),
            Some("manage_subagents") => self.note_agy_manage(update),
            Some(_) => {}
            None => {
                let Some(call) = call else { return };
                if self.agy_pending_manage.contains_key(call) {
                    self.note_agy_manage(update);
                } else if self.agy_subagents.contains_key(call) {
                    self.note_agy_invoke(update);
                }
            }
        }
    }

    fn note_agy_invoke(&mut self, update: &Value) {
        let Some(call) = update.get("toolCallId").and_then(Value::as_str) else { return };
        let status = update.get("status").and_then(Value::as_str);
        if matches!(status, Some("failed" | "cancelled")) {
            self.agy_subagents.remove(call);
            return;
        }
        let conv_id = crate::subagents::antigravity::extract_conversation_id(update);
        let log_path = crate::subagents::antigravity::extract_log_path(update);
        let entry = self.agy_subagents.entry(call.to_owned()).or_insert_with(|| AgySubagent {
            conv_id: None,
            log_path: None,
            tail: TranscriptTail::default(),
        });
        if let Some(cid) = conv_id {
            entry.conv_id = Some(cid);
        }
        if let Some(path) = log_path {
            entry.log_path = Some(path);
        }
        if let Some(cid) = entry.conv_id.clone() {
            if self.agy_known.len() >= MAX_AGY_KNOWN && !self.agy_known.contains_key(&cid) {
                self.agy_known.clear();
            }
            self.agy_known
                .insert(cid, (call.to_owned(), entry.log_path.clone(), entry.tail.clone()));
        } else if status == Some("completed") {
            // No conversationId means the foreground invocation already finished.
            self.agy_subagents.remove(call);
        }
    }

    fn note_agy_send_message(&mut self, update: &Value) {
        if update.get("status").and_then(Value::as_str) == Some("failed") {
            return;
        }
        let input = agy_tool_input(update);
        let Some(recipient) = agy_text(input, "Recipient").or_else(|| agy_text(input, "recipient"))
        else {
            return;
        };
        let recipient = recipient.trim();
        if let Some((_, active)) = self
            .agy_subagents
            .iter_mut()
            .find(|(call, s)| call.as_str() == recipient || s.conv_id.as_deref() == Some(recipient))
        {
            active.tail.mark_running();
            return;
        }
        if let Some((cid, (call_id, log_path, tail))) = self
            .agy_known
            .get_key_value(recipient)
            .or_else(|| self.agy_known.iter().find(|(_, (call, _, _))| call == recipient))
        {
            let mut tail = tail.clone();
            tail.mark_running();
            self.agy_subagents.insert(
                call_id.clone(),
                AgySubagent { conv_id: Some(cid.clone()), log_path: log_path.clone(), tail },
            );
        }
    }

    fn note_agy_manage(&mut self, update: &Value) {
        let call = update.get("toolCallId").and_then(Value::as_str);
        let status = update.get("status").and_then(Value::as_str);
        let input = agy_tool_input(update);
        if matches!(status, Some("in_progress" | "pending")) {
            if let (Some(call), Some(input)) = (call, input) {
                if self.agy_pending_manage.len() >= MAX_AGY_PENDING_MANAGE
                    && !self.agy_pending_manage.contains_key(call)
                {
                    self.agy_pending_manage.clear();
                }
                self.agy_pending_manage.insert(call.to_owned(), input.clone());
            }
            return;
        }
        if status == Some("failed") {
            if let Some(call) = call {
                self.agy_pending_manage.remove(call);
            }
            return;
        }
        if status != Some("completed") {
            return;
        }
        let saved = call.and_then(|c| self.agy_pending_manage.remove(c));
        let input = input.or(saved.as_ref());
        let Some(action) = agy_text(input, "Action").or_else(|| agy_text(input, "action")) else {
            return;
        };
        match action {
            "kill" => {
                let Some(ids) = input
                    .and_then(|v| v.get("ConversationIds").or_else(|| v.get("conversationIds")))
                    .and_then(Value::as_array)
                else {
                    return;
                };
                let targets: HashSet<&str> =
                    ids.iter().filter_map(Value::as_str).map(str::trim).collect();
                self.agy_subagents.retain(|call_id, sub| {
                    !targets.contains(call_id.as_str())
                        && !sub.conv_id.as_deref().is_some_and(|cid| targets.contains(cid))
                });
            }
            "kill_all" => {
                self.agy_subagents.clear();
            }
            _ => {}
        }
    }

    fn apply_agy_probes(&mut self, results: Vec<(String, AgySubagent, bool)>) {
        for (call, sub, finished) in results {
            if finished {
                self.agy_subagents.remove(&call);
                if let Some(cid) = sub.conv_id
                    && let Some(known) = self.agy_known.get_mut(&cid)
                {
                    known.2 = sub.tail;
                }
            } else if let Some(entry) = self.agy_subagents.get_mut(&call) {
                entry.tail = sub.tail;
            }
        }
    }

    /// Synchronously polls active Antigravity subagents' `transcript.jsonl` files against
    /// `brain_dirs` and settles any that have completed, failed, or been cancelled on disk.
    #[cfg(test)]
    pub(super) fn reconcile_agy_with_dirs(&mut self, brain_dirs: &[PathBuf]) {
        self.apply_agy_probes(poll_agy_probes(&self.agy_subagents, brain_dirs));
    }
}

fn agy_tool_input(update: &Value) -> Option<&Value> {
    update.get("rawInput").filter(|v| v.is_object()).or_else(|| update.get("args"))
}

fn agy_text<'a>(v: Option<&'a Value>, key: &str) -> Option<&'a str> {
    v.and_then(|v| v.get(key)).and_then(Value::as_str).filter(|s| !s.is_empty())
}

fn agy_brain_dirs(env: &[(String, String)]) -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    let mut push_home = |home: &Path| {
        for rel in [".gemini/antigravity-cli/brain", ".gemini/antigravity/brain"] {
            let dir = home.join(rel);
            if !dirs.contains(&dir) {
                dirs.push(dir);
            }
        }
    };
    if let Some((_, home)) = env.iter().find(|(k, _)| k == "HOME")
        && !home.is_empty()
    {
        push_home(Path::new(home));
    }
    if let Some(home) = dirs::home_dir() {
        push_home(&home);
    }
    dirs
}

fn open_agy_transcript(
    log_path: Option<&Path>,
    conv_id: Option<&str>,
    brain_dirs: &[PathBuf],
) -> Option<std::fs::File> {
    if let Some(path) = log_path
        && let Ok(file) = std::fs::File::open(path)
    {
        return Some(file);
    }
    let cid = conv_id.filter(|id| crate::subagents::antigravity::is_plain_id(id))?;
    for dir in brain_dirs {
        let path = dir.join(cid).join(".system_generated/logs/transcript.jsonl");
        if let Ok(file) = std::fs::File::open(&path) {
            return Some(file);
        }
    }
    None
}

fn poll_agy_probes(
    probes: &HashMap<String, AgySubagent>,
    brain_dirs: &[PathBuf],
) -> Vec<(String, AgySubagent, bool)> {
    probes
        .iter()
        .filter_map(|(call, sub)| {
            let mut file =
                open_agy_transcript(sub.log_path.as_deref(), sub.conv_id.as_deref(), brain_dirs)?;
            let mut sub = sub.clone();
            sub.tail.poll_file(&mut file, None).ok()?;
            // A bounded read can end on an earlier turn's DONE while a newer turn is
            // still unread, even if it is just a partially written next line.
            let finished = !matches!(sub.tail.snapshot().state, ChildState::Running)
                && sub.tail.caught_up(&file);
            Some((call.clone(), sub, finished))
        })
        .collect()
}

impl State {
    /// Note the processes under this host before its harness group is
    /// ended, while the harness still parents what it moved out of it.
    pub(super) fn note_under(&mut self) {
        for p in super::super::tree::host_descendants(&self.under_roots()) {
            if !self.under.contains(&p) {
                self.under.push(p);
            }
        }
    }

    /// The nonce the harness was started with (its `HOST_MARK`): this host's, or the first host's
    /// when this one took the harness over (`custody.rs`).
    pub(super) fn harness_mark(&self) -> String {
        self.holder
            .as_ref()
            .and_then(|h| h.adopt.as_ref())
            .and_then(|a| a.harness_mark.clone())
            .unwrap_or_else(|| self.record.start_nonce.clone())
    }

    /// Once the harness has ended, end what it started that left both its group and the tree
    /// this host last saw: a daemon that double-forked or setsid'd and was reparented to launchd
    /// (an MCP server's headless Chrome and its crashpad handler, a server's detached helpers).
    /// Each still carries the harness's `HOST_MARK` nonce, random per harness start, so it ends
    /// with the harness it came from, as `end_left_behind` ends it for a host that died; a
    /// process another chat or the daemon started carries no such nonce (`codex_pool_env.rs`
    /// `chats_own`). Before, a stopped or paused session left these running for days: a
    /// customer's 21 chrome-devtools-mcp and headless Chrome trees, about 8 GB, after their
    /// sessions ended. Nothing while the harness lives: its processes are its own then.
    pub(super) async fn end_marked(&self) {
        if self.leader_alive.load(std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        let scope = self.harness_scope.clone().flatten();
        if let Some(why) = crate::agent::end_scope(scope).await {
            super::note(&super::signals_log(&self.spec.hosts_dir), &self.record.session_id, &why);
        }
        let mark = self.harness_mark();
        blocking_or_inline(TREE_READ_WAIT, move || {
            let left = super::super::tree::marked(super::super::HOST_MARK, &mark);
            super::super::tree::kill_still_running(&left);
        })
        .await;
    }

    /// Where the processes under this host's harness hang: this host, and a replacement host's
    /// harness, which is not its child (`custody.rs`).
    fn under_roots(&self) -> Vec<(u32, Option<u32>)> {
        // Becoming a subreaper must not make an unrelated, deliberately
        // detached server ours to kill. Snapshot only the live harness
        // subtree. A reparented process still in the harness group is
        // already covered by the group signal.
        #[cfg(target_os = "linux")]
        if let Some(pid) = self.record.harness_pid
            && super::descendants::holds(pid)
        {
            return vec![(std::process::id(), Some(pid))];
        }
        let mut roots = vec![(std::process::id(), None)];
        if self.holder.as_ref().is_some_and(|h| h.adopt.is_some())
            && let Some(pid) = self.record.harness_pid
        {
            roots.push((pid, None));
        }
        roots
    }

    /// End the harness group: SIGTERM, then SIGKILL after `grace` (`ControllerFrame::Terminate`).
    /// The exit entry is the sign that it ended.
    pub(super) async fn terminate_group(&mut self, grace: std::time::Duration) {
        if let Some(pg) =
            self.pgid.filter(|_| self.leader_alive.load(std::sync::atomic::Ordering::SeqCst))
        {
            let roots = self.under_roots();
            self.under = blocking_or_inline(TREE_READ_WAIT, move || {
                super::super::tree::host_descendants(&roots)
            })
            .await;
            // SAFETY: the harness leads this process group.
            unsafe { libc::killpg(pg, libc::SIGTERM) };
            let alive = self.leader_alive.clone();
            // A bounded kill deadline, not synchronization: the exit
            // entry is the signal that the harness ended.
            tokio::spawn(async move {
                tokio::time::sleep(grace).await;
                if alive.load(std::sync::atomic::Ordering::SeqCst) {
                    // SAFETY: the leader is unreaped, so the group is ours.
                    unsafe { libc::killpg(pg, libc::SIGKILL) };
                }
            });
        }
    }

    /// Whether a hello during the end still waits ([`hello_waits`]), from this host's state.
    pub(super) fn hello_waits(&self) -> bool {
        let reaped = !self.leader_alive.load(std::sync::atomic::Ordering::SeqCst);
        let given_up = self.orphan.end_by.is_some_and(|by| std::time::Instant::now() >= by);
        hello_waits(self.exit_h.is_some(), given_up, reaped && self.output_held_back())
    }

    /// Reconciles active Antigravity subagents against their `transcript.jsonl` files off the
    /// event loop so settled children do not keep an orphaned host alive forever.
    async fn reconcile_agy_subagents(&mut self) {
        let probes = self.orphan.agy_subagents.clone();
        if probes.is_empty() {
            return;
        }
        let brain_dirs = agy_brain_dirs(&self.spec.env);
        let results =
            blocking_or_inline(TREE_READ_WAIT, move || poll_agy_probes(&probes, &brain_dirs)).await;
        self.orphan.apply_agy_probes(results);
    }

    /// What this host still holds for a next daemon ([`Pending`]).
    async fn pending(&self) -> Pending {
        let translator = !self.held.is_empty()
            || match &self.translator {
                Some(tr) => tr.holding().is_some() || tr.runs_background_work().await,
                None => false,
            };
        Pending {
            requests: self.orphan.open.len(),
            unwritten: self.orphan.unwritten,
            unlogged: self.entries.iter().filter(|e| e.needed).count(),
            translator,
            subagents: self.orphan.active_subagent_count(),
            connections: 0,
        }
    }

    /// As the host starts serving and after every event: a controller's hello ends the wait (its
    /// generation moves on); its absence starts one ([`OrphanExit`]). True once the host's own
    /// end is done: the harness exited and no controller is there to log it. A daemon that
    /// connected while the harness ended is answered once its exit entry is in (`hold_hello`): it logs
    /// the rest and the exit, as of a harness that crashed, and the host then ends as every host
    /// does (`finished`). A connection that has not said hello yet gets [`HELLO_LINGER`]; what
    /// the harness wrote as it ended that a next daemon needs gets the whole wait again, for a
    /// daemon to come and log it, and is then let go. An exit entry that never comes (output
    /// the buffer cap holds back) is waited for as long (`end_by`): the host never runs on for
    /// good.
    pub(super) async fn orphan_follow(&mut self, events: &mpsc::Sender<Event>) -> bool {
        if self.orphan.ending {
            if !self.hello_waits() {
                for (id, hello) in std::mem::take(&mut self.orphan.held) {
                    self.on_frame(id, Some(hello)).await;
                }
            }
            if self.controller.is_some() {
                return false;
            }
            let now = std::time::Instant::now();
            if self.exit_h.is_none() {
                return self.orphan.end_by.is_some_and(|by| now >= by);
            }
            let unlogged = self.entries.iter().any(|e| e.needed);
            if self.pending_conns.is_empty() && !unlogged {
                return true;
            }
            let until = match self.orphan.linger_until {
                Some(until) => until,
                None => {
                    let after =
                        if unlogged { self.orphan_idle().max(HELLO_LINGER) } else { HELLO_LINGER };
                    self.orphan_wait(events, after);
                    *self.orphan.linger_until.insert(now + after)
                }
            };
            return now >= until;
        }
        let Some(exit) = &self.spec.orphan_exit else { return false };
        if self.controller.is_some() {
            if self.orphan.since.take().is_some() {
                self.orphan.generation = self.orphan.generation.wrapping_add(1);
            }
        } else if self.orphan.since.is_none() && !self.orphan.ending {
            let wait = std::time::Duration::from_millis(exit.idle_ms);
            self.orphan.since = Some(std::time::Instant::now());
            self.orphan_wait(events, wait);
        }
        false
    }

    /// Look again after `after`, unless a controller says hello first.
    fn orphan_wait(&self, events: &mpsc::Sender<Event>, after: std::time::Duration) {
        let (events, generation) = (events.clone(), self.orphan.generation);
        // task-owner: one bounded wait; a hello makes its generation stale, the runtime ends it
        // with the host.
        tokio::spawn(async move {
            tokio::time::sleep(after).await;
            let _ = events.send(Event::Orphan(generation, None)).await;
        });
    }

    /// A wait with no controller ended (`census`: the census's answer once it ran): wait again,
    /// run the census, or end the harness and the host ([`OrphanExit`]). One of an older
    /// `generation` is stale: a controller said hello since.
    pub(super) async fn orphan_look(
        &mut self,
        events: &mpsc::Sender<Event>,
        generation: u64,
        census: Option<bool>,
    ) {
        let (Some(exit), Some(since)) = (self.spec.orphan_exit.clone(), self.orphan.since) else {
            return;
        };
        // While the end runs a wait only wakes the loop: `orphan_follow` reads its deadlines.
        if self.orphan.ending {
            return;
        }
        if generation != self.orphan.generation || self.controller.is_some() {
            return;
        }
        let wait = std::time::Duration::from_millis(exit.idle_ms);
        // Checked again on the census's answer, and on its round of the event queue: an entry or
        // a connection that came meanwhile keeps the host (a connection that has not said hello
        // yet may be a next daemon's). From here to the group's SIGTERM no other event is handled.
        self.reconcile_agy_subagents().await;
        let mut pending = self.pending().await;
        pending.connections = self.pending_conns.len();
        pending.unlogged = pending
            .unlogged
            .saturating_add(usize::from(census.is_some() && self.next_h != self.orphan.census_at));
        if let OrphanStep::Wait(after) = orphan_step(wait, since.elapsed(), pending) {
            self.orphan_wait(events, after);
            return;
        }
        let leader = self.leader_alive.load(std::sync::atomic::Ordering::SeqCst);
        match (census, self.record.harness_pid) {
            // Nothing runs that a census could find: the harness already ended.
            _ if !leader => self.orphan_end(events).await,
            (Some(true), _) if self.orphan.confirming => self.orphan_end(events).await,
            // Other tasks' events sent before the census's answer may wait behind it (tokio's
            // queue orders each sender, not all of them): one more round lets them in first.
            (Some(true), _) => {
                self.orphan.confirming = true;
                let (events, generation) = (events.clone(), self.orphan.generation);
                // task-owner: one send; the runtime ends it with the host.
                tokio::spawn(async move {
                    let _ = events.send(Event::Orphan(generation, Some(true))).await;
                });
            }
            // Something else runs under it (a dev server it left), or it can not tell.
            (Some(false), _) | (None, None) => self.orphan_wait(events, wait),
            (None, Some(pid)) => {
                (self.orphan.census_at, self.orphan.confirming) = (self.next_h, false);
                let given = self.orphan.given_servers.clone();
                let (events, generation) = (events.clone(), self.orphan.generation);
                // task-owner: one census, bounded by its own budget (`hub/idle_census.rs`).
                tokio::spawn(async move {
                    let clear = crate::sidecar_census::host_census(pid, exit, given).await;
                    let _ = events.send(Event::Orphan(generation, Some(clear))).await;
                });
            }
        }
    }

    /// No daemon controlled this host for its wait and its agent is idle: end the harness
    /// group as `Terminate` does; the host ends once its exit is in (`serve`).
    async fn orphan_end(&mut self, events: &mpsc::Sender<Event>) {
        tracing::info!("no daemon came back for this host's wait and its agent is idle; ending it");
        self.orphan.ending = true;
        let by = ORPHAN_END_GRACE.saturating_add(self.orphan_idle().max(HELLO_LINGER));
        self.orphan.end_by = Some(std::time::Instant::now() + by);
        self.orphan_wait(events, by);
        self.terminate_group(ORPHAN_END_GRACE).await;
    }

    /// The host's wait with no controller ([`OrphanExit`]).
    fn orphan_idle(&self) -> std::time::Duration {
        std::time::Duration::from_millis(self.spec.orphan_exit.as_ref().map_or(0, |e| e.idle_ms))
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "orphan_tests.rs"]
mod tests;
