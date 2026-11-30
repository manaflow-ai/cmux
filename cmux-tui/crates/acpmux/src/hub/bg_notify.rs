//! Part of `Hub`; see `hub/mod.rs`. A task started with `notify` (`bg_tasks.rs`; MCP
//! `bg_start` default) tells its chat once when it exits, stops, is killed or lost, so the agent
//! needn't poll `bg_output`. Leo, 2026-11-03: "hmm claude code desktop's summarization of tool
//! calls/parsing of them seem kinda good? we should bea bel to do that AND have condensed tools
//! that are callable in acpmux/cmux-next..."
//!
//! - End = the runner's lock (`bg_run.rs`) freed. One thread ([`watcher`]) tries all locks
//!   non-blocking (was 42 threads in `flock` at load 170, 2026-11-23): on inotify close, else each
//!   [`TICK`] (`idle_bench`). [`Hub::bg_unwatch_session`] drops a purged chat's.
//! - A tool notice (`prompt_provenance::notice`): title `bg_run::outcome`, body last
//!   [`NOTICE_LINES`] lines. A running turn reads it at its next tool step (`lane_reports.rs`);
//!   as its own turn, 92 of 382 a day did nothing (13.4M tokens/day,
//!   `tools/transcript-analytics/tx_noop_turns.py`, 2026-11-24). Idle chats get a turn; unsteerable
//!   turns get it after (`turns.rs` `run_prompt_joined`, `steer_end.rs`). Leo, 2026-11-24:
//!   "anyways, for these transcript analyses, we can likely do more tooling on things. and expand on our current
//!   repertoir."
//! - Once: prompt id `bg-done-<task>` with `resend`; `<task>.notified` marks it taken, so
//!   [`Hub::bg_notify_resume`] watches only owed ends.
//! - None to a stopped/closing/purged chat, a stopping daemon, or another folder generation.
//! - A subagent's task (`Record::subagent`, `subagent_call.rs`) goes to it while it runs, handed
//!   over after its next Bash/acpmux MCP call (`lane_report_subagents.rs`); else to the chat,
//!   naming whose (W5-M, 2026-11-08). Ok ends go via the inbox; failures wake at once
//!   ([`holds_end`]). Exit-0 inbox ends wait only for possible company ([`OWN_END_HOLD_MS`], else
//!   the burst window, longer in a loop: [`end_hold`]), never a class deadline.

use super::bg_tasks::{bg_generation, bg_view};
use super::*;
use crate::bg_run::{self, Record};
use cmux_json::JsonSet as _;
use std::path::Path;

/// Lines of the task's output the message carries at most.
const NOTICE_LINES: usize = 20;
/// Bytes of output read for those lines.
const NOTICE_TAIL: u64 = 4 << 10;
/// The notice's sender.
const SENDER: &str = "acpmux";
/// A notice's prompt id starts with this, then the task's id.
pub(super) const PROMPT_PREFIX: &str = "bg-done-";

impl Hub {
    /// Looping ([`OWN_END_POLL_HOLD_MS`]): an own `notify` task with this command ended 0 and
    /// reached the chat (sent mark) within [`POLL_WINDOW_MS`] before. A chain of different
    /// tasks is no loop (cmux#66239).
    fn bg_own_end_recently(&self, dir: &Path, record: &Record) -> bool {
        let end = record.ended_at.unwrap_or_else(crate::store::now_ms);
        self.bg_records(dir).tasks.iter().any(|t| {
            let r = &t.record;
            if r.id == record.id
                || !r.notify
                || r.subagent.is_some()
                || r.exit_code != Some(0)
                || r.command != record.command
                || !r.ended_at.is_some_and(|at| at < end)
            {
                return false;
            }
            let mark = bg_run::notified_path(dir, &r.id);
            let Ok(meta) = std::fs::metadata(&mark) else { return false };
            if std::fs::read(&mark).is_ok_and(|held| held == super::bg_handoff::HANDED_OFF_MARK) {
                return false;
            }
            let sent = meta
                .modified()
                .ok()
                .and_then(|at| at.duration_since(std::time::UNIX_EPOCH).ok())
                .map_or(0, |at| u64::try_from(at.as_millis()).unwrap_or(u64::MAX));
            end.saturating_sub(sent) < POLL_WINDOW_MS
        })
    }

