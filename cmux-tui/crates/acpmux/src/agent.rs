//! A child ACP agent; acpmux is the client. `tap` puts all raw traffic in the session log.

use crate::config::HarnessProfile;
use crate::no_panic::{LockExt as _, RwLockExt};
use crate::rpc::{Id, Message, RpcError};
use anyhow::{Context, Result, anyhow};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::process::Child;
use tokio::sync::{Mutex, mpsc, oneshot};

mod attach;
mod command;
#[cfg(unix)]
pub(crate) mod copilot_auth;
mod exit_wait;
pub(crate) mod foreign_login;
mod host_recovery;
mod host_state;
pub(crate) mod leader_exit;
mod process_end;
mod requests;
#[cfg(unix)]
pub(crate) mod session_tmp;
mod writes;
#[cfg(unix)]
pub(crate) use command::CopilotKeychainLocked;
/// Tests only; spawns use `harness_command_ready`.
#[cfg(test)]
pub(crate) use command::harness_command;
pub(crate) use command::{
    CopilotReconnect, REMOTE_ENV_POLICY_ID, REMOTE_ENV_POLICY_KEY, command_env,
    command_env_cleared, explicit_env, harness_command_ready, host_environment,
    pinned_preview_format, preview_format, resolved_profile_env,
};
pub(crate) use process_end::spawn_error;
#[cfg(unix)]
use process_end::{KillGroupOnDrop, end_still_running, under_unreaped};
#[cfg(debug_assertions)]
use process_end::{ack_fails_once, reader_stop_hold};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    /// acpmux -> agent (stdin)
    Out,
    /// agent -> acpmux (stdout)
    In,
}

/// Source pipe of an `Inbound::Stderr` line; the hub cleans each apart.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum StderrPipe {
    Stderr,
    Stdout,
}

/// Something the agent sent that acpmux must act on.
#[derive(Debug)]
pub enum Inbound {
    Request {
        id: Id,
        method: String,
        params: Option<Value>,
        /// The hosted agent entry that carried this message, when durable.
        host_seq: Option<u64>,
        /// The host incarnation or direct child generation that owns this message.
        host_incarnation: Option<String>,
    },
    /// The source [`ChildAgent::generation`]: the hub drops a replaced agent's in-flight
    /// items (hosted agents share no pid).
    Notification {
        method: String,
        params: Option<Value>,
        agent: u64,
        /// The hosted agent entry that carried this message, when durable.
        host_seq: Option<u64>,
        /// The host incarnation or direct child generation that owns this message.
        host_incarnation: Option<String>,
        /// Hosted cancel acks after its withdrawal marker is durable.
        persisted: Option<oneshot::Sender<bool>>,
    },
    /// Stderr line, `host_seq`, (generation, pipe). `[non-json stdout]` is stdout.
    Stderr(String, Option<u64>, Option<(u64, StderrPipe)>),
    /// Exit; the pid sets a replaced process's late exit apart.
    Exited { pid: Option<u32>, code: Option<i32>, host_seq: Option<u64> },
    /// After earlier items; prompt answers skip the queue, so turns barrier first.
    Barrier(tokio::sync::oneshot::Sender<()>),
    /// That generation's `session/load` (or fork prime) replay is all queued: the preview
    /// takes its words again (`ReplayHold`, `hub/lifecycle.rs`).
    ReplayDone { agent: u64 },
    /// The host-link reader stopped (entry unlogged, or link closed), so the host
    /// is unheard until reattach (#23322's full-access bound). `lost_lines`: the
    /// writer panicked; requests are answered at once, else the replay answers.
    LinkBroken { agent: u64, lost_lines: bool },
}

#[cfg(all(test, unix))]
#[path = "agent_idle_tests.rs"]
mod idle_tests;

/// Tests: reader wakeups while output is quiet (`agent_idle_tests.rs`).
#[cfg(test)]
pub(crate) mod leader_wakeups {
    thread_local! {
        static WAKEUPS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    }
    pub(crate) fn count() {
        WAKEUPS.with(|w| w.set(w.get() + 1));
    }
    /// The wakeups since the last take.
    pub(crate) fn take() -> u64 {
        WAKEUPS.with(|w| w.replace(0))
    }
}

/// Tests: what `replay_pending` reports.
#[cfg(test)]
pub(crate) static TEST_REPLAYING: std::sync::atomic::AtomicU64 =
    std::sync::atomic::AtomicU64::new(0);

/// Logs a wire message (`u64`: `hostSeq`); true if stored, which a host
/// entry's ack awaits.
pub type Tap = Arc<dyn Fn(Direction, &Message, Option<u64>) -> bool + Send + Sync>;

/// Host stderr/exit taps: logged in order before acks.
pub const HOST_STDERR: &str = "_acpmux/host_stderr";
pub const HOST_EXIT: &str = "_acpmux/host_exit";

/// A Claude stream-json harness's translator state.
#[derive(Debug, Clone, Default)]
pub struct ClaudeState {
    pub session_id: Option<String>,
    pub modes: Value,
    pub config_options: Value,
}

/// The answer to one request, as `ChildAgent::request` returns it.
pub type Response = oneshot::Receiver<Result<Value, RpcError>>;

/// [`ChildAgent::host_kind`] wait, under `agent_host::QUERY_BUDGET`: startup
/// adoption waits; profile rules until an answer.
// A late answer still counts (`note_host_kind`).
const HOST_KIND_BUDGET: std::time::Duration = std::time::Duration::from_secs(5);

/// Debug-only: `ACPMUX_TEST_HOST_KIND_LATE` counts every answer late, as on a loaded Mac
/// that drained no replay in time.
fn host_kind_waits() -> bool {
    #[cfg(debug_assertions)]
    if std::env::var_os("ACPMUX_TEST_HOST_KIND_LATE").is_some() {
        return false;
    }
    true
}

/// [`ChildAgent::host_kind`] result.
pub enum HostKind {
    /// Claude Code's (true) or another's.
    Known(bool),
    /// The host did not answer within [`HOST_KIND_BUDGET`]; its answer comes later.
    Late(LateHostKind),
    /// The query could not be sent, or the link ended before the answer.
    Unknown,
}

/// A host's answer to the kind query, after the budget the caller waited.
pub struct LateHostKind(oneshot::Receiver<crate::agent_host::link::QueryReply>);

impl LateHostKind {
    /// Claude Code's? None if the link ended.
    pub async fn answer(self) -> Option<bool> {
        self.0.await.ok().map(|reply| reply.modes.is_some())
    }
}

/// How long the reader waits for the Exit entry's ack to be written.
const EXIT_ACK_BUDGET: std::time::Duration = std::time::Duration::from_secs(2);
/// Entries logged per ack while more wait: bounds the host's unacked buffer.
const ACK_BATCH: usize = 64;

/// The agent runs under an `__agent-host` process (durable sessions).
struct Hosted {
    /// The current owner connection; replaced by `reattach`.
    link: std::sync::RwLock<Arc<crate::agent_host::link::Link>>,
    inbound: mpsc::Sender<Inbound>,
    exited: std::sync::atomic::AtomicBool,
    /// Exit logged, unacked: dead; `exited` awaits the ack.
    exit_seen: std::sync::atomic::AtomicBool,
    /// A detach is a hand-off: pending requests stay open.
    detached: Arc<std::sync::atomic::AtomicBool>,
    exit: tokio::sync::Notify,
    /// Last entry whose record reached the store.
    logged: tokio::sync::watch::Sender<u64>,
    /// Logs each entry once: after a reattach the old reader's queue and the new replay overlap;
    /// an entry at or below `logged` is only acked.
    log_turn: tokio::sync::Mutex<()>,
    /// An entry failed to log: unusable until `Hub::reach_broken_link` replays it (backoff).
    broken: std::sync::atomic::AtomicBool,
    /// `claim_broken_retry`: one retry per link, even on a full disk.
    broken_retry: std::sync::atomic::AtomicBool,
    /// How far the host replays here (`learn_replay_end`); until `logged` reaches it the session
    /// log lacks part of what the host kept. `u64::MAX` while unknown.
    replay_to: std::sync::atomic::AtomicU64,
    /// Work rebuilt after the full replay.
    recovery_replay_complete: std::sync::atomic::AtomicBool,
    /// Journal prefix intact; nothing to rebuild.
    recovery_replay_retryable: std::sync::atomic::AtomicBool,
    /// Reader stopped otherwise (link closed, ack failed): `is_stopped` (review 68 of #23322)
    /// until a reattach. Only under MDM's off (review 1 of #26059).
    stopped: std::sync::atomic::AtomicBool,
    /// Answers written to the host not yet logged back as its `out` tap. The host takes no line
    /// from a replaced connection, so one untapped after the next link's replay is lost; a
    /// reattach resends it (`resend_unlogged_answers`), or the agent waits for ever (often a
    /// permission).
    unlogged_answers: std::sync::Mutex<Vec<UnloggedAnswer>>,
    /// Concurrent reattaches (`ChildAgent::reattach_if_lost`) make one link.
    reattach_turn: tokio::sync::Mutex<()>,
    /// Harness stdio/ring/pidfd (`agent_host/custody.rs`): `ChildAgent::recover_host`
    /// replaces a dead host unseen.
    #[cfg(unix)]
    custody: std::sync::Mutex<Option<Arc<crate::agent_host::custody::Custody>>>,
    /// Ring offset past last fully logged line.
    logged_o: std::sync::atomic::AtomicU64,
    /// `HOST_MARK` nonce under a replacement host (`custody.rs`), to find its processes.
    harness_mark: std::sync::Mutex<Option<String>>,
}

