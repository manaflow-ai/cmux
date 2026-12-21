//! One turn (section 7): a fresh acpmux session in the constant session
//! directory, the prompt `[view, new messages]`, and everything the session
//! does folded into the log as it happens. The brain has already settled the
//! view, rendered it and logged the new messages; this runs on its own thread
//! so the brain keeps reading the conversation while the turn works.

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{RecvTimeoutError, Sender, TryRecvError, channel};
use std::time::{Duration, Instant};

use cmux_chief::acp::AcpmuxEvent;
use optchat_core::Kind;
use optchat_host::OptChat;
use serde_json::Value;

use crate::acpmux::{AgentPort, SessionSpec, TurnSignal};
use crate::fold::{Entry, TurnFold, Usage, answer_usage, is_cancelled};
use crate::harness_gate::Admitted;
use crate::trace::Trace;

/// How often a stop for a newer message is sent again while the turn has
/// not ended: a `session/cancel` that reaches acpmux before the prompt does
/// is lost (audit round 2), and nothing acknowledges it but the turn's end.
pub const CANCEL_RESEND: Duration = Duration::from_secs(1);

/// How long a turn whose `turn_end` is folded waits for the prompt's answer,
/// which acpmux sends after it and which alone carries the token use.
pub const ANSWER_WAIT: Duration = Duration::from_secs(10);

type ReviewAsks = std::sync::Arc<dyn Fn(&str, &TurnFold, u64, bool) + Send + Sync>;
type ForegroundCheck = Box<dyn FnOnce(bool) + Send>;

/// A human message arrived during the turn (decision 2026-10-04: interrupt
/// at once, even mid-thinking; a running tool call finishes first). The
/// brain requests it; the turn's runner acts on it.
#[derive(Default)]
pub struct Interrupt {
    wanted: AtomicBool,
    /// The owner stopped the turn: cancel at once, even while a tool call
    /// waits (`request_hard`), never only at the next tool boundary.
    hard: AtomicBool,
    /// The stop leaves the session at a point the next turn can go on
    /// from: the Chief ended its own turn (`stop`, `sleep`), or a person's
    /// newer message cut it. Such a cancelled turn's session is kept
    /// (`TurnStart::keep`), so the next turn reads its cache and its work so
    /// far instead of starting a new Claude Code with the whole view uncached.
    keeps_session: AtomicBool,
    /// A stop that ends the session (the owner's Stop, a denial, an engine
    /// change) came too: it wins over `keeps_session`, whatever the order.
    ends_session: AtomicBool,
    /// The brain moved the turn's running work to the background
    /// (`steer.rs`): the session outlives the turn until that work reports
    /// (`brain/background.rs`), so the runner hands it back, kept or not.
    moved_work: AtomicBool,
    /// A move to the background the brain asked and acpmux has not answered
    /// yet (`steer.rs`). The runner waits for the answer before it decides
    /// the session: decided at once, a move answered after the turn ended
    /// was missed and the session ended, killing the moved work.
    move_pending: (Mutex<bool>, std::sync::Condvar),
    /// The turn carries another person's text: the native engine refuses
    /// its local effects (README "Remote-origin messages").
    gate: AtomicBool,
    /// A person's message joined the running wake run: its cost limit no
    /// longer applies (`Budget`).
    budget_lifted: AtomicBool,
    /// A tool call of the running turn has started and has no result yet
    /// (the runner's fold, after each fetch). A person's steer that Claude
    /// Code has not read by the deadline waits while this holds: Claude Code
    /// reads it when the call ends, and cutting the turn would kill the call
    /// (issue 74440: a `gh issue create` cut mid-run filed a duplicate).
    tool_running: AtomicBool,
    /// The running acpmux turn's signals, woken on a request.
    wake: Mutex<Option<Sender<TurnSignal>>>,
    /// A person is waiting to correct a prompt that has not started yet.
    correction_waiting: AtomicBool,
    // Only a matching turn_started, or a contiguous Claude carry
    // naming this turn's steer, can move the live correction target.
    admitted_prompt: Mutex<Option<String>>,
    // The last session registered before sending the prompt. A daemon
    // shutdown can beat TurnProgress to the brain's mailbox. This
    // recovery pointer never admits a tool, a steer or a prompt.
    recorded_session: Mutex<Option<String>>,
    /// A new connection does not replay permission notifications. The
    /// original worker already has a cursor and the open calls.
    review_asks: Mutex<Option<(ReviewAsks, bool)>>,
    review_live: AtomicBool,
    // Only the worker holds the ordered prompt history. Never block
    // the brain on IO while a tools socket waits for this answer.
    foreground_checks: Mutex<Vec<ForegroundCheck>>,
    /// Wakes [`Interrupt::wait`] on a request.
    waiting: (Mutex<()>, std::sync::Condvar),
}

impl Interrupt {
    pub(crate) fn recorded_session(&self) -> Option<String> {
        self.recorded_session
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    pub(crate) fn admitted_prompt(&self) -> Option<String> {
        self.admitted_prompt
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    pub fn new() -> Interrupt {
        Interrupt::default()
    }

    /// The running turn's cost limit no longer applies.
    pub fn lift_budget(&self) {
        self.budget_lifted.store(true, Ordering::SeqCst);
    }

    pub fn budget_lifted(&self) -> bool {
        self.budget_lifted.load(Ordering::SeqCst)
    }

    pub fn request(&self) {
        self.ends_session.store(true, Ordering::SeqCst);
        self.signal();
    }

    fn signal(&self) {
        self.wanted.store(true, Ordering::SeqCst);
        {
            let _held = self
                .waiting
                .0
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            self.waiting.1.notify_all();
        }
        self.wake_reader();
    }

    pub(crate) fn review_asks(&self, review: ReviewAsks, reconnect: bool) {
        *self
            .review_asks
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some((review, reconnect));
        if reconnect {
            self.wake_reader();
        }
    }

    pub(crate) fn review_live_ask(&self) {
        self.review_live.store(true, Ordering::SeqCst);
        self.wake_reader();
    }

    pub(crate) fn check_foreground(&self, check: ForegroundCheck) {
        let wake = self
            .wake
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(tx) = wake.as_ref() else {
            return check(false);
        };
        self.foreground_checks
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(check);
        if tx.send(TurnSignal::Noted).is_err() {
            for check in self.take_checks() {
                check(false);
            }
        }
    }

    fn take_checks(&self) -> Vec<ForegroundCheck> {
        std::mem::take(
            &mut *self
                .foreground_checks
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        )
    }

    pub(crate) fn await_correction(&self) {
        self.correction_waiting.store(true, Ordering::SeqCst);
        self.wake_reader();
    }

    pub(crate) fn wake_reader(&self) {
        if let Some(tx) = self
            .wake
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_ref()
        {
            let _ = tx.send(TurnSignal::Noted);
        }
    }

    /// `request`, and the runner does not wait for a running tool call:
    /// the owner's stop. A call that waits for an approval never ran; one
    /// that runs is cut, as the owner asked.
    pub fn request_hard(&self) {
        self.hard.store(true, Ordering::SeqCst);
        self.request();
    }

    /// `request` from the Chief's own `stop` or `sleep`: a clean end, so
    /// the session may serve the next turn (`Settings::keep_turn_session`).
    pub fn request_own(&self) {
        self.keeps_session.store(true, Ordering::SeqCst);
        self.signal();
    }

    /// `request_hard`, and the session may serve the next turn: a person's
    /// newer message that cannot reach the turn. The next turn prompts the
    /// same session with that message, as a person who interrupts an agent
    /// and writes again does.
    pub fn request_hard_resumable(&self) {
        self.keeps_session.store(true, Ordering::SeqCst);
        self.hard.store(true, Ordering::SeqCst);
        self.signal();
    }

    /// `request`, but the session may serve the next turn, and a running
    /// tool call finishes first: a person's newer message that cannot reach
    /// the turn. The runner cancels once no tool call runs (as for the
    /// owner's `chief.stop`), so the message never kills in-flight work.
    pub fn request_resumable(&self) {
        self.keeps_session.store(true, Ordering::SeqCst);
        self.signal();
    }

    /// The runner's fold says whether a tool call runs now.
    pub fn set_tool_running(&self, running: bool) {
        self.tool_running.store(running, Ordering::SeqCst);
    }

    /// Whether the running turn has a tool call without a result.
    pub fn tool_running(&self) -> bool {
        self.tool_running.load(Ordering::SeqCst)
    }

    /// The turn's running work moved to the background (`steer.rs`).
    pub fn set_moved_work(&self) {
        self.moved_work.store(true, Ordering::SeqCst);
    }

    pub fn moved_work(&self) -> bool {
        self.moved_work.load(Ordering::SeqCst)
    }

    /// The brain asks acpmux to move the turn's work to the background;
    /// [`Interrupt::answer_move`] follows, whatever the answer.
    pub fn ask_move(&self) {
        *self.move_pending.0.lock().unwrap() = true;
    }

    /// acpmux answered the move: `moved` holds before anyone waiting in
    /// [`Interrupt::settled_moved_work`] wakes.
    pub fn answer_move(&self, moved: bool) {
        if moved {
            self.set_moved_work();
        }
        *self.move_pending.0.lock().unwrap() = false;
        self.move_pending.1.notify_all();
    }

    /// Whether the turn's work moved, once an asked move has its answer
    /// (bounded by `within`; past it, what is known now).
    pub fn settled_moved_work(&self, within: Duration) -> bool {
        let (lock, cvar) = &self.move_pending;
        let pending = lock.lock().unwrap();
        let _ = cvar
            .wait_timeout_while(pending, within, |pending| *pending)
            .unwrap();
        self.moved_work()
    }

    /// A stop that ends the session came (the owner's Stop, a denial, an
    /// engine change): the session is not kept, however the turn ended.
    pub fn ends_session(&self) -> bool {
        self.ends_session.load(Ordering::SeqCst)
    }

    pub fn keeps_session(&self) -> bool {
        self.keeps_session.load(Ordering::SeqCst) && !self.ends_session.load(Ordering::SeqCst)
    }

    pub fn is_hard(&self) -> bool {
        self.hard.load(Ordering::SeqCst)
    }

    pub fn is_set(&self) -> bool {
        self.wanted.load(Ordering::SeqCst)
    }

    /// Waits up to `limit` for a request (a bounded wait, woken by
    /// [`Interrupt::request`], never polled); whether one came.
    pub fn wait(&self, limit: Duration) -> bool {
        self.wait_until(limit, Self::is_set)
    }

    fn wait_until(&self, limit: Duration, stop: fn(&Self) -> bool) -> bool {
        let deadline = Instant::now() + limit;
        let mut held = self
            .waiting
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        while !stop(self) {
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            held = self
                .waiting
                .1
                .wait_timeout(held, deadline - now)
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .0;
        }
        true
    }

    /// Sets whether the turn's local effects are refused.
    pub fn set_gate(&self, on: bool) {
        self.gate.store(on, Ordering::SeqCst);
    }

    pub fn gated(&self) -> bool {
        self.gate.load(Ordering::SeqCst)
    }

    /// The queued messages were delivered (native engine).
    pub fn clear(&self) {
        self.wanted.store(false, Ordering::SeqCst);
        self.hard.store(false, Ordering::SeqCst);
        self.keeps_session.store(false, Ordering::SeqCst);
        self.ends_session.store(false, Ordering::SeqCst);
    }

    fn wake_with(&self, tx: Option<Sender<TurnSignal>>) {
        let done = tx.is_none();
        *self
            .wake
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = tx;
        if done {
            for check in self.take_checks() {
                check(false);
            }
        }
    }
}

mod history;
mod receipt;
mod reuse;
pub use history::adopt_orphan;
pub(crate) use history::{
    Adoption, Replay, adopt_with_reports, busy_tool, finish_orphan, observe_profile,
    pending_admission,
};
use history::{Pending, append_folded};
use receipt::{acpmux_forced_end, carried};

/// Everything a turn needs, decided by the brain.
#[derive(Clone, Debug, Default)]
pub struct TurnStart {
    /// The reply's idempotency key: `turn:optchat:<first new message id>`.
    pub key: String,
    /// The acpmux promptId (acpmux runs one id once).
    pub prompt_id: String,
    pub session: SessionSpec,
    /// The view pieces, then the new messages (prompt::turn_blocks), or the
    /// cached layout's blocks (prompt::cached_layout).
    pub blocks: Vec<Value>,
    /// The cached layout (Claude harnesses): the text the session's preset
    /// (`session.preset`) gets as its system prompt before the session
    /// starts. None: the session starts with what its preset holds.
    pub system_prompt: Option<String>,
    /// Longest a turn may run; past it the session is removed and the turn
    /// fails, so a turn that hangs in the harness cannot block every later
    /// message. None: no limit.
    pub limit: Option<Duration>,
    /// A turn with no harness event for this long ends ([`idle_error`]),
    /// unless a tool call runs (a long tool sends nothing until it ends).
    pub idle_limit: Option<Duration>,
    /// The session the last turn kept, to prompt again with only this turn's
    /// new messages (`Settings::keep_turn_session`). Taken once: a retry of
    /// this turn starts a fresh session with `blocks`.
    pub reuse: Option<Reuse>,
    /// Keep this turn's session when it ends well ([`TurnOutcome::kept`]).
    pub keep: bool,
    /// The previous session, released after this turn submits its prompt.
    pub retire: Option<Retiring>,
    /// A wake run's cost limit (check_in.rs): the turn is stopped when its
    /// estimated cost reaches it. None: no limit.
    pub budget: Option<Budget>,
    /// The permission mode an owner's Claude turn runs in
    /// (`engine::permission_mode`, cmux#37392; Manual runs under `ask`);
    /// None (a turn that carries another person's text): the session's own.
    pub permission_mode: Option<String>,
    /// Shared endpoint health, so a refused primary start contributes to the
    /// gateway-wide threshold rather than only this turn's retry loop.
    pub gateway: Option<std::sync::Arc<crate::gateway::GatewayHealth>>,
    /// A gateway outage may run this turn on the direct Messages API engine.
    pub engine_override: Option<crate::brain::Engine>,
}

/// A turn's cost limit and the rates that price its tokens as they come.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Budget {
    pub limit_usd: f64,
    /// Dollars per weighted token, by model (`usage::rates`); `fallback`
    /// for a model with no measured rate.
    pub rates: std::collections::BTreeMap<String, f64>,
    pub fallback: f64,
}

impl Budget {
    /// The estimated cost of `requests` (each request's last usage).
    pub fn spent(&self, requests: &[crate::fold::Request]) -> f64 {
        requests
            .iter()
            .map(|r| {
                let rate = r
                    .model
                    .as_deref()
                    .and_then(|m| self.rates.get(m))
                    .copied()
                    .unwrap_or(self.fallback);
                crate::usage::weighted_tokens(&r.usage) * rate
            })
            .sum()
    }
}

/// A turn session kept after its turn (`Settings::keep_turn_session`): the
/// next turn may prompt it again instead of starting a Claude Code process.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Kept {
    /// The acpmux session id.
    pub session: String,
    /// The last event seq the kept turn folded: the next turn folds after it.
    pub after: u64,
    /// The session's context at the turn's end: its last request's prompt
    /// and output tokens (None: not reported).
    pub context: Option<u64>,
    /// Claude Code's running cost of the session at the turn's end
    /// (`total_cost_usd`, the process's total): the next turn in the session
    /// counts only its rise (`own_cost`). In micro-dollars (`Kept` is `Eq`).
    pub cost_total: Option<u64>,
}