    /// When `record`'s runner ends: logs its row (`bg_registry.rs`), sends [`Hub::bg_notify`].
    /// No-op outside a runtime.
    pub(super) fn bg_watch(self: &Arc<Self>, dir: &Path, record: &Record) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else { return };
        let lock = bg_run::lock_path(dir, &record.id);
        let (dir, id) = (dir.to_owned(), record.id.clone());
        let session = record.session_id.clone();
        // Weak: a watch never pins the hub.
        let hub = Arc::downgrade(self);
        let owner = Arc::as_ptr(self) as usize;
        // A stopping hub sends nothing (`bg_notify`), so it no longer holds the watch.
        let alive = hub.clone();
        let alive = move || alive.upgrade().is_some_and(|h| !h.stopping.load(Ordering::SeqCst));
        watcher().watch(lock, owner, record.session_id.clone(), alive, move || {
            handle.spawn(async move {
                if let Some(hub) = hub.upgrade() {
                    // Blocking: publish locks, writes, retries (`bg_registry.rs`).
                    let ended = hub.clone();
                    let (d, s, i) = (dir.clone(), session.clone(), id.clone());
                    let _ = tokio::task::spawn_blocking(move || {
                        ended.bg_ended_until_logged(&d, &s, &i)
                    })
                    .await;
                    hub.bg_notify(&dir, &session, &id).await;
                }
            });
        });
    }

    /// Unwatches purged chat `session_id`'s tasks.
    pub(super) fn bg_unwatch_session(&self, session_id: &str) {
        watcher().unwatch(std::ptr::from_ref(self) as usize, session_id);
    }

    /// Drops this shut-down hub's watches: it may live on, and a kept one would take the end a
    /// restarted hub awaits (`Watcher::watch`).
    pub(super) fn bg_unwatch_all(&self) {
        watcher().unwatch_owner(std::ptr::from_ref(self) as usize);
    }

    /// At start: watches running tasks (logging rows) and owed ends (sent now if already over).
    /// Skips `.notified` listings: 5,000 of 6,043 records (owner's Mac, 2026-11-11).
    pub(super) fn bg_notify_resume(self: &Arc<Self>) {
        let root = crate::config::home().join("bg");
        // Only own chats: the first live watch wins (`Watcher::watch`); another hub's would lose
        // its end.
        let held: std::collections::HashSet<String> =
            self.sessions.lock().unwrap_or_else(|e| e.into_inner()).keys().cloned().collect();
        for entry in std::fs::read_dir(&root).into_iter().flatten().flatten() {
            // `.purged` and the like are no chat's.
            if entry.file_name().to_string_lossy().starts_with('.') {
                continue;
            }
            // Folder name = chat id (`bg_run`).
            if !held.contains(entry.file_name().to_string_lossy().as_ref()) {
                continue;
            }
            let dir = entry.path();
            let Ok(generation) = bg_generation(&dir, false) else { continue };
            let names: std::collections::HashSet<String> = std::fs::read_dir(&dir)
                .into_iter()
                .flatten()
                .flatten()
                .filter_map(|e| e.file_name().into_string().ok())
                .collect();
            for name in &names {
                let Some(id) = name.strip_suffix(".json") else { continue };
                if names.contains(&format!("{id}.notified")) {
                    continue;
                }
                let Some(record) = bg_run::read_record(&dir, id) else { continue };
                if !held.contains(&record.session_id) || record.generation != generation {
                    continue;
                }
                let owed = record.notify && !bg_run::notified_path(&dir, &record.id).exists();
                let running = record.ended_at.is_none();
                if owed || running {
                    self.bg_watch(&dir, &record);
                }
                if running && let Some(session) = self.session_get(&record.session_id) {
                    self.bg_publish(&session, &dir, &record);
                }
            }
        }
    }

    /// [`Self::bg_notify_resume`] off-thread after the store is ready: thousands of cold reads
    /// (8.9 s on a fleet Mac) nothing should wait on.
    pub(super) fn bg_notify_resume_in_background(self: &Arc<Self>) {
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            return self.bg_notify_resume();
        };
        // Weak: the pass never keeps a dropped hub alive.
        let hub = Arc::downgrade(self);
        let spawned =
            std::thread::Builder::new().name("acpmux-bg-resume".into()).spawn(move || {
                // Its watches spawn onto the daemon's runtime (`bg_watch`).
                let _runtime = runtime.enter();
                if let Some(hub) = hub.upgrade() {
                    hub.bg_notify_resume();
                }
            });
        if let Err(e) = spawned {
            tracing::warn!("the owed ends of background tasks cannot be watched: {e}");
        }
    }

    /// Sends `id`'s end once (module docs).
    async fn bg_notify(self: &Arc<Self>, dir: &Path, session_id: &str, id: &str) {
        if self.stopping.load(Ordering::SeqCst) || bg_run::notified_path(dir, id).exists() {
            return;
        }
        let Some(record) = bg_run::read_record(dir, id).filter(|r| r.notify) else { return };
        // A runner that outlived a purge writes into no later chat of this id.
        if bg_generation(dir, false).ok().as_deref() != Some(record.generation.as_str()) {
            return;
        }
        let session = self.session_get(session_id);
        let Some(session) = session else { return };
        // No longer holds the idle period (`idle_governor.rs`).
        self.idle_wake.notify_one();
        if session.closing.load(Ordering::SeqCst)
            || session.purged.load(Ordering::SeqCst)
            || session.status() == SessionStatus::Closed
        {
            return;
        }
        // Subagent's task: to it while it runs.
        if let Some(sub) = &record.subagent
            && self.bg_end_to_subagent(&session, dir, &record, sub)
        {
            return;
        }
        // Its subagent stopped, or none runs: the chat gets it, saying whose it was.
        self.bg_end_to_chat(&session, dir, &record, record.subagent.as_ref()).await;
    }

    /// To `session`, saying it was for ended subagent `ended`.
    async fn bg_end_to_chat(
        self: &Arc<Self>,
        session: &Arc<Session>,
        dir: &Path,
        record: &Record,
        ended: Option<&Value>,
    ) {
        let id = record.id.as_str();
        let notice = end_notice(dir, record);
        let (mut body, wrote) = notice_body(dir, record);
        if let Some(label) = super::lane_report_subagents::label(ended) {
            body.push_str(&format!(
                "\nThis task end is for your {label}, which started the task and has ended, so it \
comes to you."
            ));
        }
        let display = orphan_display(ended.is_some(), wrote, &notice);
        let mark = bg_run::notified_path(dir, id);
        // Mute end: marked, not sent (Leo, 2026-11-12: "What the h*** is this?").
        if display == Some("none") {
            if let Err(e) = crate::home_fs::write(&mark, b"") {
                tracing::warn!(mark = %mark.display(), "a dropped task end was not marked: {e}");
            }
            return;
        }
        let text = crate::prompt_provenance::notice_text(&notice, &body);
        let mut provenance = crate::prompt_provenance::notice(&notice, &session.id);
        provenance.set("bgTaskId", json!(id));
        // What the chat's chip calls it: its own description, else "Background task".
        if let Some(description) =
            record.description.as_deref().map(str::trim).filter(|d| !d.is_empty())
        {
            provenance.set("bgTaskDescription", json!(description));
        }
        if let Some(sub) = ended {
            provenance.set(super::lane_report_subagents::FOR_SUBAGENT, sub.clone());
        }
        // How the chat draws it: one quiet line; the agent reads the whole text.
        if let Some(display) = display {
            provenance.set(DISPLAY, json!(display));
        }
        let prompt_id = format!("{PROMPT_PREFIX}{id}");
        let ok = notice.get("severity").and_then(Value::as_str) == Some("info");
        // Handed-off ok end: no turn (`bg_handoff.rs`).
        let idle = session.turn().is_none() && session.read_meta(|m| m.turn_count) > 0;
        if super::bg_handoff::drops_end(dir, id, ok, idle, &mark) {
            return;
        }
        // Company excludes subagents' tasks.
        let company =
            self.bg_running_in(dir, |r| r.notify && r.id != id && r.subagent.is_none()) > 0;
        let polling = ok && idle && self.bg_own_end_recently(dir, record);
        let end =
            TaskEnd { prompt_id, text, provenance, ok, orphan: ended.is_some(), company, polling };
        self.deliver_task_end(session, end, move || {
            if let Err(e) = crate::home_fs::write(&mark, b"") {
                tracing::warn!(mark = %mark.display(), "a task end was not marked sent: {e}");
            }
        })
        .await;
    }

    /// Brings `end` to `session`; `taken` runs once it is held, never on failure. Also used by
    /// `harness_end_wake.rs`.
    pub(super) async fn deliver_task_end(
        self: &Arc<Self>,
        session: &Arc<Session>,
        end: TaskEnd,
        taken: impl FnOnce() + Send + 'static,
    ) {
        let TaskEnd { prompt_id, text, mut provenance, ok, orphan, company, polling } = end;
        // Ok ends: inbox if coordinator's, orphaned ([`holds_end`]) or idle ([`end_hold`]). Failures
        // wake at once; the lead's own steer into a running turn.
        let listed = self.page_rule_lists(&session.read_meta(|m| m.name.clone()));
        let idle = session.turn().is_none() && session.read_meta(|m| m.turn_count) > 0;
        let hold = end_hold(ok, listed, orphan, idle, company, polling);
        if let Some(within) = hold {
            provenance.set(crate::prompt_provenance::WITHIN, json!(within));
        }
        if hold.is_some() && self.inbox_hold_end(session, &prompt_id, &text, &provenance) {
            taken();
            return;
        }
        let id = prompt_id.clone();
        let opts = PromptOptions {
            prompt_id: Some(prompt_id),
            // Restart repeats answer from the log.
            resend: true,
            provenance: Some(provenance),
            agent: Some(SENDER.to_owned()),
            class: Some(crate::prompt_class::PromptClass::Result),
            // Taken (or a duplicate of one taken): never sent again.
            on_accepted: Some(Box::new(move |_| taken())),
            ..PromptOptions::default()
        };
        let blocks = vec![json!({"type": "text", "text": text})];
        // Steer into a turn, else own turn.
        if let Err(e) = self.prompt_with(session, blocks, SENDER, true, opts).await {
            // Held for a person who resumes the pair: it goes in then.
            if e.data.as_ref().is_none_or(|d| d["held"] != true) {
                tracing::warn!(session = %session.id, prompt = %id, "a task's end: {}", e.message);
            }
        }
    }
}

