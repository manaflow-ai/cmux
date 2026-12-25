//! A Claude subagent that failed on a transient upstream error is resumed (Leo, 2026-10-26:
//! "this needs to retry :("). Two of his chat's subagents ended "Subagent failed" on SR2's
//! "API Error: 503 no non-exhausted claude accounts available"; the chat's own turn did not
//! fail, so a turn retry (`auto_resume.rs`) never saw them.
//!
//! What acpmux sees: Claude Code ends a background agent with a `task_notification` (a
//! foreground one with its Agent call's error result) whose `summary` is the error and whose
//! `task_id` is the agent id SendMessage resumes it by. The translator puts both on the
//! subagent's `failed` end (`error`, `agentId`), and reports a SendMessage resume as that
//! subagent `running` again (`claude_stdio/inbound.rs`).
//!
//! - A top-level subagent that ended `failed` with an agent id and a transient error
//!   ([`super::turn_errors::transient_cause`]: capacity or transport) waits `autoResumeDelaysMs`
//!   (the turn retry's waits, staggered alike), then the parent chat gets one prompt, in the same
//!   session, that tells its agent to resume that subagent with SendMessage to its agent id, and
//!   to start a new one only when the resume fails. Its `user_message` carries
//!   `_meta.provenance = {kind: "subagent_retry", subagentId, agentId, attempt}`.
//! - A turn acpmux runs then: the prompt waits in the queue behind it, never steered in. Claude
//!   Code's own turn (one it started for a task notification, which acpmux never prompted) runs
//!   from its `system/init` to its `result` (`Session::harness_turn`); the prompt is sent only
//!   once it ended, as for a turn continuation that may still fire. The two processes share no
//!   lock: a notification turn Claude Code starts in the moment the prompt is written is the
//!   same race any person's prompt has, and the translator pairs results with prompts.
//! - Skipped on Stop or close, when the subagent runs again (resumed: its `running` update, or
//!   Claude Code's raw `task_started` for its agent id, which still comes when the translator
//!   forgot the agent) or ends, and when the chat starts another top-level subagent of the same
//!   name (replaced). A prompt that went out is taken back then: out of the queue
//!   (`queue_removed`), and refused if it would start later (`Hub::start_turn` asks
//!   [`Retries::start`], under the lock a skip takes). One that started already is the agent's
//!   to answer (it says to do nothing when the subagent already runs).
//! - Once its prompt's turn ends well (`end_turn`) with the subagent still failed, the agent
//!   read it and left the subagent stopped (one it dismissed on purpose): its automatic attempts
//!   end (`declined`, still `retryable` for a person), so a helper a chat ended on purpose is
//!   asked about once, not every few minutes for an outage's 6 h (one chat, 2026-11-30: 14
//!   prompts for each of two dismissed helpers). A turn that failed, was cut or cancelled did
//!   not answer it: as when the subagent fails again, the next attempt waits; after the
//!   configured attempts it is given up (`exhausted`). An outage (capacity, a refused connection) is waited out instead, as a cut
//!   turn's is: capped, jittered waits until `outage::OUTAGE_HORIZON_MS` after the failure
//!   (`subagent_retry_outage.rs`). A person's retry (`_acpmux/retry {sessionId, subagentId}`) fires a waiting
//!   attempt now, or sends one more (`subagent_retry/manual.rs`).
//! - While a retry waits, the subagent's entry in `_meta.acpmux.subagents` carries
//!   `retry: {attempt, of, reason, nextAt}` (`nextAt` in Unix ms). `retryable` says whether a
//!   person's retry can work: true while acpmux knows its agent id and the chat is open, after a
//!   Stop and after the automatic attempts are used up too; false once the chat closed, or the
//!   subagent runs again, ended, was replaced or was forgotten. The same update is logged again
//!   when the retry fires (`retry: null`), is skipped or is given up, and each step logs `subagent_retry {subagentId, agentId, attempt,
//!   of, reason, outcome, nextAt?, promptId?, skipped?}`, `outcome` one of `scheduled`, `fired`,
//!   `skipped`, `declined` or `exhausted`.
//! - From an attempt's fire (automatic or a person's) until the subagent runs again or the
//!   attempt is over, its entry carries `retryInFlight: {attempt, of, reason, firedAt, promptId,
//!   manual}` (`firedAt` in Unix ms; capability `subagent-retry-v2`), and `null` on every other
//!   entry acpmux logs: the next `scheduled`, `exhausted` or skipped one, a refused or given-back
//!   attempt, a resume (`running`), Stop and close. A person's retry meanwhile is `retry.busy`.
//!   Every entry reads it from the state at its logging ([`Hub::log_entry`]), so none can say
//!   in flight after the attempt ended.
//! - A wait lives in memory, and the log is its journal: each attempt is a `subagent_retry`
//!   record, and each entry carries its `retry` or `retryInFlight`. A daemon restart (or a move)
//!   drops the wait itself. The chat's next load (or its import) reads the entries the log left
//!   waiting or in flight ([`Hub::settle_subagent_retries`]): one still failed on a transient
//!   error, in an open chat that is no copy's first start, is re-armed (`recovered`, `rearmed`,
//!   `retryable: true`), its attempts so far counted, and once the queues resume
//!   ([`Hub::rearm_subagent_retries`]) its next attempt is scheduled as after any failure.
//!   Before, every such entry was settled `retryable: false` and its subagent was lost (on one
//!   lane VM, 2026-11-24, 8 of 26 top-level helpers that failed on a 503 lost their retry to a
//!   restart this way). Any other open entry is logged again with `retry` and `retryInFlight`
//!   null and `retryable: false`, as before.
//! - An attempt waits its configured delay, or the error's own `retry after Ss` when that is
//!   later (jittered like a turn's capacity continuation): an attempt fired while the pool is
//!   still empty only fails the chat's turn on the same error and spends one of the attempts.
//! - Given up (`exhausted`), the parent chat's agent is told, in one prompt whose provenance is
//!   `{kind: "subagent_failed", subagentId, agentId, attempts, reason, error}`, that the
//!   subagent's work is not done: a typed failure, never a silent end. A retry
//!   prompt its queue kept leaves the queue as it is restored
//!   ([`Hub::drop_unsent_subagent_retries`]): no wait is left to take it out when its subagent
//!   runs again or ends, and a paused queue would keep it for good. One that still reaches its
//!   start never starts ([`Retries::start`]). A chat keeps at most [`MAX_FAILED`]
//!   failed subagents no retry waits for (given up or stopped, for a person's retry): past
//!   that the oldest is forgotten, checked whenever one fails, is stopped or is given up. All
//!   go at close, each entry then `retryable: false`.

use super::{Hub, PromptOptions, Session, SessionStatus};
use crate::rpc::RpcError;
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::Notify;

/// The provenance kind of the prompt that asks for a subagent's resume.
pub const PROVENANCE_KIND: &str = "subagent_retry";

/// Whether a prompt of `provenance` is a subagent retry's.
pub(super) fn is_retry(provenance: Option<&Value>) -> bool {
    provenance.and_then(|p| p.get("kind")).and_then(Value::as_str) == Some(PROVENANCE_KIND)
}

/// The provenance kind of the prompt that tells the parent a subagent was given up.
pub const FAILED_KIND: &str = "subagent_failed";

/// Longest error text quoted to the agent, in characters.
const MAX_ERROR_CHARS: usize = 300;

/// Most failed subagents a chat keeps with no retry waiting; the oldest failure goes first.
const MAX_FAILED: usize = 32;

/// An outage's waits: until [`outage::OUTAGE_HORIZON_MS`] after the failure.
#[path = "subagent_retry_outage.rs"]
mod outage;
use outage::{attempt_delay, waits_out};

/// The retries, and `steps`: held through each change that logs a record together with that
/// record (a failure observed, a Stop or close, a wait planned, given up, fired or skipped), so
/// the records come in the order the changes did. Taken before the state's lock, never inside.
#[derive(Default)]
pub(crate) struct Retries(Mutex<State>, Mutex<()>);

#[derive(Default)]
struct State {
    /// Each chat's top-level subagents, by id, while they run, or failed and may be retried.
    subs: HashMap<String, HashMap<String, Sub>>,
    /// Retry prompts sent and not answered yet, by chat and prompt id: true once their retry
    /// was skipped, so a prompt that has not started is refused.
    sent: HashMap<(String, String), bool>,
    /// Each chat's last [`MAX_GONE`] failed subagents that can no longer be retried, oldest
    /// first, and why: what a person's retry of one answers (`manual.rs`).
    gone: HashMap<String, VecDeque<Gone>>,
    /// The last [`MAX_PROMPTED`] failure events a retry prompt went out for, as (agent id,
    /// failure time in Unix ms): one failure gets one prompt, so the same failure is never
    /// prompted twice, however its retry is rescheduled.
    prompted: VecDeque<(String, u64)>,
}