/// An answer [`Hosted::unlogged_answers`] keeps until the host logs it back.
struct UnloggedAnswer {
    /// [`key`] of the request it answers.
    id: String,
    msg: Value,
    /// A cut answer is never resent: the hub asks again under the bound
    /// (`hub/permissions.rs` `respond_answer`).
    fence: Option<Fence>,
    /// Last link written through: a reattach resends only from older links.
    link: std::sync::Weak<crate::agent_host::link::Link>,
}

impl Hosted {
    fn link(&self) -> Arc<crate::agent_host::link::Link> {
        self.link.read_or_recover().clone()
    }
}

/// Replay's stall and total bounds.
pub(crate) const REPLAY_STALL: std::time::Duration = std::time::Duration::from_secs(10);
pub(crate) const REPLAY_CEILING: std::time::Duration = std::time::Duration::from_secs(120);

/// How a hosted agent was reached.
pub enum Attached {
    /// Agent, host report, `awaiting` receivers made pre-replay.
    Ready(Arc<ChildAgent>, crate::agent_host::link::Adopted, Vec<Response>),
    /// The host runs a protocol this build does not speak; it keeps running.
    Incompatible { min: u16, max: u16, host_build: String },
}

/// How long `kill` lets the agent's process group exit after SIGTERM.
pub(crate) const KILL_GRACE: std::time::Duration = std::time::Duration::from_millis(300);

/// One stop's `by`: "term" (SIGTERM within `grace`) or "kill" (SIGKILL), and how long. Grace
/// derives from this; `exit_ms` adds locks and drain.
fn log_stop(
    name: &str,
    path: &'static str,
    grace: std::time::Duration,
    began: std::time::Instant,
    on_term: bool,
) {
    let ms = |d: std::time::Duration| u64::try_from(d.as_millis()).unwrap_or(u64::MAX);
    tracing::info!(
        agent = %name,
        path,
        grace_ms = ms(grace),
        stop_ms = ms(began.elapsed()),
        by = if on_term { "term" } else { "kill" },
        "agent stopped"
    );
}

/// Agent liveness poll, absent an exit event (`agent/leader_exit.rs`).
const LEADER_CHECK: std::time::Duration = std::time::Duration::from_millis(500);

/// How long the reader keeps draining stdout after the agent process exits.
const LEADER_DRAIN: std::time::Duration = std::time::Duration::from_secs(2);

/// Bounded stderr drain after stdout closes, before failing pending requests.
const STDERR_DRAIN: std::time::Duration = std::time::Duration::from_secs(1);

struct Pending {
    map: HashMap<String, oneshot::Sender<Result<Value, RpcError>>>,
    /// Unclaimed old-daemon answers, for `await_response`.
    orphans: std::collections::VecDeque<(String, Result<Value, RpcError>)>,
    /// Cancelled (`request_cancel.rs`): late answers dropped, logged, not orphaned.
    cancelled: crate::request_cancel::Cancelled,
}

impl Pending {
    /// None if unwaited (cancelled: dropped, logged).
    fn take(&mut self, id: &Id) -> Option<oneshot::Sender<Result<Value, RpcError>>> {
        let k = key(id);
        let tx = self.map.remove(&k);
        if tx.is_none() {
            self.cancelled.take_late(&k, "agent");
        }
        tx
    }
}

/// `$/cancel_request` target: ACP stdin or host. Translated harnesses have none.
enum CancelSink {
    Direct(mpsc::Sender<(String, Option<Fence>)>),
    Hosted(Arc<crate::agent_host::link::Link>),
    None,
}

impl CancelSink {
    /// Sends `note`; waits on a full queue.
    async fn send(self, note: Message) {
        match self {
            Self::Direct(tx) => {
                let _ = tx.send((note.to_line(), None)).await;
            }
            Self::Hosted(link) => {
                let _ = link.line(note.to_value()).await;
            }
            Self::None => {}
        }
    }
}

/// A cancellable request (`request_cancel.rs`): cancelled, it drops its entry, marks the id
/// so the late answer drops, then sends `$/cancel_request` (review F1 of #41285). Other
/// drops only remove the entry if `forget_on_drop` (`request_within`).
struct Abandoned {
    pending: Arc<Mutex<Pending>>,
    sink: CancelSink,
    id: i64,
    method: String,
    armed: bool,
    forget_on_drop: bool,
}

impl Drop for Abandoned {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let k = key(&Value::from(self.id));
        let runtime = tokio::runtime::Handle::try_current().ok();
        if !crate::request_cancel::requested() {
            if !self.forget_on_drop {
                return;
            }
            match self.pending.try_lock() {
                Ok(mut p) => {
                    p.map.remove(&k);
                }
                Err(_) => {
                    if let Some(rt) = &runtime {
                        let pending = self.pending.clone();
                        rt.spawn(async move { pending.lock().await.map.remove(&k) });
                    }
                }
            }
            return;
        }
        let method = std::mem::take(&mut self.method);
        let sink = std::mem::replace(&mut self.sink, CancelSink::None);
        let note = Message::notification(
            crate::rpc::method::CANCEL_REQUEST,
            serde_json::json!({"requestId": self.id}),
        );
        // Whether the agent still owes the answer: then it hears the cancel.
        let forget = move |p: &mut Pending| {
            let owed = p.map.remove(&k).is_some();
            p.cancelled.remember(k.clone(), method);
            if !owed {
                p.cancelled.take_late(&k, "agent");
            }
            owed
        };
        let Some(rt) = runtime else { return };
        match self.pending.try_lock() {
            Ok(mut p) => {
                if forget(&mut p) {
                    drop(p);
                    rt.spawn(sink.send(note));
                }
            }
            Err(_) => {
                let pending = self.pending.clone();
                rt.spawn(async move {
                    let owed = forget(&mut *pending.lock().await);
                    if owed {
                        sink.send(note).await;
                    }
                });
            }
        }
    }
}

const ORPHAN_ANSWERS: usize = 64;

/// Next [`ChildAgent::generation`].
static NEXT_GENERATION: AtomicU64 = AtomicU64::new(1);

fn key(id: &Id) -> String {
    id.to_string()
}

/// Ours, not the agent's: agent or link gone.
pub(crate) const AGENT_CLOSED: &str = "agent process closed";
/// Link broke on an unstorable entry (`ChildAgent::start_reader`), no store error given.
pub(crate) const LINK_UNLOGGED: &str =
    "the agent's output could not be stored, so its link stopped; send again to reconnect";

/// Cut (`Fence::cut`) before written.
pub const FENCE_CUT: &str =
    "an MDM push turned full access off before this message reached the agent, so it was not sent";

/// Queued, writing, written (hosted: `WRITTEN_METHOD`), cut, or failed. Family messages and
/// answers wait on it (`hub/full_access_bound.rs` `hold_until_written`).
#[derive(Clone)]
pub struct Fence(Arc<FenceState>);

struct FenceState {
    step: tokio::sync::watch::Sender<u8>,
    /// Writer a cut ends (`ChildAgent::write_fenced`, `Fence::cut_or_end`).
    writer: std::sync::OnceLock<Writer>,
    /// A hosted writer's overdue end, re-awaited, never restarted.
    ending: std::sync::Mutex<Option<tokio::task::JoinHandle<bool>>>,
}

/// Writer identity a cut proves first (review 82 of #23322); never a bare pid.
enum Writer {
    /// Slot (reaper-locked), process group, stdin writer.
    Direct {
        child: std::sync::Weak<Mutex<Option<Child>>>,
        pid: Option<u32>,
        stop: Option<WriterStop>,
    },
    /// A hosted agent: its host, proven by its start nonce's live lock.
    Hosted(crate::agent_host::HostRecord),
    /// Unresolved (`agent_host::unresolved`); `None`: all.
    Unresolved(Option<String>),
}

impl std::fmt::Debug for Fence {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("Fence").field(&*self.0.step.borrow()).finish()
    }
}

impl Default for Fence {
    fn default() -> Self {
        let step = tokio::sync::watch::channel(Self::QUEUED).0;
        let (writer, ending) = (std::sync::OnceLock::new(), std::sync::Mutex::new(None));
        Self(Arc::new(FenceState { step, writer, ending }))
    }
}

impl Fence {
    const QUEUED: u8 = 0;
    const WRITING: u8 = 1;
    const WRITTEN: u8 = 2;
    const CUT: u8 = 3;
    const FAILED: u8 = 4;

    fn step(&self, from: u8, to: u8) -> bool {
        self.0.step.send_if_modified(|s| {
            let now = *s == from;
            if now {
                *s = to;
            }
            now
        })
    }

    fn now(&self) -> u8 {
        *self.0.step.borrow()
    }

    /// Old daemon's line held by `host` (`link::adopt_receipt`); a cut ends the host.
    pub fn held_by_host(host: crate::agent_host::HostRecord) -> Self {
        Self::taken_by(Writer::Hosted(host))
    }

    /// Unresolved write (`agent_host::unresolved`): only a cut proving no host settles it (fail closed).
    pub fn unresolved(session: Option<String>) -> Self {
        Self::taken_by(Writer::Unresolved(session))
    }

    fn taken_by(writer: Writer) -> Self {
        let fence = Self::default();
        let _ = fence.0.writer.set(writer);
        fence.begin();
        fence
    }

    /// The writer takes it: false when it was cut, and it is dropped.
    pub fn begin(&self) -> bool {
        self.step(Self::QUEUED, Self::WRITING) || self.now() != Self::CUT
    }

    /// The writer wrote it.
    pub fn written(&self) {
        self.step(Self::WRITING, Self::WRITTEN);
    }