/// A task's end on its way to its chat ([`Hub::deliver_task_end`]).
pub(super) struct TaskEnd {
    /// Its prompt id, `bg-done-` then the task's.
    pub(super) prompt_id: String,
    /// The notice's text, as the agent reads it.
    pub(super) text: String,
    /// The notice's provenance (`prompt_provenance::notice`).
    pub(super) provenance: Value,
    /// It went well (exit 0).
    pub(super) ok: bool,
    /// The subagent that started it ended before it.
    pub(super) orphan: bool,
    /// Another of the chat's tasks whose end comes to it still runs ([`end_hold`]).
    pub(super) company: bool,
    /// A loop ([`OWN_END_POLL_HOLD_MS`]).
    pub(super) polling: bool,
}

impl Hub {
    /// Leaves `record`'s end for subagent `sub` (`{id, type}`), handed over after its next Bash
    /// or acpmux MCP call (`bg_hook.rs`); false if it isn't running. Left = sent (`.notified`,
    /// `subagent_notice.rs`); a crash before the mark may deliver twice (no `resend`).
    fn bg_end_to_subagent(
        &self,
        session: &Session,
        dir: &Path,
        record: &Record,
        sub: &Value,
    ) -> bool {
        let notice = end_notice(dir, record);
        let text = format!(
            "[acpmux] A background task you started ended:\n{}",
            crate::prompt_provenance::notice_text(&notice, &notice_body(dir, record).0)
        );
        // Id only (`bg_end_swept`).
        let left = json!({"text": text, "bgTask": record.id, "forSubagent": sub});
        let prompt_id = format!("{PROMPT_PREFIX}{}", record.id);
        if !self.subagent_notice_leave(session, sub, &prompt_id, &left) {
            return false;
        }
        if let Err(e) = crate::home_fs::write(bg_run::notified_path(dir, &record.id), b"") {
            tracing::warn!(task = %record.id, "a task end left for a subagent was not marked: {e}");
        }
        true
    }

    /// Sends a swept, untaken subagent end (`lane_report_subagents.rs`) to `session_id`. Unmarks
    /// first so a failed send stays owed ([`Hub::bg_notify_resume`]).
    pub(super) async fn bg_end_swept(self: &Arc<Self>, session_id: &str, left: &Value) {
        let Some(id) = left
            .get("bgTask")
            .and_then(Value::as_str)
            .filter(|id| crate::subagent_notice::name_word(id))
        else {
            return;
        };
        let session = self.session_get(session_id);
        let Some(session) = session else { return };
        let dir = self.bg_dir(&session);
        let Some(record) = bg_run::read_record(&dir, id)
            .filter(|r| r.notify && r.session_id == session.id)
            .filter(|r| bg_generation(&dir, false).ok().as_deref() == Some(r.generation.as_str()))
        else {
            return;
        };
        let _ = crate::home_fs::remove_file(bg_run::notified_path(&dir, id));
        if self.stopping.load(Ordering::SeqCst)
            || session.closing.load(Ordering::SeqCst)
            || session.purged.load(Ordering::SeqCst)
            || session.status() == SessionStatus::Closed
        {
            return;
        }
        self.bg_end_to_chat(&session, &dir, &record, left.get("forSubagent")).await;
    }
}

/// The end's notice: its outcome as the title, `warn` unless it went well.
fn end_notice(dir: &Path, record: &Record) -> Value {
    let view = bg_view(dir, record, 0);
    let (summary, status) = bg_run::outcome(&view);
    let severity = if status == "ok" { "info" } else { "warn" };
    json!({"sender": SENDER, "severity": severity, "title": summary})
}

/// Whether a task end goes through the chat's inbox even into a running turn: one that went well
/// (`ok`), in a coordinator's chat (`listed`, RFD 0041), or whose subagent ended before it
/// (`orphan`), so ends that come together steer in as one notice. A failed end still wakes the
/// chat at once: its exit is the news.
///
/// These were held to the result class's deadline (15 minutes, `prompt_class::due_at`), which
/// was the remaining way a task end woke its owner minutes late: an orphan's end because 35% of
/// the turns it started did nothing (74 of 213 on one lane VM, 2026-11-26; Leo: "simply clear th
/// bullshit"), a coordinator's to batch. But the owner may have ended its turn to wait for that
/// very end, and the Chief then read the silence as "nothing woke it" and nudged it, which
/// cancelled the late wake (a1193, 2026-11-28): one end, two wakes, minutes lost. Now each wakes
/// within seconds as the lead's own does ([`end_hold`]); an orphan's exit-0 end with no output
/// is still dropped ([`orphan_display`]), and a no-op turn costs less than a stalled owner.
fn holds_end(ok: bool, listed: bool, orphan: bool) -> bool {
    ok && (listed || orphan)
}

/// How long the lead's own exit-0 end waits in a plain chat's inbox while another `notify`
/// task runs (`company`), so its end joins the notice. One lane's 24 h (2026-11-26): 1,177 of
/// 3,060 wakes (38%) were task ends. Leo: "us not getting fucking swamped by our own fucking
/// wake-ups, our own tool calls".
///
/// It was 5 minutes, making chats slower than a terminal (cmux#65869): of 19 Chief worker
/// chats (2026-11-28), 15 waits woke 300 s late, 75 min total. Of 94 back-to-back exit-0 ends,
/// 16 came within 30 s, 37 within 5 min: 30 s catches bursts.
pub(super) const OWN_END_HOLD_MS: u64 = 30 * 1000;

/// Hold when another own end went well within [`POLL_WINDOW_MS`]: a loop (`sleep 20;
/// gh pr checks`, a retry). Short holds woke it every ~22 s (100+ turns/h; cmux#66239); this
/// caps near 20/h, while lone waits still wake at once.
pub(super) const OWN_END_POLL_HOLD_MS: u64 = 3 * 60 * 1000;

/// See [`OWN_END_POLL_HOLD_MS`].
pub(super) const POLL_WINDOW_MS: u64 = 3 * 60 * 1000;

/// Inbox deadline (ms) for a task end, or `None` to prompt (failures; the lead's own ok end
/// steers into a running turn). An ok end in an `idle` chat, or one [`holds_end`] routes,
/// waits [`OWN_END_POLL_HOLD_MS`] when `polling`, [`OWN_END_HOLD_MS`] with `company`, else the
/// inbox burst window. Never a class deadline.
fn end_hold(
    ok: bool,
    listed: bool,
    orphan: bool,
    idle: bool,
    company: bool,
    polling: bool,
) -> Option<u64> {
    if !(ok && (idle || holds_end(ok, listed, orphan))) {
        return None;
    }
    Some(if polling && idle {
        OWN_END_POLL_HOLD_MS
    } else if company {
        OWN_END_HOLD_MS
    } else {
        super::inbox::WAKE_DEBOUNCE_MS
    })
}