/// Failure events remembered as prompted.
const MAX_PROMPTED: usize = 256;

/// Whether `agent_id` was stood down outside acpmux: muted with `helper_stall.py dismiss`, or
/// recorded there as finished (it returned). Read from helper_stall's state file for the
/// Claude chat, `<dir>/<claude session id>.json` with `dismissed` (a list) and `finished` (a map),
/// ids without the `agent-` prefix. A missing or unreadable file stands nothing down.
fn stood_down_in(
    dir: &std::path::Path,
    claude_session: &str,
    agent_id: &str,
) -> Option<&'static str> {
    if claude_session.is_empty() || claude_session.contains('/') {
        return None;
    }
    let text = std::fs::read_to_string(dir.join(format!("{claude_session}.json"))).ok()?;
    let doc: Value = serde_json::from_str(&text).ok()?;
    let norm = |x: &str| x.strip_prefix("agent-").unwrap_or(x).to_owned();
    let want = norm(agent_id);
    if doc
        .get("dismissed")
        .and_then(Value::as_array)
        .is_some_and(|l| l.iter().filter_map(Value::as_str).any(|d| norm(d) == want))
    {
        return Some("dismissed");
    }
    if doc
        .get("finished")
        .and_then(Value::as_object)
        .is_some_and(|m| m.keys().any(|k| norm(k) == want))
    {
        return Some("finished");
    }
    None
}

/// [`stood_down_in`] under helper_stall's state folder (`HELPER_STALL_STATE`, else
/// `~/.cache/helper-stall`).
fn stood_down(claude_session: &str, agent_id: &str) -> Option<&'static str> {
    let dir = std::env::var_os("HELPER_STALL_STATE")
        .map(std::path::PathBuf::from)
        .or_else(|| dirs::home_dir().map(|h| h.join(".cache").join("helper-stall")))?;
    stood_down_in(&dir, claude_session, agent_id)
}

/// Remembers that failure (`agent_id`, `at`) got its prompt. False when it had one already.
fn first_prompt(prompted: &mut VecDeque<(String, u64)>, agent_id: &str, at: u64) -> bool {
    if prompted.iter().any(|(a, t)| a == agent_id && *t == at) {
        return false;
    }
    if prompted.len() >= MAX_PROMPTED {
        prompted.pop_front();
    }
    prompted.push_back((agent_id.to_owned(), at));
    true
}

/// A failed subagent no retry can bring back: its id, agent id and why (`resumed`, `replaced`,
/// `ended`, `forgotten` or `not_retryable`).
struct Gone {
    id: String,
    agent_id: Option<String>,
    why: &'static str,
}

/// Most subagents a chat remembers as no longer retryable.
const MAX_GONE: usize = 64;

/// Remembers in a chat's `gone` that its subagent `id` can no longer be retried, and why.
fn note_gone(gone: &mut VecDeque<Gone>, id: &str, agent_id: Option<&str>, why: &'static str) {
    gone.retain(|g| g.id != id);
    if gone.len() >= MAX_GONE {
        gone.pop_front();
    }
    gone.push_back(Gone { id: id.to_owned(), agent_id: agent_id.map(str::to_owned), why });
}

/// One logged state of a subagent at `at` (Unix ms), into `since`, when its run of failures
/// began: the first `failed` starts it, a resume (`running`) keeps it, any other end clears it.
fn note_run(since: &mut u64, state: Option<&str>, at: u64) {
    match state {
        Some("failed") if *since == 0 => *since = at,
        Some("failed" | "running") | None => {}
        Some(_) => *since = 0,
    }
}

/// What the settle of a chat's open retries read of one subagent (`settle_subagent_retries`).
#[derive(Default)]
struct Settled {
    state: Value,
    agent_id: Value,
    task: Value,
    error: Value,
    /// acpmux's last entry for it left a retry waiting or in flight.
    open: bool,
    /// Attempts fired at it by then: an in-flight attempt counts, a waiting one not yet.
    attempts: usize,
    /// When its run of transient failures began (Unix ms; 0: none read): the first `failed`
    /// update since it last ended any other way. Its outage's horizon counts from here.
    since: u64,
}

#[derive(Default)]
struct Sub {
    name: Option<String>,
    /// Attempts fired at it so far.
    attempts: usize,
    failed: Option<Failure>,
    /// When the failure its attempts answer began (Unix ms): a resume that fails again keeps
    /// it, so an outage's horizon counts from the first failure, not the latest.
    since: Option<u64>,
    /// The agent id of a resume only Claude Code's raw `task_started` showed (the translator
    /// forgot the agent): its raw `task_notification` then ends it here.
    raw_agent: Option<String>,
}

#[derive(Clone)]
struct Failure {
    agent_id: String,
    error: String,
    reason: &'static str,
    /// When it failed, in Unix ms.
    at: u64,
    /// Stopped or given up: no automatic attempt comes (counted against [`MAX_FAILED`]).
    idle: bool,
    wait: Option<Wait>,
}

/// One attempt, from its scheduling until its prompt's turn ends. Told apart by `wake`.
#[derive(Clone)]
struct Wait {
    attempt: usize,
    of: usize,
    next_at: u64,
    prompt_id: String,
    wake: Arc<Notify>,
    /// Its prompt went out.
    fired: bool,
    /// When it fired, in Unix ms.
    fired_at: u64,
    /// A person's retry fired it (`manual.rs`).
    manual: bool,
}

impl Wait {
    fn is(&self, other: &Wait) -> bool {
        Arc::ptr_eq(&self.wake, &other.wake)
    }
}

/// What became of one retry, logged as its `subagent_retry` record and subagent update.
struct Step<'a> {
    outcome: &'a str,
    state: &'a str,
    retry: Value,
    retryable: bool,
    extra: Value,
}

impl Retries {
    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// One logged change at a time (see [`Retries`]).
    fn steps(&self) -> std::sync::MutexGuard<'_, ()> {
        self.1.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Starts the chat's turn of `prompt_id` (`start`), unless it is a retry prompt whose retry
    /// was skipped since it went out, or a `retry` prompt (its provenance says so) no attempt of
    /// this daemon sent: one a restart or a move restored from the queue, whose retry is gone.
    /// Then the refusal. Under the lock a skip takes, so a skip either comes first and the
    /// prompt never starts, or finds it started.
    pub(super) fn start(
        &self,
        session_id: &str,
        prompt_id: &str,
        retry: bool,
        start: impl FnOnce(),
    ) -> Result<(), RpcError> {
        let all = self.lock();
        let sent = all.sent.get(&(session_id.to_owned(), prompt_id.to_owned()));
        if sent == Some(&true) || (retry && sent.is_none()) {
            return Err(RpcError::invalid_params(
                "subagent_retry.skipped: the subagent was resumed, replaced or stopped, or the \
                 daemon restarted",
            )
            .with_data(json!({"reason": "subagent_retry.skipped"})));
        }
        start();
        Ok(())
    }
}

/// Whether the chat closes or closed: `Hub::kill` sets `closing` before it takes the retries.
fn closing(session: &Session) -> bool {
    session.closing.load(Ordering::SeqCst) || session.status() == SessionStatus::Closed
}

/// Past [`MAX_FAILED`] stopped or given-up failed subagents, the oldest ones, taken.
fn forget_oldest(subs: &mut HashMap<String, Sub>) -> Vec<(String, Failure)> {
    let mut idle: Vec<(u64, String)> = subs
        .iter()
        .filter_map(|(id, s)| Some((s.failed.as_ref().filter(|f| f.idle)?.at, id.clone())))
        .collect();
    idle.sort();
    let over = idle.len().saturating_sub(MAX_FAILED);
    idle.into_iter()
        .take(over)
        .filter_map(|(_, id)| Some((id.clone(), subs.remove(&id)?.failed?)))
        .collect()
}

/// The error as the prompt quotes it, at most [`MAX_ERROR_CHARS`].
fn clip_error(error: &str) -> String {
    error.chars().take(MAX_ERROR_CHARS).collect()
}

/// A queued resume as a queue list names it (`QueuedPromptSummary.subagentRetry`): from its
/// `subagent_retry` provenance, else `None` (any other prompt, or one an edit made the person's).
pub(super) fn listed(
    provenance: Option<&Value>,
) -> Option<crate::protocol::session::QueuedSubagentRetry> {
    let p = provenance.filter(|p| is_retry(Some(p)))?;
    let text =
        |k: &str| p.get(k).and_then(Value::as_str).filter(|v| !v.is_empty()).map(str::to_owned);
    Some(crate::protocol::session::QueuedSubagentRetry {
        agent_id: text("agentId")?,
        name: text("name"),
        error: text("error"),
    })
}