    /// Transport closed: never delivered.
    pub fn failed(&self) {
        self.step(Self::WRITING, Self::FAILED);
    }

    /// No write after this; false mid-write.
    pub fn cut(&self) -> bool {
        self.step(Self::QUEUED, Self::CUT) || self.now() != Self::WRITING
    }

    /// Resolves once written, cut or failed. Never on a carrier letting go (review 82 of #23322):
    /// every carrier settles it.
    pub fn settled(&self) -> impl Future<Output = ()> + use<> {
        let mut rx = self.0.step.subscribe();
        async move {
            let _ = rx.wait_for(|s| *s >= Self::WRITTEN).await;
        }
    }

    /// Whether it is settled: written, cut or failed.
    pub fn is_settled(&self) -> bool {
        self.now() >= Self::WRITTEN
    }

    /// Can an answer lost with its link (`ChildAgent::resend_unlogged_answers`) be resent
    /// unchecked? Queued: cut now, re-asked under the bound (`hub/permissions.rs` `respond_answer`):
    /// no. Taken by its writer: the host never takes it, so failed: yes. Failed: yes. Else no.
    fn lost_with_its_link(&self) -> bool {
        if self.step(Self::QUEUED, Self::CUT) {
            return false;
        }
        self.step(Self::WRITING, Self::FAILED);
        self.now() == Self::FAILED
    }

    /// Whether it was cut while queued: never written.
    pub fn is_cut(&self) -> bool {
        self.now() == Self::CUT
    }

    /// Resolves once out of the queue: taken, cut or settled.
    pub fn taken(&self) -> impl Future<Output = ()> + use<> {
        let mut rx = self.0.step.subscribe();
        async move {
            let _ = rx.wait_for(|s| *s != Self::QUEUED).await;
        }
    }

    /// Resolves once it is cut.
    async fn was_cut(&self) {
        let _ = self.0.step.subscribe().wait_for(|s| *s == Self::CUT).await;
    }

    /// [`Self::cut`]; if its writer has it, ends that agent first (~`budget` per step; never via a
    /// chat's slot, review 81 of #23322; hosted by start nonce and live lock, `terminate_unadoptable`,
    /// one bounded try at a time, review 87). False if not proven in time: the caller retries.
    pub async fn cut_or_end(&self, budget: std::time::Duration) -> bool {
        if self.cut() {
            return true;
        }
        match self.0.writer.get() {
            Some(Writer::Direct { child, pid, stop }) => {
                let ended = end_direct(child, *pid, stop.as_ref(), budget).await;
                if ended {
                    self.failed();
                }
                ended
            }
            Some(Writer::Hosted(record)) => {
                let running = self.0.ending.lock().unwrap_or_else(|e| e.into_inner()).take();
                let mut ending = running.unwrap_or_else(|| end_hosted(record.clone()));
                let Ok(ended) = tokio::time::timeout(budget * 4, &mut ending).await else {
                    *self.0.ending.lock().unwrap_or_else(|e| e.into_inner()) = Some(ending);
                    return false;
                };
                let ended = ended.unwrap_or(false);
                if ended {
                    crate::agent_host::link::settle_receipts_of(&record.start_nonce);
                }
                ended
            }
            Some(Writer::Unresolved(session)) => {
                let running = self.0.ending.lock().unwrap_or_else(|e| e.into_inner()).take();
                let mut ending = running.unwrap_or_else(|| end_unresolved(session.clone()));
                let Ok(ended) = tokio::time::timeout(budget * 4, &mut ending).await else {
                    *self.0.ending.lock().unwrap_or_else(|e| e.into_inner()) = Some(ending);
                    return false;
                };
                let ended = ended.unwrap_or(false);
                if ended {
                    self.failed();
                }
                ended
            }
            None => false,
        }
    }
}

/// Stops its writer, then signals its group only while its leader is unreaped under its slot
/// lock: still its group.
async fn end_direct(
    child: &std::sync::Weak<Mutex<Option<Child>>>,
    pid: Option<u32>,
    stop: Option<&WriterStop>,
    budget: std::time::Duration,
) -> bool {
    // Any OS, orphaned stdin too (review 87 of #23322).
    if let Some(stop) = stop {
        stop.abort.abort();
        let mut ended = stop.ended.clone();
        if tokio::time::timeout(budget, ended.wait_for(|e| *e)).await.is_err() {
            return false;
        }
    }
    // The agent is gone: its child was killed when it went (`kill_on_drop`).
    let Some(slot) = child.upgrade() else { return true };
    // `wait_exit` holds it, bounded.
    let Ok(mut slot) = tokio::time::timeout(budget * 2, slot.lock()).await else { return false };
    let Some(child) = slot.as_mut() else { return true };
    // Reaped: group may be reused, no signal; writer stopped. A failed check: retry (review 87).
    match child.try_wait() {
        Ok(Some(_)) => return true,
        Ok(None) => {}
        Err(_) => return false,
    }
    #[cfg(unix)]
    if let Some(pg) = pid {
        // SAFETY: its leader is unreaped and its slot is locked here, so the group is its own.
        unsafe { libc::killpg(pg as i32, libc::SIGKILL) };
    }
    #[cfg(not(unix))]
    let _ = pid;
    let _ = child.start_kill();
    tokio::time::timeout(budget, child.wait()).await.is_ok()
}

/// [`crate::agent_host::unresolved::end_unresolved`], off the runtime; the caller bounds the wait.
fn end_unresolved(session: Option<String>) -> tokio::task::JoinHandle<bool> {
    tokio::task::spawn_blocking(move || {
        crate::agent_host::unresolved::end_unresolved(session.as_deref())
    })
}

fn end_hosted(record: crate::agent_host::HostRecord) -> tokio::task::JoinHandle<bool> {
    tokio::task::spawn_blocking(move || {
        for dir in crate::agent_host::live_lock_dirs(&record) {
            if crate::agent_host::live_lock_exists(&dir, &record.session_id, &record.start_nonce) {
                return crate::agent_host::terminate_unadoptable(
                    &dir,
                    &record.session_id,
                    Some(&record.start_nonce),
                    Some(record.host_pid),
                )
                .unwrap_or(false);
            }
        }
        // No live lock: the host ended and its lock went with it.
        true
    })
}

/// Direct stdin writer a cut stops; once `ended`, nothing more reaches stdin. `writing`:
/// current fence.
#[derive(Clone)]
struct WriterStop {
    abort: tokio::task::AbortHandle,
    ended: tokio::sync::watch::Receiver<bool>,
    writing: Arc<std::sync::Mutex<Option<Fence>>>,
}

impl WriterStop {
    /// Stops the writer, fails its message: no waiting for ever (review 87 of #23322).
    async fn agent_ended(&self) {
        self.abort.abort();
        let mut ended = self.ended.clone();
        if tokio::time::timeout(LEADER_DRAIN, ended.wait_for(|e| *e)).await.is_ok() {
            let writing = self.writing.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(f) = writing {
                f.failed();
            }
        }
    }
}

/// Once its writer stops, the rest is cut (failed if translated); `WriterStop::ended` set.
struct WriterQueue(mpsc::Receiver<(String, Option<Fence>)>, tokio::sync::watch::Sender<bool>);

impl Drop for WriterQueue {
    fn drop(&mut self) {
        self.0.close();
        while let Ok((_, fence)) = self.0.try_recv() {
            // One a translator took is never written now (`ChildAgent::hand_on`).
            if let Some(f) = fence
                && !f.cut()
            {
                f.failed();
            }
        }
        self.1.send_replace(true);
    }
}

/// Cuts its fence on drop unless let go.
pub(crate) struct CutOnDrop<'a>(pub(crate) Option<&'a Fence>);

impl Drop for CutOnDrop<'_> {
    fn drop(&mut self) {
        if let Some(f) = self.0 {
            f.cut();
        }
    }
}

/// Unless handed on (`ChildAgent::hand_on`), drop cuts it if queued, else fails it.
struct Unsent<'a>(Option<&'a Fence>);

impl Drop for Unsent<'_> {
    fn drop(&mut self) {
        if let Some(f) = self.0
            && !f.cut()
        {
            f.failed();
        }
    }
}

/// Tests: stdin pauses at the first line with `.0`, before taking it or (`.1`) mid-write;
/// `.2` fires, `.3` resumes.
#[cfg(test)]
pub(crate) type InputSeam =
    Arc<std::sync::Mutex<Option<(String, bool, oneshot::Sender<()>, oneshot::Receiver<()>)>>>;

#[cfg(test)]
async fn pause_input(seam: &InputSeam, line: &str, writing: bool) {
    let hit = {
        let mut seam = seam.lock().unwrap_or_else(|e| e.into_inner());
        let ours =
            seam.as_ref().is_some_and(|(p, w, ..)| *w == writing && line.contains(p.as_str()));
        if ours { seam.take() } else { None }
    };
    if let Some((_, _, arrived, release)) = hit {
        let _ = arrived.send(());
        let _ = release.await;
    }
}

/// How a harness started: argv, env picking MCP configs and programs, folder
/// (`hub/idle_census.rs`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Launch {
    pub args: Vec<String>,
    pub env: std::collections::BTreeMap<String, String>,
    pub cwd: std::path::PathBuf,
}

impl Launch {
    const ENV: [&str; 4] = ["PATH", "HOME", "CLAUDE_CONFIG_DIR", "CODEX_HOME"];