/// A turn's own cost from its session's running total `total` and the total
/// `base` the session had when the turn started (a kept session): the rise,
/// or the whole total when it went down (a new process). Before 2026-11-20 a
/// reused turn reported the session's running total as its own, so a kept
/// session's turns counted every earlier turn again (bench burst5: $0.50 a
/// probe before kept sessions, $1.83 after; the audit, ledger, analytics and
/// engine bar read the same value).
pub fn own_cost(total: Option<f64>, base: Option<u64>) -> Option<f64> {
    let base = base.map(|b| b as f64 / 1e6);
    match (total, base) {
        (Some(t), Some(b)) if t + 1e-9 >= b => Some((t - b).max(0.0)),
        (t, _) => t,
    }
}

/// `usd` in micro-dollars, for [`Kept::cost_total`].
fn micros(usd: f64) -> u64 {
    (usd.max(0.0) * 1e6).round() as u64
}

/// A kept session and the blocks that prompt it again: this turn's new
/// messages only (the session's history holds the rest), with no cache
/// marks (Claude Code places its own).
#[derive(Clone, Debug)]
pub struct Reuse {
    pub kept: Kept,
    pub blocks: Vec<Value>,
    conversation: Option<String>,
    reports: Sender<crate::brain::Input>,
    /// Set once a run took the reuse: a retry of the turn (which clones its
    /// start) runs fresh.
    spent: std::sync::Arc<AtomicBool>,
}

impl Reuse {
    pub(crate) fn new(
        kept: Kept,
        blocks: Vec<Value>,
        conversation: Option<String>,
        reports: Sender<crate::brain::Input>,
    ) -> Reuse {
        Reuse {
            kept,
            blocks,
            conversation,
            reports,
            spent: Default::default(),
        }
    }

    /// The reuse, the first time it is asked for.
    fn take(&self) -> Option<&Reuse> {
        (!self.spent.swap(true, Ordering::SeqCst)).then_some(self)
    }
}

impl PartialEq for Reuse {
    fn eq(&self, other: &Reuse) -> bool {
        self.kept == other.kept
            && self.blocks == other.blocks
            && self.conversation == other.conversation
    }
}

/// One retirement across all retries of a new prompt. A kept session
/// with a cursor has a durable report reader waiting for this first
/// conditional close. The daemon may still own work invisible to Chief.
#[derive(Clone, Debug)]
pub struct Retiring {
    pub(crate) session: String,
    drain: Option<Sender<crate::brain::Input>>,
    spent: std::sync::Arc<AtomicBool>,
}

impl Retiring {
    pub(crate) fn new(session: String, drain: Option<Sender<crate::brain::Input>>) -> Self {
        Self {
            session,
            drain,
            spent: Default::default(),
        }
    }

    pub(crate) fn finish(&self, agents: &dyn AgentPort) {
        if self.spent.swap(true, Ordering::SeqCst) {
            return;
        }
        if let Some(tx) = &self.drain {
            let _ = tx.send(crate::brain::Input::ReleaseRetired {
                session: self.session.clone(),
            });
        } else {
            // Old state without a saved kept turn has no report cursor.
            let _ = agents.end_session(&self.session);
        }
    }
}

/// The kept session a turn ends (`TurnStart::retire`): at `end`, after the
/// turn's prompt went out, or when the turn returns before that.
struct Retire<'a> {
    agents: &'a dyn AgentPort,
    session: Option<&'a Retiring>,
}

impl Retire<'_> {
    fn end(&mut self) {
        if let Some(old) = self.session.take() {
            old.finish(self.agents);
        }
    }
}

impl Drop for Retire<'_> {
    fn drop(&mut self) {
        self.end();
    }
}

/// A turn session that kept running after its acpmux connection was lost:
/// its later events are folded into the log, and it is removed, once acpmux
/// is back (section 7: everything the agent does is logged).
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Orphan {
    pub session: String,
    /// The last event seq already folded.
    pub after: u64,
    /// A confirmed Stop takes precedence over adopting a busy session.
    #[serde(default)]
    pub owner_stopped: bool,
}