/// Provenance key: `"none"` or `"line"`.
const DISPLAY: &str = "display";

/// Orphan's end: ok with no output isn't sent (`"none"`); else one quiet line (`"line"`).
/// Own ends keep their row (`None`) (Leo, 2026-11-12: "hm? what happened here").
fn orphan_display(orphan: bool, wrote: bool, notice: &Value) -> Option<&'static str> {
    if !orphan {
        return None;
    }
    let ok = notice.get("severity").and_then(Value::as_str) == Some("info");
    Some(if ok && !wrote { "none" } else { "line" })
}

/// Body: id, command, last [`NOTICE_LINES`] lines; and whether it wrote.
fn notice_body(dir: &Path, record: &Record) -> (String, bool) {
    let read = bg_run::read_output(dir, &record.id, None, NOTICE_TAIL).unwrap_or_default();
    let text = String::from_utf8_lossy(&read.data);
    let mut lines: Vec<&str> = text.lines().collect();
    // A read that starts mid-output starts mid-line: that piece goes.
    if read.start > 0 && !lines.is_empty() {
        lines.remove(0);
    }
    let from = lines.len().saturating_sub(NOTICE_LINES);
    let tail = lines.get(from..).unwrap_or_default();
    let mut body = format!("Task {}: {}", record.id, bg_run::label(None, &record.command));
    if tail.is_empty() {
        body.push_str("\nIt wrote no output.");
    } else {
        body.push_str(&format!("\nLast {} lines of its output:\n", tail.len()));
        body.push_str(&tail.join("\n"));
        body.push_str("\n(bg_output reads all of it.)");
    }
    (body, !tail.is_empty())
}

/// Lock probe interval without close events: macOS, or Linux locks lacking a close watch.
const TICK: std::time::Duration = std::time::Duration::from_secs(1);

/// Linux probe interval with close watches: a runner closes its lock at its end, so this only
/// bounds a missed event.
#[cfg(target_os = "linux")]
const CLOSE_FALLBACK: std::time::Duration = std::time::Duration::from_secs(30);

/// The process's one watcher of background tasks' locks (module docs).
fn watcher() -> &'static Watcher {
    // test-hook-allow: no hook; watches keyed per lock file
    static WATCHER: std::sync::OnceLock<Watcher> = std::sync::OnceLock::new();
    WATCHER.get_or_init(Watcher::default)
}

/// Fires each lock's end once, one thread.
#[derive(Default)]
struct Watcher {
    state: StdMutex<WatchState>,
    /// Wakes the thread from an idle wait when a watch is added.
    added: std::sync::Condvar,
}

#[derive(Default)]
struct WatchState {
    /// By lock path: one end per task; a dead or stopping hub's watch yields.
    watches: HashMap<std::path::PathBuf, Watch>,
    /// The watcher thread runs.
    running: bool,
    /// Linux: close watches and thread wake.
    #[cfg(target_os = "linux")]
    closes: Option<Closes>,
}

/// An inotify for lock closes only: the thread `poll`s it (and `wake`) instead of probing
/// each [`TICK`], so idle daemons sleep and ends are seen at once.
#[cfg(target_os = "linux")]
struct Closes {
    watches: inotify::Watches,
    /// Eventfd: shortens the wait to a tick.
    wake: std::os::fd::OwnedFd,
}

struct Watch {
    /// Held open for the probe; never locked but for a probe.
    file: std::fs::File,
    /// The hub (its address) and the chat the task is of.
    owner: usize,
    session: String,
    /// Whether the hub that watched still runs (not dropped, not stopping).
    alive: Box<dyn Fn() -> bool + Send>,
    end: Box<dyn FnOnce() + Send>,
    /// Its close watch; none: the thread probes it each tick.
    #[cfg(target_os = "linux")]
    close: Option<inotify::WatchDescriptor>,
}

impl WatchState {
    /// Removes the watch of `path`, and its close watch.
    fn remove(&mut self, path: &Path) -> Option<Watch> {
        let watch = self.watches.remove(path)?;
        #[cfg(target_os = "linux")]
        if let (Some(closes), Some(wd)) = (self.closes.as_mut(), watch.close.clone()) {
            let _ = closes.watches.remove(wd);
        }
        Some(watch)
    }

    /// Removes every watch `drop` names, firing none.
    fn remove_where(&mut self, gone_if: impl Fn(&Watch) -> bool) {
        let gone: Vec<_> =
            self.watches.iter().filter(|(_, w)| gone_if(w)).map(|(p, _)| p.clone()).collect();
        for path in gone {
            self.remove(&path);
        }
    }

    /// How long the thread may wait before it probes every lock again.
    fn wait(&self) -> std::time::Duration {
        #[cfg(target_os = "linux")]
        if self.closes.is_some() && self.watches.values().all(|w| w.close.is_some()) {
            return CLOSE_FALLBACK;
        }
        TICK
    }
}

#[cfg(target_os = "linux")]
impl Closes {
    fn open() -> std::io::Result<(Self, inotify::Inotify)> {
        use std::os::fd::FromRawFd;
        let inotify = inotify::Inotify::init()?;
        // SAFETY: eventfd takes no pointers; a nonnegative return is a new descriptor owned here.
        let fd = unsafe { libc::eventfd(0, libc::EFD_CLOEXEC | libc::EFD_NONBLOCK) };
        if fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        // SAFETY: `fd` was just opened and nothing else owns it.
        let wake = unsafe { std::os::fd::OwnedFd::from_raw_fd(fd) };
        Ok((Self { watches: inotify.watches(), wake }, inotify))
    }

    /// Close watch of `path`; None if unavailable or the lock was already let go (no event
    /// will come): then probe each tick.
    fn add(&mut self, path: &Path, file: &std::fs::File) -> Option<inotify::WatchDescriptor> {
        use inotify::WatchMask;
        let wd = self.watches.add(path, WatchMask::CLOSE_WRITE | WatchMask::CLOSE_NOWRITE).ok();
        if wd.as_ref().is_some_and(|_| !unlocked(file)) {
            return wd;
        }
        if let Some(wd) = wd {
            let _ = self.watches.remove(wd);
        }
        self.wake_thread();
        None
    }

    fn wake_thread(&self) {
        use std::os::fd::AsRawFd;
        let one = 1u64.to_ne_bytes();
        // SAFETY: writes the 8 bytes of `one` to the eventfd this owns.
        let _ = unsafe { libc::write(self.wake.as_raw_fd(), one.as_ptr().cast(), one.len()) };
    }
}