    /// From a spawn's program, args, full environment and folder.
    pub fn new(
        program: &str,
        args: &[String],
        env: &[(String, String)],
        cwd: &std::path::Path,
    ) -> Self {
        let args = std::iter::once(program.to_owned()).chain(args.iter().cloned()).collect();
        let env = env.iter().filter(|(k, _)| Self::ENV.contains(&k.as_str())).cloned().collect();
        Launch { args, env, cwd: cwd.to_path_buf() }
    }

    /// From the command a direct child runs.
    fn of(cmd: &tokio::process::Command, cwd: &std::path::Path) -> Self {
        let std = cmd.as_std();
        let args: Vec<String> = std.get_args().map(|a| a.to_string_lossy().into_owned()).collect();
        Self::new(&std.get_program().to_string_lossy(), &args, &command_env(cmd), cwd)
    }
}

pub struct ChildAgent {
    pub name: String,
    /// Weakly in fences (`Writer::Direct`).
    child: Arc<Mutex<Option<Child>>>,
    stdin_tx: mpsc::Sender<(String, Option<Fence>)>,
    /// Cut stops it; unset if hosted.
    writer_stop: std::sync::OnceLock<WriterStop>,
    next_id: AtomicI64,
    pending: Arc<Mutex<Pending>>,
    tap: Tap,
    /// Reader's inbound queue: items land behind the reader's (pooled: via hold).
    inbound: mpsc::Sender<Inbound>,
    pub pid: Option<u32>,
    /// Never reused; notifications carry it so the hub spots a replaced agent.
    pub generation: u64,
    /// For a direct stream-json child (hosts own their translator).
    pub translator: Option<Arc<crate::claude_stdio::Translator>>,
    /// For a direct `codex app-server` (`codex_app_server.rs`).
    codex: Option<CodexLink>,
    /// Its argv has the PreToolUse hook holding tools until repo sync (`codex_repo_gate.rs`).
    pub(crate) codex_repo_gated: bool,
    hosted: Option<Hosted>,
    /// All tools (`agent_tools::lists_all_tools`), for forks.
    pub all_tools: std::sync::atomic::AtomicBool,
    /// `mcpServers` given at session/new/load (`spawn.rs` `acp_params`); None if adopted.
    pub given_servers: std::sync::Mutex<Option<Value>>,
    /// Pre-start config MCP servers (`LaunchServers::read`); None if not ours.
    pub(crate) launch: std::sync::Mutex<Option<crate::sidecar_census::LaunchServers>>,
    /// Set by `retire`: later /context answers are dropped. A lock: `tap_live` holds it while it
    /// checks and logs, so a retiring failover can't interleave.
    retired: std::sync::Mutex<bool>,
    /// Ended on purpose (MDM's off): turn end leaves it idle, no failover (review 3 of #26034).
    ended_on_purpose: std::sync::atomic::AtomicBool,
    /// Direct start's pinned preview format (hosts: `hub/hosts.rs`).
    pub preview_format: Option<crate::questions::PreviewFormat>,
    /// Post-start CPU class (`cpu_class.rs`); unset if another daemon started it.
    run_class: std::sync::OnceLock<crate::cpu_class::CpuClass>,
    /// Its harness was put in `run_class` (once).
    run_class_entered: std::sync::atomic::AtomicBool,
    /// Background-class state, for `cpuClass` (`cpu_class/pressure.rs`).
    demotion: crate::cpu_class::pressure::Demotion,
    /// Tests only: a pause in its stdin writer (`InputSeam`).
    #[cfg(test)]
    pub(crate) input_seam: InputSeam,
    /// Windows: the agent's job (its process group on Unix).
    #[cfg(windows)]
    job: Option<crate::job::Job>,
    /// Unattended: ends its group if the daemon dies by any means.
    #[cfg(unix)]
    _tether: Option<cmux_process::GroupTether>,
    /// `sim_agent.rs` liveness, for `try_wait`.
    #[cfg(feature = "sim")]
    sim_alive: Option<Arc<std::sync::atomic::AtomicBool>>,
}

/// Codex bridge: translator, and queue for what it answers itself (mode updates).
struct CodexLink {
    tr: Arc<crate::codex_app_server::Translator>,
    inbound: mpsc::Sender<Inbound>,
    /// Held until its lines queue: keeps translator order.
    order: Mutex<()>,
}

/// Process (or sim stand-in) and pipes for `ChildAgent::spawn_with`.
struct Spawned {
    scratch: Option<tempfile::TempDir>,
    child: Option<Child>,
    pid: Option<u32>,
    /// The exit event of `child`, opened while it is unreaped.
    exit: Option<leader_exit::LeaderExit>,
    stdin: Box<dyn tokio::io::AsyncWrite + Unpin + Send>,
    stdout: Box<dyn tokio::io::AsyncRead + Unpin + Send>,
    stderr: Box<dyn tokio::io::AsyncRead + Unpin + Send>,
    launch: Option<crate::sidecar_census::LaunchServers>,
    preview_format: Option<crate::questions::PreviewFormat>,
    run_class: std::sync::OnceLock<crate::cpu_class::CpuClass>,
    /// Its command line carries the repository hook (`codex_repo_gate::in_args`).
    repo_gated: bool,
    plugin_hook_home: Option<std::path::PathBuf>,
    local_launch_key: Option<Arc<str>>,
    #[cfg(windows)]
    job: Option<crate::job::Job>,
    #[cfg(unix)]
    tether: Option<cmux_process::GroupTether>,
    #[cfg(feature = "sim")]
    sim_alive: Option<Arc<std::sync::atomic::AtomicBool>>,
}

impl Spawned {
    /// The harness's process, started from its profile.
    async fn child(
        name: &str,
        profile: &HarnessProfile,
        cwd: &std::path::Path,
        command_line: Option<(String, Vec<String>)>,
        session: Option<(&str, &str)>,
    ) -> Result<Self> {
        let (mut cmd, scratch) =
            harness_command_ready(name, profile, cwd, command_line, session).await?;
        // Read before start, never after.
        let launch = crate::sidecar_census::LaunchServers::read(
            &Launch::of(&cmd, cwd),
            crate::config::derive_family(name, profile),
            profile.kind,
        )
        .await;
        let preview_format = Some(pinned_preview_format(&cmd));
        let repo_gated = crate::codex_repo_gate::in_args(cmd.as_std().get_args());
        let plugin_hook_home = cmd.as_std().get_envs().find_map(|(key, value)| {
            (key == crate::bg_hook::HOME_ENV)
                .then_some(value)
                .flatten()
                .map(std::path::PathBuf::from)
        });
        #[cfg(windows)]
        cmd.creation_flags(crate::job::AGENT_FLAGS);
        // Not background at start; class from its env applies after (`cpu_class.rs`).
        let env = command_env(&cmd);
        let local_launch_key = env
            .iter()
            .find(|(key, _)| key == crate::agent_credentials::LOCAL_REDACTION)
            .and_then(|(_, name)| env.iter().find(|(key, value)| key == name && !value.is_empty()))
            .map(|(_, value)| Arc::from(value.as_str()));
        cmd.env_remove(crate::agent_credentials::LOCAL_REDACTION);
        let run_class = crate::cpu_class::CpuClass::for_session(
            profile.kind,
            &profile.argv,
            env.iter().map(|(k, v)| (k.as_str(), v.as_str())),
        );
        crate::cpu_class::start_at_normal(&mut cmd);
        // Never the daemon's OOM protection (`oom_rank.rs`).
        crate::oom_rank::agent_at_exec(&mut cmd);
        let mut child = cmd.spawn().map_err(|e| spawn_error(&format!("spawn agent {name}"), e))?;
        // Clear inherited background class; unreaped, so the pid is its own.
        if let Some(pid) = child.id() {
            crate::cpu_class::clear_running(pid);
        }
        #[cfg(windows)]
        let job = {
            let contained = child
                .raw_handle()
                .ok_or_else(|| std::io::Error::other("the agent has no process handle"))
                .and_then(crate::job::Job::contain);
            match contained {
                Ok(job) => Some(job),
                Err(e) => {
                    let _ = child.start_kill();
                    anyhow::bail!("spawn agent {name}: its job object: {e}");
                }
            }
        };
        let pid = child.id();
        // Agents no person uses (probes, model lists, titlers: `unattended_cwd`) die with this daemon
        // however it ends (`KillMode=process` restart, crash, watchdog): `cursor-agent acp` waits on
        // stdin forever (image roll 45732114266). A person's agent outlives restarts on purpose.
        #[cfg(unix)]
        let tether = match pid {
            Some(pid) if cwd.starts_with(crate::protected_folders::unattended_cwd()) => {
                match i32::try_from(pid)
                    .map_err(std::io::Error::other)
                    .and_then(cmux_process::GroupTether::join)
                {
                    Ok(tether) => Some(tether),
                    Err(e) => {
                        tracing::warn!(
                            agent = name,
                            "unattended agent: no watchdog for its group: {e}"
                        );
                        None
                    }
                }
            }
            _ => None,
        };
        let exit = pid.and_then(leader_exit::LeaderExit::open);
        let stdin = child.stdin.take().context("agent stdin")?;
        let stdout = child.stdout.take().context("agent stdout")?;
        let stderr = child.stderr.take().context("agent stderr")?;
        Ok(Self {
            scratch,
            child: Some(child),
            pid,
            exit,
            stdin: Box::new(stdin),
            stdout: Box::new(stdout),
            stderr: Box::new(stderr),
            launch: Some(launch),
            preview_format,
            run_class: std::sync::OnceLock::from(run_class),
            repo_gated,
            plugin_hook_home,
            local_launch_key,
            #[cfg(windows)]
            job,
            #[cfg(unix)]
            tether,
            #[cfg(feature = "sim")]
            sim_alive: None,
        })
    }