/// Whether a retry prompt's `result` says its turn ended well (`end_turn`): its agent answered
/// it. A turn that failed (an error), was cut or cancelled did not: its attempt is retried.
fn declined(result: &Result<Value, RpcError>) -> bool {
    matches!(result, Ok(v) if v.get("stopReason").and_then(Value::as_str) == Some("end_turn"))
}

/// The prompt the parent's agent gets.
fn retry_text(name: Option<&str>, agent_id: &str, error: &str) -> String {
    let name = name.map(|n| format!("\"{n}\" ")).unwrap_or_default();
    let error = clip_error(error);
    format!(
        "Your subagent {name}(agent id {agent_id}) failed on a transient upstream error \
         ({error}). Resume it with SendMessage to \"{agent_id}\": it picks up from its \
         transcript. Start a new subagent for its task only if that resume fails. If it is \
         already running again, you already resumed or replaced it, or you stopped it on \
         purpose, do nothing: you are not asked again."
    )
}

/// Longest wait an error's own `retry after` sets for one attempt: the longest configured
/// attempt wait (`autoResumeDelaysMs`).
const MAX_HINTED_WAIT_MS: u64 = 3_600_000;

/// The wait before attempt `attempts + 1`: the configured `delay`, staggered per chat, or the
/// failure's own `retry after Ss` when later (jittered as a turn's capacity continuation, at
/// most [`MAX_HINTED_WAIT_MS`]).
#[cfg(test)]
fn retry_wait(delay: u64, failure: &Failure, session_id: &str, attempts: usize) -> u64 {
    let base = super::auto_resume::staggered(delay, session_id);
    with_reset_hint(base, failure, session_id, attempts, crate::store::now_ms())
}

/// `base` (an attempt's staggered wait), or longer when `failure`'s error names when the
/// upstream is back (a retry-after or reset time), capped at `MAX_HINTED_WAIT_MS`.
fn with_reset_hint(
    base: u64,
    failure: &Failure,
    session_id: &str,
    attempts: usize,
    now: u64,
) -> u64 {
    use crate::protocol::session::RetryReason;
    let reset = super::auto_resume::reset_hint::reset_at(&failure.error, None, now);
    let reason =
        if failure.reason == "capacity" { RetryReason::Capacity } else { RetryReason::Transport };
    let key = format!("{session_id}#subagent#{attempts}");
    let reset = super::auto_resume::jittered_reset(reason, reset, now, &key);
    let hinted = reset.map_or(0, |at| at.saturating_sub(now)).min(MAX_HINTED_WAIT_MS);
    base.max(hinted)
}

/// The prompt the parent's agent gets once the automatic resumes of its subagent are used up.
fn given_up_text(name: Option<&str>, agent_id: &str, error: &str, attempts: usize) -> String {
    let name = name.map(|n| format!("\"{n}\" ")).unwrap_or_default();
    let error = clip_error(error);
    format!(
        "Your subagent {name}(agent id {agent_id}) failed for good: {attempts} automatic \
         resumes did not bring it back from a transient upstream error ({error}). Its work is \
         not done. Resume it once more (SendMessage, to its agent id), or start a new \
         subagent for its task, or report that task as failed to whoever asked for it. If it \
         is already running again, or you already resumed or replaced it, do nothing."
    )
}

impl Hub {
    /// Reads one live update's subagent changes (`_meta.acpmux.subagents`, after the tap logged
    /// it): names, resumes, ends and failures of the chat's own subagents.
    pub(super) fn observe_subagents(self: &Arc<Self>, session: &Arc<Session>, events: &[Value]) {
        let _steps = self.subagent_retries.steps();
        // A chat that closes retries nothing more. Checked once, under `steps`: close then
        // either came first, or drains what this change left.
        if closing(session) {
            return;
        }
        // A stopped one's Resume (`subagent_resume.rs`).
        self.observe_resumable(session, events);
        self.observe_entries(session, events);
    }

    /// [`Hub::observe_subagents`], its caller holding `steps` and having seen the chat open.
    fn observe_entries(self: &Arc<Self>, session: &Arc<Session>, events: &[Value]) {
        let mut skipped = Vec::new();
        let mut schedule = Vec::new();
        {
            let mut all = self.subagent_retries.lock();
            let all = &mut *all;
            let subs = all.subs.entry(session.id.clone()).or_default();
            let gone = all.gone.entry(session.id.clone()).or_default();
            for e in events.iter().filter(|e| e.get("parent").is_some_and(Value::is_null)) {
                // acpmux's own retry and resume updates (`log_step`, `subagent_resume.rs`)
                // change nothing.
                if e.get("retryable").is_some() || e.get("resumable").is_some() {
                    continue;
                }
                let text = |k: &str| e.get(k).and_then(Value::as_str).filter(|v| !v.is_empty());
                let (Some(id), Some(state)) = (text("id"), text("state")) else { continue };
                let name = text("task").or(text("name"));
                match state {
                    "running" => {
                        let new = !subs.contains_key(id);
                        let sub = subs.entry(id.to_owned()).or_default();
                        sub.name = name.map(str::to_owned).or(sub.name.take());
                        // The translator knows it: its updates end it.
                        sub.raw_agent = None;
                        let name = sub.name.clone();
                        // It runs again: resumed.
                        if let Some(f) = sub.failed.take() {
                            skipped.push((id.to_owned(), f, "resumed", "running", false));
                        }
                        // A new one of a failed one's name replaces it.
                        if new && name.is_some() {
                            let replaced: Vec<String> = subs
                                .iter()
                                .filter(|(other, s)| *other != id && s.name == name)
                                .filter(|(_, s)| s.failed.is_some())
                                .map(|(other, _)| other.clone())
                                .collect();
                            for other in replaced {
                                if let Some(f) = subs.remove(&other).and_then(|s| s.failed) {
                                    skipped.push((other, f, "replaced", "failed", false));
                                }
                            }
                        }
                    }
                    "failed" => {
                        let mut sub = subs.remove(id).unwrap_or_default();
                        // Its failure may name it where no `running` update did (cmux#52916).
                        sub.name = name.map(str::to_owned).or(sub.name.take());
                        // Failed again: its new failure's update follows.
                        if let Some(f) = sub.failed.take().filter(|f| f.wait.is_some()) {
                            skipped.push((id.to_owned(), f, "superseded", "failed", false));
                        }
                        let error = text("error").unwrap_or_default();
                        let reason = super::turn_errors::transient_cause(error);
                        if let (Some(agent_id), Some(reason)) = (text("agentId"), reason) {
                            // An attempt's resume failed again: the same outage, its horizon
                            // unmoved (each new failure restarting it retried for good).
                            let at = sub
                                .since
                                .filter(|_| sub.attempts > 0)
                                .unwrap_or_else(crate::store::now_ms);
                            sub.since = Some(at);
                            sub.failed = Some(Failure {
                                agent_id: agent_id.to_owned(),
                                error: error.to_owned(),
                                reason,
                                at,
                                idle: false,
                                wait: None,
                            });
                            subs.insert(id.to_owned(), sub);
                            schedule.push(id.to_owned());
                            gone.retain(|g| g.id != id);
                        } else {
                            // A bad request, a sign-in failure, or no agent id to resume it by.
                            note_gone(gone, id, text("agentId"), "not_retryable");
                        }
                    }
                    // Completed, cancelled or gone: nothing more to retry.
                    _ => {
                        match subs.remove(id).and_then(|s| s.failed) {
                            Some(f) => skipped.push((id.to_owned(), f, "ended", state, false)),
                            // Resumed earlier, it ended since.
                            None => {
                                if let Some(g) = gone.iter_mut().find(|g| g.id == id) {
                                    g.why = "ended";
                                }
                            }
                        }
                    }
                }
            }
        }
        for (id, failure, why, state, retryable) in skipped {
            self.skip_wait(session, &id, failure, why, state, retryable);
        }
        for id in schedule {
            let (hub, session) = (self.clone(), session.clone());
            tokio::spawn(async move { hub.schedule_subagent_retry(&session, &id).await });
        }
    }