/// Waits up to `wait`, then drains events.
#[cfg(target_os = "linux")]
fn wait_for_close(
    inotify: &mut inotify::Inotify,
    wake: std::os::fd::RawFd,
    wait: std::time::Duration,
    buffer: &mut [u8],
) {
    use std::os::fd::AsRawFd;
    let mut fds = [
        libc::pollfd { fd: inotify.as_raw_fd(), events: libc::POLLIN, revents: 0 },
        libc::pollfd { fd: wake, events: libc::POLLIN, revents: 0 },
    ];
    let ms = libc::c_int::try_from(wait.as_millis()).unwrap_or(libc::c_int::MAX);
    // SAFETY: `fds` is a valid array of two pollfd for the call.
    let ready = unsafe { libc::poll(fds.as_mut_ptr(), 2, ms) };
    if ready <= 0 {
        return;
    }
    while inotify.read_events(buffer).is_ok_and(|mut events| events.next().is_some()) {}
    let mut count = [0u8; 8];
    // SAFETY: reads at most the 8 bytes of `count` from the eventfd (nonblocking).
    let _ = unsafe { libc::read(wake, count.as_mut_ptr().cast(), count.len()) };
}

impl Watcher {
    /// `end` once `path` is free (missing: now).
    fn watch(
        &self,
        path: std::path::PathBuf,
        owner: usize,
        session: String,
        alive: impl Fn() -> bool + Send + 'static,
        end: impl FnOnce() + Send + 'static,
    ) {
        let Ok(file) = crate::home_fs::OpenOptions::new().read(true).write(true).open(&path) else {
            return end();
        };
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        #[cfg(target_os = "linux")]
        let mut reader = None;
        #[cfg(target_os = "linux")]
        if !state.running && state.closes.is_none() {
            match Closes::open() {
                Ok((closes, inotify)) => {
                    state.closes = Some(closes);
                    reader = Some(inotify);
                }
                Err(e) => tracing::debug!("background tasks' ends are probed each tick: {e}"),
            }
        }
        // First watch keeps the lock unless its hub is gone or stopping (a restart's leftovers).
        let keep = state.watches.get(&path).is_some_and(|old| (old.alive)());
        if !keep {
            #[cfg(target_os = "linux")]
            let close = match state.watches.get_mut(&path) {
                // The same path's close watch: inotify gives one per file, so it carries over.
                Some(old) => old.close.take(),
                None => state.closes.as_mut().and_then(|c| c.add(&path, &file)),
            };
            let watch = Watch {
                file,
                owner,
                session,
                alive: Box::new(alive),
                end: Box::new(end),
                #[cfg(target_os = "linux")]
                close,
            };
            state.watches.insert(path, watch);
        }
        if !state.running {
            #[cfg(target_os = "linux")]
            let spawned = std::thread::Builder::new()
                .name("acpmux-bg-watch".into())
                .spawn(move || watcher().run(reader));
            #[cfg(not(target_os = "linux"))]
            let spawned = std::thread::Builder::new()
                .name("acpmux-bg-watch".into())
                .spawn(|| watcher().run());
            match spawned {
                Ok(_) => state.running = true,
                Err(e) => {
                    tracing::warn!("background tasks' ends cannot be watched: {e}");
                    // The close watches went with the reader; a later watch opens them again.
                    #[cfg(target_os = "linux")]
                    {
                        state.closes = None;
                        for watch in state.watches.values_mut() {
                            watch.close = None;
                        }
                    }
                }
            }
        }
        self.added.notify_one();
    }

    /// Drops the watches of chat `session` of hub `owner`, firing none.
    fn unwatch(&self, owner: usize, session: &str) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.remove_where(|w| w.owner == owner && w.session == session);
    }

    /// Drops every watch of hub `owner`, firing none.
    fn unwatch_owner(&self, owner: usize) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.remove_where(|w| w.owner == owner);
    }

    /// Idle if none; else probes on close or [`CLOSE_FALLBACK`], or each [`TICK`].
    fn run(&self, #[cfg(target_os = "linux")] mut reader: Option<inotify::Inotify>) {
        #[cfg(target_os = "linux")]
        let mut buffer = vec![0u8; 4096];
        loop {
            let (ended, wait, wake): (Vec<Watch>, _, Option<i32>) = {
                let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
                while state.watches.is_empty() {
                    state = self.added.wait(state).unwrap_or_else(|e| e.into_inner());
                }
                let free: Vec<_> = state
                    .watches
                    .iter()
                    .filter(|(_, w)| unlocked(&w.file))
                    .map(|(p, _)| p.clone())
                    .collect();
                let ended = free.iter().filter_map(|p| state.remove(p)).collect();
                #[cfg(target_os = "linux")]
                let wake = state.closes.as_ref().map(|c| {
                    use std::os::fd::AsRawFd;
                    c.wake.as_raw_fd()
                });
                #[cfg(not(target_os = "linux"))]
                let wake = None;
                (ended, state.wait(), wake)
            };
            // Outside the lock: an end may watch again.
            for watch in ended {
                (watch.end)();
            }
            #[cfg(target_os = "linux")]
            if let (Some(inotify), Some(wake)) = (reader.as_mut(), wake) {
                wait_for_close(inotify, wake, wait, &mut buffer);
                continue;
            }
            let _ = wake;
            std::thread::sleep(wait.min(TICK));
        }
    }
}