    /// `sim_agent.rs`: no process, pid, launch.
    #[cfg(feature = "sim")]
    fn in_process(pipes: crate::sim_agent::Pipes) -> Self {
        Self {
            scratch: None,
            child: None,
            pid: None,
            exit: None,
            stdin: pipes.stdin,
            stdout: pipes.stdout,
            stderr: pipes.stderr,
            launch: None,
            preview_format: None,
            run_class: std::sync::OnceLock::new(),
            repo_gated: false,
            plugin_hook_home: None,
            local_launch_key: None,
            #[cfg(windows)]
            job: None,
            #[cfg(unix)]
            tether: None,
            sim_alive: Some(pipes.alive),
        }
    }
}

/// News only the process gives (Claude /context, usage limits); a replaced one's isn't the chat's.
pub fn process_state(params: &Value) -> bool {
    params
        .pointer("/update/_meta/acpmux")
        .is_some_and(|m| m.get("contextBreakdown").is_some() || m.get("usageLimits").is_some())
        || params.pointer("/update/_meta/codexAppServer/rateLimits").is_some()
}

impl ChildAgent {
    /// No host record: scope request ids to this process generation.
    fn direct_incarnation(&self) -> String {
        format!("direct:{}", self.generation)
    }

    /// Ends every process in the agent's job (Windows; killpg on Unix).
    #[cfg(windows)]
    fn kill_job(&self) {
        if let Some(job) = &self.job {
            job.kill();
        }
    }

    /// Spawn agent + reader loop; inbound on `inbound`.
    pub async fn spawn(
        name: &str,
        profile: &HarnessProfile,
        cwd: &std::path::Path,
        inbound: mpsc::Sender<Inbound>,
        tap: Tap,
    ) -> Result<Arc<Self>> {
        Self::spawn_with(name, profile, cwd, inbound, tap, None, None, None).await
    }

    /// Explicit argv (Claude stdio backend), optional translator.
    pub async fn spawn_with(
        name: &str,
        profile: &HarnessProfile,
        cwd: &std::path::Path,
        inbound: mpsc::Sender<Inbound>,
        tap: Tap,
        command_line: Option<(String, Vec<String>)>,
        translator: Option<Arc<crate::claude_stdio::Translator>>,
        // (id, name) as ACPMUX_* env, so the agent can drive the CLI.
        session: Option<(&str, &str)>,
    ) -> Result<Arc<Self>> {
        Self::spawn_with_codex(
            name,
            profile,
            cwd,
            inbound,
            tap,
            command_line,
            translator,
            session,
            false,
        )
        .await
    }