    /// Claude Code's raw task lines. A `task_started` for a failed subagent's agent id is
    /// SendMessage's resume: it runs again, also when the translator forgot the agent and says
    /// nothing. For such a forgotten one, its later `task_notification` ends it here: failed
    /// (retried again when transient), or completed.
    pub(super) fn observe_task_line(self: &Arc<Self>, session: &Arc<Session>, line: &Value) {
        let text = |k: &str| line.get(k).and_then(Value::as_str).filter(|v| !v.is_empty());
        let (Some(subtype), Some(task)) = (text("subtype"), text("task_id")) else { return };
        let _steps = self.subagent_retries.steps();
        // As in `observe_subagents`: once, under `steps`.
        if closing(session) {
            return;
        }
        match subtype {
            "task_started" => {
                let resumed: Vec<(String, Failure)> = {
                    let mut all = self.subagent_retries.lock();
                    let Some(subs) = all.subs.get_mut(&session.id) else { return };
                    subs.iter_mut()
                        .filter_map(|(id, s)| {
                            let failed = s.failed.take_if(|f| f.agent_id == task)?;
                            // Until the translator says it runs (`observe_entries`).
                            s.raw_agent = Some(task.to_owned());
                            Some((id.clone(), failed))
                        })
                        .collect()
                };
                for (id, failure) in resumed {
                    self.skip_wait(session, &id, failure, "resumed", "running", false);
                }
            }
            "task_notification" => {
                let ended = {
                    let mut all = self.subagent_retries.lock();
                    let Some(subs) = all.subs.get_mut(&session.id) else { return };
                    let found = subs.iter_mut().find(|(_, s)| s.raw_agent.as_deref() == Some(task));
                    let Some((id, sub)) = found else { return };
                    sub.raw_agent = None;
                    (id.clone(), sub.name.clone())
                };
                let (id, name) = ended;
                let state = match text("status") {
                    Some("failed") => "failed",
                    Some("completed") => "completed",
                    _ => "cancelled",
                };
                let error = text("summary").unwrap_or_default();
                let transient =
                    state == "failed" && super::turn_errors::transient_cause(error).is_some();
                let none = Failure {
                    agent_id: task.to_owned(),
                    error: String::new(),
                    reason: "",
                    at: 0,
                    idle: true,
                    wait: None,
                };
                // Its end, as the translator would have said it.
                self.log_entry(session, &id, &none, state, Value::Null, transient);
                let entry = json!({"id": id, "parent": null, "state": state, "task": name,
                    "agentId": task, "error": error});
                self.observe_entries(session, &[entry]);
            }
            _ => {}
        }
    }

    /// A subagent retry's prompt about to start (`turns.rs`, holding the chat's turn slot):
    /// while Claude Code runs a turn of its own (one it started for a task notification after
    /// the prompt was queued), the prompt waits for that turn's end rather than land in it. It
    /// rechecks at each of the hub's records and goes on at that turn's `result` or the host's
    /// exit, when the retry is skipped (`Hub::start_turn` then refuses it) or when the chat
    /// closes. Any other prompt goes on at once.
    pub(super) async fn hold_retry_start(&self, session: &Session, prompt_id: &str) {
        let key = (session.id.clone(), prompt_id.to_owned());
        let mut events = self.events.control.subscribe();
        loop {
            let pending = self.subagent_retries.lock().sent.get(&key) == Some(&false);
            if !pending || !session.harness_turn.load(Ordering::SeqCst) || closing(session) {
                return;
            }
            if let Err(tokio::sync::broadcast::error::RecvError::Closed) = events.recv().await {
                return;
            }
        }
    }

    /// Stop (`closed`: close) ends every retry the chat's subagents wait for, and takes back a
    /// sent one still queued.
    pub(super) fn stop_subagent_retries(&self, session: &Arc<Session>, closed: bool) {
        let _steps = self.subagent_retries.steps();
        let waits: Vec<(String, Failure)> = {
            let mut all = self.subagent_retries.lock();
            let mut waits = Vec::new();
            if closed {
                all.gone.remove(&session.id);
                // Every failure goes, waiting or not: each entry then says it can't be retried.
                for (id, sub) in all.subs.remove(&session.id).into_iter().flatten() {
                    if let Some(f) = sub.failed {
                        waits.push((id, f));
                    }
                }
            } else {
                // Waiting, or failed a moment ago with its first wait not planned yet.
                for (id, sub) in all.subs.get_mut(&session.id).into_iter().flatten() {
                    if let Some(f) = sub.failed.as_mut().filter(|f| !f.idle) {
                        waits.push((id.clone(), f.clone()));
                        f.wait = None;
                        f.idle = true;
                    }
                }
            }
            waits
        };
        let why = if closed { "closed" } else { "stopped" };
        for (id, failure) in waits {
            // After a Stop a person can still retry it; not after close.
            self.skip_wait(session, &id, failure, why, "failed", !closed);
        }
        if closed {
            // Nothing of a closed chat resumes (`subagent_resume.rs`).
            self.forget_resumable(session);
            // Every entry it logged is settled now.
            self.set_retry_open(session, false);
        } else {
            self.forget_past_limit(session);
        }
    }

    /// The chat's log entries say a retry waits or is in flight (`open`), or none does: kept in
    /// its saved meta for the next load ([`Hub::settle_subagent_retries`]). Saved on a change
    /// only.
    fn set_retry_open(&self, session: &Session, open: bool) {
        let changed = {
            let mut meta = session.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            std::mem::replace(&mut meta.subagent_retry_open, open) != open
        };
        if changed {
            self.save_meta(session);
        }
    }

    /// At a chat's load (`log_load.rs`) or its arrival from another daemon (`transfer.rs`):
    /// each subagent whose last entry acpmux logged has a retry waiting or in flight gets one
    /// more entry, `retry` and `retryInFlight` null and `retryable: false`, in its last state.
    /// That retry was this daemon's (or the source's) and is gone: a person's retry of it now
    /// answers `retry.unknown_subagent`. Read only when the saved meta says an entry may be
    /// open (a close settles its chat's; one the daemon stopped in the middle of is settled
    /// here too). A log that cannot be read keeps the mark, for the next load.
    pub(super) fn settle_subagent_retries(&self, session: &Session) {
        let open = session.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !open.subagent_retry_open {
            return;
        }
        drop(open);
        // Each subagent's last state, agent id, task (its name) and error, and whether acpmux's
        // last entry left it open.
        let mut subs: HashMap<String, Settled> = HashMap::new();
        let kinds = ["subagent_state_update", "subagent_spawned"];
        let scanned =
            self.scan_for_rebuild_off(session, &kinds, &mut |e: crate::store::EventRecord| {
                let entries =
                    e.msg.pointer("/params/_meta/acpmux/subagents").and_then(Value::as_array);
                for entry in entries.into_iter().flatten() {
                    let Some(id) = entry.get("id").and_then(Value::as_str) else { continue };
                    let sub = subs.entry(id.to_owned()).or_default();
                    // A spawn only names the subagent: its `running` is no state to settle.
                    let spawn = e.kind == "subagent_spawned";
                    note_run(&mut sub.since, entry.get("state").and_then(Value::as_str), e.at);
                    for (key, slot) in [
                        ("state", &mut sub.state),
                        ("agentId", &mut sub.agent_id),
                        ("error", &mut sub.error),
                    ] {
                        if spawn && key != "agentId" {
                            continue;
                        }
                        if let Some(v) = entry.get(key).filter(|v| v.is_string()) {
                            *slot = v.clone();
                        }
                    }
                    if let Some(v) = ["task", "name"].into_iter().find_map(|k| {
                        entry.get(k).filter(|v| v.as_str().is_some_and(|s| !s.trim().is_empty()))
                    }) {
                        sub.task = v.clone();
                    }
                    if entry.get("retryable").is_some() {
                        let set = |k: &str| entry.get(k).is_some_and(|v| !v.is_null());
                        sub.open = set("retry") || set("retryInFlight");
                        let attempt =
                            |k: &str| entry.pointer(k).and_then(Value::as_u64).map(|a| a as usize);
                        if let Some(a) = attempt("/retryInFlight/attempt") {
                            sub.attempts = a;
                        } else if let Some(a) = attempt("/retry/attempt") {
                            sub.attempts = a.saturating_sub(1);
                        }
                    }
                }
                true
            });
        if let Err(e) = scanned {
            tracing::warn!(session = %session.id, "settling subagent retries: {e}");
            return;
        }
        // A copy's first start resumes nothing (`clone_boot.rs`); a closed chat nothing either.
        let can_rearm = self.clone_of().is_none() && session.status() != SessionStatus::Closed;
        let mut rearmed = 0;
        for (id, sub) in subs.into_iter().filter(|(_, s)| s.open) {
            let state = sub.state.as_str().unwrap_or("failed").to_owned();
            if can_rearm && state == "failed" && self.rearm(session, &id, &sub) {
                rearmed += 1;
                continue;
            }
            // An end written after the fact (`recovered`), with what names it and why it failed:
            // a pane that never read its spawn (an older page) draws nothing for it, and one that
            // did keeps its line, now with no retry to wait for (cmux#52916: two "Subagent Failed
            // 0s" lines, nameless and reasonless, under a reply after a restart).
            let mut entry = json!({"id": id, "parent": null, "state": state,
                "agentId": sub.agent_id, "retry": null, "retryInFlight": null,
                "retryable": false, "recovered": true});
            if let Some(fields) = entry.as_object_mut() {
                if !sub.task.is_null() {
                    fields.insert("task".into(), sub.task);
                }
                if !sub.error.is_null() {
                    fields.insert("error".into(), sub.error);
                }
            }
            self.append_entry(session, &id, &state, entry);
        }
        // A re-armed one is open until its next attempt is planned and logged.
        self.set_retry_open(session, rearmed > 0);
    }

