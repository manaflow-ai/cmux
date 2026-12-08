//! Computer Use sessions whose owner is gone: the menu bar never lists them,
//! and the worker ends them (cmux#74746).
//!
//! The worker's `activity` rows (`computer_use_host/activity.rs`, or cmux
//! Remote's Swift host, `ComputerUseActivity.swift`) end when a session's
//! cursor hides. That misses an owner that went away without a turn end or a
//! presence close: a terminal agent killed with its pane, a chat closed
//! while a call was still in flight (the call's late cursor event lists the
//! session again), a host whose rows never expire (cmux Remote's Swift host
//! prunes only when another line arrives). The menu bar then lists sessions
//! no one runs, and Show Window answers that the chat or terminal is gone.
//!
//! Every row the daemon relays to the app (`computer-use-activity`, and the
//! `remote-host-status` the app reads at connect) passes [`verdict`] first:
//!
//! - `terminal:<terminal>:<pid>` (a terminal agent, `agent_computer_use.rs`):
//!   its agent's process exited: the worker ends the session (`session/end`).
//! - An agent chat's session id: the chat closed: ended; the chat's turn is
//!   over and the session has not acted for [`IDLE_GRACE_MS`]: idled
//!   (`session/idle`, its approvals stay). A chat the daemon does not know
//!   (no acpmux watch yet, another machine's) keeps its row.
//! - Any row that has not acted for [`FORGET_AFTER_MS`] is not listed.
//! - Detached sessions (`cli`, `cli:NAME`, `remote:...`, `unbound-...`)
//!   have no owner to check: the worker ends them once idle
//!   (cmux-computer-use `server/detached.rs`).
//!
//! The check runs on each relay (so a host adopted at launch with dead rows
//! lists none) and on a sweep every [`SWEEP_EVERY`] while any row is
//! listed, so an owner that dies with nothing else changing still goes.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use serde_json::{Value, json};

use crate::mux::Mux;

/// A row that has not acted for this long is not listed (the worker's own
/// table drops it after the same time, `computer_use_host/activity.rs`).
pub(crate) const FORGET_AFTER_MS: i64 = crate::computer_use_host::activity::FORGET_AFTER_MS;
/// A chat whose turn is over keeps its row this long after its last action
/// (the turn end's own `session/idle` usually ends it first).
pub(crate) const IDLE_GRACE_MS: i64 = 2 * 60 * 1000;
/// How often listed rows are checked again with nothing else changing.
pub(crate) const SWEEP_EVERY: Duration = Duration::from_secs(30);
/// The most chats whose phase is kept; past it the ones not running go.
const CHATS_MAX: usize = 4096;

/// Which worker a row came from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Source {
    /// The daemon's own worker (`computer_use_host.rs`).
    Own,
    /// cmux Remote's worker (`remote_host/unix.rs`).
    Remote,
}

/// What happens to one row.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Verdict {
    /// Listed.
    Keep,
    /// Not listed: it went quiet ([`FORGET_AFTER_MS`]).
    Hide,
    /// Not listed, and the worker idles it: its chat's turn is over.
    Idle,
    /// Not listed, and the worker ends it: its owner is gone.
    End,
}

impl Verdict {
    /// The worker request that goes with it, if any.
    pub(crate) fn method(self) -> Option<&'static str> {
        match self {
            Self::Idle => Some("session/idle"),
            Self::End => Some("session/end"),
            Self::Keep | Self::Hide => None,
        }
    }
}

/// What the daemon knows of an agent chat (`mux/agent_chat_notices.rs`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ChatPhase {
    /// A turn runs.
    Running,
    /// No turn runs.
    Idle,
    /// The person closed or removed it.
    Closed,
}

/// Who owns the sessions, as the daemon knows it now.
pub(crate) trait Owners {
    /// Whether process `pid` still runs.
    fn pid_alive(&self, pid: u32) -> bool;
    /// What the daemon knows of chat `session`; `None` when it knows nothing.
    fn chat(&self, session: &str) -> Option<ChatPhase>;
}

/// The sessions that have no owner the daemon can check.
fn detached(key: &str) -> bool {
    key == "cli" || ["cli:", "remote:", "unbound-"].iter().any(|prefix| key.starts_with(prefix))
}

/// The agent pid of a `terminal:<terminal>:<pid>` key.
fn terminal_pid(key: &str) -> Option<u32> {
    let (terminal, pid) = key.strip_prefix("terminal:")?.rsplit_once(':')?;
    if terminal.is_empty() {
        return None;
    }
    pid.parse::<u32>().ok().filter(|pid| *pid > 0)
}

/// The verdict on session `key` that last acted at `last_action_ms`, at `now_ms`.
pub(crate) fn verdict(key: &str, last_action_ms: i64, now_ms: i64, owners: &dyn Owners) -> Verdict {
    let quiet_ms = now_ms.saturating_sub(last_action_ms);
    if key.starts_with("terminal:") {
        if terminal_pid(key).is_some_and(|pid| !owners.pid_alive(pid)) {
            return Verdict::End;
        }
    } else if !detached(key) {
        match owners.chat(key) {
            Some(ChatPhase::Closed) => return Verdict::End,
            Some(ChatPhase::Idle) if quiet_ms >= IDLE_GRACE_MS => return Verdict::Idle,
            _ => {}
        }
    }
    if quiet_ms >= FORGET_AFTER_MS { Verdict::Hide } else { Verdict::Keep }
}