    /// Spawn with the person/agent choice for a direct Codex bridge.
    pub async fn spawn_with_codex(
        name: &str,
        profile: &HarnessProfile,
        cwd: &std::path::Path,
        inbound: mpsc::Sender<Inbound>,
        tap: Tap,
        command_line: Option<(String, Vec<String>)>,
        translator: Option<Arc<crate::claude_stdio::Translator>>,
        session: Option<(&str, &str)>,
        codex_for_person: bool,
    ) -> Result<Arc<Self>> {
        // The build-session kill switch: no agent process at all (cx-9ettq).
        crate::launch_policy::refuse_if_disabled()?;
        let codex = (translator.is_none()
            && command_line.is_none()
            && crate::codex_app_server::is_profile_launch(&profile.argv))
        .then(|| CodexLink {
            tr: crate::codex_app_server::translator_for_person(codex_for_person),
            inbound: inbound.clone(),
            order: Mutex::new(()),
        });
        // Secrets may have changed since startup; never spawn on stale env.
        anyhow::ensure!(
            crate::login_env::machine_env_fresh_before_spawn().await,
            "machine environment changed; login env refresh failed"
        );
        #[cfg(feature = "sim")]
        let spawned = match crate::sim_agent::take(name, profile) {
            Some(pipes) => Spawned::in_process(pipes),
            None => Spawned::child(name, profile, cwd, command_line, session).await?,
        };
        #[cfg(not(feature = "sim"))]
        let spawned = Spawned::child(name, profile, cwd, command_line, session).await?;
        let Spawned {
            scratch,
            child,
            pid,
            exit,
            stdin,
            stdout,
            stderr,
            launch,
            preview_format,
            run_class,
            repo_gated,
            plugin_hook_home,
            local_launch_key,
            #[cfg(windows)]
            job,
            #[cfg(unix)]
            tether,
            #[cfg(feature = "sim")]
            sim_alive,
        } = spawned;
        if let (Some(translator), Some(home)) = (&translator, plugin_hook_home) {
            let _ = translator.plugin_hook_home.set(home);
        }

        let (stdin_tx, stdin_rx) = mpsc::channel::<(String, Option<Fence>)>(256);
        let pending = Arc::new(Mutex::new(Pending {
            map: HashMap::new(),
            orphans: Default::default(),
            cancelled: Default::default(),
        }));
        let agent = Arc::new(Self {
            name: name.to_owned(),
            child: Arc::new(Mutex::new(child)),
            stdin_tx,
            next_id: AtomicI64::new(1),
            pending: pending.clone(),
            tap: tap.clone(),
            inbound: inbound.clone(),
            pid,
            translator: translator.clone(),
            codex_repo_gated: repo_gated && codex.is_some(),
            codex,
            hosted: None,
            all_tools: std::sync::atomic::AtomicBool::new(false),
            given_servers: std::sync::Mutex::new(None),
            launch: std::sync::Mutex::new(launch),
            retired: std::sync::Mutex::new(false),
            ended_on_purpose: std::sync::atomic::AtomicBool::new(false),
            generation: NEXT_GENERATION.fetch_add(1, Ordering::Relaxed),
            preview_format,
            run_class,
            run_class_entered: std::sync::atomic::AtomicBool::new(false),
            demotion: Default::default(),
            writer_stop: std::sync::OnceLock::new(),
            #[cfg(test)]
            input_seam: InputSeam::default(),
            #[cfg(windows)]
            job,
            #[cfg(unix)]
            _tether: tether,
            #[cfg(feature = "sim")]
            sim_alive,
        });

        #[cfg(test)]
        let seam = agent.input_seam.clone();
        let (ended_tx, ended) = tokio::sync::watch::channel(false);
        let writing = Arc::new(std::sync::Mutex::new(None));
        let in_flight = writing.clone();
        // Unpolled writers still settle their queue (review 87, #23322).
        let mut queue = WriterQueue(stdin_rx, ended_tx);
        let writer = tokio::spawn(async move {
            use futures_util::FutureExt as _;
            let mut stdin = stdin;
            let wrote = std::panic::AssertUnwindSafe(async {
                while let Some((line, fence)) = queue.0.recv().await {
                    #[cfg(test)]
                    pause_input(&seam, &line, false).await;
                    if fence.as_ref().is_some_and(|f| !f.begin()) {
                        continue;
                    }
                    if let Some(f) = &fence {
                        *in_flight.lock().unwrap_or_else(|e| e.into_inner()) = Some(f.clone());
                    }
                    #[cfg(test)]
                    pause_input(&seam, &line, true).await;
                    crate::supervise::panic_point("agent writer", &line);
                    if stdin.write_all(line.as_bytes()).await.is_err()
                        || stdin.flush().await.is_err()
                    {
                        if let Some(f) = fence {
                            f.failed();
                        }
                        break;
                    }
                    in_flight.lock().unwrap_or_else(|e| e.into_inner()).take();
                    if let Some(f) = fence {
                        f.written();
                    }
                }
            })
            .catch_unwind()
            .await;
            // A panicked writer's message fails now, like its queue (`WriterQueue`); aborts
            // settle their own (`end_direct`, `WriterStop::agent_ended`). #54378.
            if wrote.is_err()
                && let Some(f) = in_flight.lock().unwrap_or_else(|e| e.into_inner()).take()
            {
                f.failed();
            }
            drop(queue);
        });
        let _ = agent.writer_stop.set(WriterStop { abort: writer.abort_handle(), ended, writing });

        // Translator stdin replies (repo-sync hook, `claude_stdio/hook_callback.rs`) send when ready.
        if let Some(tr) = agent.translator.as_ref() {
            let tx = agent.stdin_tx.clone();
            let tap = tap.clone();
            let ready = tr.replies_ready();
            let weak = Arc::downgrade(tr);
            // Ends when the stdin writer ends (its channel closes) or the translator does.
            tr.scope().spawn_until_cancelled("claude-replies-write", async move {
                loop {
                    tokio::select! {
                        () = ready.notified() => {}
                        () = tx.closed() => return,
                    }
                    let Some(tr) = weak.upgrade() else { return };
                    for l in tr.take_stdin_replies().await {
                        tap(
                            Direction::Out,
                            &Message::notification("claude.stdin", l.clone()),
                            None,
                        );
                        let mut s = l.to_string();
                        s.push('\n');
                        if tx.send((s, None)).await.is_err() {
                            return;
                        }
                    }
                }
            });
        }

        // The app-server's initialize goes out at spawn, before the hub's.
        if let Some(cx) = &agent.codex {
            let first = crate::codex_app_server::split(cx.tr.start());
            agent.codex_lines(first.server, None).await;
        }

        let launch_key = local_launch_key.or_else(|| {
            profile
                .env
                .get(crate::agent_credentials::MARKER)
                .filter(|name| crate::agent_credentials::NAMES.contains(&name.as_str()))
                .and_then(|name| profile.env.get(name))
                .or_else(|| profile.env.get(crate::agent_credentials::COPILOT_TOKEN))
                .map(|key| Arc::from(key.as_str()))
        });
        let stderr_done = {
            let inbound = inbound.clone();
            let generation = agent.generation;
            let launch_key = launch_key.clone();
            tokio::spawn(async move {
                // Lossy: a line that is not UTF-8 never ends the pipe (`lossy_lines`).
                let mut lines = crate::lossy_lines::LossyLines::new(BufReader::new(stderr));
                while let Ok(Some(line)) = lines.next_line().await {
                    let line = crate::agent_credentials::redact_line(line, launch_key.as_deref());
                    let _ = inbound
                        .send(Inbound::Stderr(line, None, Some((generation, StderrPipe::Stderr))))
                        .await;
                }
            })
        };

        {
            let inbound = inbound.clone();
            let pending = pending.clone();
            let tap = tap.clone();
            let agent_for_exit = agent.clone();
            tokio::spawn(async move {
                let mut lines = crate::lossy_lines::LossyLines::new(BufReader::new(stdout));
                // A descendant may hold stdout past the leader's exit: watch it by kernel exit event,
                // else poll every LEADER_CHECK.
                let mut exit = exit;
                let mut leader_check = exit.is_none().then(|| tokio::time::interval(LEADER_CHECK));
                let mut leader_gone: Option<tokio::time::Instant> = None;
                // Carry already held (`carry.rs`).
                let mut held: Option<u64> = None;
                loop {
                    let leader = async {
                        match (leader_gone, &exit, leader_check.as_mut()) {
                            // Give buffered output a moment, then stop reading.
                            (Some(at), _, _) => {
                                let until = at.checked_add(LEADER_DRAIN).unwrap_or(at);
                                tokio::time::sleep_until(until).await;
                            }
                            (None, Some(exit), _) => exit.exited().await,
                            (None, None, Some(check)) => {
                                check.tick().await;
                            }
                            (None, None, None) => std::future::pending().await,
                        }
                    };
                    let next = tokio::select! {
                        next = lines.next_line() => next,
                        _ = leader => {
                            #[cfg(test)]
                            leader_wakeups::count();
                            if leader_gone.is_some() {
                                break;
                            } else if !agent_for_exit.is_alive().await {
                                leader_gone = Some(tokio::time::Instant::now());
                                // Stop what the agent left running so the pipe closes.
                                #[cfg(unix)]
                                if let Some(pg) = agent_for_exit.pid {
                                    unsafe {
                                        libc::killpg(pg as i32, libc::SIGKILL);
                                    }
                                }
                                #[cfg(windows)]
                                agent_for_exit.kill_job();
                            } else if exit.take().is_some() {
                                // An exit event for a process still running: check on a timer.
                                leader_check = Some(tokio::time::interval(LEADER_CHECK));
                            }
                            continue;
                        }
                    };
                    let line = match next {
                        Ok(Some(line)) => {
                            crate::agent_credentials::redact_line(line, launch_key.as_deref())
                        }
                        _ => break,
                    };
                    if line.trim().is_empty() {
                        continue;
                    }
                    let msgs: Vec<Message> = if let Some(tr) = &agent_for_exit.translator {
                        let raw: Value = match serde_json::from_str(&line) {
                            Ok(v) => v,
                            Err(_) => {
                                let _ = inbound
                                    .send(Inbound::Stderr(
                                        format!("[non-json stdout] {line}"),
                                        None,
                                        Some((agent_for_exit.generation, StderrPipe::Stdout)),
                                    ))
                                    .await;
                                continue;
                            }
                        };
                        // Keep the raw claude line in the log under its own kind.
                        // A hook run's report is counted (hook_bytes.rs), not logged.
                        if !crate::claude_stdio::hook_line_unlogged(&raw) {
                            tap(Direction::In, &crate::claude_stdio::logged_line(&raw), None);
                        }
                        let translated = tr.inbound(&raw).await;
                        // Answers the translator owes claude itself.
                        for l in tr.take_stdin_replies().await {
                            tap(
                                Direction::Out,
                                &Message::notification("claude.stdin", l.clone()),
                                None,
                            );
                            let mut s = l.to_string();
                            s.push('\n');
                            let _ = agent_for_exit.stdin_tx.send((s, None)).await;
                        }
                        let mut translated = translated;
                        // Same tap as native ACP; drop a retired agent's /context answer.
                        translated.retain(|m| {
                            matches!(m, Message::Response { .. })
                                || agent_for_exit
                                    .tap_live(m, || tap(Direction::In, m, None))
                                    .is_some()
                        });
                        translated
                    } else if let Some(cx) = &agent_for_exit.codex {
                        let raw: Value = match serde_json::from_str(&line) {
                            Ok(v) => v,
                            Err(_) => {
                                let _ = inbound
                                    .send(Inbound::Stderr(
                                        format!("[non-json stdout] {line}"),
                                        None,
                                        Some((agent_for_exit.generation, StderrPipe::Stdout)),
                                    ))
                                    .await;
                                continue;
                            }
                        };
                        if let Some(kind) = crate::codex_app_server::tap_kind(&raw) {
                            let safe = crate::codex_app_server::logged(&raw);
                            tap(Direction::In, &Message::notification(&kind, safe), None);
                        }
                        let order = cx.order.lock().await;
                        let split = crate::codex_app_server::split(cx.tr.from_server(&raw));
                        agent_for_exit.codex_lines(split.server, None).await;
                        drop(order);
                        for m in &split.hub {
                            if !matches!(m, Message::Response { .. }) {
                                let safe = crate::codex_app_server::redact(&m.to_value());
                                if let Ok(safe) = Message::from_value(safe) {
                                    tap(Direction::In, &safe, None);
                                }
                            }
                        }
                        split.hub
                    } else {
                        match Message::parse(&line) {
                            Ok(m) => {
                                tap(Direction::In, &m, None);
                                vec![m]
                            }
                            Err(e) => {
                                tracing::warn!(agent = %agent_for_exit.name, "bad line from agent: {e}: {line}");
                                let _ = inbound
                                    .send(Inbound::Stderr(
                                        format!("[non-json stdout] {line}"),
                                        None,
                                        Some((agent_for_exit.generation, StderrPipe::Stdout)),
                                    ))
                                    .await;
                                continue;
                            }
                        }
                    };
                    for msg in msgs {
                        match msg {
                            Message::Response { id, result, error } => {
                                let tx = pending.lock().await.take(&id);
                                if let Some(tx) = tx {
                                    let _ = tx.send(match error {
                                        Some(e) => Err(e),
                                        None => Ok(result.unwrap_or(Value::Null)),
                                    });
                                }
                            }
                            Message::Request { id, method, params } => {
                                let _ = inbound
                                    .send(Inbound::Request {
                                        id,
                                        method,
                                        params,
                                        host_seq: None,
                                        host_incarnation: Some(agent_for_exit.direct_incarnation()),
                                    })
                                    .await;
                            }
                            Message::Notification { method, params } => {
                                let _ = inbound
                                    .send(Inbound::Notification {
                                        method,
                                        params,
                                        agent: agent_for_exit.generation,
                                        host_seq: None,
                                        host_incarnation: Some(agent_for_exit.direct_incarnation()),
                                        persisted: None,
                                    })
                                    .await;
                            }
                        }
                    }
                    // Unread steers at turn end: hold next line until the hub logs end and next start,
                    // bounded (`claude_stdio/carry.rs`); once per carry.
                    let tr = agent_for_exit.translator.as_ref();
                    let holding = tr.and_then(|tr| tr.holding().map(|carry| (tr, carry)));
                    match holding {
                        Some((tr, carry)) if held != Some(carry) => {
                            tr.wait_unheld(crate::claude_stdio::CARRY_HOLD_MAX).await;
                            held = Some(carry);
                        }
                        Some(_) => {}
                        None => held = None,
                    }
                }
                // Claude's background shells ended with it (cx-ncc.84).
                if let Some(tr) = &agent_for_exit.translator {
                    for m in tr.end_background_shells().await {
                        tap(Direction::In, &m, None);
                        if let Message::Notification { method, params } = m {
                            let _ = inbound
                                .send(Inbound::Notification {
                                    method,
                                    params,
                                    agent: agent_for_exit.generation,
                                    host_seq: None,
                                    host_incarnation: Some(agent_for_exit.direct_incarnation()),
                                    persisted: None,
                                })
                                .await;
                        }
                    }
                }
                // Settle the app-server translator's requests too.
                if let Some(cx) = &agent_for_exit.codex {
                    let closed = crate::codex_app_server::split(cx.tr.server_closed("it exited"));
                    agent_for_exit.codex_to_hub(cx, closed.hub).await;
                }
                // Queue stderr first so limit/sign-in deaths are not continued.
                let _ = tokio::time::timeout(STDERR_DRAIN, stderr_done).await;
                let mut p = pending.lock().await;
                for (_, tx) in p.map.drain() {
                    let _ = tx.send(Err(RpcError::internal(AGENT_CLOSED)));
                }
                drop(p);
                let code = agent_for_exit.wait_exit().await;
                drop(scratch);
                if let Some(stop) = agent_for_exit.writer_stop.get() {
                    stop.agent_ended().await;
                }
                let _ = inbound
                    .send(Inbound::Exited { pid: agent_for_exit.pid, code, host_seq: None })
                    .await;
            });
        }
        Ok(agent)
    }