    /// Puts a failed subagent the restart cut its retry off from back among the chat's retries,
    /// with the attempts its log says were fired, and logs its entry re-armed. False (nothing
    /// done) when its failure is not transient or names no agent id.
    fn rearm(&self, session: &Session, id: &str, sub: &Settled) -> bool {
        let (Some(agent_id), Some(error)) = (sub.agent_id.as_str(), sub.error.as_str()) else {
            return false;
        };
        let Some(reason) = super::turn_errors::transient_cause(error) else { return false };
        let name = sub.task.as_str().map(str::to_owned);
        // The horizon counts from its first failure, not from this load: a daemon restarted
        // every few hours would otherwise retry an outage's subagent for good.
        let at = if sub.since > 0 { sub.since } else { crate::store::now_ms() };
        let failure = Failure {
            agent_id: agent_id.to_owned(),
            error: error.to_owned(),
            reason,
            at,
            idle: false,
            wait: None,
        };
        {
            let mut all = self.subagent_retries.lock();
            let subs = all.subs.entry(session.id.clone()).or_default();
            subs.insert(
                id.to_owned(),
                Sub {
                    name,
                    attempts: sub.attempts,
                    failed: Some(failure),
                    since: Some(at),
                    raw_agent: None,
                },
            );
        }
        let mut entry = json!({"id": id, "parent": null, "state": "failed",
            "agentId": agent_id, "retry": null, "retryInFlight": null,
            "retryable": true, "recovered": true, "rearmed": true, "error": error});
        if let (Some(fields), false) = (entry.as_object_mut(), sub.task.is_null()) {
            fields.insert("task".into(), sub.task.clone());
        }
        self.append_entry(session, id, "failed", entry);
        let msg = json!({"subagentId": id, "agentId": agent_id, "reason": reason,
            "outcome": "rearmed", "attempt": sub.attempts});
        self.append(session, "mux", "subagent_retry", msg);
        true
    }

    /// Once a loaded chat's queue resumes (`queue.rs`): schedules the next attempt at each
    /// failed subagent its load re-armed ([`Hub::settle_subagent_retries`]). Any other call
    /// finds none waiting to be planned, or plans it once (`plan_retry` holds `steps`).
    pub(super) fn rearm_subagent_retries(self: &Arc<Self>, session: &Arc<Session>) {
        let ids: Vec<String> = {
            let all = self.subagent_retries.lock();
            let subs = all.subs.get(&session.id).into_iter().flatten();
            subs.filter(|(_, s)| s.failed.as_ref().is_some_and(|f| f.wait.is_none() && !f.idle))
                .map(|(id, _)| id.clone())
                .collect()
        };
        for id in ids {
            let (hub, session) = (self.clone(), session.clone());
            self.scope.spawn_until_cancelled("subagent-retry-rearm", async move {
                hub.wait_startup().await;
                hub.schedule_subagent_retry(&session, &id).await;
            });
        }
    }

    /// Tells the parent chat's agent that its subagent was given up after `attempts` automatic
    /// resumes: one prompt, `subagent_failed` provenance (see the module docs).
    fn tell_given_up(
        self: &Arc<Self>,
        session: &Arc<Session>,
        id: &str,
        failure: &Failure,
        attempts: usize,
        name: Option<String>,
    ) {
        let provenance = json!({"kind": FAILED_KIND, "subagentId": id,
            "agentId": failure.agent_id, "attempts": attempts, "reason": failure.reason,
            "error": clip_error(&failure.error)});
        let opts = PromptOptions { provenance: Some(provenance), ..PromptOptions::default() };
        let text = given_up_text(name.as_deref(), &failure.agent_id, &failure.error, attempts);
        let (hub, session) = (self.clone(), session.clone());
        self.scope.spawn_until_cancelled("subagent-retry-given-up", async move {
            let blocks = vec![json!({"type": "text", "text": text})];
            if let Err(e) = hub.prompt_with(&session, blocks, "acpmux", false, opts).await {
                tracing::warn!(session = %session.id, "subagent given up: {}", e.message);
            }
        });
    }

    /// After `restore_queue` (a restart's load, its second pass after adoption, or a chat moved
    /// or imported here): every subagent retry prompt in the queue that no attempt of this
    /// daemon sent leaves it, `queue_removed` with reason `subagent_retry`. Its wait was not
    /// persisted, so nothing takes it out when its subagent runs again or ends (`skip_wait`),
    /// and a queue a failed turn paused never brings it to its start, where [`Retries::start`]
    /// would refuse it: it would sit in the queue for good. The removal is logged, so the next
    /// load does not restore it again.
    pub(super) fn drop_unsent_subagent_retries(&self, session: &Arc<Session>) {
        let queued: Vec<String> = session
            .queue()
            .into_iter()
            .filter(|q| is_retry(q.run.provenance.as_ref()))
            .map(|q| q.prompt_id)
            .collect();
        if queued.is_empty() {
            return;
        }
        // One this daemon sent and has not skipped is still its attempt's.
        let unsent: Vec<String> = {
            let all = self.subagent_retries.lock();
            queued
                .into_iter()
                .filter(|id| all.sent.get(&(session.id.clone(), id.clone())) != Some(&false))
                .collect()
        };
        for prompt_id in unsent {
            self.remove_queued_because(session, &prompt_id, Some(PROVENANCE_KIND));
        }
    }

    /// Forgets the chat's oldest failures past [`MAX_FAILED`] no retry waits for: each entry
    /// then says it can't be retried. The caller holds `steps`.
    fn forget_past_limit(&self, session: &Arc<Session>) {
        let forgotten = match self.subagent_retries.lock().subs.get_mut(&session.id) {
            Some(subs) => forget_oldest(subs),
            None => return,
        };
        for (id, failure) in forgotten {
            self.skip_wait(session, &id, failure, "forgotten", "failed", false);
        }
    }

    /// Schedules the first attempt at a failed subagent and runs it, and the ones after it.
    async fn schedule_subagent_retry(self: &Arc<Self>, session: &Arc<Session>, id: &str) {
        let delays = self.retry_delays().await;
        if let Some((wait, delay)) = self.plan_retry(session, id, &delays) {
            self.run_subagent_retry(session, id, wait, delay).await;
        }
    }

    /// `autoResumeDelaysMs`, else the Settings waits (`agents.autoRetry.*`), else the default.
    async fn retry_delays(&self) -> Vec<u64> {
        let configured = self.config.read().await.auto_resume_delays_ms.clone();
        super::auto_resume::effective_delays(configured)
    }

    /// Whether the failure waiting for its next attempt needs none: its helper was dismissed or
    /// finished (helper_stall's state), or its failure already got a prompt. Then it is idle.
    fn stand_down_repeat(&self, session: &Session, id: &str) -> bool {
        let claude = session.meta().agent_session_id.map(|s| s.to_string()).unwrap_or_default();
        let mut all = self.subagent_retries.lock();
        let all = &mut *all;
        let Some(failed) = all.subs.get_mut(&session.id).and_then(|s| s.get_mut(id)) else {
            return false;
        };
        let Some(f) = failed.failed.as_mut().filter(|f| f.wait.is_none() && !f.idle) else {
            return false;
        };
        let prompted = all.prompted.iter().any(|(a, t)| *a == f.agent_id && *t == f.at);
        if prompted || stood_down(&claude, &f.agent_id).is_some() {
            f.idle = true;
            return true;
        }
        false
    }

