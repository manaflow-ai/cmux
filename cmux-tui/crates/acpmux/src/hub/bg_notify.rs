//! Part of `Hub`; see `hub/mod.rs`. A background task started with `notify` (`bg_tasks.rs`; the
//! `acpmux` MCP server's `bg_start` asks for it unless told not to) brings its end to its chat:
//! one message when it exits, is stopped, is killed or is lost, so the agent never has to
//! remember `bg_output`. Leo, 2026-11-03: "hmm claude code desktop's summarization of tool
//! calls/parsing of them seem kinda good? we should bea bel to do that AND have condensed tools
//! that are callable in acpmux/cmux-next..."
//!
//! - The end is learned from the runner's own lock (`bg_run.rs`), which the runner holds until
//!   it wrote its exit, or the kernel frees when the runner dies. One thread of the process
//!   (`acpmux-bg-watch`, [`watcher`]) holds every watched task's lock file open and tries each
//!   lock without blocking: the threads stay constant at any task count (a host at load 170 had
//!   42 threads parked in `flock`, one per task, 2026-11-23). On Linux it tries them when one of
//!   the lock files is closed (inotify; the runner's end closes it), else once a [`TICK`]: 50
//!   running tasks woke it 10 times in 10 idle seconds, and a task's end waited half a tick for
//!   its notice (`idle_bench`). A purged chat's tasks leave it ([`Hub::bg_unwatch_session`]).
//! - The message is a tool's notice (`prompt_provenance::notice`, sender `acpmux`): its title is
//!   the task's summary line (`bg_run::outcome`), its body the last [`NOTICE_LINES`] lines of
//!   output. A chat whose turn runs reads it at that turn's next tool step, as a lane's report
//!   steers in (`lane_reports.rs`): queued behind the turn, it was a turn of its own once the turn
//!   ended, and 92 of 382 such turns in a day did nothing (no tool, or only a wait or a status
//!   read; median 125k tokens each, 13.4M tokens a day on one lane VM, cmuxterm-hq
//!   `tools/transcript-analytics/tx_noop_turns.py`, 2026-11-24). An idle chat gets it as a turn
//!   of its own; a turn it may not steer into (the person's own, one past its cap, a review's, an
//!   agent that does not steer) or that ends before the agent read it gets it after, as before
//!   (`turns.rs` `run_prompt_joined`, `steer_end.rs`). Leo, 2026-11-24: "anyways, for these
//!   transcript analyses, we can likely do more tooling on things. and expand on our current
//!   repertoir."
//! - Once per task: its prompt id is `bg-done-<task>`, sent with `resend`, so a second send (a
//!   restart between the send and the mark) is answered from the chat's log instead of running
//!   again; and once the chat took it, `<task>.notified` beside the record says so, so a
//!   restarted daemon ([`Hub::bg_notify_resume`]) watches only tasks whose end is still owed.
//! - A chat that is stopped, closing or purged, a daemon that is shutting down, and a record of
//!   another folder generation get none (the mark stays unwritten).
//! - A task a Claude Code subagent started through MCP (`Record::subagent`, `subagent_call.rs`)
//!   brings its end to that subagent while it runs, as a lane's no-wait report does
//!   (`lane_report_subagents.rs`): left in its folder, handed over after its next Bash or acpmux
//!   MCP call, and marked sent once left. One it never took, or one that ended after it stopped
//!   or while no subagent runs, goes to the chat, saying whose it was (W5-M, 2026-11-08: the end of a subagent's
//!   `acpmux run` task carried a lane's reply into its lead's chat). One that went well goes
//!   through the chat's inbox, as a coordinator's does; a failed one wakes it at once
//!   ([`holds_end`]). Every exit-0 end that waits in the inbox, these and the lead's own in an
//!   idle chat, waits only for company that can come: [`OWN_END_HOLD_MS`] while another of its
//!   tasks with `notify` runs, else the inbox's burst window, longer only in a loop
//!   ([`end_hold`]). None waits for a class deadline, so a job's end wakes its owner within
//!   seconds.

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
    /// Whether the chat is looping on `record`'s command ([`OWN_END_POLL_HOLD_MS`]): another of
    /// its own `notify` tasks (no subagent's) with the same command ended with exit 0 and reached
    /// the chat (its sent mark, not a handed-off drop's) less than [`POLL_WINDOW_MS`] before this
    /// one ended. The window counts from when that end reached the chat (its mark's time), so a
    /// loop's every end after the first waits, not every other one. A build then its tests, or any
    /// chain of different short tasks, is no loop: each end wakes the chat at once (review of
    /// cmux#66239).
    fn bg_own_end_recently(&self, dir: &Path, record: &Record) -> bool {
        let end = record.ended_at.unwrap_or_else(crate::store::now_ms);
        self.bg_records(dir).tasks.iter().any(|t| {
            let r = &t.record;
            if r.id == record.id
                || !r.notify
                || r.subagent.is_some()
                || r.exit_code != Some(0)
                || r.command != record.command
                || r.ended_at.is_none_or(|at| at >= end)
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

    /// Watches task `record` of folder `dir` and, once its runner is gone, logs its ended row in
    /// the process registry (`bg_registry.rs`) and sends its end to its chat ([`Hub::bg_notify`],
    /// a task with `notify`). Outside a runtime it watches nothing.
    pub(super) fn bg_watch(self: &Arc<Self>, dir: &Path, record: &Record) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else { return };
        let lock = bg_run::lock_path(dir, &record.id);
        let (dir, id) = (dir.to_owned(), record.id.clone());
        let session = record.session_id.clone();
        // Weak: a watch never keeps a dropped hub alive, and a dropped hub sends nothing.
        let hub = Arc::downgrade(self);
        let owner = Arc::as_ptr(self) as usize;
        // A stopping hub sends nothing (`bg_notify`), so it no longer holds the watch.
        let alive = hub.clone();
        let alive = move || alive.upgrade().is_some_and(|h| !h.stopping.load(Ordering::SeqCst));
        watcher().watch(lock, owner, record.session_id.clone(), alive, move || {
            handle.spawn(async move {
                if let Some(hub) = hub.upgrade() {
                    // Off the runtime's workers: a publish takes its chat's lock, writes the log,
                    // and waits to try again when the log refused the end (`bg_registry.rs`).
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

    /// Shares the task's existing liveness watch with a bounded output request.
    pub(crate) async fn bg_wait_for_output(
        self: &Arc<Self>,
        session: &Session,
        id: &str,
        bound: std::time::Duration,
    ) -> Result<(), crate::rpc::RpcError> {
        let (dir, record) = self.bg_record(session, id)?;
        if record.ended_at.is_some() || super::bg_tasks::bg_gone(&dir, id) {
            return Ok(());
        }
        let path = bg_run::lock_path(&dir, id);
        let owner = Arc::as_ptr(self) as usize;
        let receiver = watcher().subscribe(&path, owner).or_else(|| {
            // The daemon may have just adopted the task, before its startup pass watches it.
            self.bg_watch(&dir, &record);
            watcher().subscribe(&path, owner)
        });
        if let Some(mut receiver) = receiver {
            // Removing the watch on exit, purge or daemon shutdown closes the channel.
            let _ = tokio::time::timeout(bound, receiver.changed()).await;
        }
        Ok(())
    }

    /// Stops watching the tasks of chat `session_id` (it is purged): their ends go nowhere, and
    /// a runner that outlives the purge holds no watch.
    pub(super) fn bg_unwatch_session(&self, session_id: &str) {
        watcher().unwatch(std::ptr::from_ref(self) as usize, session_id);
    }

    /// Stops every watch of this hub (it shut down): a hub shut down in this process may live
    /// on (its loops hold it until the daemon stops), and its watch kept would take the end a
    /// restarted hub's pass watches for (`Watcher::watch` keeps the first live watch of a lock).
    pub(super) fn bg_unwatch_all(&self) {
        watcher().unwatch_owner(std::ptr::from_ref(self) as usize);
    }

    /// At a start: watches every task of every chat folder that still runs, or whose end is still
    /// owed (asked for, not marked sent), and logs each running one's registry row
    /// (`bg_registry.rs`). One owed that ended while no daemon ran is sent at once.
    ///
    /// It reads only the records whose folder listing shows no `.notified` mark: on the owner's
    /// Mac 5,000 of 6,043 records had one (2026-11-11).
    pub(super) fn bg_notify_resume(self: &Arc<Self>) {
        let root = crate::config::home().join("bg");
        // Only this hub's chats: an end goes nowhere but a chat it holds (`bg_notify`), and the
        // first live watch of a lock keeps it (`Watcher::watch`), so a watch taken for another
        // hub's chat (hubs of one home in one process) would swallow the end that hub owes.
        let held: std::collections::HashSet<String> =
            self.sessions.lock().unwrap_or_else(|e| e.into_inner()).keys().cloned().collect();
        for entry in std::fs::read_dir(&root).into_iter().flatten().flatten() {
            // `.purged` and the like are no chat's.
            if entry.file_name().to_string_lossy().starts_with('.') {
                continue;
            }
            // A chat's folder is named by its id (`bg_run`): another hub's is not read at all.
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

    /// [`Self::bg_notify_resume`] on a thread of its own, after the store is ready: it reads a
    /// file per task of every chat, thousands at a start, cold after an update (8.9 s on a
    /// fleet Mac's disk), and nothing that answers a request or adopts an agent waits on it.
    /// A task's end it finds owed reaches its chat a little later, as one that ends now does.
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

    /// Sends task `id`'s end to chat `session_id` (module docs), unless it went already.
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
        // The task no longer holds its chat's idle period up (`idle_governor.rs`): the reaper
        // takes the new deadline.
        self.idle_wake.notify_one();
        if session.closing.load(Ordering::SeqCst)
            || session.purged.load(Ordering::SeqCst)
            || session.status() == SessionStatus::Closed
        {
            return;
        }
        // A subagent's task: its end goes to that subagent while it runs, as a lane's report.
        if let Some(sub) = &record.subagent
            && self.bg_end_to_subagent(&session, dir, &record, sub)
        {
            return;
        }
        // Its subagent stopped, or none runs: the chat gets it, saying whose it was.
        self.bg_end_to_chat(&session, dir, &record, record.subagent.as_ref()).await;
    }

    /// Sends task `record`'s end to its chat `session`, saying it is for subagent `ended` (one
    /// that started the task and ended before it took the end).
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
        // A task end with nothing to say to anyone (its subagent ended, it went well, it wrote
        // nothing) is not sent: it counts as sent, so no restart owes it (Leo, 2026-11-12, on a
        // chat of such ends: "What the h*** is this?").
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
        // An exit-0 end whose command handed off, in an idle chat, starts no turn
        // (`bg_handoff.rs`).
        let idle = session.turn().is_none() && session.read_meta(|m| m.turn_count) > 0;
        if super::bg_handoff::drops_end(dir, id, ok, idle, &mark) {
            return;
        }
        // Company is a task whose end comes to this chat: not one a running subagent takes.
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

    /// Brings task end `end` to chat `session`. `taken` runs once the chat holds it or took it,
    /// never for a send that failed. Shared by the daemon's tasks (above) and the ends of a
    /// harness's own background processes that its harness never brings back
    /// (`harness_end_wake.rs`).
    pub(super) async fn deliver_task_end(
        self: &Arc<Self>,
        session: &Arc<Session>,
        end: TaskEnd,
        taken: impl FnOnce() + Send + 'static,
    ) {
        let TaskEnd { prompt_id, text, mut provenance, ok, orphan, company, polling } = end;
        // An ok end goes through the inbox when it is a coordinator's or its subagent ended
        // first ([`holds_end`]), or the chat is idle: it waits there seconds for company that
        // can come, longer only in a loop ([`end_hold`]), then wakes the chat, and counts as
        // sent there. A failed one wakes the chat at once; the lead's own end in a running turn
        // steers in.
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
        // A prompt that wakes an idle chat for an ended subagent's task resumes the chat's
        // session id: one start at a time, and not while a subagent still runs (`resume_gate.rs`).
        let gate = super::resume_gate::ResumeGate::for_end(session, orphan).await;
        let opts = PromptOptions {
            prompt_id: Some(prompt_id),
            // A send the chat took before a restart is answered from its log, never run again.
            resend: true,
            provenance: Some(provenance),
            agent: Some(SENDER.to_owned()),
            class: Some(crate::prompt_class::PromptClass::Result),
            // Taken (or a duplicate of one taken): never sent again.
            on_accepted: Some(Box::new(move |_| {
                drop(gate);
                taken()
            })),
            ..PromptOptions::default()
        };
        let blocks = vec![json!({"type": "text", "text": text})];
        // Into a running turn at its next tool step, else a turn of its own (module docs).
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
    /// Another of the chat's own ended well just before it: a loop ([`OWN_END_POLL_HOLD_MS`]).
    pub(super) polling: bool,
}

impl Hub {
    /// Leaves task `record`'s end for subagent `sub` (`{id, type}`) of `session`, which started
    /// it: true when it is left (the subagent's hook hands it over after its next Bash or acpmux
    /// MCP call, `bg_hook.rs`), false when that subagent stopped or none of `session` runs, so
    /// the end goes to `session` itself. Once left, the end counts as sent (`.notified`): a
    /// restart finds it in the subagent's folder (`subagent_notice.rs`), not owed here. A crash
    /// between leaving it and the mark leaves it again at the next start: the subagent may then
    /// read it twice (the chat's path has `resend` for this; the subagent's has none).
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
        // Only the task's id: the sweep finds its folder from the chat (`bg_end_swept`).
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

    /// A task end left for a subagent that none took (`lane_report_subagents.rs` sweep): to
    /// chat `session_id`, saying whose it was. Only a task of that chat's own folder, of its
    /// current generation, whose end was asked for. Its sent mark is removed first: until the
    /// chat takes it (`on_accepted` marks it again), a restarted daemon still owes it
    /// ([`Hub::bg_notify_resume`]), so a failed or cut-short send loses nothing.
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

/// The end's notice: its outcome as the title, `warn` unless it went well (an exit 0 whose
/// command may hide a failure, `bg_run::exit_warning`, is not known to have gone well).
///
/// `outcome` is what the chat's line says (webviews `bgDoneNotice.ts`): `failed` only for an end that
/// failed (a nonzero exit, stopped, killed, lost), `unverified` for an exit 0 whose command may hide
/// a failure, `finished` otherwise. The severity stays `warn` for an unverified end, so the agent
/// still looks; the person's line no longer calls an exit 0 a failure (Leo, 2026-12-04, on
/// "Background task failed" for a task that exited 0: "wtf happened to the chat rendering?").
fn end_notice(dir: &Path, record: &Record) -> Value {
    let view = bg_view(dir, record, 0);
    let (summary, status) = bg_run::outcome(&view);
    let warned = view.get("exitWarning").is_some();
    let severity = if status == "ok" && !warned { "info" } else { "warn" };
    json!({"sender": SENDER, "severity": severity, "title": summary,
        "outcome": end_outcome(status, warned)})
}

/// A task end's outcome for the chat's line (`end_notice`).
fn end_outcome(status: &str, exit_warning: bool) -> &'static str {
    match (status, exit_warning) {
        ("ok", false) => "finished",
        ("ok", true) => "unverified",
        _ => "failed",
    }
}

/// Whether a task end goes through the chat's inbox even into a running turn: one that went well
/// (`ok`), in a coordinator's chat (`listed`, RFD 0041), or whose subagent ended before it
/// (`orphan`), so ends that come together steer in as one notice. A failed end still wakes the
/// chat at once: its exit is the news.
///
/// These were held to the result class's deadline (15 minutes, `prompt_class::due_at`), which
/// was the remaining way a task end woke its owner minutes late: an orphan's end because 35% of
/// the turns it started did nothing (74 of 213 on one lane VM, 2026-11-26; Leo: "simply clear th
/// nonsense"), a coordinator's to batch. But the owner may have ended its turn to wait for that
/// very end, and the Chief then read the silence as "nothing woke it" and nudged it, which
/// cancelled the late wake (a1193, 2026-11-28): one end, two wakes, minutes lost. Now each wakes
/// within seconds as the lead's own does ([`end_hold`]); an orphan's exit-0 end with no output
/// is still dropped ([`orphan_display`]), and a no-op turn costs less than a stalled owner.
fn holds_end(ok: bool, listed: bool, orphan: bool) -> bool {
    ok && (listed || orphan)
}

/// How long the lead's own exit-0 end waits in a plain chat's inbox before it wakes the chat,
/// while another of the chat's tasks with `notify` runs (`company`): an end that comes within it
/// goes in the same notice. One lane's 24 h (one lane VM, 2026-11-26): 1,177 of its 3,060 wakes
/// (38%) were task ends, each a turn of its own. Leo: "us not getting swamped by our own
/// wake-ups, our own tool calls".
///
/// It was 5 minutes, for every such end, and that was most of what made an acpmux chat slower
/// than the same agent in a terminal, where Claude Code's own background command wakes it at
/// once (cmux#65869). The chat had ended its turn to wait for that very end: in 19 worker chats
/// Chief started on 2026-11-28, 15 such waits were each woken 300 s after the task ended, 75
/// minutes in all, 5 of them with no other task of the chat running that could have joined. Of 94 back-to-back exit-0 ends in a chat that day, 16 came within 30 s of the one
/// before and 37 within 5 minutes: 30 s keeps the bursts that come together, and the rest are
/// the long waits (fleet runs, CI) that the agent acts on one at a time anyway.
pub(super) const OWN_END_HOLD_MS: u64 = 30 * 1000;

/// How long the lead's own exit-0 end waits when another of its own ended well less than
/// [`POLL_WINDOW_MS`] before it: a chat that ends a task that often is looping on one (`sleep 20;
/// gh pr checks`, a retry), and each wake is a whole turn. With the short holds alone such a loop
/// woke its chat about every 22 s, over 100 turns an hour, where the 5-minute hold allowed 12
/// (review of cmux#66239); this caps it near 20 while a single wait, or waits minutes apart
/// (fleet runs, CI), still wakes the chat at once.
pub(super) const OWN_END_POLL_HOLD_MS: u64 = 3 * 60 * 1000;

/// See [`OWN_END_POLL_HOLD_MS`].
pub(super) const POLL_WINDOW_MS: u64 = 3 * 60 * 1000;

/// Whether a task end waits in the chat's inbox, and its deadline there (ms): `None` sends it as
/// a prompt (a failure: its exit is the news; the lead's own exit-0 end into a running turn
/// steers in). An exit-0 end when the chat is `idle` (no turn runs, and it ran one), or one
/// [`holds_end`] routes through the inbox, waits [`OWN_END_POLL_HOLD_MS`] in an idle chat when
/// another of its own runs of the same command ended well just before (`polling`, a loop),
/// [`OWN_END_HOLD_MS`] while another of its `notify` tasks runs (`company`), else only the
/// inbox's burst window, as nothing of its own can join it. No end waits for a class deadline.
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

/// The provenance field that says how the chat draws a task end (`"none"` or `"line"`).
const DISPLAY: &str = "display";

/// What happens to a task end whose subagent ended before it (`orphan`), so it would come to the
/// lead: one that went well and wrote nothing tells no one anything and is not sent (`"none"`);
/// any other is sent and draws as one quiet line, its output behind it (`"line"`). A failure
/// with no output is still sent: its exit is the news. A task end for the chat's own agent keeps
/// its usual row (`None`) (Leo, 2026-11-12, on such an end drawn as a card: "hm? what happened
/// here").
fn orphan_display(orphan: bool, wrote: bool, notice: &Value) -> Option<&'static str> {
    if !orphan {
        return None;
    }
    let ok = notice.get("severity").and_then(Value::as_str) == Some("info");
    Some(if ok && !wrote { "none" } else { "line" })
}

/// The command sends its stdout to a file: an unquoted `>` or `>>` (also `1>`, `&>`), not an fd
/// copy (`2>&1`, `>&2`) and not stderr alone (`2>`). Read, never run; a quoted `>` is text.
fn stdout_to_file(command: &str) -> bool {
    let cs: Vec<char> = command.chars().collect();
    let mut quote: Option<char> = None;
    let mut i = 0;
    while let Some(&c) = cs.get(i) {
        match quote {
            Some(q) => {
                if c == q {
                    quote = None;
                } else if c == '\\' && q == '"' {
                    i += 1;
                }
            }
            None => match c {
                '\'' | '"' => quote = Some(c),
                '\\' => i += 1,
                '>' => {
                    let before = i.checked_sub(1).and_then(|j| cs.get(j)).copied();
                    let after = cs.get(i + 1).copied();
                    let after2 = if after == Some('>') { cs.get(i + 2).copied() } else { after };
                    let other_fd = before.is_some_and(|b| b.is_ascii_digit() && b != '1')
                        && i.checked_sub(2)
                            .and_then(|j| cs.get(j))
                            .is_none_or(|p| p.is_whitespace());
                    if after2 != Some('&')
                        && !other_fd
                        && before != Some('>')
                        && before != Some('<')
                    {
                        return true;
                    }
                }
                _ => {}
            },
        }
        i += 1;
    }
    false
}

/// The message's body: the task's id and command, and its last [`NOTICE_LINES`] lines; and
/// whether the task wrote any output.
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
        // A command that sent its stdout to a file wrote its output there: "wrote no output"
        // says the opposite of what it did, and the command line in this body already shows where.
        if !stdout_to_file(&record.command) {
            body.push_str("\nIt wrote no output.");
        }
    } else {
        body.push_str(&format!("\nLast {} lines of its output:\n", tail.len()));
        body.push_str(&tail.join("\n"));
        body.push_str("\n(bg_output reads all of it.)");
    }
    (body, !tail.is_empty())
}

/// How often the watcher tries the watched locks when it cannot be told of their close: on macOS,
/// and on Linux while a watched lock has no close watch (no inotify, or a lock let go before its
/// watch was added).
const TICK: std::time::Duration = std::time::Duration::from_secs(1);

/// How often the watcher tries every lock anyway while each has its close watch (Linux). A
/// runner's lock is its own open file, which it closes at its end (`drop(lock)` in `bg_run.rs`,
/// or the kernel at its death), so the close event is the news; this only bounds one missed.
#[cfg(target_os = "linux")]
const CLOSE_FALLBACK: std::time::Duration = std::time::Duration::from_secs(30);

/// The process's one watcher of background tasks' locks (module docs).
fn watcher() -> &'static Watcher {
    // test-hook-allow: holds no hook; the daemon's one watcher, each watch keyed by its own lock file, so no test replaces another's
    static WATCHER: std::sync::OnceLock<Watcher> = std::sync::OnceLock::new();
    WATCHER.get_or_init(Watcher::default)
}

/// Lock files watched until nothing holds them; each fires its end once, from one thread.
#[derive(Default)]
struct Watcher {
    state: StdMutex<WatchState>,
    /// Wakes the thread from an idle wait when a watch is added.
    added: std::sync::Condvar,
}

#[derive(Default)]
struct WatchState {
    /// By lock path: a task watched twice (a start and a restart's pass) ends once; a watch whose
    /// hub is gone or stopping gives way to the next.
    watches: HashMap<std::path::PathBuf, Watch>,
    /// The watcher thread runs.
    running: bool,
    /// Linux: the close watches of the locks, and the wake of the thread's wait for them.
    #[cfg(target_os = "linux")]
    closes: Option<Closes>,
}

/// One inotify instance asked only for closes of the watched lock files: the watcher thread
/// sleeps in `poll` on it (and on `wake`) instead of probing every lock once a [`TICK`], so an
/// idle daemon with running background tasks does not wake each second, and a task's end is
/// seen when it comes rather than up to a tick later.
#[cfg(target_os = "linux")]
struct Closes {
    watches: inotify::Watches,
    /// An eventfd: a watch added without a close watch shortens the thread's wait to a tick.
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
    /// Created only for a task with a waiting tool call. Dropped when its watch ends.
    completion: Option<tokio::sync::watch::Sender<()>>,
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

    /// The close watch of the lock at `path`, opened as `file`. None when it cannot be had, or
    /// when the lock was let go before it was added (that close came before the watch, so no
    /// event will): such a watch is probed each tick, and the thread is woken to wait a tick.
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

/// Waits up to `wait` for a close of a watched lock (or a wake), then drains what came.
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
    fn subscribe(&self, path: &Path, owner: usize) -> Option<tokio::sync::watch::Receiver<()>> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let watch = state.watches.get_mut(path).filter(|watch| watch.owner == owner)?;
        Some(watch.completion.get_or_insert_with(|| tokio::sync::watch::channel(()).0).subscribe())
    }

    /// Calls `end` once nothing holds the lock at `path` (a missing file holds nothing: at once).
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
        // The first watch of a lock keeps it, unless its hub is gone or stopping: a hub shut down in
        // this process (a restart) leaves its watches behind, and keeping one sends that end nowhere.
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
                completion: None,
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

    /// The watcher thread: idle while nothing is watched, else a probe of every lock after each
    /// close of one (Linux; at most [`CLOSE_FALLBACK`] apart), or each tick.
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

/// Whether nothing holds the lock of `file`, without blocking; a probe that takes it lets go
/// at once, so a liveness probe elsewhere sees it free. An interrupted probe counts as held (the
/// next tick tries again); another error as free, as the runner's lock is then no news.
fn unlocked(file: &std::fs::File) -> bool {
    use cmux_file_lock::{FileLock, Kind};
    match FileLock::held_elsewhere(file, Kind::Exclusive) {
        Ok(held) => !held,
        Err(e) => e.kind() != std::io::ErrorKind::Interrupted,
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;
    use crate::hub::inbox::Item;
    use crate::prompt_class::PromptClass;

    /// Only a failed end says failed: an exit 0 a pipe may have hidden is unverified, not failed.
    #[test]
    fn an_exit_0_with_an_exit_warning_is_unverified_not_failed() {
        assert_eq!(end_outcome("ok", false), "finished");
        assert_eq!(end_outcome("ok", true), "unverified");
        assert_eq!(end_outcome("failed", false), "failed");
        assert_eq!(end_outcome("failed", true), "failed");
    }

    /// The body names the task and carries only its last lines; a cut first line goes.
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
        assert!(stdout_to_file("make test > log 2>&1; echo done"));
        assert!(stdout_to_file("make test >> log"));
        assert!(stdout_to_file("make test &> log"));
        assert!(stdout_to_file("make test 1> log"));
        assert!(!stdout_to_file("make test 2>&1"));
        assert!(!stdout_to_file("make test 2> err.log"));
        assert!(!stdout_to_file("make test >&2"));
        assert!(!stdout_to_file("echo 'a > b'"));
        assert!(!stdout_to_file("sleep 5"));
    }

    /// A task end whose subagent ended draws nothing when it went well with no output, one quiet
    /// line otherwise; the chat's own task end keeps its row.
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

    /// 200 watched tasks take one thread, not 200; a lock let go fires its end once, within a
    /// tick or two; a purged chat's watches go without firing while their locks are still held.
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

    /// A hub with idle chat `name` (it ran turns before; no agent), on the coordinator list
    /// when `listed`.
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

    /// In a chat on the coordinator list, an end with exit 0 goes through the inbox: it waits
    /// there seconds (its wake timed), counts as sent, rides with any notice that goes first, and
    /// a second send adds no second one.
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
        // It rides with the next turn the chat takes: a lane's block wakes it, the end is in
        // that notice.
        let block = Item::carried("b1", "lane-a", "blocked on #12");
        let mut block = block;
        block.noticed = false;
        block.class = PromptClass::Block;
        session.inbox().items.push(block);
        let inbox = session.inbox();
        let new: Vec<&Item> = inbox.items.iter().filter(|i| !i.noticed).collect();
        assert!(super::super::inbox::render(&new).0.contains("exit 0"));
    }

    /// A failed end (nonzero exit, a signal) wakes the chat as before, listed or not: it is
    /// never left in the inbox.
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
            // Held, it would be marked sent at once; a prompt is marked only when a turn takes
            // it, and this chat has no agent to take it.
            assert!(!bg_run::notified_path(dir.path(), id).exists(), "{id} took the prompt path");
        }
    }

    /// Which ends wait in the inbox: one that went well, in a listed chat or of an ended subagent.
    #[test]
    fn which_task_ends_are_held() {
        assert!(holds_end(true, true, false), "a coordinator's own exit 0");
        assert!(holds_end(true, false, true), "an ended subagent's exit 0, any chat");
        assert!(!holds_end(true, false, false), "the lead's own exit 0 in a plain chat wakes");
        assert!(!holds_end(false, true, true), "a failure always wakes");
        assert!(!holds_end(false, false, true));
    }

    /// In a chat not on the list, the exit-0 end of a task whose subagent ended goes through the
    /// inbox: it waits there seconds, counts as sent, and names whose it was. Its failed end
    /// still wakes at once.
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

    /// Which ends wait, and how long: every exit-0 end that waits, a coordinator's and an
    /// orphan's too, [`OWN_END_HOLD_MS`] while another of its chat's tasks can join it, else the
    /// burst window, longer only in an idle chat's loop; a failure not at all.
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
        // The chat ended its turn to wait for this end: it hears of it about as soon as a
        // terminal agent's own background command would wake it, never 5 minutes on (#65869).
        const { assert!(OWN_END_HOLD_MS <= 30_000) };
    }

    /// A chat not on the list holds its own exit-0 end: an inbox item due within the burst window
    /// when no other task of it runs, marked sent, no turn tried; a second end in that window
    /// joins it, one wake for both.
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

    /// While another of the chat's `notify` tasks runs, its exit-0 end waits [`OWN_END_HOLD_MS`]
    /// for that one to join it; a task without `notify` brings no end, so it is no company.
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

    /// A chat looping on a task (another of its own ended well just before this one) waits
    /// [`OWN_END_POLL_HOLD_MS`]; one whose last end was longer ago, or was a subagent's, does
    /// not.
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
        {
            let inbox = session.inbox();
            let within = |id: &str| inbox.items.iter().find(|i| i.prompt_id == id).unwrap().within;
            assert_eq!(within("bg-done-p1"), Some(crate::hub::inbox::WAKE_DEBOUNCE_MS));
            assert_eq!(within("bg-done-p2"), Some(OWN_END_POLL_HOLD_MS));
        }
        // An earlier end of the same command that was handed off (dropped, never shown) is no
        // loop either.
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
        // A build, then its tests: another command, so no loop; it wakes the chat at once.
        let mut chain = ended("p3", &session, 0);
        chain.command = "cargo test".into();
        chain.ended_at = Some(now);
        hub.bg_end_to_chat(&session, &dir, &chain, None).await;
        let inbox = session.inbox();
        let within = inbox.items.iter().find(|i| i.prompt_id == "bg-done-p3").unwrap().within;
        assert_eq!(within, Some(crate::hub::inbox::WAKE_DEBOUNCE_MS));
    }

    /// Every exit-0 end wakes its owner within seconds: a coordinator's own and one whose
    /// subagent ended too, not at the result class's 15-minute deadline. a1193, 2026-11-28: a
    /// held end read as "nothing woke it", and the Chief's nudge cancelled the late wake.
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

/// `cargo test -p acpmux --lib bg_watch_idle_bench -- --ignored --nocapture`: with 50 background
/// tasks running, the watcher thread's context switches over 10 idle seconds, then the delay
/// from each task's end (its lock let go) to its end firing. Touches only `watcher().watch`, so
/// the same bench runs on a tree without the close watch.
#[cfg(all(test, acpmux_tests_hub, target_os = "linux"))]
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