/// What a turn used, for the trace's `turn.end`.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct TurnStats {
    /// The turn's first model request (reads what another turn cached).
    pub first: Option<Usage>,
    /// The turn's total (Claude Code) or its last request (codex-acp).
    pub totals: Option<(Usage, &'static str)>,
    /// What the harness says the turn cost (Claude Code's `cost_usd`).
    pub cost: Option<f64>,
    pub requests: usize,
    pub tools: usize,
    pub tool_errors: usize,
    /// From the turn's start (the settled view) to its prompt going out:
    /// the harness session's start, ms.
    pub start_ms: Option<u64>,
    /// The first request's time to first token (`fold::Request::ttft_ms`).
    pub ttft_ms: Option<u64>,
    /// The first request's time to its `message_start`
    /// (`fold::Request::headers_ms`): the model route's share of `ttft_ms`.
    pub headers_ms: Option<u64>,
    /// The model that answered the turn's last request, as the harness
    /// reported it (Claude Code's `message.model`): what actually ran, which
    /// can differ from the engine asked for (a harness default the catalog
    /// guesses, an account's own default, a plan's fallback). None when the
    /// harness did not say.
    pub served_model: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct TurnOutcome {
    /// The turn's final assistant text.
    pub reply: Option<String>,
    pub error: Option<String>,
    pub orphan: Option<Orphan>,
    /// The turn ended with stop reason `cancelled` (stopped for a newer message).
    pub cancelled: bool,
    pub stats: TurnStats,
    /// The harness the turn ran on (harness_gate); None before admission.
    /// Boxed: the outcome travels in `Input::TurnEnded`.
    pub harness: Option<Box<Admitted>>,
    /// The gate refused the harness (`error` says why): nothing ran on it,
    /// or acpmux moved the session onto a refused profile.
    pub refused: bool,
    /// The turn's last draft (`done`), published after its reply is posted.
    pub done_draft: Option<crate::draft::Draft>,
    /// The session this turn left running for the next turn (`TurnStart::keep`
    /// and a clean end); None: the session was ended.
    pub kept: Option<Kept>,
    /// A follower owns this session even when the foreground cannot reuse it.
    pub drain_only: bool,
    /// A Claude background bracket was read alongside the foreground result.
    /// It needs no moved process or exit notification to complete.
    pub ordinary_report: bool,
    /// The foreground's last page also contained a background bracket
    /// or an unanswered permission. The follower needs to read it now.
    pub follow_after: Option<u64>,
    /// The host stopped the turn at its cost limit: the estimated dollars.
    pub budget_stopped: Option<f64>,
    /// The turn failed before its prompt reached a harness (its session did
    /// not start, or its system prompt was not set): nothing ran, so running it again repeats nothing. Set only where that
    /// holds; any other failure keeps false and is never rerun for it.
    pub unstarted: bool,
    /// A tool ran across a history gap. Even a confirmed failure (for
    /// example, the model hitting a limit) cannot safely replay the prompt.
    pub no_replay: bool,
}

/// The error of a turn whose acpmux connection was lost while it ran.
pub const CONNECTION_LOST: &str = "the acpmux connection was lost during the turn";

/// The waits before each new try of a turn's `session/new` that failed for
/// a passing reason: about 7 s in all, inside the turn's limit.
const NEW_SESSION_BACKOFF: [Duration; 3] = [
    Duration::from_millis(500),
    Duration::from_secs(2),
    Duration::from_secs(4),
];

/// Errors of a turn's `session/new` that a new try can cure: the harness
/// process closed as it started (`sr2 claude` exits while the sr2 gateway
/// answers 502 or refuses), the agent host missed its hello, the acpmux link
/// was between daemons (an update relaunch hands the daemon off), or the
/// upstream answered a passing error. A setup error (a refused env key, a
/// login) fails at once.
const TRANSIENT_SESSION_FAILURES: [&str; 13] = [
    "agent process closed",
    "agent host did not answer hello",
    "agent host exited before it was ready",
    "connection closed",
    "not connected",
    "is shutting down",
    "Connection refused",
    "ECONNREFUSED",
    "ECONNRESET",
    "502",
    "503",
    "504",
    "the CLI exited",
];

/// How long a turn's session starts before the app says the machine is busy, and how often that
/// count moves after.
const START_NOTICE_AFTER: Duration = Duration::from_secs(30);
const START_NOTICE_EVERY: u64 = 10;

/// Whether an `unstarted` turn's error is a start that ran out of time or
/// broke off, not one refused for a reason the person must fix (a refused env
/// key, a missing preset, a sign-in): acpmux's `deadline_exceeded` errors
/// ("<wait> did not finish within <t>", retryable by its own data), Chief's
/// own waits on them, and a harness that closed as it started for no reason
/// or a passing one (`subagents::is_transient_start_failure`: never one that
/// is not signed in). Such a turn is rerun and its error never posted
/// (`brain/turns.rs` `cut_kind`).
pub fn is_start_stall(error: &str) -> bool {
    crate::host::start_stall(error) || crate::subagents::is_transient_start_failure(error)
}

/// Whether a turn's start error is acpmux's for a harness that did no work for
/// its whole wait (`hub/lifecycle.rs` `start_hung`): a Chief start waits on its
/// harness (`waitStart`), so this, not a deadline, is how a start that stays
/// stuck ends (#36028). acpmux ended that harness; a fresh one may start. Such a
/// turn is rerun by the reply ledger alone, never cut: each try took minutes.
pub fn is_hung_start(error: &str) -> bool {
    error_head(error).contains("its agent did no work for")
}

/// An error's words before acpmux's process detail ("; its agent process
/// (pid 15023) ... ran 502 s ..."), whose numbers read as HTTP statuses.
pub fn error_head(error: &str) -> &str {
    error.split("; its agent process").next().unwrap_or(error)
}

/// Terminal diagnostics can include an entire event or the process log.
/// Only project known causes and a numeric wait into a Home reply.
pub(crate) fn recovery_notice(error: &str) -> String {
    let error = error_head(error).trim();
    let lower = error.to_ascii_lowercase();
    if error.starts_with(crate::acpmux::UNCONFIRMED) {
        return crate::acpmux::UNCONFIRMED.to_owned();
    }
    let reason = match error {
        "Pi retried the request but returned no answer."
        | "Pi finished without an answer after using a tool." => error.to_owned(),
        "the turn stopped early (max_tokens)" => "The model reached its output limit.".to_owned(),
        "the turn stopped early (max_turn_requests)" => {
            "The model reached its request limit.".to_owned()
        }
        "the turn stopped early (refusal)" => "The model declined the request.".to_owned(),
        _ if lower.contains("quota exhausted") => {
            let wait = lower
                .split_once("quota exhausted, reset in ")
                .and_then(|(_, wait)| {
                    let mut words = wait.split_whitespace();
                    let n: u32 = words.next()?.parse().ok()?;
                    let unit = words.next()?.trim_end_matches(['.', ',']);
                    matches!(
                        unit,
                        "minute" | "minutes" | "hour" | "hours" | "second" | "seconds"
                    )
                    .then(|| format!(", reset in {n} {unit}"))
                })
                .unwrap_or_default();
            format!("The provider reported quota exhausted{wait}.")
        }
        _ if lower.contains("rate limit") || lower.contains("http 429") => {
            "The provider reached its rate limit.".to_owned()
        }
        _ => "The model stopped before it could finish the reply.".to_owned(),
    };
    format!("{reason} Check any work already done before retrying.")
}

/// Whether a turn's `session/new` error is worth a new try.
pub fn is_transient_session_failure(error: &str) -> bool {
    let error = error_head(error);
    TRANSIENT_SESSION_FAILURES.iter().any(|t| error.contains(t))
}

/// `session/new`, tried again after each [`NEW_SESSION_BACKOFF`] wait while
/// it fails for a passing reason. A stop request, the turn's deadline or a
/// setup error ends the tries with the last error.
fn new_session_with_retry(
    agents: &dyn AgentPort,
    spec: &SessionSpec,
    gateway: Option<&crate::gateway::GatewayHealth>,
    interrupt: &Interrupt,
    deadline: Option<Instant>,
    keep_waiting: &mut dyn FnMut(Duration) -> bool,
    note: &dyn Fn(&str, Duration),
) -> Result<String, String> {
    let mut waits = NEW_SESSION_BACKOFF.iter();
    loop {
        let error = match agents.new_session_watching(spec, keep_waiting) {
            Ok(id) => return Ok(id),
            Err(e) => e,
        };
        let Some(&wait) = waits.next() else {
            return Err(error);
        };
        if !is_transient_session_failure(&error)
            || interrupt.is_set()
            || deadline.is_some_and(|d| Instant::now() + wait >= d)
        {
            return Err(error);
        }
        let wait = gateway.map_or(wait, |gateway| {
            gateway.record_refusal(&spec.name, &error);
            gateway.retry_wait().max(wait)
        });
        note(&error, wait);
        // A bounded wait that a stop request ends early (never a poll).
        if interrupt.wait(wait) {
            return Err(error);
        }
        // A start that failed halfway can leave its name taken.
        if let Ok(Some(old)) = agents.find(&spec.name) {
            let _ = agents.end_session(&old);
        }
    }
}

/// A turn the harness gate refused: traced, and posted as its error.
fn refused(trace: &Trace, start: &TurnStart, reason: &str) -> TurnOutcome {
    crate::harness_gate::trace_refusal(trace, "turn", &start.session.harness, reason);
    TurnOutcome {
        error: Some(crate::harness_gate::refusal(reason)),
        refused: true,
        ..TurnOutcome::default()
    }
}

/// Runs the turn to its end; never panics on a port failure (it becomes the
/// outcome's error, and the brain posts it). `progress` hears the session id
/// once it exists and the fold position after each fetch that moved it.
pub fn run(
    agents: &dyn AgentPort,
    chat: &OptChat,
    start: &TurnStart,
    interrupt: &Interrupt,
    log: &dyn Fn(&str),
    progress: &dyn Fn(&str, u64),
    trace: &Trace,
) -> TurnOutcome {
    run_with_drafts(
        agents,
        chat,
        start,
        interrupt,
        log,
        progress,
        trace,
        &|_| {},
        &|_| {},
        &|_| {},
    )
}

/// `run`, publishing drafts of the reply as it streams (`draft.rs`), the turn's run record as it
/// changes (`run.rs`), and how long a slow session start has taken (`starting`; None once it ended).
#[allow(clippy::too_many_arguments)]
pub fn run_with_drafts(
    agents: &dyn AgentPort,
    chat: &OptChat,
    start: &TurnStart,
    interrupt: &Interrupt,
    log: &dyn Fn(&str),
    progress: &dyn Fn(&str, u64),
    trace: &Trace,
    draft: &dyn Fn(crate::draft::Draft),
    run: &dyn Fn(crate::run::RunUpdate),
    starting: &dyn Fn(Option<u64>),
) -> TurnOutcome {
    // Release the old session after submitting the prompt so its
    // shutdown never delays a new turn. Cover preflight failures too.
    let mut retire = Retire {
        agents,
        session: start.retire.as_ref(),
    };
    let scope = serde_json::json!({"turn": start.key});
    let began = Instant::now();
    // The limit covers the session's start too: a harness that never
    // initializes must not hold the turn (and every later message) forever.
    let deadline = start.limit.map(|limit| Instant::now() + limit);
    let candidate = start.reuse.as_ref().and_then(Reuse::take);
    // Claude only through acpmux's own Claude Code adapter: the profile is
    // found by kind and command, never by the name alone.
    let (admitted, catalog) =
        match crate::harness_gate::admit_and_catalog(agents, &start.session.harness) {
            Ok(admitted) => admitted,
            Err(reason) => {
                log(&format!("turn {}: {reason}", start.key));
                if let Some(r) = candidate {
                    r.hand_off(r.kept.after, None);
                }
                return refused(trace, start, &reason);
            }
        };
    let spec = SessionSpec {
        harness: admitted.profile.clone(),
        ..start.session.clone()
    };
    // The kept session, while acpmux still has it and nothing waits in it.
    let ready = candidate.and_then(|r| {
        r.before_prompt(agents, chat, &start.key, log)
            .map(|after| (r, after))
    });
    let reused = ready.map(|(r, _)| r);
    let after = ready.map_or(0, |(_, after)| after);
    let session = match reused {
        Some(r) => r.kept.session.clone(),
        None => {
            // A session of this name is left from a host that stopped mid-turn.
            if let Ok(Some(old)) = agents.find(&start.session.name) {
                let _ = agents.end_session(&old);
            }
            // The cached layout: the stable prefix (system text and view head) is
            // the preset's system prompt, which acpmux writes into its own preset
            // directory and checks by sha256 when the session starts.
            if let Some(text) = &start.system_prompt {
                let set = match &start.session.preset {
                    Some(preset) => agents.set_system_prompt(preset, text),
                    None => Err("the cached layout needs the turn preset".to_owned()),
                };
                if let Err(e) = set {
                    return TurnOutcome {
                        error: Some(format!("setting the turn's system prompt: {e}")),
                        unstarted: true,
                        ..TurnOutcome::default()
                    };
                }
            }
            // acpmux keeps the start going while its harness works: the wait has no wall clock of
            // its own. It says how long it has taken, and ends on a stop or the turn's limit.
            let past_limit = || deadline.is_some_and(|d| Instant::now() >= d);
            let mut stopped = false;
            let mut said = 0;
            let mut keep_waiting = |waited: Duration| {
                let tens = waited.as_secs() / START_NOTICE_EVERY;
                if waited >= START_NOTICE_AFTER && tens != said {
                    said = tens;
                    starting(Some(tens * START_NOTICE_EVERY));
                }
                stopped = interrupt.is_set() || past_limit();
                !stopped
            };
            let created = new_session_with_retry(
                agents,
                &spec,
                start.gateway.as_deref(),
                interrupt,
                deadline,
                &mut keep_waiting,
                &|e, wait| {
                    log(&format!(
                        "turn {}: {e}; the session starts again in {} ms",
                        start.key,
                        wait.as_millis()
                    ))
                },
            );
            starting(None);
            match created {
                Ok(id) => id,
                Err(e) => {
                    // Its start still runs under the name: ending the session ends it.
                    if stopped && let Ok(Some(old)) = agents.find(&start.session.name) {
                        let _ = agents.end_session(&old);
                    }
                    let cancelled = stopped && interrupt.is_set();
                    let error = match (stopped, cancelled) {
                        (_, true) => None,
                        (true, false) => {
                            Some("the session did not start within the turn's limit".to_owned())
                        }
                        (false, false) => Some(e),
                    };
                    return TurnOutcome {
                        error,
                        cancelled,
                        harness: Some(Box::new(admitted)),
                        unstarted: true,
                        ..TurnOutcome::default()
                    };
                }
            }
        }
    };
    if spec.harness.starts_with("claude")
        && start
            .gateway
            .as_ref()
            .is_some_and(|gateway| matches!(gateway.route(), crate::gateway::GatewayRoute::Primary))
        && let Some(gateway) = &start.gateway
    {
        gateway.mark_healthy();
    }
    // Admission can fail after this session acquired work. Only an
    // unshared, freshly-created session belongs to this attempt alone.
    let abandon_unstarted = || {
        if let Some(r) = reused {
            r.hand_off(after, None);
        } else {
            let _ = agents.end_session(&session);
        }
    };
    let hand_off_queued = |fold: &TurnFold| {
        if let Some(reader) = reused {
            // The follower already reads the tail. Let its durable
            // cursor finish discovery, even across an outage at Stop.
            let known = (
                fold.earlier_through,
                fold.earlier_tools.clone(),
                start.prompt_id.clone(),
            );
            reader.transfer(after, None, Some(known));
        } else {
            abandon_unstarted();
        }
    };
    let mut fold = TurnFold::after(after);
    // acpmux resolves a name that is also a family through its preference
    // list: the session's own harness is what answers.
    let admitted = match crate::harness_gate::session_harness(agents, &session, &admitted) {
        Ok(actual) => actual,
        Err(reason) => {
            log(&format!("turn {}: {reason}", start.key));
            abandon_unstarted();
            return refused(trace, start, &reason);
        }
    };
    fold.set_profiles(&catalog, &admitted.argv0);
    drop(catalog);
    // A Manual turn on a Claude harness runs under `ask` (brain/turns.rs, from
    // the brain's guess of the family): under any other policy acpmux would
    // allow every ask, so a session that turned out Claude is refused.
    if admitted.family == crate::acpmux::Family::Claude
        && start.permission_mode.as_deref() == Some("default")
        && start.session.policy != crate::approval::ASK
    {
        let reason = format!(
            "the turn's permission mode is Manual, but its session runs under {}",
            start.session.policy
        );
        log(&format!("turn {}: {reason}", start.key));
        abandon_unstarted();
        return refused(trace, start, &reason);
    }
    // codex under approve-all: no workspace-write sandbox, so the turn's
    // cmux calls reach the app and daemon sockets (E6). A Claude turn under
    // approve-all: the Chief's permission mode (cmux#37392), set on a kept
    // session too, so a change applies from the next turn. Before the prompt.
    if let Some(mode) = crate::acpmux::chief_turn_mode(
        admitted.family,
        &start.session.policy,
        start.permission_mode.as_deref(),
    ) && let Err(e) = agents.set_mode(&session, mode)
    {
        // A narrower mode the person or the Chief chose (Auto, Manual) that did
        // not apply: the session may run wider (a kept bypass session, or
        // Claude Code's own Auto under Manual), so the turn never runs in it.
        if admitted.family == crate::acpmux::Family::Claude && mode != "bypassPermissions" {
            let reason = format!("the turn's permission mode {mode} did not apply: {e}");
            log(&format!("turn {}: {reason}", start.key));
            abandon_unstarted();
            return refused(trace, start, &reason);
        }
        log(&format!(
            "turn {}: {e}; it runs in the session's current mode",
            start.key
        ));
    }
    let drafter = std::cell::RefCell::new(crate::draft::Drafter::new(
        &start.key,
        Some(admitted.profile.clone()),
    ));
    // Steps in appends the owner takes, then the summary on its own: a refused step append
    // never loses the run's start or end.
    let send_run = |summary: serde_json::Map<String, Value>,
                    steps: Vec<Value>,
                    images: Vec<crate::run::RunImage>| {
        let mut images = Some(images);
        for chunk in crate::run::chunks(steps) {
            run(crate::run::RunUpdate {
                turn: start.key.clone(),
                run: serde_json::Map::new(),
                steps: chunk,
                images: images.take().unwrap_or_default(),
                live: Vec::new(),
            });
        }
        if !summary.is_empty() {
            run(crate::run::RunUpdate {
                turn: start.key.clone(),
                run: summary,
                steps: Vec::new(),
                images: Vec::new(),
                live: Vec::new(),
            });
        }
    };
    let publish = |fold: &mut TurnFold| {
        let (closed, open) = fold.take_segments();
        for d in drafter.borrow_mut().update(closed, open, Instant::now()) {
            draft(d);
        }
        // The live frames first: a step's last delta before its row.
        let live = fold.take_run_live();
        if !live.is_empty() {
            run(crate::run::RunUpdate {
                turn: start.key.clone(),
                run: serde_json::Map::new(),
                steps: Vec::new(),
                images: Vec::new(),
                live,
            });
        }
        let steps = fold.take_run_steps(Instant::now(), false);
        if !steps.is_empty() {
            let images = fold.take_run_images();
            send_run(serde_json::Map::new(), steps, images);
        }
    };
    // The session is on record before it can act: a host that stops from
    // here on folds what it did at the next start, even if the brain never
    // saved the id (it hears of it through `progress`, later).
    let adapter = vec![
        fold.profile_write(&session),
        (crate::state::pi_failed_key(&session), None),
    ];
    if append_folded(chat, &session, &[], after, adapter, log).is_err() {
        abandon_unstarted();
        return TurnOutcome {
            error: Some("I couldn’t save the request to memory, so I didn’t start it.".into()),
            ..TurnOutcome::default()
        };
    }
    *interrupt
        .recorded_session
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(session.clone());
    // The run is on the conversation before the harness acts.
    send_run(
        crate::run::started(
            &session,
            &admitted.profile,
            spec.model.as_deref(),
            crate::run::epoch_ms(),
        ),
        Vec::new(),
        Vec::new(),
    );
    let durable = std::cell::Cell::new(after);
    let failed_write = std::cell::Cell::new(false);
    let commit = |entries: &[Entry], seq: u64, pending| {
        if failed_write.get() || append_folded(chat, &session, entries, seq, pending, log).is_err()
        {
            failed_write.set(true);
            return false;
        }
        durable.set(seq);
        true
    };
    let finish = |fold: &mut TurnFold, error, recoverable: bool| {
        if recoverable && let Some(text) = fold.open_draft() {
            // A lost tail is not a message boundary. Leave the reply
            // cursor intact and stage a fallback for a vanished session.
            commit(&[], fold.seq(), vec![history::stage_draft(&session, text)]);
            fold.defer_reply(error);
            return;
        }
        let before = Pending::of(fold);
        let entries = fold.finish(error);
        commit(&entries, fold.seq(), before.changes(&session, fold));
    };
    progress(&session, after);
    let (tx, rx) = channel();
    interrupt.wake_with(Some(tx.clone()));
    let blocks = reused.map_or_else(|| start.blocks.clone(), |r| r.blocks.clone());
    let started = agents.start_turn_prompt(&session, blocks, &start.prompt_id, tx);
    // Before the old session's end, which overlaps the model's first byte.
    let start_ms = Some(began.elapsed().as_millis() as u64);
    retire.end();
    if let Err(e) = started {
        interrupt.wake_with(None);
        abandon_unstarted();
        if reused.is_some() {
            // The kept session refused the prompt: a fresh one takes the turn.
            log(&format!(
                "turn {}: the kept session {session} refused the prompt ({e}); starting a new one",
                start.key
            ));
            // The kept session refused the prompt, so nothing ran on it: the
            // fresh start's outcome stands as it is.
            return run_with_drafts(
                agents, chat, start, interrupt, log, progress, trace, draft, run, starting,
            );
        }
        // Keep the conversation from showing an active run after a
        // failed start. The prompt might already have gone out.
        send_run(
            crate::run::ended(Some(&e), false, None, None, None),
            Vec::new(),
            Vec::new(),
        );
        return TurnOutcome {
            error: Some(e),
            ..TurnOutcome::default()
        };
    }
    let over_budget: std::cell::Cell<Option<f64>> = std::cell::Cell::new(None);
    let last_event = std::cell::Cell::new(Instant::now());
    let missing_page = std::cell::Cell::new(None::<Instant>);
    // Give live notifications first refusal (notably memory tools).
    // A single bounded reread covers any notification lost on this link.
    let ask_due = std::cell::Cell::new(None::<(Instant, u64)>);
    let reviewed_through = std::cell::Cell::new(0u64);
    // An unread page is neither proof that a tool is busy nor proof
    // that cancelling it is safe. Give one outage its own deadline,
    // independent of notifications or the optional wall-clock limit.
    let recover_by = std::cell::Cell::new(None::<Instant>);
    let recovery = start
        .idle_limit
        .unwrap_or(crate::acpmux_daemon::ACTIVE_LINK_WAIT)
        .clamp(ANSWER_WAIT, crate::acpmux_daemon::ACTIVE_LINK_WAIT);
    let history_gap = std::cell::Cell::new(false);
    // Yield regularly to queued receipts and corrections, even if
    // the socket stays open and one history response never arrives.
    const LIVE_READ: Duration = Duration::from_secs(2);
    let delivered = std::cell::Cell::new(false);
    // The ready snapshot predates admission, and a queued prompt can
    // wait behind another agent. Only our journal start owns the reply.
    let awaiting = std::cell::RefCell::new(reused.map(|r| reuse::Admission::new(r, after)));
    let admitted_at = std::cell::Cell::new(None::<u64>);
    let replaced = std::cell::Cell::new(false);
    let steer_prefix = format!("optchat-steer:{}:", start.key);
    let hard_cancel = || {
        if awaiting.borrow().is_some() {
            // The next read may contain our start. Never cancel the
            // older task merely because a prompt receipt arrived.
            return Ok(());
        }
        let stop = if reused.is_some() {
            let active = interrupt.admitted_prompt();
            agents.stop_admitted(&session, active.as_deref().unwrap_or(&start.prompt_id))
        } else {
            agents.cancel(&session)
        };
        stop.map(|()| delivered.set(true))
    };
    let fetch_before = |fold: &mut TurnFold, by: Instant| -> Result<(), String> {
        let was_hard = interrupt.is_hard();
        let keep_reading = || was_hard || !interrupt.is_hard();
        let until = Some(if was_hard {
            by.min(Instant::now() + LIVE_READ)
        } else {
            by
        });
        // Publish and commit each page before requesting another. If the
        // next request fails, the next fetch resumes after the last commit.
        let reviews = || {
            interrupt
                .review_asks
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
        };
        // A review requested during this read belongs to the next one.
        let review = reviews().clone();
        let checks = interrupt.take_checks();
        let live = interrupt.review_live.swap(false, Ordering::SeqCst);
        let read =
            agents.visit_event_pages(&session, fold.seq(), until, &keep_reading, &mut |page| {
                let before = fold.seq();
                let pending = Pending::of(fold);
                let mut entries = Vec::new();
                for event in page {
                    // A timer or a safety read can be the only way we learn
                    // about new work. A replay or a steer echo is not progress.
                    if event.valid && event.dir == "in" && event.seq > fold.seq() {
                        last_event.set(Instant::now());
                    }
                    if reuse::before_start(
                        &mut awaiting.borrow_mut(),
                        &start.prompt_id,
                        fold,
                        &event,
                        &mut entries,
                    ) {
                        continue;
                    }
                    if reused.is_some() && event.valid && event.seq > fold.seq() {
                        // The foreground reader can outlive this prompt.
                        // Only a carry from our turn shares its receipt.
                        fold.scope.observe(&event);
                        if admitted_at.get().is_none() {
                            admitted_at.set(fold.scope.root);
                        }
                        if fold.scope.root != admitted_at.get() {
                            replaced.set(true);
                            fold.end_carry_wait();
                            interrupt
                                .admitted_prompt
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .take();
                            break;
                        }
                        if event.dir == "mux" && event.kind == "turn_started" {
                            let target = fold.scope.prompt.as_ref().filter(|p| {
                                *p == &start.prompt_id
                                    || p.strip_prefix(&steer_prefix)
                                        .is_some_and(|id| id.parse::<u64>().is_ok())
                            });
                            *interrupt
                                .admitted_prompt
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner) =
                                target.cloned();
                            if target.is_none() {
                                replaced.set(true);
                                break;
                            }
                        }
                        if fold.outside_foreground(&event) {
                            fold.skip_foreign_ask(event.seq);
                            continue;
                        }
                    }
                    entries.extend(fold.apply(&event));
                }
                // A tool can begin on the very next page. Tell the steer timer
                // about starts at once, but clear the flag only after a full read.
                if fold.tool_running() {
                    interrupt.set_tool_running(true);
                }
                crate::trace::tools(trace, &scope, fold.take_tool_traces());
                if fold.seq() != before {
                    // The entries and the position they reach, in one transaction.
                    // Store offsets only on changes. The chunks themselves
                    // are already durable in acpmux.
                    if commit(&entries, fold.seq(), pending.changes(&session, fold)) {
                        optchat_host::fault("turn:after-fold");
                        if awaiting.borrow().is_none() {
                            progress(&session, fold.seq());
                        }
                    }
                    publish(fold);
                    // A wake run past its cost limit stops now (check_in.rs).
                    if let Some(budget) = &start.budget
                        && over_budget.get().is_none()
                        && !interrupt.budget_lifted()
                    {
                        let spent = budget.spent(fold.requests());
                        if spent >= budget.limit_usd {
                            over_budget.set(Some(spent));
                            log(&format!(
                                "turn {}: about ${spent:.3} reached its ${:.2} limit; stopping it",
                                start.key, budget.limit_usd
                            ));
                            interrupt.request_hard();
                        }
                    }
                }
            });
        for check in checks {
            check(
                read.is_ok()
                    && !interrupt.is_hard()
                    && reused.is_some()
                    && awaiting.borrow().is_none()
                    && !replaced.get()
                    && admitted_at.get().is_some()
                    && admitted_at.get() == fold.scope.root
                    && !fold.scope.closed
                    && interrupt.admitted_prompt().is_some(),
            );
        }
        if live && read.is_err() {
            interrupt.review_live.store(true, Ordering::SeqCst);
        }
        if read.is_ok() {
            missing_page.set(None);
            recover_by.set(None);
            interrupt.set_tool_running(fold.tool_running());
            if let Some((review, reconnect)) = review {
                // A live request can be just ahead of another one's
                // notification. Keep that other request's grace period.
                if live && !reconnect {
                    review(&session, fold, fold.seq(), true);
                }
                let now = Instant::now();
                let through = if reconnect {
                    if let Some((current, armed)) = reviews().as_mut()
                        && std::sync::Arc::ptr_eq(current, &review)
                    {
                        *armed = false;
                    }
                    Some(fold.seq())
                } else {
                    ask_due
                        .get()
                        .filter(|(at, _)| *at <= now)
                        .map(|(_, through)| through)
                };
                if let Some(seq) = through {
                    review(&session, fold, seq, false);
                    reviewed_through.set(seq);
                    ask_due.set(None);
                }
                if let Some(seq) = fold
                    .latest_ask()
                    .filter(|seq| *seq > reviewed_through.get())
                {
                    if ask_due.get().is_none() {
                        ask_due.set(Some((now + Duration::from_secs(1), seq)));
                    }
                } else {
                    ask_due.set(None);
                }
            }
        } else {
            // Even the first page could hide work or an approval.
            // Only a complete read proves that it is safe to interrupt.
            history_gap.set(true);
            interrupt.set_tool_running(true);
            let now = Instant::now();
            if recover_by.get().is_none() {
                recover_by.set(Some(now + recovery));
            }
            missing_page.set(Some(now + CANCEL_RESEND));
        }
        read
    };
    let fetch = |fold: &mut TurnFold| {
        // A responsive but slow local daemon may never make the
        // first, short deadline. Allow the next read to catch up.
        let end = recover_by
            .get()
            .unwrap_or_else(|| Instant::now() + LIVE_READ);
        fetch_before(fold, deadline.map_or(end, |at| at.min(end)))
    };
    let mut last_fetch = Instant::now();
    let mut stream_due: Option<Instant> = None;
    // Most starts are pushed immediately. A lost notification must
    // not leave a tool or correction waiting for an entire response.
    // Limit routine probes. If a correction is pending, keep checking
    // until the prompt starts, including across a lost notification.
    let mut admission_checks = [
        Duration::from_millis(300),
        Duration::from_secs(1),
        Duration::from_secs(3),
    ]
    .into_iter()
    .peekable();
    let mut orphan = None;
    let mut totals = None;
    let mut cost = None;
    // The prompt's answer arrived (or never will: lost, past the limit).
    let mut answered = false;
    let mut last_cancel: Option<Instant> = None;
    // The prompt's answer was an error (even one after the fold ended on
    // `turn_end`): the session is not kept.
    let mut answer_failed = false;
    let mut unconfirmed = false;
    let mut timed_out = false;
    let mut acknowledged_cancel = false;
    let mut usage_limit = None;
    let mut recorded_failure = false;
    let mut handoff_until = None;
    let mut carry_by = None;
    // When the fold ended on `turn_end` with the prompt's answer still to
    // come: the answer says whether Claude Code runs on into a carried turn
    // (a message steered in after its last answer), which this turn folds.
    let mut ended_at: Option<Instant> = None;
    // acpmux ended the turn itself (Claude Code did not answer the cancel in
    // time, or acpmux restarted it): the old turn may still run and its late
    // events would fold into the next turn, so the session is never kept.
    let mut forced_end = false;
    // A safety check may deliver the last page just as a notification
    // can. Apply the same carry and settlement rules to both paths.
    let refresh = |fold: &mut TurnFold,
                   answered: bool,
                   ended_at: &mut Option<Instant>,
                   carry_by: &mut Option<Instant>| {
        let carries = fold.carries();
        let waiting_for_end = fold.carry_before_end();
        let fetched = fetch(fold);
        // turn_end and turn_result are separate journal writes. One
        // read can cross an entire prompt, so a visible end can belong
        // to a new prompt even if the previous read also saw an end.
        let new_prompt = fold.carries() > carries;
        if new_prompt {
            *ended_at = None;
        }
        if let Err(e) = &fetched {
            log(&format!("turn {}: {e}", start.key));
        }
        // A committed final turn_result wins over the state of a
        // different (background) job in the same session. An unread
        // tail still makes this session ineligible for reuse.
        if answered && fold.final_result() {
            return true;
        }
        if fetched.is_ok() && fold.settled(answered) {
            // After an active session outlived its receipt, a successful
            // but still empty read can end at the previous turn. Wait for
            // the new result or a positive idle observation. In particular,
            // don't send a soft cancel into a tool in the unpublished tail.
            if let Some(by) = *carry_by
                && !interrupt.is_hard()
                && Instant::now() < by
            {
                match receipt::active(agents, &session) {
                    Ok(false) => return true,
                    Ok(true) => *carry_by = Some(receipt::deadline()),
                    Err(_) => {}
                }
                *ended_at = None;
                interrupt.set_tool_running(true);
                missing_page.set(Some(Instant::now() + CANCEL_RESEND));
                return false;
            }
            return true;
        }
        // There is no separate prompt waiter for a carry. Each new
        // gap needs a finite deadline, including on the original link.
        if answered && fetched.is_err() {
            carry_by.get_or_insert_with(receipt::deadline);
        }
        if let Some(by) = *carry_by {
            *carry_by = if interrupt.is_hard() {
                Some(by.min(Instant::now() + LIVE_READ))
            } else if fold.carry_before_end() {
                // An empty page on a Running session is not a start.
                // Only journal progress may disarm the receipt deadline.
                Some(by)
            } else {
                // A newly observed start owns its own interval. The
                // status cache may still describe the previous prompt,
                // or fetching it may time out on this very read.
                let advanced = new_prompt || (waiting_for_end && fold.ended().is_some());
                let by = if advanced { receipt::deadline() } else { by };
                receipt::carry_deadline(agents, &session, fetched.is_ok(), by)
            };
        }
        if fold.ended().is_some() && fetched.is_ok() {
            ended_at.get_or_insert_with(Instant::now);
        } else {
            *ended_at = None;
        }
        false
    };
    let mut read_for_cancel = false;
    loop {
        // A newer human message: stop the model at once, but let a running
        // tool call finish (Claude Code's interrupt would abort it), and
        // send the stop again until the turn ends. Read the newest events
        // first: a tool may have started since the last fetch.
        let requested =
            interrupt.is_set() && (fold.ended().is_none() || missing_page.get().is_some());
        let due = last_cancel.is_none_or(|t| t.elapsed() >= CANCEL_RESEND);
        // A read begun after this request is the safety check. Doing
        // another immediately would discard a slow successful retry.
        let checked = std::mem::take(&mut read_for_cancel);
        if requested
            && due
            && !checked
            && missing_page.get().is_none_or(|at| Instant::now() >= at)
            && !interrupt.is_hard()
            && refresh(&mut fold, answered, &mut ended_at, &mut carry_by)
        {
            break;
        }
        if requested && due && awaiting.borrow().is_some() {
            // A session-wide cancel here belongs to a different prompt.
            // If dequeue raced us, establish ownership from its journal
            // before attempting the ordinary cancellation.
            if matches!(agents.remove_queued(&session, &start.prompt_id), Ok(true)) {
                interrupt.wake_with(None);
                hand_off_queued(&fold);
                send_run(
                    crate::run::ended(None, true, None, None, None),
                    Vec::new(),
                    Vec::new(),
                );
                return TurnOutcome {
                    cancelled: true,
                    error: crate::fold::stop_error("cancelled"),
                    ..TurnOutcome::default()
                };
            }
            if refresh(&mut fold, answered, &mut ended_at, &mut carry_by) {
                break;
            }
            if awaiting.borrow().is_some() {
                last_cancel = Some(Instant::now());
            }
        }
        let stopping = requested
            && (fold.ended().is_none() || missing_page.get().is_some())
            && (interrupt.is_hard() || (missing_page.get().is_none() && !fold.tool_running()));
        // A read can finish committing A's exit while B's start is
        // already in the queue. Process that notification before using
        // the snapshot as permission to cancel. Stop always wins.
        let mut queued = if stopping && due && !interrupt.is_hard() {
            // Streamed is only a subsequent assistant text chunk. It
            // cannot announce a new tool. A draft produced during every
            // read must not indefinitely postpone the requested cancel.
            loop {
                match rx.try_recv() {
                    Ok(TurnSignal::Streamed) => {
                        last_event.set(Instant::now());
                        stream_due.get_or_insert(last_fetch + crate::draft::STREAM_GAP);
                    }
                    next => break next.ok(),
                }
            }
        } else {
            None
        };
        if stopping && due && queued.is_none() && awaiting.borrow().is_none() {
            if last_cancel.is_none() {
                log(&format!(
                    "turn {}: a new message arrived; interrupting session {session}",
                    start.key
                ));
            }
            let attempt = if interrupt.is_hard() {
                hard_cancel().map(|()| true)
            } else {
                agents.cancel_text(
                    &session,
                    fold.seq(),
                    reused.is_none() && handoff_until.is_none(),
                )
            };
            match attempt {
                Err(e) => log(&format!("turn {}: interrupting: {e}", start.key)),
                Ok(false) => {
                    stream_due = Some(Instant::now() + crate::draft::STREAM_GAP);
                }
                Ok(true) => {}
            }
            last_cancel = Some(Instant::now());
        }
        let resend = last_cancel.filter(|_| stopping).map(|t| t + CANCEL_RESEND);
        // A turn that waits on a permission request is idle too: its
        // running tool is not at work, and nobody may ever answer.
        let idle_at = start
            .idle_limit
            .filter(|_| {
                // A permission decision may be on the missing page too.
                missing_page.get().is_none()
                    && (!fold.tool_running() || fold.awaits_permission())
                    && last_cancel.is_none()
                    && fold.ended().is_none()
            })
            .map(|limit| (last_event.get() + limit).max(handoff_until.unwrap_or(last_event.get())));
        if queued.is_none()
            && idle_at.is_some_and(|at| Instant::now() >= at)
            && deadline.is_none_or(|by| Instant::now() < by)
        {
            // A quiet link may have lost a tool-start notification.
            // Read before cancelling, including while waiting for an
            // approval on another call. Honor a queued receipt first.
            let previous = last_event.get();
            if refresh(&mut fold, answered, &mut ended_at, &mut carry_by) {
                break;
            }
            if last_event.get() != previous
                || missing_page.get().is_some()
                || fold.ended().is_some()
                || (fold.tool_running() && !fold.awaits_permission())
                || interrupt.is_hard()
            {
                continue;
            }
            queued = rx.try_recv().ok();
        }
        if queued.is_none()
            && idle_at.is_some_and(|at| Instant::now() >= at)
            && deadline.is_none_or(|by| Instant::now() < by)
        {
            let cancelled = if awaiting.borrow().is_some() {
                agents.remove_queued(&session, &start.prompt_id)
            } else {
                agents.cancel_text(
                    &session,
                    fold.seq(),
                    reused.is_none() && handoff_until.is_none(),
                )
            };
            if matches!(cancelled, Ok(false)) {
                // Another tool or an approval can win after the final
                // read. Keep the receiver, re-read, and give it a full
                // idle interval. Never retry a prompt on this refusal.
                last_event.set(Instant::now());
                if refresh(&mut fold, answered, &mut ended_at, &mut carry_by) {
                    break;
                }
                continue;
            }
            timed_out = true;
            let fetched = fetch(&mut fold);
            // An idle retry gets a fresh prompt id. Never issue it after
            // a handoff, or if cancellation or the final read was lost.
            unconfirmed = handoff_until.is_some()
                || cancelled.is_err()
                || fetched.is_err()
                || (history_gap.get() && fold.saw_tool());
            let limit = start.idle_limit.unwrap_or_default();
            log(&format!("turn {}: {}", start.key, idle_error(limit)));
            finish(&mut fold, Some(idle_error(limit)), unconfirmed);
            break;
        }
        let answer_by = ended_at.map(|t| (t + ANSWER_WAIT).max(handoff_until.unwrap_or(t)));
        let review_due = ask_due
            .get()
            .map(|(at, _)| at)
            .filter(|_| missing_page.get().is_none());
        let admission_due = if awaiting.borrow().is_some() && missing_page.get().is_none() {
            admission_checks
                .peek()
                .copied()
                .into_iter()
                .chain(
                    interrupt
                        .correction_waiting
                        .load(Ordering::SeqCst)
                        .then_some(Duration::from_millis(750)),
                )
                .min()
                .map(|delay| last_fetch + delay)
        } else {
            None
        };
        let read_due = stream_due
            .into_iter()
            .chain(admission_due)
            .chain(missing_page.get())
            .chain(review_due)
            .min();
        let wake = [
            deadline,
            resend,
            read_due,
            idle_at,
            answer_by,
            carry_by,
            recover_by.get(),
        ]
        .into_iter()
        .flatten()
        .min();
        let signal = match (queued, wake) {
            // A busy notification queue must not starve the last
            // read for a carry whose first turn_end never arrived.
            _ if answered
                && fold.carry_before_end()
                && carry_by.is_some_and(|by| Instant::now() >= by) =>
            {
                timed_out = true;
                TurnSignal::Done(Err(crate::acpmux::UNCONFIRMED.into()))
            }
            (Some(next), _) => next,
            (None, None) => rx.recv().unwrap_or(TurnSignal::Lost),
            (None, Some(at)) => match rx.recv_timeout(at.saturating_duration_since(Instant::now()))
            {
                Ok(signal) => signal,
                Err(RecvTimeoutError::Timeout)
                    if read_due.is_some_and(|due| Instant::now() >= due)
                        || recover_by.get().is_some_and(|by| Instant::now() >= by) =>
                {
                    TurnSignal::Noted
                }
                // Do not fall back to a retryable turn_error when the
                // authoritative answer never arrives.
                Err(RecvTimeoutError::Timeout)
                    if answer_by.is_some_and(|by| Instant::now() >= by)
                        || carry_by.is_some_and(|by| Instant::now() >= by) =>
                {
                    timed_out = true;
                    TurnSignal::Done(Err(crate::acpmux::UNCONFIRMED.into()))
                }
                Err(RecvTimeoutError::Timeout) if deadline.is_none_or(|d| Instant::now() < d) => {
                    continue;
                }
                Err(RecvTimeoutError::Timeout) => {
                    // A timeout withdraws our prompt just like a Stop.
                    // Dequeue can race the withdrawal. Preserve its identity
                    // until recovery confirms removal or the matching start.
                    let pending = awaiting.borrow().is_some();
                    let removed = pending
                        && matches!(agents.remove_queued(&session, &start.prompt_id), Ok(true));
                    let fetched = fetch_before(&mut fold, Instant::now() + LIVE_READ);
                    let expired = reused.is_some()
                        && !removed
                        && !replaced.get()
                        && (fold.ended().is_none() || fold.expects_carry());
                    if expired && awaiting.borrow().is_none() {
                        // An idle-only close cannot interrupt a hung prompt.
                        // Leave a durable exact Stop until the journal confirms
                        // it, even when the cancel RPC itself succeeded.
                        if let Err(error) = hard_cancel() {
                            log(&format!("stopping the expired prompt: {error}"));
                        }
                    }
                    if expired || (pending && !removed && fold.ended().is_none()) {
                        orphan = Some(Orphan {
                            session: session.clone(),
                            after: durable.get(),
                            owner_stopped: true,
                        });
                    }
                    unconfirmed =
                        fetched.is_err() || handoff_until.is_some() || fold.ended().is_some();
                    let limit = start.limit.unwrap_or_default();
                    finish(
                        &mut fold,
                        Some(format!(
                            "the turn ran past its limit of {} minutes and was stopped",
                            limit.as_secs() / 60
                        )),
                        unconfirmed,
                    );
                    break;
                }
                Err(RecvTimeoutError::Disconnected) => TurnSignal::Lost,
            },
        };
        // Only the harness's own events are progress: our steers' echoes,
        // a stop request and the draft timer are not (the idle watchdog).
        if matches!(signal, TurnSignal::Changed | TurnSignal::Streamed) {
            last_event.set(Instant::now());
        }
        let signal = match signal {
            // Stop can itself wake a quiet reader. Go straight to cancel
            // instead of issuing a status read first.
            TurnSignal::Changed | TurnSignal::Streamed | TurnSignal::Noted
                if interrupt.is_hard()
                    && last_cancel.is_none()
                    && (fold.ended().is_none() || missing_page.get().is_some()) =>
            {
                continue;
            }
            TurnSignal::Noted => TurnSignal::Changed,
            other => other,
        };
        // Streamed text is read at most every STREAM_GAP; a change at once.
        let signal = match signal {
            TurnSignal::Streamed if last_fetch.elapsed() < crate::draft::STREAM_GAP => {
                stream_due.get_or_insert(last_fetch + crate::draft::STREAM_GAP);
                continue;
            }
            TurnSignal::Streamed => TurnSignal::Changed,
            other => other,
        };
        // Coalesce a burst of change signals into one fetch.
        let signal = match signal {
            TurnSignal::Changed => {
                let mut last = TurnSignal::Changed;
                loop {
                    match rx.try_recv() {
                        Ok(TurnSignal::Changed | TurnSignal::Streamed) => {
                            last_event.set(Instant::now());
                        }
                        Ok(TurnSignal::Noted) => {}
                        Ok(other) => {
                            last = other;
                            break;
                        }
                        Err(TryRecvError::Empty | TryRecvError::Disconnected) => break,
                    }
                }
                last
            }
            other => other,
        };
        match signal {
            TurnSignal::Handoff => {
                // A new daemon has a full handoff window for each real
                // disconnect. Failed dial attempts cannot extend the wait.
                handoff_until = Some(receipt::deadline());
                // A carried Claude turn no longer has a prompt waiter.
                // Bound recovery even if a tool or Stop disables idle.
                if answered {
                    if fold.carry_before_end() {
                        carry_by = carry_by.or(handoff_until);
                    } else {
                        carry_by = handoff_until;
                    }
                }
            }
            TurnSignal::Streamed => {}
            TurnSignal::Changed | TurnSignal::Noted => {
                stream_due = None;
                // Coalescing above gives already queued receipts priority.
                // The unread tail can hold an approval or a successor
                // to the last completed tool. Do not send a partially
                // read job to forced adoption on a queued correction.
                // Keep listening for Done and Stop. The wall limit and
                // the individual read deadlines still apply.
                if recover_by.get().is_some_and(|by| Instant::now() >= by)
                    && (fold.saw_tool()
                        || interrupt.is_set()
                        || (answered && carry_by.is_some_and(|by| Instant::now() < by)))
                    && !interrupt.is_hard()
                    && last_cancel.is_none()
                    && deadline.is_none_or(|by| Instant::now() < by)
                {
                    recover_by.set(Some(Instant::now() + recovery));
                }
                if recover_by.get().is_some_and(|by| Instant::now() >= by) {
                    orphan = Some(Orphan {
                        session: session.clone(),
                        after: durable.get(),
                        owner_stopped: interrupt.ends_session(),
                    });
                    unconfirmed = true;
                    log(&format!(
                        "turn {}: history unavailable; leaving the session for recovery",
                        start.key
                    ));
                    finish(&mut fold, Some(crate::acpmux::UNCONFIRMED.into()), true);
                    break;
                }
                if missing_page.get().is_some_and(|due| Instant::now() < due) {
                    continue;
                }
                last_fetch = Instant::now();
                if admission_due.is_some_and(|due| last_fetch >= due) {
                    admission_checks.next();
                }
                read_for_cancel = interrupt.is_set();
                if refresh(&mut fold, answered, &mut ended_at, &mut carry_by) {
                    break;
                }
            }
            TurnSignal::Done(_) if timed_out && answered => {
                // This deadline belongs to the journal, not to the
                // already successful receipt. The last read can reveal
                // the missing turn_end or even a new carried prompt.
                let carries = fold.carries();
                let awaiting_end = fold.ended().is_none();
                let probing_start = carry_by.is_some() && awaiting_end && carries > 0;
                if refresh(&mut fold, answered, &mut ended_at, &mut carry_by) {
                    timed_out = false;
                    break;
                }
                // The previous probe could have observed a stale Idle.
                // A readable, running continuation clears its probe
                // deadline even if the next chunk has not arrived yet.
                let live = probing_start && carry_by.is_none() && fold.ended().is_none();
                if (live || fold.carries() > carries || (awaiting_end && fold.ended().is_some()))
                    && !interrupt.is_hard()
                    && !replaced.get()
                {
                    timed_out = false;
                    continue;
                }
                unconfirmed = true;
                answer_failed = true;
                finish(&mut fold, Some(crate::acpmux::UNCONFIRMED.into()), true);
                break;
            }
            TurnSignal::Done(answer) => {
                answered = true;
                answer_failed = answer.is_err();
                forced_end |= answer.as_ref().is_ok_and(acpmux_forced_end);
                totals = answer.as_ref().ok().and_then(answer_usage);
                cost = answer.as_ref().ok().and_then(answer_cost);
                // The receipt can be the very first signal. Share the
                // deadline across the first read and all retries.
                // An answer queued behind a read that hit the turn
                // limit wins over recv_timeout. Give it the same short
                // cleanup read as an expiry with no queued answer.
                let now = Instant::now();
                let by = match deadline {
                    Some(at) if at <= now => now + LIVE_READ,
                    Some(at) => at.min(now + ANSWER_WAIT),
                    None => now + ANSWER_WAIT,
                };
                if interrupt.is_hard()
                    && !delivered.get()
                    && let Err(e) = hard_cancel()
                {
                    log(&format!("stopping before final history: {e}"));
                }
                let mut fetched = fetch_before(&mut fold, by);
                // Done can win the signal race before any notification.
                // A Stop in the middle of that read interrupts pagination.
                // Deliver it before draining the journal, with a fresh,
                // bounded cleanup budget and no new prompt.
                if interrupt.is_hard() && !delivered.get() {
                    if let Err(e) = hard_cancel() {
                        log(&format!("stopping during final history: {e}"));
                    }
                    fetched = fetch_before(&mut fold, Instant::now() + LIVE_READ);
                }
                // Done may be the only notification. Keep the original
                // receipt and retry just the unread tail, never the prompt.
                // Bound the whole catch-up, even when a page stops replying.
                if fetched.is_err() {
                    for pause in [50, 150, 400].map(Duration::from_millis) {
                        if interrupt.is_hard() || Instant::now() + pause >= by {
                            break;
                        }
                        // A pending correction still needs the receipt.
                        // Only an explicit stop should cut the wait short.
                        if interrupt.wait_until(pause, Interrupt::is_hard) {
                            break;
                        }
                        fetched = fetch_before(&mut fold, by);
                        if fetched.is_ok() {
                            break;
                        }
                    }
                }
                if !replaced.get() && answer.as_ref().is_ok_and(carried) {
                    fold.expect_carry();
                }
                // The foreground receipt can be on the last committed
                // page, followed only by unrelated background events.
                // Preserve that outcome and retire the unread session.
                if fetched.is_err()
                    && fold.final_result()
                    && answer.as_ref().is_ok_and(|v| {
                        v.get("stopReason").and_then(Value::as_str) == Some("end_turn")
                    })
                {
                    break;
                }
                // The saved T1 answer may precede both the carry marker
                // and T2's first event. Never retire a live T2 just
                // because those events are on an unreadable page.
                if (history_gap.get() || handoff_until.is_some())
                    && !replaced.get()
                    && !fold.final_result()
                    && !forced_end
                    && !interrupt.is_hard()
                    && deadline.is_none_or(|at| Instant::now() < at)
                    && answer.as_ref().is_ok_and(|v| {
                        v.get("stopReason").and_then(Value::as_str) == Some("end_turn")
                    })
                    && (fetched.is_err() || fold.settled(true))
                    && receipt::active(agents, &session) == Ok(true)
                {
                    ended_at = None;
                    carry_by = Some(receipt::deadline());
                    missing_page.set(Some(Instant::now() + CANCEL_RESEND));
                    interrupt.set_tool_running(true);
                    continue;
                }
                // A saved outcome may omit Claude's carried metadata. Its
                // turn_result and the carried turn_started are durable too.
                if answer.is_ok()
                    && (fold.expects_carry() || fold.carries() > 0)
                    && (fetched.is_err() || !fold.settled(true))
                    && !(fetched.is_err() && interrupt.is_hard())
                {
                    // Bounded: a carried turn that never starts or ends.
                    ended_at = fold
                        .ended()
                        .filter(|_| fetched.is_ok())
                        .map(|_| Instant::now());
                    // The handoff can precede the receipt. An idle session
                    // may have only a failed turn_result for its carry.
                    if fetched.is_err() || fold.carry_before_end() {
                        carry_by = Some(receipt::deadline());
                    } else if handoff_until.is_some() {
                        carry_by =
                            receipt::carry_deadline(agents, &session, true, receipt::deadline());
                    }
                    log(&format!(
                        "turn {}: Claude Code runs on with a message steered in late; following it",
                        start.key
                    ));
                    continue;
                }
                // An unread page could contain the effects of a
                // completed command. Never replay a retryable error
                // or hand a half-read session to the next prompt.
                if fetched.is_err() {
                    answer_failed = true;
                    // A confirmed cancel still supersedes this turn.
                    // Missing history prevents reuse but must not
                    // turn a correction into a connection-loss post.
                    acknowledged_cancel = answer.as_ref().is_ok_and(|v| {
                        v.get("stopReason").and_then(Value::as_str) == Some("cancelled")
                    });
                    unconfirmed = !interrupt.is_hard() && !acknowledged_cancel;
                }
                if fetched.is_err() {
                    // A live daemon can also fail an event read. The
                    // receipt may be the only copy of a command's output.
                    // Reconcile on this connection or its replacement.
                    orphan = Some(Orphan {
                        session: session.clone(),
                        after: durable.get(),
                        owner_stopped: interrupt.ends_session(),
                    });
                }
                if let Err(e) = &fetched {
                    log(&format!("turn {}: {e}", start.key));
                }
                recorded_failure = fold.ended().is_some_and(|e| e.error.is_some());
                let error = receipt::error(answer, fetched);
                unconfirmed |= error.as_deref() == Some(crate::acpmux::UNCONFIRMED);
                if unconfirmed {
                    // Keep a confirmed quota diagnosis and reset time.
                    // The missing tail still forbids replay and reuse.
                    usage_limit = error
                        .as_deref()
                        .into_iter()
                        .chain(fold.ended().and_then(|e| e.error.as_deref()))
                        .find(|message| {
                            matches!(
                                crate::auto_resume::classify_error(error_head(message)),
                                crate::auto_resume::StopKind::UsageLimit(_)
                            )
                        })
                        .map(str::to_owned);
                }
                answer_failed |= unconfirmed;
                finish(&mut fold, error, orphan.is_some() || unconfirmed);
                break;
            }
            // The connection closed after the turn ended: as before, only
            // its answer is missing.
            TurnSignal::Lost if missing_page.get().is_none() && fold.settled(true) => {
                answer_failed = true;
                break;
            }
            TurnSignal::Lost => {
                // The session may still run and act: it cannot be ended now
                // (no connection), so the brain keeps it as an orphan. What
                // can still be read is folded now (a fetch fails harmlessly
                // when the connection is really gone).
                let _ = fetch(&mut fold);
                orphan = Some(Orphan {
                    session: session.clone(),
                    after: fold.seq(),
                    owner_stopped: false,
                });
                finish(&mut fold, Some(CONNECTION_LOST.into()), true);
                break;
            }
        }
    }
    // Applies to both a prompt receipt and the final page of a
    // carried turn. A retryable error does not prove an earlier
    // tool had no effects. Never replay it after a history gap.
    let recorded = fold.ended().and_then(|e| e.error.as_deref());
    // A clean first read on the replacement link can contain a command
    // that already acted and a retryable model error. Do not repeat it,
    // even when reconnection itself never failed a history RPC.
    // On an otherwise healthy link the idle watchdog can beat the
    // prompt receipt. A finished call is still evidence of effects.
    // An unanswered approval alone is not.
    let no_replay = fold.tool_counts().0 > 0
        || fold.terminal_after().is_some()
        || (fold.saw_tool()
            && (history_gap.get()
                || handoff_until.is_some()
                || (answered && (recorded.is_some() || answer_failed))));
    // A transport failure leaves the result in doubt. Preserve
    // confirmed model errors and their recovery instructions, even
    // when a harness reports its quota only in the RPC response.
    if history_gap.get()
        && no_replay
        && !acknowledged_cancel
        && !is_cancelled(recorded)
        && !interrupt.is_set()
    {
        use crate::auto_resume::{StopKind, classify_error};
        unconfirmed |= match recorded {
            None => answer_failed,
            Some(e) if e == CONNECTION_LOST || is_connection_error(e) => true,
            Some(e) if answer_failed && !recorded_failure => matches!(
                classify_error(error_head(e)),
                StopKind::Transient(_) | StopKind::Network(_)
            ),
            Some(_) => false,
        };
    }
    // Keep both a preview and its replay cursor until the daemon
    // confirms close. An exit arriving after a failed close supersedes
    // the preview. A crash after close still publishes it exactly once.
    // finish() seals the local fold. It says nothing about whether
    // the agent has started a command or even sent its first byte.
    if unconfirmed && orphan.is_none() {
        // A Stop can coincide with a lost prompt result. Even when the
        // tail read worked, it does not prove the host has stopped.
        let owner_stopped = interrupt.ends_session();
        // The idle watchdog or receipt deadline has already expired.
        // Give a silent text turn the same guarded interruption as an
        // adopted correction. Never cancel an unseen command to make
        // the recovery queue progress.
        if !owner_stopped
            && awaiting.borrow().is_none()
            && timed_out
            && !fold.saw_tool()
            && missing_page.get().is_none()
            && !fold.expects_carry()
        {
            if let Err(e) = agents.interrupt_text(&session, fold.seq()) {
                log(&format!("retiring expired text turn: {e}"))
            }
        }
        // An unadopted host can still be executing this command even
        // though the replacement daemon has the earlier log pages.
        orphan = Some(Orphan {
            session: session.clone(),
            after: durable.get(),
            owner_stopped,
        });
    }
    let partial = fold.terminal_after().is_some();
    if partial {
        match history::stage_terminal(&mut fold, &session) {
            Ok(write) => {
                commit(&[], fold.seq(), vec![write]);
            }
            Err(e) => {
                log(&format!("staging terminal output: {e}"));
                failed_write.set(true);
            }
        }
        answer_failed = true;
    }
    // A session kept for a storage retry can still be reached. Only
    // a missing link prevents verifying the final harness.
    let link_unavailable = orphan.is_some() && agents.link_down(&session);
    // Do not purge the only copy of a receipt when SQLite refused
    // its transaction. The next host can continue from the last commit.
    if failed_write.get() {
        let owner_stopped = interrupt.ends_session();
        if owner_stopped && !acknowledged_cancel && awaiting.borrow().is_none() {
            // Stop execution now. Purging the only copy of the log
            // has to wait for a host with a working writer.
            if let Err(e) = hard_cancel() {
                log(&format!("stopping a turn awaiting receipt recovery: {e}"));
            }
        }
        orphan = Some(Orphan {
            session: session.clone(),
            after: durable.get(),
            owner_stopped,
        });
        unconfirmed = true;
    }
    // What the turn's end closed (every streaming step's last live frame,
    // before the run's end and the reply: the reply replaces the streaming
    // text with no jump), then the last draft (the brain publishes it once
    // the reply is posted).
    fold.close_run_steps();
    publish(&mut fold);
    let done_draft = Some(drafter.borrow_mut().done());
    interrupt.wake_with(None);
    log(&usage_line(&start.key, fold.first_usage(), totals));
    crate::trace::tools(trace, &scope, fold.take_tool_traces());
    let mut requests = fold.requests().to_vec();
    // codex-acp reports no per-request lines: its last request stands in.
    if requests.is_empty()
        && let Some((u, "last request")) = totals
    {
        requests.push(crate::fold::Request {
            id: String::new(),
            model: start.session.model.clone(),
            usage: u,
            ..crate::fold::Request::default()
        });
    }
    crate::trace::requests(trace, &scope, &requests);
    let (tools, tool_errors) = fold.tool_counts();
    // A fallback can move a session onto another profile mid-turn: what it
    // ran on at the end is recorded, and a refused one is said.
    let (admitted, moved) = match link_unavailable {
        true => (admitted, None),
        false => match crate::harness_gate::session_harness(agents, &session, &admitted) {
            Ok(actual) => (actual, None),
            Err(reason) => {
                log(&format!("turn {}: {reason}", start.key));
                crate::harness_gate::trace_refusal(trace, "turn", &start.session.harness, &reason);
                (admitted, Some(crate::harness_gate::refusal(&reason)))
            }
        },
    };
    // The folded answer can outlive the worker. Replace it before
    // retirement, while the session can still prove the profile change.
    // If storage is unavailable, leave that proof for adoption.
    if let Some(refusal) = &moved
        && fold.sealed_pi_result()
        && let Err(e) =
            chat.put_state(&[(crate::state::pi_failed_key(&session), Some(refusal.clone()))])
    {
        log(&format!(
            "retaining session {session} after saving its refusal failed: {e}"
        ));
        orphan = Some(Orphan {
            session: session.clone(),
            after: durable.get(),
            owner_stopped: interrupt.ends_session(),
        });
    }
    // finish() preserves an earlier turn_error. That diagnostic can be
    // retryable, but a missing receipt takes precedence over it.
    let error = if acknowledged_cancel && !unconfirmed {
        crate::fold::stop_error("cancelled")
    } else if unconfirmed {
        Some(match usage_limit {
            Some(detail) => format!("{}\n\n{detail}", crate::acpmux::UNCONFIRMED),
            None => crate::acpmux::UNCONFIRMED.to_owned(),
        })
    } else {
        fold.ended()
            .and_then(|e| e.error.clone())
            .or_else(|| fold.pi_failure())
    };
    let cancelled = is_cancelled(error.as_deref());
    // A clean end keeps the session, and so does a cancel at a point the
    // next turn goes on from (the Chief's own stop or sleep, a person's newer
    // message: `Interrupt::keeps_session`). A failed or moved one, or one the
    // owner stopped, may hold a half-done step, and the next turn starts from
    // the view again. Before 2026-11-19 every cancel ended the session, and
    // as nearly every Chief turn ends with its own `stop` or `sleep`, almost
    // no session was kept (8 of ~1,400 turns, Nov 12-19): each turn started
    // a new Claude Code and wrote its whole input to the cache again.
    let resumable = cancelled && interrupt.keeps_session() && !forced_end;
    // The owner's Stop (or a denial, an engine change) ends the session even
    // when the harness answered it `end_turn` (a turn that finished as the
    // stop came): acpmux reads such a turn as stopped too.
    // A move asked late in the turn may be answered after it ended: its
    // answer decides whether the session outlives the turn (acpmux bounds
    // the request at 10 s). A recorded move is conclusive even
    // when the RPC reply itself was lost.
    let moved_work = fold.moved_after.is_some()
        || (!interrupt.ends_session() && interrupt.settled_moved_work(Duration::from_secs(12)));
    // A moved command has a separate lifetime. A missing page forbids
    // another foreground prompt on this session, but killing the session
    // also kills that command and its pending report.
    let can_follow = !interrupt.ends_session() && orphan.is_none() && moved.is_none();
    let reusable = can_follow
        && !replaced.get()
        && !fold.expects_carry()
        && missing_page.get().is_none()
        && (error.is_none() || resumable)
        && !answer_failed
        && (!cancelled || resumable)
        && !forced_end
        && fold.ended().is_some();
    // A permission can precede the first report bracket, even on the
    // final page. If that page is missing we cannot rule out either.
    // Deliver the foreground answer, then let the reader catch up and
    // conditionally close. An orphan first recovers its foreground.
    let pending_tail = can_follow
        && fold.ended().is_some()
        // The idle watchdog can synthesize an end while a foreground
        // question has no approver. Its explicit cancel owns that ask.
        && (missing_page.get().is_some() || (!timed_out && fold.asks_after().is_some()));
    let ordinary_report = !moved_work && (fold.background_after().is_some() || pending_tail);
    // Owner Stop ends this foreground prompt. A task from the
    // previous one still needs a reader, even on a live cancellation.
    let drain_only = (!interrupt.ends_session() || (moved_work && !fold.earlier_tools.is_empty()))
        && moved.is_none()
        && (moved_work || (ordinary_report && !(reusable && start.keep)));
    // A process update in the gap belongs to the earlier caller.
    // Keep its original report reader, even if that update looks
    // like moved work from an admitted prompt.
    let owns_prompt = awaiting.borrow().is_none();
    let kept = (owns_prompt && ((reusable && start.keep) || drain_only)).then(|| Kept {
        session: session.clone(),
        after: fold.background_after().unwrap_or(fold.seq()),
        cost_total: cost.map(micros),
        context: fold
            .requests()
            .last()
            .map(|r| r.usage.input + r.usage.cache_read + r.usage.cache_write + r.usage.output),
    });
    if orphan.is_none() && !owns_prompt {
        // The foreground never acquired this session. Preserve the
        // previous reader even when the queued prompt was refused.
        hand_off_queued(&fold);
    } else if orphan.is_none() && kept.is_none() && !replaced.get() {
        // Never purge past another user's start. Even when the last
        // page was clean, admission can race the final close.
        let close = if reused.is_some() {
            agents
                .retire_session(&session, fold.seq())
                .map(|r| r == crate::acpmux::Retirement::Closed)
        } else {
            agents.end_session(&session).map(|()| true)
        };
        let closed = match close {
            Ok(closed) => closed,
            Err(e) if e.contains("no session matches") => true,
            Err(e) => {
                log(&format!("ending turn session {}: {e}", start.session.name));
                false
            }
        };
        // In particular an owner's Stop can race a link handoff. A
        // failed cancel and kill must leave a durable instruction to
        // cancel again when acpmux reconnects, even for a busy carry.
        let pending = if closed && partial {
            history::finish_orphan(chat, &session)
                .inspect_err(|e| log(e))
                .is_err()
        } else {
            !closed
                && (partial
                    || interrupt.ends_session()
                    || unconfirmed
                    || missing_page.get().is_some())
        };
        if pending {
            orphan = Some(Orphan {
                session: session.clone(),
                after: durable.get(),
                owner_stopped: interrupt.ends_session(),
            });
        }
    }
    // From here on the cost is this turn's own (the session's total less
    // what it was when this turn took the kept session).
    let cost = own_cost(cost, reused.and_then(|r| r.kept.cost_total));
    // The run's end: what is left of its steps, its use and cost.
    send_run(
        // A turn cut by a lost acpmux link (an update relaunch) runs again
        // on the resume note: its run ends stopped, never "failed" with the
        // link's error (user 2026-10-20 "every time i update cmux").
        crate::run::ended(
            error
                .as_deref()
                .filter(|_| orphan.is_none())
                .or(moved.as_deref()),
            cancelled || orphan.is_some(),
            totals.map(|(u, _)| u),
            cost,
            requests.last().and_then(|r| r.model.as_deref()),
        ),
        fold.take_run_steps(Instant::now(), true),
        fold.take_run_images(),
    );
    let refused = moved.is_some();
    let error = match (error, moved) {
        (Some(e), _) if unconfirmed => Some(e),
        (Some(e), Some(m)) => Some(format!("{e}; {m}")),
        (e, m) => e.or(m),
    };
    // Keep the cancellation for session retirement and supersession. A
    // restricted Codex turn can end at a denial without a final answer.
    // Its earlier progress text is not a reply and must not be replayed.
    let (reply, error) = if refused
        || (orphan.is_some() && (fold.open_draft().is_some() || fold.unsealed_pi_tool()))
    {
        (None, error)
    } else if unconfirmed {
        (
            (!link_unavailable).then(|| fold.final_text()).flatten(),
            error,
        )
    } else if orphan.is_none() {
        turn_reply(&fold, admitted.family, interrupt, error)
    } else {
        (fold.final_text(), error)
    };
    TurnOutcome {
        reply,
        budget_stopped: over_budget.get(),
        done_draft,
        cancelled,
        unstarted: false,
        no_replay: no_replay
            || fold.pi_failure().is_some()
            || unconfirmed
            || moved_work
            || ordinary_report,
        drain_only,
        ordinary_report,
        follow_after: fold
            .background_after()
            .into_iter()
            .chain(fold.asks_after())
            .min(),
        error,
        orphan,
        harness: Some(Box::new(admitted)),
        refused,
        kept,
        stats: TurnStats {
            first: fold.first_usage(),
            totals,
            cost,
            requests: requests.len(),
            tools,
            tool_errors,
            start_ms,
            ttft_ms: requests.first().and_then(|r| r.ttft_ms),
            headers_ms: requests.first().and_then(|r| r.headers_ms),
            served_model: requests.iter().rev().find_map(|r| r.model.clone()),
        },
    }
}