    /// Records the next attempt's wait and logs it (`scheduled`, or `exhausted` past the
    /// configured attempts): the wait and its delay in ms.
    fn plan_retry(
        self: &Arc<Self>,
        session: &Arc<Session>,
        id: &str,
        delays: &[u64],
    ) -> Option<(Wait, u64)> {
        let _steps = self.subagent_retries.steps();
        if closing(session) {
            return None;
        }
        if self.stand_down_repeat(session, id) {
            return None;
        }
        let (failure, wait, delay) = {
            let mut all = self.subagent_retries.lock();
            let sub = all.subs.get_mut(&session.id)?.get_mut(id)?;
            let attempts = sub.attempts;
            let failure = sub.failed.as_mut().filter(|f| f.wait.is_none() && !f.idle)?;
            let now = crate::store::now_ms();
            // An outage's attempts count on past the configured ones (as a cut turn's do).
            let of = if waits_out(failure, delays) {
                delays.len().max(attempts + 1)
            } else {
                delays.len()
            };
            let delay = match attempt_delay(failure, attempts, delays, &session.id, now)
                .map(|delay| with_reset_hint(delay, failure, &session.id, attempts, now))
            {
                Some(delay) => delay,
                None => {
                    failure.idle = true;
                    let failure = failure.clone();
                    let name = sub.name.clone();
                    drop(all);
                    self.tell_given_up(session, id, &failure, attempts, name);
                    let extra = json!({"attempt": attempts, "of": of});
                    self.log_step(
                        session,
                        id,
                        &failure,
                        Step {
                            outcome: "exhausted",
                            state: "failed",
                            retry: Value::Null,
                            // The automatic attempts end; a person's retry still works.
                            retryable: true,
                            extra,
                        },
                    );
                    self.forget_past_limit(session);
                    return None;
                }
            };
            let next_at = now + delay;
            let tool = id.rsplit('/').next().unwrap_or(id);
            let wait = Wait {
                attempt: attempts + 1,
                of,
                next_at,
                prompt_id: format!("subagent-retry-{tool}-{}-{next_at}", attempts + 1),
                wake: Arc::new(Notify::new()),
                fired: false,
                fired_at: 0,
                manual: false,
            };
            failure.wait = Some(wait.clone());
            (failure.clone(), wait, delay)
        };
        let retry = json!({"attempt": wait.attempt, "of": wait.of, "reason": failure.reason,
            "nextAt": wait.next_at});
        let extra = json!({"attempt": wait.attempt, "of": wait.of, "nextAt": wait.next_at,
            "promptId": wait.prompt_id});
        self.log_step(
            session,
            id,
            &failure,
            Step { outcome: "scheduled", state: "failed", retry, retryable: true, extra },
        );
        Some((wait, delay))
    }

    /// Runs `wait`, and the attempts after it while its prompt's turn ends with the subagent
    /// still failed (the agent did not resume it).
    async fn run_subagent_retry(
        self: &Arc<Self>,
        session: &Arc<Session>,
        id: &str,
        mut wait: Wait,
        mut delay: u64,
    ) {
        while self.attempt_retry(session, id, &wait, delay).await {
            let delays = self.retry_delays().await;
            let Some((next, next_delay)) = self.plan_retry(session, id, &delays) else {
                return;
            };
            (wait, delay) = (next, next_delay);
        }
    }

    /// Waits out `delay` (or a wake), and Claude Code's own turn, then sends the prompt and
    /// waits for its turn. True when that turn ended with the subagent still failed.
    async fn attempt_retry(
        self: &Arc<Self>,
        session: &Arc<Session>,
        id: &str,
        wait: &Wait,
        delay: u64,
    ) -> bool {
        tokio::select! {
            _ = tokio::time::sleep(Duration::from_millis(delay)) => {}
            _ = wait.wake.notified() => {}
        }
        // Subscribed before the check: no change between them is missed.
        let mut events = self.events.control.subscribe();
        loop {
            if !self.still_waiting(session, id, wait) {
                return false; // Skipped, and logged, by what took it.
            }
            if let Some(why) = self.waiting_stood_down(session, id) {
                let _steps = self.subagent_retries.steps();
                if let Some(f) = self.take_wait(session, id, wait) {
                    self.skip_wait(session, id, f, why, "failed", false);
                }
                return false;
            }
            if closing(session) || session.moving().is_some() {
                let _steps = self.subagent_retries.steps();
                if let Some(f) = self.take_wait(session, id, wait) {
                    self.skip_wait(session, id, f, "closed", "failed", false);
                }
                return false;
            }
            // Claude Code's own turn (no acpmux turn shows it), or a turn continuation that may
            // still fire. A turn acpmux runs is not waited for: the prompt queues behind it.
            let own_turn = session.harness_turn.load(Ordering::SeqCst) && session.turn().is_none();
            if !own_turn && !self.continuation_pending(session) {
                break;
            }
            // Its end is a record (`turn_result`, the harness's `result`, an exit): checked
            // again at each of the hub's records, or when Stop, close or a resume wakes it.
            tokio::select! {
                got = events.recv() => {
                    if matches!(got, Err(tokio::sync::broadcast::error::RecvError::Closed)) {
                        return false;
                    }
                }
                _ = wait.wake.notified() => {}
            }
        }
        drop(events);
        let fired = {
            let _steps = self.subagent_retries.steps();
            let fired = self.fire_wait(session, id, wait);
            if let Some((failure, _)) = &fired {
                let extra =
                    json!({"attempt": wait.attempt, "of": wait.of, "promptId": wait.prompt_id});
                let retry = Value::Null;
                let step =
                    Step { outcome: "fired", state: "failed", retry, retryable: true, extra };
                self.log_step(session, id, failure, step);
            }
            fired
        };
        let Some((failure, name)) = fired else { return false };
        let provenance = json!({"kind": PROVENANCE_KIND, "subagentId": id,
            "agentId": failure.agent_id, "attempt": wait.attempt});
        let opts = PromptOptions { provenance: Some(provenance), ..PromptOptions::default() };
        let result =
            self.send_attempt(session, id, wait, &failure, name.as_deref(), opts, None).await;
        if let Err(e) = &result {
            tracing::warn!(session = %session.id, subagent = id, "subagent retry: {}", e.message);
        }
        if declined(&result) {
            self.end_declined(session, id, wait);
            return false;
        }
        self.end_attempt(session, id, wait)
    }

    /// The sent `wait`'s turn ended well with its subagent still failed: the agent read the
    /// prompt and left it stopped (on purpose: a helper it dismissed or no longer needs). Its
    /// automatic attempts end there (`declined`), as after a Stop; a person's retry still
    /// works. Not when the wait is no longer the subagent's (it ran again, or failed anew).
    fn end_declined(&self, session: &Arc<Session>, id: &str, wait: &Wait) {
        let _steps = self.subagent_retries.steps();
        let taken = {
            let mut all = self.subagent_retries.lock();
            all.sent.remove(&(session.id.clone(), wait.prompt_id.clone()));
            let failed = all
                .subs
                .get_mut(&session.id)
                .and_then(|s| s.get_mut(id))
                .and_then(|s| s.failed.as_mut())
                .filter(|f| f.wait.as_ref().is_some_and(|w| w.is(wait)));
            failed.map(|f| {
                f.wait = None;
                f.idle = true;
                f.clone()
            })
        };
        let Some(failure) = taken else { return };
        let extra = json!({"attempt": wait.attempt, "of": wait.of, "promptId": wait.prompt_id});
        let step = Step {
            outcome: "declined",
            state: "failed",
            retry: Value::Null,
            retryable: true,
            extra,
        };
        self.log_step(session, id, &failure, step);
        self.forget_past_limit(session);
    }

    /// The sent `wait`'s prompt answered: no longer refused at its start. Whether the wait is
    /// still the subagent's (its turn ended with it still failed), taken.
    fn end_attempt(&self, session: &Session, id: &str, wait: &Wait) -> bool {
        let sent = (session.id.clone(), wait.prompt_id.clone());
        self.subagent_retries.lock().sent.remove(&sent);
        self.take_wait(session, id, wait).is_some()
    }