/// Non-blocking: is `file` unlocked? A probe taking it drops it at once.
/// Interrupted: held (retry next tick); other errors: free.
fn unlocked(file: &std::fs::File) -> bool {
    use cmux_file_lock::{FileLock, Kind};
    match FileLock::held_elsewhere(file, Kind::Exclusive) {
        Ok(held) => !held,
        Err(e) => e.kind() != std::io::ErrorKind::Interrupted,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hub::inbox::Item;
    use crate::prompt_class::PromptClass;

    /// Task name and last whole lines only.
    #[test]
    fn a_notice_body_carries_the_last_lines() {
        let dir = cmux_unix_socket::short_test_dir("bg-notice");
        let mut spool = bg_run::Spool::create(dir.path(), "t", 1 << 20).unwrap();
        let out: String = (0..30).map(|i| format!("line-{i}\n")).collect();
        spool.write(out.as_bytes()).unwrap();
        let record = Record { id: "t".into(), command: "make  test\n".into(), ..Record::default() };
        let (body, wrote) = notice_body(dir.path(), &record);
        assert!(wrote);
        assert!(body.starts_with("Task t: make test\nLast 20 lines"), "{body}");
        assert!(body.contains("line-10\n") && body.contains("line-29\n"), "{body}");
        assert!(!body.contains("line-9\n"), "{body}");
        let quiet = Record { id: "none".into(), command: "true".into(), ..Record::default() };
        let (body, wrote) = notice_body(dir.path(), &quiet);
        assert!(!wrote);
        assert!(body.ends_with("It wrote no output."));
    }

    /// Orphan end: nothing if ok and silent, else one line; own end keeps its row.
    #[test]
    fn an_orphan_task_end_is_quiet() {
        let ok = json!({"severity": "info"});
        let failed = json!({"severity": "warn"});
        assert_eq!(orphan_display(true, false, &ok), Some("none"));
        assert_eq!(orphan_display(true, true, &ok), Some("line"));
        assert_eq!(orphan_display(true, false, &failed), Some("line"));
        assert_eq!(orphan_display(false, false, &ok), None);
    }

    /// Number of this process's threads named `acpmux-bg-watch`.
    #[cfg(target_os = "linux")]
    fn watch_threads() -> usize {
        std::fs::read_dir("/proc/self/task")
            .unwrap()
            .flatten()
            .filter(|t| {
                std::fs::read_to_string(t.path().join("comm"))
                    .is_ok_and(|c| c.trim() == "acpmux-bg-watch")
            })
            .count()
    }

    /// A lock file held as a runner holds it, by its own open file.
    fn held_lock(dir: &Path, name: &str) -> (std::path::PathBuf, cmux_file_lock::FileLock) {
        let path = dir.join(format!("{name}.lock"));
        let file = crate::home_fs::create_file(&path).unwrap();
        let held =
            cmux_file_lock::FileLock::try_take(file, cmux_file_lock::Kind::Exclusive).unwrap();
        (path, held)
    }

    /// 200 tasks, one thread; a freed lock fires once within 2 ticks; purge unwatches unfired.
    #[test]
    fn bg_watch_one_thread_fires_once_and_unwatches() {
        let dir = cmux_unix_socket::short_test_dir("bg-watch");
        let owner = 0xb9_0001;
        let fired = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let (tx, rx) = std::sync::mpsc::channel();
        let mut held = Vec::new();
        for i in 0..200 {
            let (path, file) = held_lock(dir.path(), &format!("t{i}"));
            let session = if i == 0 { "live" } else { "purged" };
            let (fired, tx) = (fired.clone(), tx.clone());
            watcher().watch(
                path,
                owner,
                session.into(),
                || true,
                move || {
                    fired.fetch_add(1, Ordering::SeqCst);
                    let _ = tx.send(i);
                },
            );
            held.push(file);
        }
        #[cfg(target_os = "linux")]
        assert_eq!(watch_threads(), 1, "200 watched tasks take one thread");
        // The purged chat's 199 watches go; their locks stay held.
        watcher().unwatch(owner, "purged");
        let left =
            watcher().state.lock().unwrap().watches.values().filter(|w| w.owner == owner).count();
        assert_eq!(left, 1);
        assert_eq!(fired.load(Ordering::SeqCst), 0, "nothing fired while every lock is held");
        // Every lock let go: only the one still watched fires, once, within the tick.
        let started = std::time::Instant::now();
        drop(held);
        assert_eq!(rx.recv_timeout(TICK * 3).unwrap(), 0);
        assert!(started.elapsed() < TICK * 3);
        std::thread::sleep(TICK * 2);
        assert_eq!(fired.load(Ordering::SeqCst), 1, "one end, once");
        #[cfg(target_os = "linux")]
        assert_eq!(watch_threads(), 1);
    }

    /// A task whose lock file is gone ends at once, on the caller's thread.
    #[test]
    fn bg_watch_of_a_missing_lock_ends_at_once() {
        let dir = cmux_unix_socket::short_test_dir("bg-watch-missing");
        let fired = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let f = fired.clone();
        watcher().watch(
            dir.path().join("gone.lock"),
            0xb9_0002,
            "s".into(),
            || true,
            move || {
                f.store(true, Ordering::SeqCst);
            },
        );
        assert!(fired.load(Ordering::SeqCst));
    }

    /// Idle agentless chat `name` (listed if `listed`).
    async fn hub_with_chat(name: &str, listed: bool) -> (Arc<Hub>, Arc<Session>) {
        let mut cfg = crate::config::Config::default();
        cfg.store.mode = crate::config::StoreMode::Memory;
        if listed {
            cfg.page_rule =
                Some(crate::config::PageRuleConfig { sessions: vec![format!("host/{name}")] });
        }
        let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
        let meta = json!({"schema": crate::store::META_SCHEMA, "id": name, "name": name,
            "harness": "claude", "cwd": "/tmp", "status": "idle", "turnCount": 3,
            "createdAt": 1, "updatedAt": 2});
        store.save(&serde_json::from_value(meta).unwrap()).unwrap();
        let hub = Hub::new(cfg, store);
        hub.begin_startup(false);
        let session = hub.resolve(name).unwrap();
        (hub, session)
    }

    /// An ended task of chat `session`, that exited with `code`.
    fn ended(id: &str, session: &Session, code: i32) -> Record {
        Record {
            id: id.into(),
            session_id: session.id.clone(),
            command: "make test".into(),
            ended_at: Some(2),
            exit_code: Some(code),
            notify: true,
            ..Record::default()
        }
    }

    /// Listed chat, exit 0: held seconds in inbox, marked sent, rides an earlier notice, not
    /// duplicated.
    #[tokio::test]
    async fn a_listed_chats_exit_zero_end_waits_in_the_inbox() {
        let (hub, session) = hub_with_chat("coord-bg-ok", true).await;
        let dir = cmux_unix_socket::short_test_dir("bg-fold-ok");
        let record = ended("ok1", &session, 0);
        let writer = hub.config.write().await;
        tokio::time::timeout(
            std::time::Duration::from_secs(2),
            hub.bg_end_to_chat(&session, dir.path(), &record, None),
        )
        .await
        .expect("an exit notice reaches the inbox while configuration is being written");
        drop(writer);
        hub.bg_end_to_chat(&session, dir.path(), &record, None).await;
        assert!(bg_run::notified_path(dir.path(), "ok1").exists(), "sent: no restart owes it");
        {
            let inbox = session.inbox();
            assert_eq!(inbox.items.len(), 1, "once, however often it is sent");
            let item = &inbox.items[0];
            assert_eq!(item.prompt_id, "bg-done-ok1");
            assert!(!item.noticed, "no notice told the agent of it");
            assert!(
                item.text.contains("make test") && item.text.contains("exit 0"),
                "{}",
                item.text
            );
            assert!(inbox.in_flight.is_none() && inbox.refused_at == 0, "no turn was tried");
            assert!(inbox.timer.is_some(), "its flush is timed");
        }
        // Rides the next wake: here a lane's block.
        let block = Item::carried("b1", "lane-a", "blocked on #12");
        let mut block = block;
        block.noticed = false;
        block.class = PromptClass::Block;
        session.inbox().items.push(block);
        let inbox = session.inbox();
        let new: Vec<&Item> = inbox.items.iter().filter(|i| !i.noticed).collect();
        assert!(super::super::inbox::render(&new).0.contains("exit 0"));
    }

    /// Failed ends (nonzero, signal) always wake.
    #[tokio::test]
    async fn a_listed_chats_failed_end_still_wakes() {
        let (hub, session) = hub_with_chat("coord-bg-failed", true).await;
        let dir = cmux_unix_socket::short_test_dir("bg-fold-failed");
        let mut killed = ended("k1", &session, 0);
        killed.exit_code = None;
        killed.signal = Some(9);
        for record in [ended("f1", &session, 2), killed] {
            hub.bg_end_to_chat(&session, dir.path(), &record, None).await;
        }
        assert!(session.inbox().items.is_empty(), "a failure is no inbox item: it is a prompt");
        for id in ["f1", "k1"] {
            // Held marks sent now; a prompt only when a turn takes it.
            assert!(!bg_run::notified_path(dir.path(), id).exists(), "{id} took the prompt path");
        }
    }

    /// Held: ok ends, listed chat or orphan.
    #[test]
    fn which_task_ends_are_held() {
        assert!(holds_end(true, true, false), "a coordinator's own exit 0");
        assert!(holds_end(true, false, true), "an ended subagent's exit 0, any chat");
        assert!(!holds_end(true, false, false), "the lead's own exit 0 in a plain chat wakes");
        assert!(!holds_end(false, true, true), "a failure always wakes");
        assert!(!holds_end(false, false, true));
    }

    /// Unlisted chat, orphan's exit 0: held seconds, marked sent, names its owner; failure wakes now.
    #[tokio::test]
    async fn an_ended_subagents_exit_zero_end_waits_in_any_chat() {
        let (hub, session) = hub_with_chat("plain-bg-orphan", false).await;
        let dir = cmux_unix_socket::short_test_dir("bg-fold-orphan");
        let mut spool = bg_run::Spool::create(dir.path(), "o1", 1 << 20).unwrap();
        spool.write(b"3 passed\n").unwrap();
        let sub = json!({"id": "a9d84c88ffff", "type": "fork"});
        hub.bg_end_to_chat(&session, dir.path(), &ended("o1", &session, 0), Some(&sub)).await;
        assert!(bg_run::notified_path(dir.path(), "o1").exists(), "held: no restart owes it");
        {
            let inbox = session.inbox();
            assert_eq!(inbox.items.len(), 1);
            let item = &inbox.items[0];
            assert_eq!(item.prompt_id, "bg-done-o1");
            assert!(!item.noticed && inbox.in_flight.is_none(), "no turn was tried");
            assert!(item.text.contains("3 passed") && item.text.contains("fork subagent a9d84c88"));
        }
        hub.bg_end_to_chat(&session, dir.path(), &ended("o2", &session, 1), Some(&sub)).await;
        assert_eq!(session.inbox().items.len(), 1, "a failed end is a prompt, not an inbox item");
        assert!(!bg_run::notified_path(dir.path(), "o2").exists(), "o2 took the prompt path");
    }

    /// Exit-0: [`OWN_END_HOLD_MS`] while a sibling may join, else burst window (more if
    /// looping idle); failure: none.
    #[test]
    fn how_long_task_ends_wait() {
        let window = crate::hub::inbox::WAKE_DEBOUNCE_MS;
        for idle in [false, true] {
            let soon = |company| if company { OWN_END_HOLD_MS } else { window };
            for company in [false, true] {
                assert_eq!(end_hold(true, true, false, idle, company, false), Some(soon(company)));
                assert_eq!(end_hold(true, false, true, idle, company, false), Some(soon(company)));
                assert_eq!(
                    end_hold(false, false, false, idle, company, false),
                    None,
                    "a failure wakes"
                );
                assert_eq!(end_hold(false, true, true, idle, company, false), None);
            }
        }
        for company in [false, true] {
            assert_eq!(
                end_hold(true, false, false, false, company, true),
                None,
                "a turn may wait on it"
            );
        }
        assert_eq!(end_hold(true, false, false, true, true, false), Some(OWN_END_HOLD_MS));
        for company in [false, true] {
            let looping = end_hold(true, false, false, true, company, true);
            assert_eq!(looping, Some(OWN_END_POLL_HOLD_MS), "a loop's ends wake it less");
        }
        let alone = end_hold(true, false, false, true, false, false);
        assert_eq!(alone, Some(window), "nothing can join it");
        // Wake about as fast as a terminal bg command, never 5 min later (#65869).
        assert!(OWN_END_HOLD_MS <= 30_000);
    }

    /// Unlisted, own exit 0, alone: due in the burst window, marked sent, no turn; a second
    /// end joins it.
    #[tokio::test]
    async fn an_unlisted_chats_exit_zero_end_waits_briefly() {
        let (hub, session) = hub_with_chat("plain-bg-ok", false).await;
        let dir = cmux_unix_socket::short_test_dir("bg-fold-unlisted");
        hub.bg_end_to_chat(&session, dir.path(), &ended("u1", &session, 0), None).await;
        hub.bg_end_to_chat(&session, dir.path(), &ended("u2", &session, 0), None).await;
        for id in ["u1", "u2"] {
            assert!(bg_run::notified_path(dir.path(), id).exists(), "{id} held, so marked sent");
        }
        let inbox = session.inbox();
        assert_eq!(inbox.items.len(), 2);
        let window = crate::hub::inbox::WAKE_DEBOUNCE_MS;
        for item in &inbox.items {
            assert_eq!(item.within, Some(window), "no task of it runs that could join");
            assert_eq!(item.due(), item.at + window, "due in the burst window, not 5 minutes");
        }
        assert!(inbox.in_flight.is_none() && inbox.refused_at == 0, "no turn was tried yet");
        assert!(inbox.timer.is_some(), "its wake is timed");
    }

    /// Waits [`OWN_END_HOLD_MS`] only while another `notify` task runs; others don't count.
    #[cfg(unix)]
    #[tokio::test]
    async fn an_end_waits_for_company_only_while_another_task_runs() {
        let (hub, session) = hub_with_chat("plain-bg-company", false).await;
        let dir = hub.bg_dir(&session);
        let _quiet = hub.bg_fake_running(&session, false).unwrap();
        hub.bg_end_to_chat(&session, &dir, &ended("c1", &session, 0), None).await;
        let _other = hub.bg_fake_running(&session, true).unwrap();
        hub.bg_end_to_chat(&session, &dir, &ended("c2", &session, 0), None).await;
        let inbox = session.inbox();
        let within = |id: &str| inbox.items.iter().find(|i| i.prompt_id == id).unwrap().within;
        assert_eq!(within("bg-done-c1"), Some(crate::hub::inbox::WAKE_DEBOUNCE_MS));
        assert_eq!(within("bg-done-c2"), Some(OWN_END_HOLD_MS));
    }

    /// After a recent own end: [`OWN_END_POLL_HOLD_MS`]; older or orphan: no.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_loop_of_task_ends_wakes_its_chat_less_often() {
        let (hub, session) = hub_with_chat("plain-bg-loop", false).await;
        let dir = hub.bg_dir(&session);
        std::fs::create_dir_all(&dir).unwrap();
        let generation = bg_generation(&dir, true).unwrap();
        let now = crate::store::now_ms();
        let done = |id: &str, ago: u64, subagent: Option<Value>| {
            let record = Record {
                id: id.into(),
                session_id: session.id.clone(),
                command: "make test".into(),
                generation: generation.clone(),
                notify: true,
                exit_code: Some(0),
                ended_at: Some(now - ago),
                subagent,
                ..Record::default()
            };
            // Its mark's time is when it reached the chat: when it ended, here.
            let mark = bg_run::notified_path(&dir, id);
            std::fs::write(&mark, b"").unwrap();
            let at = std::time::UNIX_EPOCH + std::time::Duration::from_millis(now - ago);
            std::fs::File::options().write(true).open(&mark).unwrap().set_modified(at).unwrap();
            record
        };
        bg_run::write_record(&dir, &done("old", POLL_WINDOW_MS + 60_000, None)).unwrap();
        bg_run::write_record(&dir, &done("sub", 20_000, Some(json!({"id": "a1"})))).unwrap();
        let mut fresh = ended("p1", &session, 0);
        fresh.ended_at = Some(now);
        hub.bg_end_to_chat(&session, &dir, &fresh, None).await;
        bg_run::write_record(&dir, &done("p0", 20_000, None)).unwrap();
        let mut next = ended("p2", &session, 0);
        next.ended_at = Some(now);
        hub.bg_end_to_chat(&session, &dir, &next, None).await;
        let inbox = session.inbox();
        let within = |id: &str| inbox.items.iter().find(|i| i.prompt_id == id).unwrap().within;
        assert_eq!(within("bg-done-p1"), Some(crate::hub::inbox::WAKE_DEBOUNCE_MS));
        assert_eq!(within("bg-done-p2"), Some(OWN_END_POLL_HOLD_MS));
        drop(inbox);
        // A handed-off earlier end is no loop.
        std::fs::write(
            bg_run::notified_path(&dir, "p0"),
            super::super::bg_handoff::HANDED_OFF_MARK,
        )
        .unwrap();
        let mut again = ended("p4", &session, 0);
        again.ended_at = Some(now);
        hub.bg_end_to_chat(&session, &dir, &again, None).await;
        {
            let inbox = session.inbox();
            let within = inbox.items.iter().find(|i| i.prompt_id == "bg-done-p4").unwrap().within;
            assert_eq!(
                within,
                Some(crate::hub::inbox::WAKE_DEBOUNCE_MS),
                "a dropped end is no loop"
            );
        }
        // Other command: no loop, wakes now.
        let mut chain = ended("p3", &session, 0);
        chain.command = "cargo test".into();
        chain.ended_at = Some(now);
        hub.bg_end_to_chat(&session, &dir, &chain, None).await;
        let inbox = session.inbox();
        let within = inbox.items.iter().find(|i| i.prompt_id == "bg-done-p3").unwrap().within;
        assert_eq!(within, Some(crate::hub::inbox::WAKE_DEBOUNCE_MS));
    }

    /// Exit-0 ends wake in seconds, not 15 min (a1193, 2026-11-28: read as "nothing woke it").
    #[tokio::test]
    async fn a_coordinators_and_an_orphans_exit_zero_end_wake_within_seconds() {
        let window = crate::hub::inbox::WAKE_DEBOUNCE_MS;
        let (hub, session) = hub_with_chat("coord-bg-soon", true).await;
        let dir = cmux_unix_socket::short_test_dir("bg-soon-coord");
        hub.bg_end_to_chat(&session, dir.path(), &ended("s1", &session, 0), None).await;
        let (plain, lead) = hub_with_chat("plain-bg-orphan-soon", false).await;
        let lead_dir = cmux_unix_socket::short_test_dir("bg-soon-orphan");
        let mut spool = bg_run::Spool::create(lead_dir.path(), "s2", 1 << 20).unwrap();
        spool.write(b"3 passed\n").unwrap();
        let sub = json!({"id": "a9d84c88ffff", "type": "fork"});
        plain.bg_end_to_chat(&lead, lead_dir.path(), &ended("s2", &lead, 0), Some(&sub)).await;
        for (chat, id) in [(&session, "bg-done-s1"), (&lead, "bg-done-s2")] {
            let inbox = chat.inbox();
            let item = inbox.items.iter().find(|i| i.prompt_id == id).expect(id);
            assert_eq!(item.within, Some(window), "{id}: nothing of its chat can join it");
            assert_eq!(item.due(), item.at + window, "{id}: due in seconds, not 15 minutes");
            assert!(inbox.timer.is_some(), "{id}: its wake is timed");
        }
    }

    /// Its failed end is still a prompt, at once.
    #[tokio::test]
    async fn an_unlisted_chats_failed_end_is_unchanged() {
        let (hub, session) = hub_with_chat("plain-bg-bad", false).await;
        let dir = cmux_unix_socket::short_test_dir("bg-fold-unlisted-bad");
        hub.bg_end_to_chat(&session, dir.path(), &ended("u3", &session, 1), None).await;
        assert!(session.inbox().items.is_empty());
        assert!(!bg_run::notified_path(dir.path(), "u3").exists(), "it took the prompt path");
    }
}