fn turn_reply(
    fold: &TurnFold,
    family: crate::acpmux::Family,
    interrupt: &Interrupt,
    error: Option<String>,
) -> (Option<String>, Option<String>) {
    if family == crate::acpmux::Family::Codex
        && interrupt.gated()
        && !interrupt.is_set()
        && fold.ended_on_denial()
    {
        return (
            Some("I couldn’t finish that request. This turn doesn’t have permission to run that action.".into()),
            None,
        );
    }
    (fold.final_text(), error)
}

/// What a prompt's answer says it cost (Claude Code's `_meta.claude.cost_usd`).
pub fn answer_cost(answer: &Value) -> Option<f64> {
    answer
        .pointer("/_meta/claude/cost_usd")
        .and_then(Value::as_f64)
}

/// One host.log line per turn with its cache use (section 8: verify with the
/// usage fields). The first request shows what this turn read of the view
/// another turn cached; the totals cover the whole tool loop.
pub fn usage_line(
    key: &str,
    first: Option<Usage>,
    totals: Option<(Usage, &'static str)>,
) -> String {
    let show = |u: Option<Usage>| match u {
        Some(u) => format!(
            "read {} written {} uncached {} output {}",
            u.cache_read, u.cache_write, u.input, u.output
        ),
        None => "not reported".to_owned(),
    };
    let (scope, totals) = match totals {
        Some((u, scope)) => (scope, Some(u)),
        None => ("turn total", None),
    };
    format!(
        "turn {key} cache: first request {}; {scope} {}",
        show(first),
        show(totals)
    )
}

/// The log entries of a kept session's events after `after` that no turn
/// prompted: each prompt as a note naming where it came from, each answer
/// as a note saying it was not posted, tool calls and results as they are.
pub fn between_turn_entries(events: &[AcpmuxEvent], after: u64) -> Vec<Entry> {
    let mut gap = reuse::Between::new(after);
    let mut out = Vec::new();
    for event in events.iter().filter(|e| e.valid && e.seq > after) {
        gap.record(event, &mut out);
    }
    gap.finish(&mut out);
    out
}

/// The wait before a capacity refusal names no retry-after.
pub const CAPACITY_DEFAULT_WAIT: Duration = Duration::from_secs(60);
/// The longest a turn waits for capacity in all (the turn limit still
/// applies); past it the refusal is the turn's error.
pub const CAPACITY_MAX_WAIT: Duration = Duration::from_secs(2 * 60 * 60);

/// How long to wait before a turn that the model route refused for want of
/// capacity runs again: the subrouter's "no non-exhausted ... accounts"
/// (503) and the API's overload (529), at their "retry after Ns", else
/// [`CAPACITY_DEFAULT_WAIT`]. None for any other error.
pub fn capacity_retry_after(error: &str) -> Option<Duration> {
    // What the error says is read once for acpmux, the compactor and this turn
    // (cmux_upstream_error; ask-616b73f6bc): "HTTP 529 ...; retry-after: 30" waits here as
    // it does there. An overload without a retry-after stays the turn's error (the shared
    // corpus, cmux-chief-corpus/1, pins "(turn failed: ...)" for it); the subrouter's
    // exhausted pool waits even unnamed.
    let wait = cmux_upstream_error::retry_after(error);
    let exhausted = error.to_ascii_lowercase().contains("no non-exhausted");
    if !(exhausted || cmux_upstream_error::is_capacity(error) && wait.is_some()) {
        return None;
    }
    Some(wait.unwrap_or(CAPACITY_DEFAULT_WAIT))
}

/// Runs `outcome`'s turn again while its route refuses it for want of
/// capacity or cannot be reached ([`transient_retry_after`]): each time it
/// waits (a newer message ends the
/// wait, and the turn then stops as for that message), with one log line
/// and one trace event, and never posts the refusal. Past
/// [`CAPACITY_MAX_WAIT`] in all, the refusal stays the turn's error.
pub fn run_after_capacity_waits(
    mut outcome: TurnOutcome,
    start: &TurnStart,
    interrupt: &Interrupt,
    log: &dyn Fn(&str),
    trace: &Trace,
    mut again: impl FnMut(&TurnStart) -> TurnOutcome,
) -> TurnOutcome {
    let mut waited = Duration::ZERO;
    let mut attempt = 0u32;
    loop {
        if outcome.no_replay {
            return outcome;
        }
        let error = outcome.error.clone().unwrap_or_default();
        let Some(wait) = transient_retry_after(&error, attempt) else {
            return outcome;
        };
        let why = if capacity_retry_after(&error).is_some() {
            "the model route has no capacity now"
        } else if is_idle_error(&error) {
            "the harness stopped sending events"
        } else {
            "the model API cannot be reached now"
        };
        if outcome.reply.is_some() || waited + wait > CAPACITY_MAX_WAIT || interrupt.is_set() {
            return outcome;
        }
        attempt += 1;
        log(&format!(
            "turn {}: {why}; running the turn again in {} s (attempt {attempt})",
            start.key,
            wait.as_secs()
        ));
        trace.emit(
            "turn.capacity_wait",
            serde_json::json!({"turn": start.key, "seconds": wait.as_secs(), "attempt": attempt}),
        );
        if interrupt.wait(wait) {
            return outcome;
        }
        waited += wait;
        let mut next = start.clone();
        next.prompt_id = format!("{}:capacity{attempt}", start.prompt_id);
        // A try that reached a harness may have done its work: the turn is
        // not `unstarted` though a later try's start stalls.
        let ran = !outcome.unstarted;
        outcome = again(&next);
        outcome.unstarted &= !ran;
    }
}

/// Tries a turn gets after a connection error before the error stands.
pub const CONNECTION_TRIES: u32 = 8;
/// The longest wait between two tries after a connection error.
pub const CONNECTION_MAX_WAIT: Duration = Duration::from_secs(60);

/// Whether `error` says the model API could not be reached at all (DNS,
/// refused or reset connections, Claude Code's "Can't reach the API
/// server" once its own retries end).
pub fn is_connection_error(error: &str) -> bool {
    let lower = error.to_ascii_lowercase();
    [
        "can't reach the api",
        "connection error",
        "enotfound",
        "econnrefused",
        "econnreset",
        "etimedout",
        "eai_again",
        "getaddrinfo",
        "fetch failed",
        "socket hang up",
        "network error",
    ]
    .iter()
    .any(|needle| lower.contains(needle))
}

/// The wait before try `attempt` (0-based) runs a turn again after a
/// transient error: a capacity refusal's own retry-after, or for a
/// connection error 1 s doubling to [`CONNECTION_MAX_WAIT`] for
/// [`CONNECTION_TRIES`] tries. None for any other error, and once the tries
/// are spent.
pub fn transient_retry_after(error: &str, attempt: u32) -> Option<Duration> {
    if let Some(wait) = capacity_retry_after(error) {
        return Some(wait);
    }
    // A turn the idle watchdog stopped runs once again, at once.
    if is_idle_error(error) {
        return (attempt == 0).then_some(Duration::ZERO);
    }
    if !is_connection_error(error) || attempt >= CONNECTION_TRIES {
        return None;
    }
    Some(Duration::from_secs(1u64 << attempt.min(16)).min(CONNECTION_MAX_WAIT))
}

/// The idle watchdog's default: a turn with no harness event for this long
/// ends (`OPTCHAT_CHIEF_TURN_IDLE_MIN`; 0 turns it off).
pub const DEFAULT_TURN_IDLE: Duration = Duration::from_secs(10 * 60);

/// The idle watchdog's turn error.
pub fn idle_error(limit: Duration) -> String {
    let minutes = limit.as_secs() / 60;
    if minutes > 0 {
        format!("the turn made no progress for {minutes} minutes and was stopped")
    } else {
        format!(
            "the turn made no progress for {} ms and was stopped",
            limit.as_millis()
        )
    }
}

/// Whether `error` is the idle watchdog's.
pub fn is_idle_error(error: &str) -> bool {
    error.contains("the turn made no progress for")
}

#[cfg(test)]
mod restricted_reply_tests {
    use super::{Interrupt, TurnFold, turn_reply};
    use crate::acpmux::Family;
    use serde_json::json;

    fn cancelled_after_command(option: &str, continued: bool) -> TurnFold {
        let mut fold = TurnFold::new();
        let mut seq = 0;
        let mut push = |kind: &str, msg: serde_json::Value| {
            seq += 1;
            fold.apply(
                &serde_json::from_value(json!({
                    "seq": seq, "at": 1000 + seq, "dir": "mux", "kind": kind, "msg": msg
                }))
                .unwrap(),
            );
        };
        push(
            "agent_message_chunk",
            json!({"params":{"update":{
                "sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Checking."}
            }}}),
        );
        push(
            "tool_call",
            json!({"params":{"update":{
                "sessionUpdate":"tool_call","toolCallId":"cmd","title":"Command"
            }}}),
        );
        push(
            "permission_request",
            json!({"permissionId":"p","request":{
                "toolCall":{"toolCallId":"cmd"},"options":[{"kind":"reject_once","optionId":"no"}]
            }}),
        );
        push(
            "permission_decision",
            json!({"permissionId":"p","outcome":{
                "outcome":"selected","optionId":option
            }}),
        );
        push(
            "tool_call_update",
            json!({"params":{"update":{
                "sessionUpdate":"tool_call_update","toolCallId":"cmd","status":"failed"
            }}}),
        );
        if continued {
            push(
                "agent_message_chunk",
                json!({"params":{"update":{
                    "sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Continuing."}
                }}}),
            );
        }
        push("turn_end", json!({"stopReason":"cancelled"}));
        fold
    }

    #[test]
    fn a_failed_command_or_an_earlier_denial_does_not_explain_a_later_cancel() {
        assert!(!cancelled_after_command("yes", false).ended_on_denial());
        assert!(!cancelled_after_command("no", true).ended_on_denial());
    }

    #[test]
    fn codex_cancellation_after_denial_replaces_progress_only_on_restricted_turns() {
        let fold = cancelled_after_command("no", false);
        let interrupt = Interrupt::new();
        let error = fold.ended().unwrap().error.clone();
        let original = (Some("Checking.".to_owned()), error.clone());
        let reply = |family| turn_reply(&fold, family, &interrupt, error.clone());
        assert_eq!(reply(Family::Codex), original);
        interrupt.set_gate(true);
        let (text, failure) = reply(Family::Codex);
        assert_eq!(failure, None);
        assert!(text.unwrap().contains("permission"));
        assert_eq!(reply(Family::Claude), original);
        interrupt.request_hard();
        assert_eq!(reply(Family::Codex), original);
    }
}