    /// Sends fired `wait`'s prompt under `opts` (its rules and provenance) and waits for its
    /// turn, telling `accepted` once the prompt is recorded: the prompt's outcome.
    #[allow(clippy::too_many_arguments)]
    async fn send_attempt(
        self: &Arc<Self>,
        session: &Arc<Session>,
        id: &str,
        wait: &Wait,
        failure: &Failure,
        name: Option<&str>,
        mut opts: PromptOptions,
        accepted: Option<Box<dyn FnOnce(Value) + Send>>,
    ) -> Result<Value, RpcError> {
        // Stop, close or a resume between the fire and the queue: taken back from the queue.
        let (hub, owner, sub, sent) = (self.clone(), session.clone(), id.to_owned(), wait.clone());
        let on_accepted: Box<dyn FnOnce(Value) + Send> = Box::new(move |v: Value| {
            if v.get("queued") == Some(&json!(true)) && !hub.is_wait(&owner, &sub, &sent) {
                tokio::spawn(async move {
                    hub.remove_queued_because(&owner, &sent.prompt_id, Some(PROVENANCE_KIND));
                });
            }
            if let Some(accepted) = accepted {
                accepted(v);
            }
        });
        opts.prompt_id = Some(wait.prompt_id.clone());
        opts.on_accepted = Some(on_accepted);
        // What a queue list names it by (`listed`): the subagent and the error, beside its ids.
        if let Some(provenance) = opts.provenance.as_mut().and_then(Value::as_object_mut) {
            if let Some(name) = name {
                provenance.insert("name".to_owned(), json!(name));
            }
            provenance.insert("error".to_owned(), json!(clip_error(&failure.error)));
        }
        let text = retry_text(name, &failure.agent_id, &failure.error);
        let blocks = vec![json!({"type": "text", "text": text})];
        self.prompt_with(session, blocks, "acpmux", false, opts).await
    }

    /// Why the failed subagent no longer needs a prompt, when helper_stall dismissed it or
    /// recorded it finished.
    fn waiting_stood_down(&self, session: &Session, id: &str) -> Option<&'static str> {
        let agent_id = {
            let all = self.subagent_retries.lock();
            all.subs.get(&session.id)?.get(id)?.failed.as_ref()?.agent_id.clone()
        };
        let claude = session.meta().agent_session_id.map(|s| s.to_string())?;
        stood_down(&claude, &agent_id)
    }

    /// Whether `wait` is still the subagent's.
    fn is_wait(&self, session: &Session, id: &str, wait: &Wait) -> bool {
        let all = self.subagent_retries.lock();
        let sub = all.subs.get(&session.id).and_then(|s| s.get(id));
        sub.and_then(|s| s.failed.as_ref()?.wait.as_ref()).is_some_and(|w| w.is(wait))
    }

    /// Whether `wait` is still the subagent's and has not fired.
    fn still_waiting(&self, session: &Session, id: &str, wait: &Wait) -> bool {
        let all = self.subagent_retries.lock();
        let sub = all.subs.get(&session.id).and_then(|s| s.get(id));
        sub.and_then(|s| s.failed.as_ref()?.wait.as_ref()).is_some_and(|w| w.is(wait) && !w.fired)
    }

    /// Marks `wait` fired and counts its attempt: the failure and the subagent's name. None when
    /// it is no longer the subagent's, or fired already.
    fn fire_wait(
        &self,
        session: &Session,
        id: &str,
        wait: &Wait,
    ) -> Option<(Failure, Option<String>)> {
        let mut all = self.subagent_retries.lock();
        let all = &mut *all;
        let sub = all.subs.get_mut(&session.id)?.get_mut(id)?;
        let failed = sub.failed.as_mut()?;
        let ours = failed.wait.as_mut().filter(|w| w.is(wait) && !w.fired)?;
        ours.fired = true;
        ours.fired_at = crate::store::now_ms();
        let failure = failed.clone();
        // One prompt per failure event: never a second for the same one.
        if !first_prompt(&mut all.prompted, &failure.agent_id, failure.at) {
            return None;
        }
        sub.attempts = sub.attempts.max(wait.attempt);
        all.sent.insert((session.id.clone(), wait.prompt_id.clone()), false);
        Some((failure, sub.name.clone()))
    }

    /// Takes `wait`, when it is still the subagent's.
    fn take_wait(&self, session: &Session, id: &str, wait: &Wait) -> Option<Failure> {
        let mut all = self.subagent_retries.lock();
        let failed = all.subs.get_mut(&session.id)?.get_mut(id)?.failed.as_mut()?;
        if !failed.wait.as_ref()?.is(wait) {
            return None;
        }
        let taken = failed.clone();
        failed.wait = None;
        Some(taken)
    }

    /// A failure acpmux stops retrying (`why`), with the subagent now `state`. A sent prompt
    /// that has not started is refused from now on and leaves the queue; one that started, or a
    /// failure no retry waited for, only gets its entry's `retryable` updated.
    fn skip_wait(
        &self,
        session: &Arc<Session>,
        id: &str,
        failure: Failure,
        why: &'static str,
        state: &str,
        retryable: bool,
    ) {
        // Closed, the chat answers for all; superseded, its new failure follows.
        if !retryable && why != "closed" && why != "superseded" {
            let mut all = self.subagent_retries.lock();
            let gone = all.gone.entry(session.id.clone()).or_default();
            note_gone(gone, id, Some(&failure.agent_id), why);
        }
        let skipped = failure.wait.as_ref().filter(|wait| {
            wait.wake.notify_one();
            if !wait.fired {
                return true;
            }
            let started = {
                let mut all = self.subagent_retries.lock();
                let key = (session.id.clone(), wait.prompt_id.clone());
                let unanswered = all.sent.get_mut(&key).map(|skip| *skip = true);
                unanswered.is_none()
                    || session.turn().is_some_and(|t| t.prompt_id == wait.prompt_id)
            };
            if !started {
                self.remove_queued_because(session, &wait.prompt_id, Some(PROVENANCE_KIND));
            }
            !started
        });
        let Some(wait) = skipped else {
            self.log_entry(session, id, &failure, state, Value::Null, retryable);
            return;
        };
        let extra = json!({"attempt": wait.attempt, "of": wait.of, "skipped": why});
        self.log_step(
            session,
            id,
            &failure,
            Step { outcome: "skipped", state, retry: Value::Null, retryable, extra },
        );
    }

    /// Logs one step: the subagent's update with its retry state, then `subagent_retry`.
    fn log_step(&self, session: &Session, id: &str, failure: &Failure, step: Step<'_>) {
        self.log_entry(session, id, failure, step.state, step.retry, step.retryable);
        let mut msg = json!({"subagentId": id, "agentId": failure.agent_id,
            "reason": failure.reason, "outcome": step.outcome});
        if let (Some(msg), Some(extra)) = (msg.as_object_mut(), step.extra.as_object()) {
            msg.extend(extra.clone());
        }
        self.append(session, "mux", "subagent_retry", msg);
    }

    /// Logs the subagent's update with its retry state, and its attempt in flight as the state
    /// holds it now (a fired wait still the subagent's, else null). The caller holds no lock of
    /// the retries' state.
    fn log_entry(
        &self,
        session: &Session,
        id: &str,
        failure: &Failure,
        state: &str,
        retry: Value,
        retryable: bool,
    ) {
        let in_flight = self.in_flight(session, id);
        let open = !retry.is_null() || !in_flight.is_null();
        if open {
            self.set_retry_open(session, true);
        }
        let mut entry = json!({"id": id, "parent": null, "state": state,
            "agentId": failure.agent_id, "retry": retry, "retryInFlight": in_flight,
            "retryable": retryable});
        // What names it and why it failed, on every entry: a pane whose history starts after its
        // spawn names its line from this one (cmux#52916).
        let name = {
            let all = self.subagent_retries.lock();
            all.subs.get(&session.id).and_then(|s| s.get(id)).and_then(|s| s.name.clone())
        };
        if let Some(fields) = entry.as_object_mut() {
            if let Some(name) = name {
                fields.insert("task".into(), Value::String(name));
            }
            // Only a failed entry names the failure: a resumed `running` one must not carry it.
            if state == "failed" && !failure.error.is_empty() {
                fields.insert("error".into(), Value::String(failure.error.clone()));
            }
        }
        self.append_entry(session, id, state, entry);
        // The last open entry settled: no load needs to read the log for it.
        if !open && !self.any_open(session) {
            self.set_retry_open(session, false);
        }
    }

    /// Whether one of the chat's failed subagents may have an entry logged open: a retry waits
    /// or is in flight, or one may come (not stopped or given up, whose entries are settled).
    fn any_open(&self, session: &Session) -> bool {
        let all = self.subagent_retries.lock();
        let subs = all.subs.get(&session.id).into_iter().flat_map(|s| s.values());
        subs.filter_map(|s| s.failed.as_ref()).any(|f| f.wait.is_some() || !f.idle)
    }

    /// The subagent's `retryInFlight`: its wait that fired and is still its own, else null.
    fn in_flight(&self, session: &Session, id: &str) -> Value {
        let all = self.subagent_retries.lock();
        let sub = all.subs.get(&session.id).and_then(|s| s.get(id));
        let Some(failure) = sub.and_then(|s| s.failed.as_ref()) else { return Value::Null };
        match failure.wait.as_ref().filter(|w| w.fired) {
            Some(w) => json!({"attempt": w.attempt, "of": w.of, "reason": failure.reason,
                "firedAt": w.fired_at, "promptId": w.prompt_id, "manual": w.manual}),
            None => Value::Null,
        }
    }

    /// Logs `entry` as the subagent's update.
    fn append_entry(&self, session: &Session, id: &str, state: &str, entry: Value) {
        let update = json!({"jsonrpc": "2.0", "method": crate::rpc::method::SESSION_UPDATE,
            "params": {"sessionId": session.id,
                "update": {"sessionUpdate": "subagent_state_update", "subagentSessionId": id,
                    "state": state},
                "_meta": {"acpmux": {"subagents": [entry]}}}});
        self.append(session, "in", "subagent_state_update", update);
    }
}