/// `cargo test -p acpmux --lib bg_watch_idle_bench -- --ignored --nocapture`:
/// 50 tasks; idle context switches (10 s), unlock-to-fire delay.
#[cfg(all(test, target_os = "linux"))]
mod idle_bench {
    use super::*;
    use std::time::{Duration, Instant};

    fn watch_thread_switches() -> u64 {
        let task = std::fs::read_dir("/proc/self/task")
            .unwrap()
            .flatten()
            .find(|t| {
                std::fs::read_to_string(t.path().join("comm"))
                    .is_ok_and(|c| c.trim() == "acpmux-bg-watch")
            })
            .expect("the watcher thread runs");
        std::fs::read_to_string(task.path().join("status"))
            .unwrap()
            .lines()
            .filter(|l| l.contains("ctxt_switches:"))
            .filter_map(|l| l.split_whitespace().nth(1)?.parse::<u64>().ok())
            .sum()
    }

    #[test]
    #[ignore = "bench: run alone with --ignored --nocapture"]
    fn bg_watch_idle_bench() {
        let dir = cmux_unix_socket::short_test_dir("bg-bench");
        let (tx, rx) = std::sync::mpsc::channel::<Instant>();
        let mut held = Vec::new();
        for i in 0..50 {
            let path = dir.path().join(format!("b{i}.lock"));
            let file = crate::home_fs::create_file(&path).unwrap();
            held.push(
                cmux_file_lock::FileLock::try_take(file, cmux_file_lock::Kind::Exclusive).unwrap(),
            );
            let tx = tx.clone();
            watcher().watch(
                path,
                0xbe_0001,
                "bench".into(),
                || true,
                move || {
                    let _ = tx.send(Instant::now());
                },
            );
        }
        std::thread::sleep(Duration::from_secs(2));
        let before = watch_thread_switches();
        std::thread::sleep(Duration::from_secs(10));
        let wakes = watch_thread_switches() - before;
        let mut delays = Vec::new();
        for lock in held.drain(..).take(30) {
            let let_go = Instant::now();
            drop(lock);
            let fired = rx.recv_timeout(Duration::from_secs(60)).expect("its end fired");
            delays.push(fired.duration_since(let_go).as_secs_f64() * 1000.0);
            // Apart from the tick, so each delay is its own.
            std::thread::sleep(Duration::from_millis(137));
        }
        delays.sort_by(f64::total_cmp);
        println!(
            "BENCH bg_watch idle_switches_10s={wakes} end_delay_ms p50={:.3} p90={:.3} max={:.3}",
            delays[delays.len() / 2],
            delays[delays.len() * 9 / 10],
            delays[delays.len() - 1]
        );
    }
}