fn row_key(row: &Value) -> Option<&str> {
    row.get("session").and_then(Value::as_str).filter(|key| !key.is_empty())
}

fn row_last_action_ms(row: &Value) -> i64 {
    row.get("last_action_ms").and_then(Value::as_i64).unwrap_or(0)
}

/// The rows of `rows` that are listed at `now_ms`.
pub(crate) fn listed(rows: &Value, now_ms: i64, owners: &dyn Owners) -> Value {
    let rows = rows.as_array().map(Vec::as_slice).unwrap_or_default();
    Value::Array(
        rows.iter()
            .filter(|row| {
                row_key(row).is_some_and(|key| {
                    verdict(key, row_last_action_ms(row), now_ms, owners) == Verdict::Keep
                })
            })
            .cloned()
            .collect(),
    )
}

/// One pass over a source's rows: what the app is sent and the worker told.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Pass {
    /// The listed rows, when they differ from the ones sent last (or `always`).
    pub(crate) show: Option<Value>,
    /// The sessions to idle or end on the worker, each told once.
    pub(crate) tell: Vec<(String, Verdict)>,
}

/// The rows each source reported last, what the app was sent, and the chats.
#[derive(Default)]
pub(crate) struct ReaperState {
    reported: HashMap<Source, Value>,
    shown: HashMap<Source, Value>,
    /// The sessions whose worker was told, with what: told again only after
    /// the verdict changed.
    told: HashSet<(Source, String, &'static str)>,
    chats: HashMap<String, ChatPhase>,
}

impl ReaperState {
    /// Notes what the daemon knows of chat `session` (a closed chat stays
    /// closed until it runs again).
    pub(crate) fn note_chat(&mut self, session: &str, phase: ChatPhase) {
        if phase == ChatPhase::Idle && self.chats.get(session) == Some(&ChatPhase::Closed) {
            return;
        }
        if !self.chats.contains_key(session) && self.chats.len() >= CHATS_MAX {
            self.chats.retain(|_, phase| *phase == ChatPhase::Running);
        }
        self.chats.insert(session.to_owned(), phase);
    }

    /// Takes `rows` from `source` (`None`: the same rows again, a sweep) at
    /// `now_ms`. `always`: the listed rows are returned even when unchanged.
    pub(crate) fn pass(
        &mut self,
        source: Source,
        rows: Option<Value>,
        now_ms: i64,
        always: bool,
        pids: &dyn Fn(u32) -> bool,
    ) -> Pass {
        if let Some(rows) = rows {
            self.reported.insert(source, rows);
        }
        let owners = StateOwners { chats: &self.chats, pids };
        let reported = self.reported.get(&source).cloned().unwrap_or_else(|| json!([]));
        let mut shown = Vec::new();
        let mut tell = Vec::new();
        let mut telling = HashSet::new();
        for row in reported.as_array().map(Vec::as_slice).unwrap_or_default() {
            let Some(key) = row_key(row) else { continue };
            let verdict = verdict(key, row_last_action_ms(row), now_ms, &owners);
            if verdict == Verdict::Keep {
                shown.push(row.clone());
            }
            if let Some(method) = verdict.method() {
                let told = (source, key.to_owned(), method);
                if !self.told.contains(&told) {
                    tell.push((key.to_owned(), verdict));
                }
                telling.insert(told);
            }
        }
        // A session told and listed again (it acted, its chat runs) is told again next time.
        self.told.retain(|told| told.0 != source || telling.contains(told));
        self.told.extend(telling);
        let shown = Value::Array(shown);
        let changed = self.shown.get(&source) != Some(&shown);
        self.shown.insert(source, shown.clone());
        Pass { show: (changed || always).then_some(shown), tell }
    }

    /// Whether any source reported a row (listed or not).
    fn any_reported(&self) -> bool {
        self.reported.values().any(|rows| rows.as_array().is_some_and(|rows| !rows.is_empty()))
    }
}

struct StateOwners<'a> {
    chats: &'a HashMap<String, ChatPhase>,
    pids: &'a dyn Fn(u32) -> bool,
}

impl Owners for StateOwners<'_> {
    fn pid_alive(&self, pid: u32) -> bool {
        (self.pids)(pid)
    }
    fn chat(&self, session: &str) -> Option<ChatPhase> {
        self.chats.get(session).copied()
    }
}

/// Whether process `pid` runs (signal 0 only asks).
#[cfg(unix)]
pub(crate) fn pid_alive(pid: u32) -> bool {
    let Ok(pid) = libc::pid_t::try_from(pid) else { return true };
    if pid <= 0 {
        return true;
    }
    // SAFETY: kill with signal 0 sends nothing; it only asks whether the process exists.
    if unsafe { libc::kill(pid, 0) } == 0 {
        return true;
    }
    // Another user's process (EPERM) still runs; only ESRCH says it is gone.
    std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
}