#[path = "subagent_retry_manual.rs"]
mod manual;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "subagent_retry_tests.rs"]
mod race_tests;

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;

    #[test]
    fn the_prompt_names_the_agent_and_says_to_resume_it() {
        let text = retry_text(Some("Push relay"), "a8e1b68b93aac9d16", "API Error: 503");
        assert!(text.contains("\"Push relay\" (agent id a8e1b68b93aac9d16)"), "{text}");
        assert!(text.contains("SendMessage to \"a8e1b68b93aac9d16\""), "{text}");
        assert!(text.contains("only if that resume fails"), "{text}");
        let long = "x".repeat(1000);
        assert!(retry_text(None, "a", &long).len() < 700);
    }

    #[test]
    fn only_a_turn_that_ended_well_declines_a_retry() {
        assert!(declined(&Ok(json!({"stopReason": "end_turn"}))));
        for other in ["cancelled", "steered", "max_tokens"] {
            assert!(!declined(&Ok(json!({"stopReason": other}))), "{other}");
        }
        assert!(!declined(&Ok(json!({"stopReason": null}))));
        assert!(!declined(&Err(RpcError::internal("API Error: 529 overloaded"))));
    }

    #[test]
    fn a_queue_list_names_a_resume_by_its_provenance_and_nothing_else() {
        let p = json!({"kind": PROVENANCE_KIND, "subagentId": "s/t2", "agentId": "a8e1", "attempt": 1,
            "name": "Push \"relay\"", "error": "API Error: 503"});
        let resume = listed(Some(&p)).expect("a resume");
        assert_eq!(resume.agent_id, "a8e1");
        assert_eq!(resume.name.as_deref(), Some("Push \"relay\""));
        assert_eq!(resume.error.as_deref(), Some("API Error: 503"));
        // An older record with no name or error still names the agent.
        let bare =
            json!({"kind": PROVENANCE_KIND, "subagentId": "s/t2", "agentId": "a8e1", "attempt": 1});
        assert_eq!(listed_name(&bare), (Some("a8e1".to_owned()), None));
        // The person's prompt (no provenance, or a teammate's) and an agent's message are none.
        assert!(listed(None).is_none());
        assert!(listed(Some(&json!({"kind": "person_message", "from": "u-2"}))).is_none());
        assert!(listed(Some(&json!({"kind": "agent_message", "from": "acp:x"}))).is_none());
    }

    fn listed_name(p: &Value) -> (Option<String>, Option<String>) {
        let l = listed(Some(p));
        (l.as_ref().map(|l| l.agent_id.clone()), l.and_then(|l| l.name))
    }

    /// A retry prompt skipped after it went out never starts; others start, the same prompt
    /// id in another chat too.
    #[test]
    fn a_skipped_retry_prompt_never_starts() {
        let retries = Retries::default();
        let key = ("s1".to_owned(), "p".to_owned());
        retries.lock().sent.insert(key.clone(), false);
        let mut started = false;
        retries.start("s1", "p", true, || started = true).unwrap();
        assert!(started);
        retries.lock().sent.insert(key, true);
        let mut again = false;
        let refused = retries.start("s1", "p", true, || again = true).unwrap_err();
        assert!(!again);
        assert_eq!(refused.data.unwrap()["reason"], "subagent_retry.skipped");
        retries.start("s1", "other", false, || {}).unwrap();
        let mut elsewhere = false;
        retries.start("s2", "p", false, || elsewhere = true).unwrap();
        assert!(elsewhere, "another chat's prompt of the same id starts");
        // A retry prompt no attempt here sent (a restart restored it) never starts.
        let mut restored = false;
        let refused = retries.start("s2", "p", true, || restored = true).unwrap_err();
        assert!(!restored);
        assert_eq!(refused.data.unwrap()["reason"], "subagent_retry.skipped");
    }

    /// An attempt waits the configured delay, or the error's own `retry after` when later
    /// (capped), never less than the delay.
    #[test]
    fn an_attempt_waits_for_the_errors_retry_after() {
        let failure = |error: &str| Failure {
            agent_id: "a1".into(),
            error: error.into(),
            reason: "capacity",
            at: 0,
            idle: false,
            wait: None,
        };
        let plain = failure("API Error: 503 no non-exhausted claude accounts available");
        let wait = retry_wait(10_000, &plain, "s1", 0);
        assert!((10_000..20_000).contains(&wait), "{wait}");
        let hinted =
            failure("API Error: 503 no non-exhausted claude accounts available, retry after 1269s");
        let wait = retry_wait(10_000, &hinted, "s1", 0);
        assert!((1_260_000..=MAX_HINTED_WAIT_MS).contains(&wait), "{wait}");
        // A later configured delay still wins over a short hint.
        let short = failure("API Error: 529 overloaded, retry after 5s");
        assert!(retry_wait(300_000, &short, "s1", 0) >= 300_000);
        // A hint past the cap waits the cap.
        let far = failure("API Error: 503 no non-exhausted accounts, retry after 86400s");
        assert_eq!(retry_wait(10_000, &far, "s1", 0), MAX_HINTED_WAIT_MS);
        assert!(given_up_text(None, "a1", "x", 4).contains("4 automatic"));
    }

    /// Past the limit the oldest stopped or given-up failures go; a waiting one stays.
    #[test]
    fn failed_subagents_past_the_limit_forget_only_the_oldest() {
        let failed = |at: u64, waiting: bool| Sub {
            failed: Some(Failure {
                agent_id: format!("a{at}"),
                error: String::new(),
                reason: "capacity",
                at,
                idle: !waiting,
                wait: waiting.then(|| Wait {
                    attempt: 1,
                    of: 1,
                    next_at: 0,
                    prompt_id: String::new(),
                    wake: Arc::new(Notify::new()),
                    fired: false,
                    fired_at: 0,
                    manual: false,
                }),
            }),
            ..Sub::default()
        };
        let mut subs: HashMap<String, Sub> = HashMap::new();
        subs.insert("waiting".into(), failed(0, true));
        for at in 1..=(MAX_FAILED as u64 + 2) {
            subs.insert(format!("s{at}"), failed(at, false));
        }
        let mut gone: Vec<String> =
            forget_oldest(&mut subs).into_iter().map(|(id, _)| id).collect();
        gone.sort();
        assert_eq!(gone, ["s1", "s2"]);
        assert_eq!(subs.len(), MAX_FAILED + 1);
        assert!(subs.contains_key("waiting"));
        assert!(forget_oldest(&mut subs).is_empty());
    }

    #[test]
    fn a_dismissed_or_finished_helper_is_stood_down() {
        let dir = std::env::temp_dir().join(format!("helper-stall-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = json!({"dismissed": ["a1", "agent-a2"], "finished": {"a3": 1.5}});
        std::fs::write(dir.join("sess.json"), state.to_string()).unwrap();
        assert_eq!(stood_down_in(&dir, "sess", "agent-a1"), Some("dismissed"));
        assert_eq!(stood_down_in(&dir, "sess", "a2"), Some("dismissed"));
        assert_eq!(stood_down_in(&dir, "sess", "a3"), Some("finished"));
        assert_eq!(stood_down_in(&dir, "sess", "a4"), None);
        assert_eq!(stood_down_in(&dir, "other", "a1"), None);
        assert_eq!(stood_down_in(&dir, "../sess", "a1"), None);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn one_failure_event_gets_one_prompt() {
        let mut prompted = VecDeque::new();
        assert!(first_prompt(&mut prompted, "a1", 100));
        assert!(!first_prompt(&mut prompted, "a1", 100));
        assert!(first_prompt(&mut prompted, "a1", 200));
        assert!(first_prompt(&mut prompted, "a2", 100));
        for t in 0..MAX_PROMPTED as u64 {
            first_prompt(&mut prompted, "x", t);
        }
        assert!(prompted.len() <= MAX_PROMPTED);
    }
}