    async fn wait_exit(&self) -> Option<i32> {
        let mut guard = self.child.lock().await;
        if let Some(child) = guard.as_mut() {
            let status = tokio::time::timeout(std::time::Duration::from_secs(5), child.wait())
                .await
                .ok()
                .and_then(|r| r.ok());
            if let Some(s) = status {
                *guard = None;
                return s.code();
            }
            let _ = child.kill().await;
            *guard = None;
        }
        None
    }

    /// Bounded stop: SIGTERM the group, wait `grace`, SIGKILL it. No unbounded lock or pipe wait.
    pub async fn terminate(&self, grace: std::time::Duration) {
        self.retire();
        #[cfg(feature = "sim")]
        self.end_sim();
        if let Some(h) = &self.hosted {
            if h.exited.load(Ordering::SeqCst) || h.link().is_closed() {
                return;
            }
            let exited = h.exit.notified();
            tokio::pin!(exited);
            exited.as_mut().enable();
            if h.exited.load(Ordering::SeqCst) {
                return;
            }
            // Bounded; a stalled host is ended by nonce (`host_unended`). The send runs on in
            // case its queue clears.
            let link = h.link();
            let began = std::time::Instant::now();
            let mut send = tokio::spawn(async move { link.terminate(grace).await });
            let told = tokio::time::timeout(grace, &mut send).await;
            if matches!(told, Ok(Ok(Ok(())))) {
                // Exit entry ends it; bound for silent hosts.
                let on_term =
                    tokio::time::timeout(grace + std::time::Duration::from_secs(1), exited)
                        .await
                        .is_ok();
                // The host escalates on its own past `grace`: an exit after it is a kill's.
                log_stop(&self.name, "hosted", grace, began, on_term && began.elapsed() <= grace);
            }
            return;
        }
        let pgid = self.pid.map(|p| p as i32);
        // Armed before any await: a caller's cut (shutdown deadline), even mid process-table scan,
        // still SIGKILLs the group, or a SIGTERM-ignoring agent outlives the daemon (Codex review
        // of #42296).
        #[cfg(unix)]
        let escalate = KillGroupOnDrop(pgid);
        // Busy: the exit watcher is reaping; skip helpers.
        #[cfg(unix)]
        let under = match self.child.try_lock() {
            Ok(g) => under_unreaped(g.as_ref()).await,
            Err(_) => Vec::new(),
        };
        #[cfg(unix)]
        if let Some(pg) = pgid {
            unsafe {
                libc::killpg(pg, libc::SIGTERM);
            }
        }
        // Windows: Ctrl+Break to the agent's process group first.
        #[cfg(windows)]
        if let Some(pg) = pgid {
            crate::job::ctrl_break(pg as u32);
        }
        let began = std::time::Instant::now();
        let on_term = tokio::time::timeout(grace, async {
            // The exit watcher frees this once reaped; else wait here.
            if let Some(child) = self.child.lock().await.as_mut() {
                let _ = child.wait().await;
            }
        })
        .await
        .is_ok();
        log_stop(&self.name, "direct", grace, began, on_term);
        // Kill the job; Unix: the guard's drop.
        #[cfg(windows)]
        self.kill_job();
        #[cfg(unix)]
        drop(escalate);
        if let Ok(mut g) = self.child.try_lock()
            && let Some(c) = g.as_mut()
        {
            let _ = c.start_kill();
        }
        #[cfg(unix)]
        end_still_running(under).await;
    }

    /// Reconnect on a new owner link, keeping open requests, waiters and turns; resume after
    /// the last logged entry, no recovery. Replay pending until `learn_replay_end`.
    pub async fn reattach(self: &Arc<Self>) -> Result<()> {
        let Some(h) = &self.hosted else { return Ok(()) };
        let _turn = h.reattach_turn.lock().await;
        self.reattach_now(h).await
    }

    /// [`Self::reattach`] if the link is lost; false if not or another reattach replaced it.
    pub async fn reattach_if_lost(self: &Arc<Self>) -> Result<bool> {
        let Some(h) = &self.hosted else { return Ok(false) };
        let _turn = h.reattach_turn.lock().await;
        let lost = h.link().is_closed()
            || h.broken.load(Ordering::SeqCst)
            || h.stopped.load(Ordering::SeqCst);
        if !lost {
            return Ok(false);
        }
        self.reattach_now(h).await.map(|()| true)
    }

    /// [`Self::reattach`] under `h.reattach_turn`.
    async fn reattach_now(self: &Arc<Self>, h: &Hosted) -> Result<()> {
        let record = h.link().record.clone();
        self.reattach_to(h, record).await
    }

    /// [`Self::reattach_now`] to `record`'s host (`recover_host`).
    async fn reattach_to(
        self: &Arc<Self>,
        h: &Hosted,
        record: crate::agent_host::HostRecord,
    ) -> Result<()> {
        use crate::agent_host::link::{Connect, connect};
        let after = *h.logged.borrow();
        let link: Arc<crate::agent_host::link::Link> = match connect(record, after).await? {
            Connect::Ready(link, _) => Arc::from(link),
            Connect::Incompatible { min, max, host_build } => {
                let (message, data) = crate::protocol::range::agent_host_incompatible(
                    (crate::agent_host::PROTOCOL_MIN, crate::agent_host::PROTOCOL_MAX),
                    (min, max),
                    &host_build,
                );
                let recovery = data.get("recovery").and_then(Value::as_str).unwrap_or_default();
                return Err(anyhow!(
                    "{message} ({}): {recovery}",
                    crate::recovery::kind::VERSION_INCOMPATIBLE
                ));
            }
        };
        {
            // Both locks: `fail_pending_if_unheard` and `mark_link_unheard` (#26059) see the swap
            // atomically, and an old-link `learn_replay_end` end never counts here.
            let _pending = self.pending.lock().await;
            let mut current = h.link.write_or_recover();
            h.replay_to.store(u64::MAX, Ordering::SeqCst);
            *current = link.clone();
            drop(current);
            h.broken.store(false, Ordering::SeqCst);
            h.stopped.store(false, Ordering::SeqCst);
        }
        self.start_reader(link.clone());
        let earlier = |a: &UnloggedAnswer| a.link.upgrade().is_none_or(|l| !Arc::ptr_eq(&l, &link));
        // Old-link writes kept theirs (`hand_on`).
        if h.unlogged_answers.lock_or_recover().iter().any(earlier) {
            let agent = self.clone();
            tokio::spawn(async move { agent.resend_unlogged_answers(&link).await });
        }
        Ok(())
    }

    /// Once `link`'s replay is fully logged, rewrite through it, once, each earlier-link answer
    /// the host never logged; never while the replay is unknown or after a later reattach.
    async fn resend_unlogged_answers(&self, link: &Arc<crate::agent_host::link::Link>) {
        let Some(h) = &self.hosted else { return };
        let replayed = match self.learn_replay_end(REPLAY_STALL).await {
            Some(end) => self.wait_replayed(end, REPLAY_STALL, REPLAY_CEILING).await,
            None => false,
        };
        if !replayed {
            tracing::warn!(agent = %self.name, "agent host replay incomplete after a reattach; unlogged answers wait for the next one");
            return;
        }
        let resend: Vec<Value> = {
            // Link lock: a later reattach takes them.
            let current = h.link.read_or_recover();
            if !Arc::ptr_eq(&current, link) {
                return;
            }
            let mut unlogged = h.unlogged_answers.lock_or_recover();
            let earlier =
                |a: &UnloggedAnswer| a.link.upgrade().is_none_or(|l| !Arc::ptr_eq(&l, link));
            // Unresent earlier-link answers (cut/written): dropped.
            unlogged
                .retain(|a| !earlier(a) || a.fence.as_ref().is_none_or(Fence::lost_with_its_link));
            unlogged
                .iter_mut()
                .filter(|a| earlier(a))
                .map(|a| {
                    a.link = Arc::downgrade(link);
                    // Sent again with no fence: what held the first write was settled above.
                    a.fence = None;
                    a.msg.clone()
                })
                .collect()
        };
        for msg in resend {
            tracing::info!(agent = %self.name, "an answer written while the agent host link was down is sent again");
            if let Err(e) = link.line_fenced(msg, None).await {
                // Kept: the next reattach sends it.
                tracing::warn!(agent = %self.name, "resending an answer failed: {e:#}");
                return;
            }
        }
    }

    /// Replay pending until `learn_replay_end`.
    pub fn mark_replay_unknown(&self) {
        if let Some(h) = &self.hosted {
            let _current = h.link.write_or_recover();
            h.replay_to.store(u64::MAX, Ordering::SeqCst);
            h.recovery_replay_complete.store(false, Ordering::SeqCst);
        }
    }

    pub(crate) fn mark_recovery_replay_complete(&self) {
        if let Some(h) = &self.hosted {
            h.recovery_replay_complete.store(true, Ordering::SeqCst);
        }
    }

    pub(crate) fn mark_recovery_replay_retryable(&self) {
        if let Some(h) = &self.hosted {
            h.recovery_replay_retryable.store(true, Ordering::SeqCst);
        }
    }

    pub(crate) fn recovery_replay_retryable(&self) -> bool {
        self.hosted.as_ref().is_some_and(|h| h.recovery_replay_retryable.load(Ordering::SeqCst))
    }

    pub(crate) fn recovery_replay_complete(&self) -> bool {
        !self.replay_pending()
            && self
                .hosted
                .as_ref()
                .is_none_or(|h| h.recovery_replay_complete.load(Ordering::SeqCst))
    }