/// No process check off Unix: a terminal agent's row goes only when it goes quiet.
#[cfg(not(unix))]
pub(crate) fn pid_alive(_pid: u32) -> bool {
    true
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// The daemon's reaper: [`ReaperState`] and its sweep.
#[derive(Default)]
pub(crate) struct Reaper {
    state: Mutex<ReaperState>,
    sweeping: AtomicBool,
}

impl Reaper {
    fn state(&self) -> MutexGuard<'_, ReaperState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The rows of `rows` listed now (a status read; tells no worker).
    pub(crate) fn listed(&self, rows: &Value) -> Value {
        let state = self.state();
        listed(rows, now_ms(), &StateOwners { chats: &state.chats, pids: &pid_alive })
    }
}

impl Mux {
    /// Relays a worker's `computer-use-activity` payload from `source` to the
    /// app with only the rows whose owner lives ([`verdict`]); the rest are
    /// idled or ended on that worker.
    pub(crate) fn relay_computer_use_activity(self: &Arc<Self>, source: Source, payload: Value) {
        let rows = payload.get("sessions").cloned().unwrap_or_else(|| json!([]));
        let pass =
            self.computer_use_reaper.state().pass(source, Some(rows), now_ms(), true, &pid_alive);
        self.apply_computer_use_pass(source, pass);
        self.ensure_computer_use_sweep();
    }

    /// What the daemon learned of chat `session` (`mux/agent_chat_notices.rs`).
    pub(crate) fn note_computer_use_chat(&self, session: &str, phase: ChatPhase) {
        self.computer_use_reaper.state().note_chat(session, phase);
    }

    /// The rows of a status's `activity` the app may list.
    pub(crate) fn listed_computer_use(&self, rows: &Value) -> Value {
        self.computer_use_reaper.listed(rows)
    }

    fn apply_computer_use_pass(self: &Arc<Self>, source: Source, pass: Pass) {
        if let Some(rows) = pass.show {
            let acting = rows.as_array().is_some_and(|rows| !rows.is_empty());
            self.emit(crate::MuxEvent::ComputerUseActivity(Arc::new(
                json!({"event": "computer-use-activity", "sessions": rows}),
            )));
            #[cfg(unix)]
            if acting {
                self.ensure_computer_use_preview();
            }
            #[cfg(not(unix))]
            let _ = acting;
        }
        for (session, verdict) in pass.tell {
            let Some(method) = verdict.method() else { continue };
            eprintln!("cmux-tui: Computer Use: {method} {session}: its owner is gone");
            self.tell_computer_use_worker(source, method, session);
        }
    }

    /// Tells `source`'s running worker `method` for `session` on a thread of
    /// its own; never starts a worker.
    fn tell_computer_use_worker(&self, source: Source, method: &'static str, session: String) {
        match source {
            Source::Own => {
                let host = self.computer_use.clone();
                let _ = std::thread::Builder::new().name("cu-reap".into()).spawn(move || {
                    if let Err(error) = host.session_request(method, &session) {
                        eprintln!("cmux-tui: Computer Use: {method} {session}: {error}");
                    }
                });
            }
            #[cfg(unix)]
            Source::Remote => self.remote_host.tell_computer_use(method, session),
            #[cfg(not(unix))]
            Source::Remote => {}
        }
    }

    /// One sweep thread while any row is reported: rows whose owner died with
    /// nothing else changing go within [`SWEEP_EVERY`].
    fn ensure_computer_use_sweep(self: &Arc<Self>) {
        let reaper = &self.computer_use_reaper;
        if !reaper.state().any_reported() || reaper.sweeping.swap(true, Ordering::SeqCst) {
            return;
        }
        let weak: Weak<Self> = Arc::downgrade(self);
        let spawned = std::thread::Builder::new().name("cu-reaper".into()).spawn(move || {
            loop {
                // A bounded wait between checks of other processes' liveness, which
                // sends no event: there is nothing to wait on instead.
                std::thread::sleep(SWEEP_EVERY);
                let Some(mux) = weak.upgrade() else { return };
                let passes: Vec<(Source, Pass)> = {
                    let mut state = mux.computer_use_reaper.state();
                    let now = now_ms();
                    [Source::Own, Source::Remote]
                        .into_iter()
                        .map(|source| (source, state.pass(source, None, now, false, &pid_alive)))
                        .collect()
                };
                for (source, pass) in passes {
                    mux.apply_computer_use_pass(source, pass);
                }
                let state = mux.computer_use_reaper.state();
                if !state.any_reported() {
                    mux.computer_use_reaper.sweeping.store(false, Ordering::SeqCst);
                    return;
                }
            }
        });
        if spawned.is_err() {
            reaper.sweeping.store(false, Ordering::SeqCst);
        }
    }
}

#[cfg(test)]
#[path = "computer_use_reaper_tests.rs"]
mod tests;