    /// Keep recovery's work check and termination on the same host link.
    pub(crate) fn try_hold_host_link(
        &self,
    ) -> Result<Option<tokio::sync::MutexGuard<'_, ()>>, tokio::sync::TryLockError> {
        self.hosted.as_ref().map(|h| h.reattach_turn.try_lock()).transpose()
    }

    /// Learn the current link's replay end (`Link::replay_end_within`) for `replay_pending`;
    /// None past `budget` (never complete on this link).
    pub async fn learn_replay_end(&self, budget: std::time::Duration) -> Option<u64> {
        let Some(h) = &self.hosted else { return Some(0) };
        let link = h.link();
        let end = link.replay_end_within(budget).await.ok()?;
        let current = h.link.read_or_recover();
        if Arc::ptr_eq(&current, &link) {
            h.replay_to.store(end, Ordering::SeqCst);
        }
        Some(end)
    }

    /// Replay not yet all logged, or unknown (`learn_replay_end`).
    pub fn replay_pending(&self) -> bool {
        #[cfg(test)]
        if TEST_REPLAYING.load(Ordering::SeqCst) == self.generation {
            return true;
        }
        self.hosted
            .as_ref()
            .is_some_and(|h| *h.logged.borrow() < h.replay_to.load(Ordering::SeqCst))
    }

    /// Hosted agents run on (shutdown, upgrade); direct ones end.
    pub async fn detach(&self, grace: std::time::Duration) {
        match &self.hosted {
            Some(h) => {
                h.detached.store(true, Ordering::SeqCst);
                let _ = tokio::time::timeout(grace, h.link().detach()).await;
            }
            None => self.terminate(grace).await,
        }
    }

    /// Read `link`: log, act, then ack (batched, [`ACK_BATCH`]).
    fn start_reader(self: &Arc<Self>, link: Arc<crate::agent_host::link::Link>) {
        #[cfg(unix)]
        self.take_custody(&link);
        let reader = self.clone();
        tokio::spawn(async move {
            use futures_util::FutureExt as _;
            let Some(hosted) = reader.hosted.as_ref() else { return };
            let read = std::panic::AssertUnwindSafe(async {
                let mut entries = link.entries.lock().await;
                // Entries logged since the last ack.
                let mut unacked = 0usize;
                while let Some((h, entry)) = entries.recv().await {
                    let is_exit = matches!(entry, crate::agent_host::Entry::Exit { .. });
                    crate::supervise::panic_point_with("agent reader", || format!("{entry:?}"));
                    #[cfg(debug_assertions)]
                    let ack_fails = ack_fails_once(&entry);
                    #[cfg(not(debug_assertions))]
                    let ack_fails = false;
                    // Already logged by an earlier link's reader (replayed): ack only.
                    let turn = hosted.log_turn.lock().await;
                    let fresh = h > *hosted.logged.borrow();
                    if fresh && !reader.on_host_entry(h, entry, &hosted.inbound).await {
                        drop(turn);
                        // Unstored: stop acks; `Inbound::LinkBroken` fails open requests, the next reattaches.
                        tracing::warn!(agent = %reader.name, "agent host entry {h} not logged; acks stop");
                        if !reader.mark_link_unheard(hosted, &link, &hosted.broken).await {
                            return;
                        }
                        // Debug-only, bounded: `ACPMUX_TEST_LINK_BROKEN_DELAY_MS` delays the broken notice so
                        // tests can reattach first.
                        #[cfg(debug_assertions)]
                        if let Some(ms) = std::env::var("ACPMUX_TEST_LINK_BROKEN_DELAY_MS")
                            .ok()
                            .and_then(|v| v.parse::<u64>().ok())
                        {
                            tokio::time::sleep(std::time::Duration::from_millis(ms.min(10_000))).await;
                        }
                        let _ =
                            hosted.inbound.send(Inbound::LinkBroken { agent: reader.generation, lost_lines: false }).await;
                        return;
                    }
                    if fresh {
                        hosted.logged.send_replace(h);
                    }
                    // The ring offset of the last line logged through `h` (the agent holder).
                    if let Some(o) = link.take_offset_through(h) {
                        hosted.logged_o.fetch_max(o, Ordering::SeqCst);
                    }
                    drop(turn);
                    if is_exit {
                        // The harness ended: its stdio copies go (`custody.rs`).
                        #[cfg(unix)]
                        {
                            *hosted.custody.lock_or_recover() = None;
                        }
                        // Ack first: a daemon exiting at once still acks Exit.
                        let acked = link.ack_written(h, EXIT_ACK_BUDGET).await;
                        hosted.exited.store(true, Ordering::SeqCst);
                        hosted.exit.notify_waiters();
                        if acked.is_err() {
                            break;
                        }
                        continue;
                    }
                    if ack_fails {
                        break;
                    }
                    // Cumulative acks (`host.rs` `drop_through`): one per ACK_BATCH, plus the queue's last,
                    // so idle links leave none.
                    unacked += 1;
                    if unacked >= ACK_BATCH || entries.is_empty() {
                        if link.ack(h).await.is_err() {
                            break;
                        }
                        unacked = 0;
                    }
                }
                // A panicked writer (#54378) may lose lines; break the link so its notice answers their
                // requests (`is_broken`).
                if link.writer_panicked.load(Ordering::SeqCst) {
                    eprintln!("acpmux: agent {} host link writer panicked; its link breaks", reader.name);
                    if reader.mark_link_unheard(hosted, &link, &hosted.broken).await {
                        let _ = hosted
                            .inbound
                            .send(Inbound::LinkBroken { agent: reader.generation, lost_lines: true })
                            .await;
                    }
                    return;
                }
                #[cfg(debug_assertions)]
                reader_stop_hold().await;
                // Holder (`agent_host/custody.rs`) replaced a dead host: the turn goes on.
                #[cfg(unix)]
                if Arc::ptr_eq(&hosted.link(), &link) && reader.recover_host().await {
                    return;
                }
                // Host died, taken over, or an ack failed: unheard first. Detach hands requests to the
                // next daemon; a replaced link, to its reader; a live host keeps them for the reattach
                // (`hub/hosts.rs` `reach_lost_link`); they fail once it is gone (`fail_pending_once_host_ends`).
                let dead = crate::agent_host::host_dead_now(&link.record);
                {
                    let mut p = reader.pending.lock().await;
                    if hosted.detached.load(Ordering::SeqCst) || !Arc::ptr_eq(&hosted.link(), &link) {
                        return;
                    }
                    hosted.stopped.store(true, Ordering::SeqCst);
                    if dead {
                        for (_, tx) in p.map.drain() {
                            let _ = tx.send(Err(RpcError::internal(AGENT_CLOSED)));
                        }
                    }
                }
                if !dead {
                    let agent = reader.clone();
                    let link = link.clone();
                    // task-owner: ends with the host, or now if unwatchable; no-op if `link` replaced.
                    tokio::spawn(async move { agent.fail_pending_once_host_ends(&link).await });
                }
                let _ = hosted.inbound.send(Inbound::LinkBroken { agent: reader.generation, lost_lines: false }).await;
            })
            .catch_unwind()
            .await;
            // A panicked reader stops as an unlogged entry does: `Inbound::LinkBroken` fails open
            // requests, `Hub::reach_broken_link` reattaches with backoff, the host replays (#54378).
            if read.is_err() {
                tracing::error!(agent = %reader.name, "agent host reader panicked; its link stops");
                if reader.mark_link_unheard(hosted, &link, &hosted.broken).await {
                    let _ = hosted
                        .inbound
                        .send(Inbound::LinkBroken { agent: reader.generation, lost_lines: false })
                        .await;
                }
            }
        });
    }

    /// Background custody of `link`'s harness (`agent_host/custody.rs`) if the holder is on, the
    /// host can hold (`HostRecord::may_hold`) and none yet. Best effort.
    #[cfg(unix)]
    fn take_custody(self: &Arc<Self>, link: &Arc<crate::agent_host::link::Link>) {
        let Some(hosted) = &self.hosted else { return };
        if !crate::agent_host::custody::holder_on() || !link.record.may_hold() {
            return;
        }
        let held = hosted.custody.lock_or_recover().clone();
        if held.is_some_and(|c| c.record.start_nonce == link.record.start_nonce) {
            return;
        }
        let agent = self.clone();
        let record = link.record.clone();
        // task-owner: one exchange, 10 s timeout.
        tokio::spawn(async move {
            let nonce = record.start_nonce.clone();
            let taken =
                tokio::task::spawn_blocking(move || crate::agent_host::custody::take(&record))
                    .await;
            let Some(hosted) = &agent.hosted else { return };
            match taken {
                Ok(Ok(Some(custody))) => {
                    // Only while that host is still this agent's.
                    if hosted.link().record.start_nonce == nonce
                        && !hosted.exit_seen.load(Ordering::SeqCst)
                    {
                        // A daemon that adopted the host logged at least what it acknowledged.
                        hosted.logged_o.fetch_max(custody.acked_o, Ordering::SeqCst);
                        if custody.harness_mark.as_ref().is_some_and(|m| *m != nonce) {
                            *hosted.harness_mark.lock_or_recover() = custody.harness_mark.clone();
                        }
                        *hosted.custody.lock_or_recover() = Some(Arc::new(custody));
                    }
                }
                Ok(Ok(None)) => {}
                Ok(Err(e)) => {
                    tracing::warn!(agent = %agent.name, "agent holder: no custody of the harness: {e:#}")
                }
                Err(e) => tracing::warn!(agent = %agent.name, "agent holder: custody task: {e}"),
            }
        });
    }
}

#[cfg(all(test, unix))]
mod spawn_error_tests;

#[cfg(all(test, unix))]
mod fence_tests;

/// #41285 F1/F4 (`request_cancel.rs`).
#[cfg(test)]
mod cancel_tests;
