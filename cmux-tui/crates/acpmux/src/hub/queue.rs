//! Part of `Hub`; see `hub/mod.rs`. Prompts waiting for a session's running turn.
//!
//! The queue is durable: each `queued` record carries the whole prompt, and a
//! new daemon rebuilds every session's queue from its log (`restore_queues`)
//! and runs it (`resume_queues`), so queued prompts survive a crash, an update
//! relaunch, a quit and a reboot.

use super::queue_admission::QueueLimits;
use super::subsession_runs::{ClaimedTurn, TurnGuard, WaitMark};
use super::*;
use cmux_json::JsonSet as _;
use std::sync::atomic::Ordering;

#[path = "queue_after_compaction.rs"]
mod queue_after_compaction;
#[path = "queue_closing.rs"]
mod queue_closing;
use queue_closing::refuses_closing;
pub(super) use queue_closing::{closed_error, closing, is_lane_report, refuses_closing_run};

/// The speculative queue count while a prompt waits for the turn lock. If its
/// admission deadline drops that wait, no queue entry exists to retire the count.
struct TurnLockWait<'a>(Option<&'a std::sync::atomic::AtomicU64>);

impl Drop for TurnLockWait<'_> {
    fn drop(&mut self) {
        if let Some(count) = self.0 {
            count.fetch_sub(1, Ordering::SeqCst);
        }
    }
}

// A prompt dequeued for a turn that never started goes back at the head (`restore_queue`).
#[path = "lost_start.rs"]
mod lost_start;
// A direct prompt accepted before its turn started goes back at the head (`restore_queue`).
#[path = "unstarted_prompt.rs"]
mod unstarted_prompt;
// The waiting records and the order a restore reads, indexed (`restore_queue`).
#[path = "queue_waiting.rs"]
mod queue_waiting;
// A new daemon rebuilds each queue from its log (`restore_queue`).
#[path = "queue_restore.rs"]
mod queue_restore;

// `_acpmux/queue_approve` and `_acpmux/queue_decline`: a person's prompt waits for the owner.
#[path = "queue_approve.rs"]
mod queue_approve;
pub use queue_approve::Approver;
pub(crate) use queue_approve::approved_prompts_error;
pub(super) use queue_approve::{HeldFold, approved_error, declined_error, released};

// `_meta.acpmux.supersede`: a prompt replaces its sender's queued one under the same key.
#[path = "supersede.rs"]
pub(super) mod supersede;

/// A session's prompt ids and their outcomes (`Session::prompts`, `prompt_ledger.rs`).
pub(super) type PromptLedger = std::collections::VecDeque<(String, PromptOutcome)>;

/// What `_acpmux/queue_remove` did with one prompt (`Hub::withdraw_queued`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Withdrawn {
    Removed,
    /// Not in the queue: it started, ended or was already removed.
    NotWaiting,
    /// Kept: asked for another agent's message only, and it is not one (the person's own, or
    /// an agent's message the person edited, which keeps its sender but is no longer only theirs).
    NotFromAgent,
}

/// A prompt waiting for the running turn to end.
#[derive(Debug, Clone)]
pub struct QueuedPrompt {
    pub prompt_id: String,
    pub turn_id: String,
    pub client: String,
    pub preview: String,
    pub queued_at: u64,
    /// Fired by `remove_queued`: the waiting `session/prompt` answers withdrawn at once.
    pub(super) withdraw: Arc<Notify>,
    /// What it runs when its turn comes: an edit (`queue_edit.rs`) replaces it.
    pub(super) run: Arc<PromptRun>,
    /// Rebuilt from the log at daemon start (`restore_queues`).
    pub(super) restored: bool,
    /// Rebuilt, and no task runs it yet (`resume_queues`).
    pub(super) resume: bool,
    /// Send now into the running turn (`queue_edit.rs`): its waiting task steers it.
    pub(super) steer: bool,
    /// The person's steer that came while no turn showed yet: another prompt held the turn
    /// (`Session::turn_claimed`, its agent starting, its uploads read) and it queued behind it.
    /// It steers into that turn once it shows, as it would have had it come a moment later
    /// (Leo, 2026-11-14: "but all my things should be steer by default in the app?").
    pub(super) steer_on_start: bool,
    /// Another agent's message that asked to steer (a task's end, `bg_notify.rs`) and queued
    /// only because no turn took it then: none showed, or the person's own or a trigger's turn
    /// ran, which no agent steers into (`turns.rs`). It steers into the next turn that takes an
    /// agent's steer once that turn shows, as later messages of the same kind do. Before, it
    /// waited for that whole turn while later ones steered past it, and reached the agent as news
    /// once the turn ended: a1362, 2026-12-03, two task ends 21 h late, after a restart's
    /// resumed turn ran 20 h and took 28 later ends.
    pub(super) agent_steer: bool,
    /// Waited behind a turn that failed (`pause_queue`): it waits until the queue is resumed.
    pub(super) held: bool,
    /// A person's prompt that waits for the owner (`author.rs` `approval`, `queue_approve.rs`):
    /// skipped like a held one until approved, never steered.
    pub(super) awaiting_owner: bool,
    /// Its version for the owner's approval: 0 when queued, one more at each edit by its author
    /// (`queue_edit.rs`). `_acpmux/queue_approve` names the one the owner saw.
    pub(super) revision: u64,
    /// Set by `_acpmux/queue_decline` before it is withdrawn: its `session/prompt` answers
    /// `queue.declined`.
    pub(super) declined: Arc<std::sync::atomic::AtomicBool>,
    /// Sent now (`put_next`): a turn that fails as it stops does not hold it.
    pub(super) sent_now: bool,
    /// Set when it went in with an earlier agent message's turn (`digest.rs`): its waiting task
    /// answers with that turn, or waits again when that turn failed (`requeue_joined`).
    pub(super) joined: Arc<StdMutex<Option<super::digest::Joined>>>,
    /// Put back once after a failed turn of agent messages (`requeue_joined`): not again.
    pub(super) requeued: bool,
    /// Times a hold let it go by itself (`digest.rs` `retry_held_agent_messages`): the next
    /// hold waits longer.
    pub(super) retries: usize,
}

impl QueuedPrompt {
    /// The person who sent it (`author.rs`), `None` for the owner or an agent.
    pub(super) fn sender(&self) -> Option<&str> {
        crate::author::of_provenance(self.run.provenance.as_ref())
    }

    /// It waits aside, not for its place: a failed turn holds it, or it waits for the owner.
    pub(super) fn aside(&self) -> bool {
        self.held || self.awaiting_owner
    }

    /// Another agent's message, acpmux's inbox notice of such messages (`inbox.rs`), or a surge
    /// digest of them (`surge_triage.rs`): no prompt of the person's, so a failed turn's hold lets
    /// it go by itself (`digest.rs` `retry_held_agent_messages`) and never waits for the person's
    /// Resume. A notice held as the person's prompt sat under "Paused after an error" until Resume
    /// (Leo, 2026-11-05: "Why is the thing still queued? ... don't show these kinds of things").
    /// A surge digest has no agent sender, so it was held as the person's prompt: a coordinator
    /// whose turns hit "429 no non-exhausted claude accounts" spent its three retries and then
    /// sat on "queue paused" for 19 hours with the digest undelivered (2026-11-30
    /// 03:24Z; Leo: the coordinators were "stuck ... doing nothing").
    pub(super) fn goes_in_by_itself(&self) -> bool {
        let provenance = self.run.provenance.as_ref();
        self.run.agent.is_some()
            || super::inbox::is_notice(provenance)
            || super::surge_triage::is_digest(provenance)
    }

    /// Whether a failed turn's hold of it waits for the person's Resume (`queue_paused`). Another
    /// agent's message or a notice never does, unless a person's Stop holds it (`cancel.rs`).
    /// The person's own prompt goes in again by itself after the hold's wait (`digest.rs`
    /// `retry_held_agent_messages`), [`PERSON_RETRIES`] times, so a chat whose turn failed keeps
    /// draining (Leo, 2026-11-05: "Don't have it work this kind of way"); after those it waits.
    pub(super) fn waits_for_resume(&self, stop_held: bool) -> bool {
        if self.goes_in_by_itself() { stop_held } else { self.retries >= PERSON_RETRIES }
    }
}

/// How many times failed turns' holds let the person's own queued prompt go by themselves before
/// it waits for their Resume: a chat that keeps failing is not sent their prompts over and over.
pub(super) const PERSON_RETRIES: usize = 3;

/// A queued prompt and the rules it runs under.
#[derive(Debug, Clone)]
pub(super) struct PromptRun {
    pub(super) blocks: Vec<Value>,
    /// Sanitized app display metadata, keyed by ACP block index. It is persisted with queued
    /// records and used only to rebuild the transcript; it never crosses the agent boundary.
    pub(super) display_parts: Option<Value>,
    pub(super) control: Control,
    pub(super) cloud_mobile: bool,
    pub(super) trust_gate: bool,
    /// Who sent it (`prompt_provenance.rs`); an edit keeps it and adds its editor
    /// (`prompt_provenance::edited_by`).
    pub(super) provenance: Option<Value>,
    /// Another agent's name when it is that agent's message, `None` when it is the person's
    /// (`digest.rs`); an edit makes it the person's.
    pub(super) agent: Option<String>,
    /// Its class when it is another agent's message (`prompt_class.rs`), `None` when it is the
    /// person's; an edit makes it the person's.
    pub(super) class: Option<crate::prompt_class::PromptClass>,
    /// Its `_meta.acpmux.supersede` key (`supersede.rs`); an edit drops it.
    pub(super) supersede: Option<String>,
    /// The paired machine whose Full-access setting covered its sender (`PromptOptions`); an
    /// edit keeps it only from that machine.
    pub(super) full_access_device: Option<String>,
    /// Delivery metadata normalized before queueing or recovered from a durable queued record.
    pub(super) message_id: Option<String>,
    pub(super) message_sender: Option<Value>,
    /// What its content holds, measured once (`queue_admission::run_bytes`).
    pub(super) size: std::sync::OnceLock<u64>,
}

/// A prompt asking for its turn (`queue_slot`).
pub(super) struct Slot<'a> {
    pub(super) text: &'a str,
    pub(super) blocks: &'a [Value],
    pub(super) display_parts: Option<&'a Value>,
    pub(super) client: &'a str,
    pub(super) prompt_id: &'a str,
    pub(super) control: Control,
    pub(super) cloud_mobile: bool,
    pub(super) trust_gate: bool,
    /// A steer the agent cannot take (`_meta.acpmux.interrupt`): it goes to the head of the
    /// queue and the running turn stops.
    pub(super) interrupt: bool,
    /// The turn `interrupt` was aimed at, when it was one turn (`PromptOptions::interrupt_turn`):
    /// another turn running now is not stopped.
    pub(super) interrupt_turn: Option<&'a str>,
    pub(super) provenance: Option<&'a Value>,
    /// Another agent's name when it is that agent's message (`digest.rs`).
    pub(super) agent: Option<&'a str>,
    /// Its class when it is another agent's message (`prompt_class.rs`).
    pub(super) class: Option<crate::prompt_class::PromptClass>,
    /// Its `_meta.acpmux.supersede` key (`supersede.rs`).
    pub(super) supersede: Option<&'a str>,
    /// `PromptOptions::full_access_device`.
    pub(super) full_access_device: Option<&'a str>,
    /// Set to the prompts it replaced when it queues (`enqueue`), for its acceptance.
    pub(super) replaced: &'a std::sync::OnceLock<Vec<String>>,
    /// `PromptOptions::no_queue`.
    pub(super) no_queue: bool,
    /// `PromptOptions::admitted`.
    pub(super) admitted: bool,
    /// An automatic continuation (`PromptOptions::after_turn`, `auto_resume.rs`): it never
    /// queues, so a prompt about to start its turn (`Session::turn_claimed`) does not make it
    /// queue; it waits for the lock, and `check_cut` decides after.
    pub(super) after_turn: bool,
    /// [`QueuedPrompt::steer_on_start`]: the person's steer to an agent that steers, sent before
    /// the turn it is for showed.
    pub(super) steer_on_start: bool,
    /// [`QueuedPrompt::agent_steer`].
    pub(super) agent_steer: bool,
    /// When its sender must have its answer (`prompt_admission.rs`): a prompt that would still
    /// wait for the turn lock then joins the queue and is accepted as queued. None: it waits.
    pub(super) answer_due: Option<tokio::time::Instant>,
}

/// What a queued prompt's task waits on (`enqueue`): its withdrawal, the turn it joined
/// (`digest.rs`), and whether the owner declined it.
type Waits =
    (Arc<Notify>, Arc<StdMutex<Option<super::digest::Joined>>>, Arc<std::sync::atomic::AtomicBool>);

/// What a prompt's `session/prompt` answers.
pub(super) type Answer = Result<Value, RpcError>;

/// How a queued prompt's wait ends (`queue_turn`).
pub(super) enum Wait<'a> {
    Turn(TurnGuard<'a>),
    Withdrawn,
    Steer,
}

/// What a prompt, or a change to the queue or the draft, gets while the chat is being moved to
/// another daemon (`transfer_out.rs`). One whose move committed keeps its move's mark for good
/// (`MOVED_AWAY` after a restart), and answers where it went: no move of it is under way.
pub(super) fn moving_error(session: &Session) -> RpcError {
    if session.moving().as_deref() == Some(super::AUTO_AWAY) {
        return RpcError::new(-32000, "auto_session: this chat is held on another machine");
    }
    match session.read_meta(|m| m.moved_to.clone()) {
        Some(to) => super::transfer_out::moved_error(&to),
        None => {
            RpcError::new(-32000, "transfer.moving: this chat is being moved to another daemon")
        }
    }
}

/// What a withdrawn prompt's `session/prompt` answers: no turn ran.
pub(super) fn withdrawn_reply(prompt_id: &str, turn_id: &str) -> Value {
    json!({
        "stopReason": "cancelled",
        "_meta": {"acpmux": {"promptId": prompt_id, "turnId": turn_id, "withdrawn": true}},
    })
}

/// What a queued prompt answers that `take_queued` no longer found: the answer of the inbox
/// digest that took it (`inbox_digest.rs` takes messages without the turn lock, so one may go
/// between its task's turn and its take), else `withdrawn`, no turn having run.
async fn gone_reply(
    joined: &StdMutex<Option<super::digest::Joined>>,
    prompt_id: &str,
    withdrawn: Value,
) -> Answer {
    let went_in = joined.lock().unwrap_or_else(|e| e.into_inner()).clone();
    match went_in {
        Some(went_in) => super::digest::joined_reply(&went_in, prompt_id).await,
        None => Ok(withdrawn),
    }
}

/// [`gone_reply`], unless the owner declined it (`queue_approve.rs`): its `queue_moved` may wake
/// its task before its withdrawal does, and the decline is its answer.
async fn gone_or_declined(
    declined: &std::sync::atomic::AtomicBool,
    joined: &StdMutex<Option<super::digest::Joined>>,
    prompt_id: &str,
    turn_id: &str,
    withdrawn: Value,
) -> Answer {
    if declined.load(Ordering::SeqCst) {
        return Err(queue_approve::declined_error(prompt_id, turn_id));
    }
    gone_reply(joined, prompt_id, withdrawn).await
}

/// A restored prompt the owner approved runs under the stricter of its sender's rules and the
/// ones the owner approved it under (`queue_approve.rs`), as it did before the restart. A
/// `queue_approved` record that names none restores as the Web's: the strictest.
fn approved_rules(run: PromptRun, approval: Option<&Value>) -> PromptRun {
    let Some(approval) = approval else { return run };
    let control = Control::from_recorded(approval.get("control").and_then(Value::as_str));
    let trust_gate = approval.get("trustGate").and_then(Value::as_bool).unwrap_or(true);
    run.restricted(control, trust_gate, None)
}

/// Whether a prompt waits in the chat's queue that a failed turn does not hold, read under the
/// queue's lock.
pub(super) fn queue_waits(session: &Session) -> bool {
    let queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    queue.iter().any(|q| !q.aside())
}

/// [`queue_waits`] for a prompt about to start; the person's (`agent` false) does not count
/// another agent's message waiting out its gather window (`digest.rs` `AGENT_GATHER_MS`).
fn queue_waits_for(session: &Session, agent: bool) -> bool {
    let gather = if agent { None } else { super::digest::open_gather(session) };
    let queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    queue.iter().any(|q| !q.aside() && gather.as_ref().is_none_or(|t| *t != q.turn_id))
}

impl Hub {
    /// Gets a prompt its turn: at once when nothing runs or waits, else after it joins the queue
    /// (and `accept` hears `queued`) and reaches its head. A family prompt to a sub-session whose
    /// parent's run slots are all taken joins the queue too (`subsession_runs.rs`), and `accept`
    /// also hears `waitsForSlot`. Returns the turn id, whether it waited, the turn lock (with the
    /// run slot it holds), and what it runs (an edit may have changed a prompt that waited);
    /// `Err` when it left the queue another way. A prompt `restore_queues` rebuilt is in the
    /// queue already.
    pub(super) async fn queue_slot<'a>(
        self: &Arc<Self>,
        session: &'a Arc<Session>,
        p: Slot<'_>,
        accept: &mut impl FnMut(Value),
    ) -> Result<(String, bool, TurnGuard<'a>, Arc<PromptRun>), Answer> {
        let (limits, hold_ms) = {
            let cfg = match p.answer_due {
                Some(due) => tokio::time::timeout_at(due, self.config.read())
                    .await
                    .map_err(|_| Err(super::auto_resume::retry_turn::busy()))?,
                None => self.config.read().await,
            };
            (
                QueueLimits::of(&cfg),
                super::person_hold::hold_ms(&cfg, &session.read_meta(|m| m.name.clone())),
            )
        };
        // Claimed under the queue lock, as `restore_queue` takes them: a turn of agent messages
        // joins only a restored prompt its task claimed (`digest.rs` `take_joined`).
        let restored = {
            let queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let mut ids =
                session.restored.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let i = ids.iter().position(|(id, _)| id == p.prompt_id);
            i.map(|i| {
                let turn_id = ids.remove(i).1;
                let q = queue.iter().find(|q| q.turn_id == turn_id);
                (turn_id, q.map(|q| (q.withdraw.clone(), q.joined.clone(), q.declined.clone())))
            })
        };
        let (turn_id, withdraw) = match restored {
            // Queued already, unless `remove_queued` withdrew it meanwhile: then it never runs.
            Some((turn_id, Some(waits))) => (turn_id, Some(waits)),
            Some((turn_id, None)) => return Err(Ok(withdrawn_reply(p.prompt_id, &turn_id))),
            // Nothing is awaited from this check to the commit below.
            None => {
                if let Some(refused) = self.takes_no_prompt(session, &p) {
                    return Err(Err(refused));
                }
                let turn_id = uuid::Uuid::now_v7().to_string();
                // Another agent's message never overtakes the ones a failed turn held: they run
                // again and it waits behind them, to go in with them (`digest.rs`).
                // While a person's Stop holds them (`cancel.rs`), it waits with them, held.
                let stop_held =
                    p.agent.is_some() && (session.stop_hold.load(Ordering::SeqCst) != 0);
                if p.agent.is_some() && !stop_held {
                    // A Stop since the read above keeps them: the release checks under the lock.
                    self.release_held_agent_messages(session, 0);
                }
                // Whether it waits, and its place in the count, are one step under `admit`: two
                // prompts that come together never both find the chat free, so the second
                // queues and is accepted at once instead of waiting unanswered for the lock
                // (fuzz row g, g1). Nothing is awaited under it.
                let awaiting_owner = crate::author::awaits_owner(p.provenance);
                let waiting = loop {
                    // A journal restore holds the chat (`journal_restore.rs`): it is admitted
                    // once the restore settled, never between its check and its settle.
                    let done = session.restore_done.notified();
                    tokio::pin!(done);
                    done.as_mut().enable();
                    if session.restoring.load(Ordering::SeqCst) {
                        // The journal belongs to the restore until its last page. A sender
                        // waiting for an answer may retry the same id after the restore.
                        match p.answer_due {
                            Some(due) => tokio::time::timeout_at(due, done)
                                .await
                                .map_err(|_| Err(super::prompt_admission::restore_deadline()))?,
                            None => done.await,
                        }
                        continue;
                    }
                    let _admit = session.admit.lock().unwrap_or_else(|e| e.into_inner());
                    if session.restoring.load(Ordering::SeqCst) {
                        continue;
                    }
                    // Prompts a failed turn holds (`pause_queue`) or that wait for the owner do
                    // not hold up a new one. A prompt that waits for the owner (its provenance's
                    // `approval`, `author.rs`) always queues.
                    let mut held = session.queue().iter().filter(|q| q.aside()).count() as u64;
                    // The person's prompt never waits out another agent's gather window
                    // (`digest.rs` `AGENT_GATHER_MS`): it does not count the message that waits.
                    if p.agent.is_none() && super::digest::open_gather(session).is_some() {
                        held += 1;
                    }
                    // A rate limit's compaction goes ahead of what the hold queued: those go in
                    // after it, with the continuation (`rate_hold.rs`, `compact_first.rs`).
                    let rate_compaction = p.after_turn
                        && (super::auto_resume::rate_compaction_runs(session)
                            || super::cold_wake::goes_ahead_of_batch(session, p.provenance));
                    // A prompt that took the turn lock and has not shown its turn yet
                    // (`start_turn` runs after awaits) is a turn too. The count is read before
                    // the claim: a prompt counts in `queued` until it holds the claim.
                    let waiting = stop_held
                        || (session.queued() > held && !rate_compaction)
                        || (session.turn_claimed() && !p.after_turn)
                        || session.turn().is_some()
                        || awaiting_owner;
                    // It never queues: busy when the queue's own test says it would wait. The
                    // turn lock is tried below, and the queue read again under it.
                    if p.no_queue && waiting {
                        return Err(Err(super::auto_resume::retry_turn::busy()));
                    }
                    // Another agent's message to an idle chat waits in the queue for the ones
                    // right after it, to go in with them (`digest.rs` `gathers`).
                    let gather = !waiting && super::digest::gathers(session, &p);
                    if gather {
                        // A cold chat's batch (`cold_wake.rs`): the message waits for it, a burst
                        // window past its deadline, so the inbox's notice at the deadline leads
                        // the turn and takes it (`take_joined`).
                        // A time watch's wake does not wait for it: the chat set that time.
                        let wait = self.cold_batch_wait(session, p.provenance, now_ms());
                        let until = tokio::time::Instant::now()
                            + std::time::Duration::from_millis(
                                wait + super::digest::AGENT_GATHER_MS,
                            );
                        *session.gathering.lock().unwrap_or_else(|e| e.into_inner()) =
                            Some((turn_id.clone(), until));
                    }
                    // The person's prompt to a held chat waits in the queue for the person's
                    // prompts after it, to go in with them (`person_hold.rs`).
                    let hold =
                        !waiting && !gather && hold_ms.is_some() && super::person_hold::holds(&p);
                    if let Some(ms) = hold_ms.filter(|_| hold) {
                        super::person_hold::open(session, &turn_id, ms);
                    }
                    session.queued.fetch_add(1, Ordering::SeqCst);
                    break waiting || gather || hold;
                };
                let withdraw = if waiting {
                    // The admission loop released `admit`; enqueue reacquires it so a restore
                    // cannot start between its final check and the durable queued record.
                    let (waits, position) = self
                        .enqueue_or_refuse(session, &p, &turn_id, limits)
                        .inspect_err(|_| {
                        super::digest::end_gather(session, &turn_id);
                        super::person_hold::end(session, &turn_id);
                    })?;
                    let mut accepted = json!({"sessionId": session.id, "promptId": p.prompt_id, "turnId": turn_id, "queued": true, "state": "queued", "position": position});
                    if awaiting_owner {
                        crate::author::mark_awaiting(&mut accepted, p.provenance);
                    }
                    accept(accepted);
                    // A small model reads each of the person's prompts that holds or joins a
                    // hold: urgent ones end it (`person_hold.rs`).
                    if hold_ms.is_some()
                        && super::person_hold::holds(&p)
                        && super::person_hold::is_open(session)
                    {
                        self.triage_held(session, p.text.to_owned());
                    }
                    // The person's own prompt takes a parked chat back (`rate_hold.rs`), once
                    // it is in the queue the continuation folds.
                    self.persons_prompt_unparks(session, p.agent, p.provenance);
                    Some(waits)
                } else {
                    None
                };
                (turn_id, withdraw)
            }
        };
        // `_slot_wait` counts the sub-session as waiting for a run slot from the moment its prompt
        // is queued for one, so the summary that `queued` record brings already says so.
        let (withdraw, _slot_wait): (_, Option<WaitMark<'_>>) = match withdraw {
            Some(withdraw) => (withdraw, None),
            None => 'run: {
                let guard = if p.no_queue {
                    // A prompt about to start holds the lock with no turn shown yet. Held, a
                    // turn or a prompt waiting in the queue (read under its lock: the count may
                    // not show one yet) still makes it busy; a prompt that comes later waits
                    // behind it.
                    let guard = session.turn_lock.try_lock().ok();
                    // A restore that holds the chat makes it busy too (review of #37284 at
                    // 4dcbe192, F3).
                    let free = |_: &_| {
                        session.turn().is_none()
                            && !queue_waits_for(session, p.agent.is_some())
                            && !Self::rate_holds(session, p.provenance)
                            && (!self.restore_holds(session) || self.at_4dcb())
                    };
                    match guard.filter(free) {
                        Some(guard) => ClaimedTurn::new(session, guard),
                        None => {
                            session.queued.fetch_sub(1, Ordering::SeqCst);
                            return Err(Err(super::auto_resume::retry_turn::busy()));
                        }
                    }
                } else {
                    // A restore that took the lock first and holds the chat (between its tries
                    // too) may have come after this prompt's admission (review of #37284 at
                    // 4dcbe192, F3): it waits until the restore ends or lapses, as an admission
                    // does, and never runs into the seqs the restore needs.
                    // Its sender hears from it by its due time (`prompt_admission.rs`): a turn
                    // lock still held then (a turn that has not shown, or a call that never came
                    // back) leaves it None, and it queues below. It waits at most
                    // `TURN_LOCK_WAIT` for the lock: a lock held with no turn shown frees no sooner
                    // for waiting, and the queue answers now.
                    let lock_due = p.answer_due.map(|due| {
                        due.min(
                            tokio::time::Instant::now() + super::prompt_admission::TURN_LOCK_WAIT,
                        )
                    });
                    let mut pending = TurnLockWait(Some(&session.queued));
                    let guard = loop {
                        let done = session.restore_done.notified();
                        tokio::pin!(done);
                        done.as_mut().enable();
                        let lock = session.turn_lock.lock();
                        let guard = match lock_due {
                            Some(due) => match tokio::time::timeout_at(due, lock).await {
                                Ok(guard) => guard,
                                Err(_) => break None,
                            },
                            None => lock.await,
                        };
                        if !self.restore_holds(session) || self.at_4dcb() {
                            break Some(guard);
                        }
                        drop(guard);
                        // The restore wait keeps the same due time (as #55502 bounds it).
                        match lock_due {
                            Some(due) => {
                                if tokio::time::timeout_at(due, done).await.is_err() {
                                    break None;
                                }
                            }
                            None => done.await,
                        }
                    };
                    // The synchronous claim or enqueue below now owns this count.
                    pending.0.take();
                    // `waiting` was read before the lock: a prompt the owner approved (or a
                    // resumed one) since then waits in the queue ahead of this one and keeps its
                    // place (`queue_approve.rs`). This one queues behind it, never claiming the
                    // turn.
                    // A chat the rate limit holds starts nothing now (`rate_hold.rs`): it queues;
                    // only its compaction goes ahead of what the hold queued.
                    let rate_compaction = p.after_turn
                        && (super::auto_resume::rate_compaction_runs(session)
                            || super::cold_wake::goes_ahead_of_batch(session, p.provenance));
                    let guard = match guard {
                        Some(guard) => guard,
                        None => {
                            tracing::warn!(session = %session.id, prompt = %p.prompt_id, "turn lock not free by the answer's due time: queued");
                            let (waits, position) =
                                self.enqueue_or_refuse(session, &p, &turn_id, limits)?;
                            accept(
                                json!({"sessionId": session.id, "promptId": p.prompt_id, "turnId": turn_id, "queued": true, "state": "queued", "position": position}),
                            );
                            self.persons_prompt_unparks(session, p.agent, p.provenance);
                            break 'run (waits, None);
                        }
                    };
                    if (queue_waits_for(session, p.agent.is_some()) && !rate_compaction)
                        || Self::rate_holds(session, p.provenance)
                    {
                        drop(guard);
                        // Its `queued` reservation is still counted.
                        let (waits, position) =
                            self.enqueue_or_refuse(session, &p, &turn_id, limits)?;
                        accept(
                            json!({"sessionId": session.id, "promptId": p.prompt_id, "turnId": turn_id, "queued": true, "state": "queued", "position": position}),
                        );
                        self.persons_prompt_unparks(session, p.agent, p.provenance);
                        break 'run (waits, None);
                    }
                    ClaimedTurn::new(session, guard)
                };
                // Claimed before it leaves the count: a prompt that comes between sees one.
                session.queued.fetch_sub(1, Ordering::SeqCst);
                // Its close may have begun while it waited for the turn.
                if refuses_closing(&p) && closing(session) {
                    return Err(Err(closed_error(session)));
                }
                // A move began while it waited for the lock (`transfer_out.rs`): it runs nowhere.
                if session.moving().is_some() {
                    return Err(Err(moving_error(session)));
                }
                // A turn whose task takes the lock after it runs (the turn its agent ran on into
                // as the one before ended, `carried_turn.rs`; one recovered from a host): this
                // prompt waited for the lock, not that turn, and queues behind it.
                if session.turn().is_some() {
                    drop(guard);
                    session.queued.fetch_add(1, Ordering::SeqCst);
                    let (waits, position) =
                        self.enqueue_or_refuse(session, &p, &turn_id, limits)?;
                    accept(
                        json!({"sessionId": session.id, "promptId": p.prompt_id, "turnId": turn_id, "queued": true, "state": "queued", "position": position}),
                    );
                    (waits, None)
                } else {
                    match self.take_run_slot(session, p.provenance) {
                        Ok(slot) => {
                            let mut message_opts = PromptOptions::default();
                            super::message_events::restore_message_options(
                                &mut message_opts,
                                p.provenance,
                            );
                            let run = PromptRun {
                                size: Default::default(),
                                blocks: p.blocks.to_vec(),
                                display_parts: p.display_parts.cloned(),
                                control: p.control,
                                cloud_mobile: p.cloud_mobile,
                                trust_gate: p.trust_gate,
                                provenance: p.provenance.cloned(),
                                agent: p.agent.map(str::to_owned),
                                class: p.class,
                                supersede: p.supersede.map(str::to_owned),
                                full_access_device: p.full_access_device.map(str::to_owned),
                                message_id: message_opts.message_id,
                                message_sender: message_opts.message_sender,
                            };
                            return Ok((
                                turn_id,
                                false,
                                TurnGuard::new(guard, slot),
                                Arc::new(run),
                            ));
                        }
                        // The parent's run slots are all taken: it waits in the queue for one.
                        Err(parent) => {
                            drop(guard);
                            if p.no_queue {
                                return Err(Err(super::auto_resume::retry_turn::busy()));
                            }
                            let mark = self.mark_waiting_for_slot(&parent, session);
                            session.queued.fetch_add(1, Ordering::SeqCst);
                            let (waits, position) =
                                self.enqueue_or_refuse(session, &p, &turn_id, limits)?;
                            accept(
                                json!({"sessionId": session.id, "promptId": p.prompt_id, "turnId": turn_id, "queued": true, "state": "queued", "position": position, "waitsForSlot": true}),
                            );
                            (waits, Some(mark))
                        }
                    }
                }
            }
        };
        let (withdraw, joined, declined) = withdraw;
        // A steer the agent cannot take goes next, and stops the turn that runs now, unless it was
        // aimed at a turn that has ended since: the one running now is another prompt's.
        if p.interrupt {
            let running = session.turn().map(|t| t.turn_id);
            if self.put_next(session, p.prompt_id, None).is_ok_and(|next| next)
                && let Some(running) = running
                && p.interrupt_turn.is_none_or(|aimed| aimed == running)
            {
                self.cancel_turn_for_replacement(session, &running, p.prompt_id).await;
            }
        }
        // A queued prompt `remove_queued` withdraws answers at once, not when the turn ends.
        // A lane's report queued behind a turn its parent's close then ended is refused before
        // its turn starts (`turns.rs`), so it never reopens the parent.
        let (guard, run) = loop {
            match self.queue_turn(session, &turn_id, &withdraw).await {
                Wait::Turn(guard) => match self.take_queued(session, p.prompt_id, &turn_id) {
                    Ok(Some(run)) => break (guard, run),
                    // It still waits for the owner, whatever let it out (`queue_approve.rs`).
                    Ok(None) => drop(guard),
                    // Gone as its turn came: withdrawn, declined by the owner, or taken into an
                    // inbox digest, which takes no turn lock (`inbox_digest.rs`). The turn is
                    // freed first (the digest runs in it), and the digest's answer is its own
                    // unless that turn failed and put it back (`requeue_joined`): then it waits
                    // again.
                    Err(gone) => {
                        drop(guard);
                        let answer =
                            gone_or_declined(&declined, &joined, p.prompt_id, &turn_id, gone).await;
                        if session.queue().iter().any(|q| q.turn_id == turn_id) {
                            continue;
                        }
                        return Err(answer);
                    }
                },
                // Gone in with an earlier agent message's turn (`digest.rs`): that turn's answer.
                // A failed one put it back in the queue (`requeue_joined`): it waits again.
                Wait::Withdrawn => {
                    let went_in = joined.lock().unwrap_or_else(|e| e.into_inner()).clone();
                    let answer = match went_in {
                        Some(went_in) => super::digest::joined_reply(&went_in, p.prompt_id).await,
                        None if declined.load(Ordering::SeqCst) => {
                            Err(queue_approve::declined_error(p.prompt_id, &turn_id))
                        }
                        None => Ok(withdrawn_reply(p.prompt_id, &turn_id)),
                    };
                    if session.queue().iter().any(|q| q.turn_id == turn_id) {
                        continue;
                    }
                    return Err(answer);
                }
                Wait::Steer => {
                    // The person's steer that came before its turn showed, not a Send now.
                    let (on_start, agent_steer) = session
                        .queue
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .iter()
                        .find(|q| q.turn_id == turn_id && !q.steer)
                        .map_or((false, false), |q| {
                            (q.steer_on_start || q.agent_steer, q.agent_steer)
                        });
                    let run = match self.take_queued(session, p.prompt_id, &turn_id) {
                        Ok(Some(run)) => run,
                        Ok(None) => continue,
                        Err(gone) => {
                            let answer =
                                gone_or_declined(&declined, &joined, p.prompt_id, &turn_id, gone)
                                    .await;
                            if session.queue().iter().any(|q| q.turn_id == turn_id) {
                                continue;
                            }
                            return Err(answer);
                        }
                    };
                    let answer = self
                        .steer_queued(session, run, p.client, p.prompt_id, on_start, agent_steer)
                        .await;
                    // Refused: logged, so a restart does not queue it again (`lost_start.rs`).
                    if let Err(e) = &answer {
                        let msg = json!({"promptId": p.prompt_id, "turnId": turn_id, "client": p.client, "error": e.message, "data": e.data});
                        self.append(session, "mux", "prompt_refused", msg);
                    }
                    return Err(answer);
                }
            }
        };
        Ok((turn_id, true, guard, run))
    }

    /// Runs a queued prompt sent now (`queue_edit.rs` `send_now`) as a steer under its own prompt
    /// id, so its `session/prompt` answers how it ran. A turn that ended meanwhile leaves it next.
    /// `on_start`: the person's steer that queued only because no turn showed yet
    /// ([`QueuedPrompt::steer_on_start`]): it was never asked to stop a turn, so one that ended
    /// meanwhile leaves it queued again, stopping nothing. `agent_steer`: another agent's message
    /// ([`QueuedPrompt::agent_steer`]), admitted as one again: a turn it may not steer into now
    /// (its cap, a person's prompt waiting) queues it as before, never as the person's Send now.
    pub(super) async fn steer_queued(
        self: &Arc<Self>,
        session: &Arc<Session>,
        run: Arc<PromptRun>,
        client: &str,
        prompt_id: &str,
        on_start: bool,
        agent_steer: bool,
    ) -> Answer {
        let (control, trust_gate) = (run.control, run.trust_gate);
        let digest = super::digest::inbox_digest::is_digest(run.provenance.as_ref());
        // The person's Send now (`queue_edit.rs`) marks it in `steer_now.step` until it steers.
        let persons = session
            .steer_now
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .step
            .contains(prompt_id);
        let (prompt_id, provenance) = (Some(prompt_id.to_owned()), run.provenance.clone());
        let opts = PromptOptions {
            prompt_id,
            message_id: run.message_id.clone(),
            control,
            cloud_mobile: run.cloud_mobile,
            trust_gate,
            // An inbox digest whose turn ended first waits behind the person's prompts
            // (`enqueue`), and stops no turn.
            interrupt: !digest && !on_start,
            provenance,
            message_sender: run.message_sender.clone(),
            agent: run.agent.clone(),
            class: run.class,
            display_parts: run.display_parts.clone(),
            full_access_device: run.full_access_device.clone(),
            // Send now is the person's; a digest the drain marked to steer is agents' messages,
            // which a turn past its cap does not take (`turn_cap.rs`): it waits for the next turn.
            send_now: (!digest && !agent_steer) || persons,
            // Taken out of the queue to steer: if it waits again, it waited already.
            admitted: true,
            ..Default::default()
        };
        Box::pin(self.run_prompt(session, run.blocks.clone(), client, true, opts)).await
    }

    /// Stops the turn `turn_id` if it still runs: a bare cancel stops whatever turn runs now,
    /// which may already be the next one.
    pub(super) async fn cancel_turn(self: &Arc<Self>, session: &Arc<Session>, turn_id: &str) {
        if session.turn().is_some_and(|t| t.turn_id == turn_id)
            && let Err(e) = self.cancel(session).await
        {
            tracing::warn!(session = %session.id, "interrupt for a steer: {}", e.message);
        }
    }

    /// Stops only the targeted turn and preserves the prompt that requested its replacement.
    pub(super) async fn cancel_turn_for_replacement(
        self: &Arc<Self>,
        session: &Arc<Session>,
        turn_id: &str,
        prompt_id: &str,
    ) {
        if session.turn().is_some_and(|t| t.turn_id == turn_id)
            && let Err(e) = self.cancel_preserving_queued(session, Some(prompt_id)).await
        {
            tracing::warn!(session = %session.id, "interrupt for a queued prompt: {}", e.message);
        }
    }

    /// Puts a prompt that waits for the running turn in the queue and tells every client right
    /// away. The returned `Notify` fires when `remove_queued` withdraws it or it joins an earlier
    /// agent message's turn (then `joined` is set, `digest.rs`). Also returns its place in the
    /// queue (1: next), as an inbox digest names its own (`inbox_digest.rs`): where it went in,
    /// not the count, which a prompt about to start its turn is still in. A prompt the queue has
    /// no room for is counted back out of the session's queued total, and its refusal is what
    /// `session/prompt` answers.
    pub(super) fn enqueue_or_refuse(
        &self,
        session: &Arc<Session>,
        p: &Slot<'_>,
        turn_id: &str,
        limits: QueueLimits,
    ) -> Result<(Waits, u64), Answer> {
        // Config, restore and turn-lock waits can overtake the pre-admission cut check.
        // A continuation that would queue has lost its cut before we write or accept it.
        if p.after_turn {
            session.queued.fetch_sub(1, Ordering::SeqCst);
            return Err(Err(super::auto_resume::superseded()));
        }
        self.enqueue(session, p, turn_id, limits, false, |_, waits| waits).map_err(Err)
    }

    /// Why the chat takes no new prompt now, if it takes none: [`Self::queue_slot`] and a
    /// deferred prompt (`prompt_admission.rs`) refuse it alike.
    pub(super) fn takes_no_prompt(&self, session: &Session, p: &Slot<'_>) -> Option<RpcError> {
        // A chat being moved takes no prompt: its new daemon does (`transfer_out.rs`).
        if session.moving().is_some() {
            return Some(moving_error(session));
        }
        // A watched chat takes no prompt until it is taken over (`watch.rs`).
        if session.read_meta(|m| m.watching.clone()).is_some() {
            return Some(super::watch::read_only());
        }
        // A chat handing its conversation to a terminal takes no new prompt: the terminal
        // does, once the turn ends (`release_to_watch.rs`).
        if session.releasing.load(Ordering::SeqCst) {
            return Some(super::release_to_watch::releasing_error());
        }
        // A lane's report to a parent whose close has begun: refused, never reopening it
        // (`lane_reports.rs`).
        if refuses_closing(p) && closing(session) {
            return Some(closed_error(session));
        }
        // Nor once a shutdown began: no agent may start from then on (`shutdown.rs`).
        if refuses_closing(p) && self.shutting_down() {
            return Some(super::shutdown::shutting_down_error());
        }
        None
    }

    /// [`Self::enqueue_or_refuse`]'s step: puts `p` in the queue, unless it has no room for it
    /// (`queue_admission.rs`): then nothing is put in, written or replaced.
    pub(super) fn enqueue<T>(
        &self,
        session: &Arc<Session>,
        p: &Slot<'_>,
        turn_id: &str,
        limits: QueueLimits,
        claimed_turn: bool,
        register: impl FnOnce(&mut QueuedPrompt, Waits) -> T,
    ) -> Result<(T, u64), RpcError> {
        let _admit = session.admit.lock().unwrap_or_else(|e| e.into_inner());
        self.enqueue_admitted(session, p, turn_id, limits, claimed_turn, register)
    }

    /// Inserts a prompt while the caller already holds `session.admit`.
    ///
    /// Keep this separate from [`Self::enqueue`] so admission can make its check and queue
    /// insertion one atomic step without attempting to lock the non-reentrant mutex twice.
    pub(super) fn enqueue_admitted<T>(
        &self,
        session: &Arc<Session>,
        p: &Slot<'_>,
        turn_id: &str,
        limits: QueueLimits,
        claimed_turn: bool,
        register: impl FnOnce(&mut QueuedPrompt, Waits) -> T,
    ) -> Result<(T, u64), RpcError> {
        // Measured before the lock: under it only sizes measured already are added up.
        let size = super::queue_admission::slot_bytes(p);
        let withdraw = Arc::new(Notify::new());
        let joined = Arc::new(StdMutex::new(None));
        let declined = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let awaiting_owner = crate::author::awaits_owner(p.provenance);
        // `prompt`, `control`, `trustGate`, the provenance and the sending agent let a new daemon
        // run it (`restore_queues`). Made, and its images kept, before the queue's lock: a large
        // image is written without holding up the queue.
        let mut queued = json!({"text": p.text, "client": p.client, "promptId": p.prompt_id, "turnId": turn_id, "prompt": p.blocks, "control": p.control.as_str(), "trustGate": p.trust_gate, "cloudMobile": p.cloud_mobile, "phoneAsApp": self.phone_record(p.control, p.full_access_device)});
        if let Some(agent) = p.agent {
            queued.set("fromAgent", json!(agent));
        }
        if let Some(class) = p.class {
            queued.set("class", json!(class));
        }
        if let Some(key) = p.supersede {
            queued.set("supersede", json!(key));
        }
        // The person's steer that waits only for its turn to show (`QueuedPrompt::steer_on_start`):
        // a client keeps its bubble in the transcript, never a queued row it leaves a moment later
        // (Leo, 2026-11-24: "my message passes through the composer hat/composer area and it looks
        // like it goes through the queue and THEN goes properly").
        // An agent's message that waits only for a turn that takes agent steers
        // (`QueuedPrompt::agent_steer`): a restart restores it as such (`queue_restore.rs`).
        if p.agent_steer {
            queued.set("agentSteer", json!(true));
        }
        if p.steer_on_start {
            queued.set("steerOnStart", json!(true));
        }
        // It waits for the owner (`queue_approve.rs`); a restart keeps it waiting.
        if awaiting_owner {
            queued.set("awaitingOwner", json!(true));
            queued.set("revision", json!(0));
        }
        // Its images are kept now and named, so its row shows them before it runs
        // (`prompt_images.rs`).
        let images = super::prompt_images::keep_sourced(p.blocks, p.display_parts);
        if !images.is_empty() {
            queued.set("images", Value::Array(images));
        }
        let inline_parts = super::prompt_images::inline_parts(
            p.blocks,
            queued.get("images").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default(),
            p.display_parts,
        );
        if !inline_parts.is_empty() {
            queued.set("inlineParts", Value::Array(inline_parts));
        }
        if let Some(display_parts) = p.display_parts {
            queued.set("displayParts", display_parts.clone());
        }
        // Its provenance first: `mark_pasted` reads it to leave a daemon-made prompt unnoted.
        let mut queued = crate::prompt_provenance::marked(queued, p.provenance);
        super::session::mark_pasted(&mut queued, p.blocks);
        // A restore may have started while the prompt waited for the turn lock.
        // The caller holds admission through the queued record so its receipt always names a
        // durable entry.
        if session.restoring.load(Ordering::SeqCst)
            || session.restore_token.load(Ordering::SeqCst) != 0
        {
            session.queued.fetch_sub(1, Ordering::SeqCst);
            return Err(super::prompt_admission::restore_deadline());
        }
        // Read before the queue's lock, as every other reader of the turn takes it.
        let behind_compact = queue_after_compaction::after_compaction(session, p);
        let mut queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        // Check and insert under one lock: simultaneous prompts cannot all reserve the last
        // held slot. Rejection precedes superseding and logging, so it has no queue side effects.
        // Either refusal releases the queued reservation the caller made.
        let refused = |_: &RpcError| {
            session.queued.fetch_sub(1, Ordering::SeqCst);
        };
        if awaiting_owner {
            queue_approve::held_cap(&queue, p.provenance).inspect_err(refused)?;
        }
        // Checked and put in under one lock, so two prompts cannot both take the last room. The
        // prompts it replaces leave as it comes in, so they do not count against it.
        let replaces = |q: &QueuedPrompt| {
            p.supersede.is_some_and(|key| supersede::superseded(q, key, p.agent, p.prompt_id))
        };
        if !p.admitted {
            // Every prompt waiting but this one: those in the queue, and those about to join it
            // or waiting for the turn lock, which `Session::queued` counts already.
            let others = session.queued.load(Ordering::SeqCst).saturating_sub(1);
            // The messages an inbox digest took wait with it, out of the queue, until its turn
            // takes them over (`digest.rs` `take_joined`) or they go back in: their charge, read
            // under the queue's lock, where every move in or out of it changes it.
            let taken = session.digest_bytes.load(Ordering::SeqCst);
            super::queue_admission::room(&queue, others, taken, size, replaces, limits)
                .inspect_err(refused)?;
        }
        // The sender's prompts under its key leave under the lock that puts this one in
        // (`supersede.rs`), with the ledger pinned first as `remove_queued_because` pins it.
        let superseded = p.supersede.map(|key| {
            let gone = supersede::take(session, &mut queue, key, p.agent, p.prompt_id);
            (gone, session.prompts.lock().unwrap_or_else(|e| e.into_inner()))
        });
        // Ahead of the prompts a failed turn holds: a prompt sent after the failure runs first.
        // The person's prompt goes ahead of every prompt the person did not send too: another
        // agent's message, an inbox notice or digest, a surge digest (`queue_origin::person_place`),
        // behind the person's own and a prompt sent now.
        // An inbox digest goes behind the person's prompts, held ones too (`inbox_digest.rs`).
        // Another agent's message while a person's Stop holds them waits held, behind them
        // (`cancel.rs` `hold_agent_messages`); a digest then waits held in its place.
        let stop_held = p.agent.is_some() && (session.stop_hold.load(Ordering::SeqCst) != 0);
        let at = match p.agent {
            _ if claimed_turn && !stop_held => Some(0),
            Some(_) if super::digest::inbox_digest::is_digest(p.provenance) => {
                Some(super::digest::inbox_digest::place(&queue))
            }
            Some(_) if stop_held => None,
            Some(_) => queue.iter().position(|q| q.held),
            None if super::queue_origin::of(p.provenance, None)
                == super::queue_origin::QueueOrigin::Person =>
            {
                super::queue_origin::person_place(&queue)
            }
            None => queue.iter().position(|q| q.held || (q.run.agent.is_some() && !q.sent_now)),
        };
        let at = at.unwrap_or(queue.len());
        let position = at as u64 + 1;
        // Its place is known once it has one: the `queued` record names it.
        queued.set("position", json!(position));
        queue_after_compaction::mark(&mut queued, behind_compact, position);
        let mut message_opts = PromptOptions::default();
        super::message_events::restore_message_options(&mut message_opts, p.provenance);
        queue.insert(
            at,
            QueuedPrompt {
                prompt_id: p.prompt_id.to_owned(),
                turn_id: turn_id.to_owned(),
                client: p.client.to_owned(),
                preview: short_text(super::inbox::relay_body(p.text), 200),
                queued_at: now_ms(),
                withdraw: withdraw.clone(),
                run: Arc::new(PromptRun {
                    size: size.into(),
                    blocks: p.blocks.to_vec(),
                    display_parts: p.display_parts.cloned(),
                    control: p.control,
                    cloud_mobile: p.cloud_mobile,
                    trust_gate: p.trust_gate,
                    provenance: p.provenance.cloned(),
                    agent: p.agent.map(str::to_owned),
                    class: p.class,
                    supersede: p.supersede.map(str::to_owned),
                    full_access_device: p.full_access_device.map(str::to_owned),
                    message_id: message_opts.message_id,
                    message_sender: message_opts.message_sender,
                }),
                restored: false,
                resume: false,
                steer: false,
                steer_on_start: p.steer_on_start,
                agent_steer: p.agent_steer,
                held: stop_held,
                awaiting_owner,
                revision: 0,
                declined: declined.clone(),
                sent_now: false,
                joined: joined.clone(),
                requeued: false,
                retries: 0,
            },
        );
        let order: Vec<String> = queue.iter().map(|q| q.prompt_id.clone()).collect();
        let ahead = at + 1 < queue.len();
        if let Some((gone, mut ledger)) = superseded {
            let ids = self.settle_superseded(session, gone, &mut ledger, p.prompt_id);
            let _ = p.replaced.set(ids);
        }
        // A deferred runner and its outcome must be visible before withdrawal or superseding
        // can take this row. The superseded prompt's ledger guard was released above.
        let registration = register(&mut queue[at], (withdraw, joined, declined));
        #[cfg(test)]
        {
            let seam = self.queued_log_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(seam) = seam {
                seam();
            }
        }
        self.append(session, "mux", "queued", queued);
        if ahead {
            self.append(
                session,
                "mux",
                "queue_order",
                json!({"promptId": p.prompt_id, "order": order}),
            );
        }
        if stop_held {
            self.append(
                session,
                "mux",
                "queue_paused",
                json!({"held": [p.prompt_id], "reason": "stop"}),
            );
        }
        // Logged under the lock that put it in, as approvals, declines and edits are
        // (`queue_approve.rs`, `queue_edit.rs`): none of them can be logged before its `queued`
        // record, which a restart would read as a prompt no answer reached (review of #26747).
        drop(queue);
        Ok((registration, position))
    }

    /// Waits until the queued prompt `turn_id` is at the head of the queue and no other turn
    /// runs, and returns the turn lock; or until `remove_queued` withdraws it, or `send_now`
    /// sends it into the running turn. A turn recovered from an agent host runs first, though its
    /// task may take the lock later.
    pub(super) async fn queue_turn<'a>(
        &self,
        session: &'a Session,
        turn_id: &str,
        withdraw: &Notify,
    ) -> Wait<'a> {
        // Set while it waits for a run slot of its parent (`subsession_runs.rs`).
        let mut slot_wait: Option<WaitMark<'_>> = None;
        loop {
            let moved = session.queue_moved.notified();
            tokio::pin!(moved);
            moved.as_mut().enable();
            // Enabled before the slots are looked at, so a slot freed in between is not missed.
            let freed = self.run_slots_changed();
            tokio::pin!(freed);
            freed.as_mut().enable();
            // Enabled before `restoring` is read, so a restore that ends in between is not missed.
            let done = session.restore_done.notified();
            tokio::pin!(done);
            done.as_mut().enable();
            // The person's steer that came before its turn showed goes in once that turn's own
            // prompt is written (`steer_end.rs` wakes the queue then): written before it, the steer
            // would reach the agent ahead of the prompt it steers. Never into a verified trigger's
            // turn, which takes no steer (`turns.rs`).
            let turn_runs = session.turn().is_some_and(|t| {
                !t.trigger
                    && session
                        .unwritten_prompt
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .as_ref()
                        .is_none_or(|(unwritten, _)| *unwritten != t.turn_id)
            });
            // Another agent's message that waited only for a turn that takes agent steers
            // (`QueuedPrompt::agent_steer`): one that is not the person's or a trigger's.
            let agents_turn = turn_runs
                && session.turn().is_some_and(|t| !t.persons)
                && !session.rate_hold.limited();
            let steer =
                session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner).iter().any(
                    |q| {
                        q.turn_id == turn_id
                            && (q.steer
                                || (q.steer_on_start && turn_runs && !q.held)
                                || (q.agent_steer && agents_turn && !q.held))
                            && !q.awaiting_owner
                    },
                );
            // A chat being moved sends nothing into its turn; an abort lets it steer again.
            if steer && session.moving().is_none() {
                return Wait::Steer;
            }
            // Another agent's message to an idle chat waits out its gather window first
            // (`digest.rs` `gathers`); the agent messages that come meanwhile queue behind it.
            if let Some(until) = super::digest::gather_until(session, turn_id) {
                tokio::select! {
                    () = tokio::time::sleep_until(until) => {}
                    () = withdraw.notified() => {
                        super::digest::end_gather(session, turn_id);
                        return Wait::Withdrawn;
                    }
                    () = moved.as_mut() => {}
                }
                continue;
            }
            // The person's prompt to a held chat waits out its hold first, unless the triage
            // ends it (`person_hold.rs`); the person's prompts that come meanwhile queue behind.
            if let Some(until) = super::person_hold::until(session, turn_id) {
                tokio::select! {
                    () = tokio::time::sleep_until(until) => {}
                    () = withdraw.notified() => {
                        super::person_hold::end(session, turn_id);
                        return Wait::Withdrawn;
                    }
                    () = moved.as_mut() => {}
                }
                continue;
            }
            let guard = tokio::select! {
                guard = session.turn_lock.lock() => guard,
                () = withdraw.notified() => return Wait::Withdrawn,
                () = moved.as_mut() => continue,
            };
            // A journal restore holds the chat for its whole try and the hold between tries
            // (`journal_restore.rs`, review of #37284 at 91b1343d, F2): a prompt that waited
            // before it began takes no turn until it ends or lapses, as a new one is admitted.
            if self.restore_holds(session) {
                drop(guard);
                tokio::select! {
                    () = done.as_mut() => continue,
                    () = withdraw.notified() => return Wait::Withdrawn,
                }
            }
            // Prompts a failed turn holds, or that wait for the owner, wait wherever they are; the
            // first other one is next. Read with the lock held: the turn that just ended may have
            // held this one.
            // A chat the rate limit holds starts no queued turn until its reset but acpmux's own
            // continuation, which goes ahead of what the hold keeps (`rate_hold.rs`).
            let (head, held, provenance) = {
                let queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                let mine = queue.iter().find(|q| q.turn_id == turn_id);
                let held = mine.is_some_and(QueuedPrompt::aside);
                let provenance = mine.and_then(|q| q.run.provenance.clone());
                let waits = |q: &&QueuedPrompt| {
                    q.aside() || Self::rate_holds(session, q.run.provenance.as_ref())
                };
                let head = queue.iter().find(|q| !waits(q)).is_none_or(|q| q.turn_id == turn_id);
                (head, held, provenance)
            };
            let moving = session.moving().is_some();
            let rate_held = Self::rate_holds(session, provenance.as_ref());
            if head && !held && !moving && !rate_held && session.turn().is_none() {
                if !self.shutting_down() {
                    match self.take_run_slot(session, provenance.as_ref()) {
                        // Claimed before `take_queued` takes it out of the count.
                        Ok(slot) => {
                            return Wait::Turn(TurnGuard::new(
                                ClaimedTurn::new(session, guard),
                                slot,
                            ));
                        }
                        // Its parent's run slots are all taken: it waits for one to free (or a
                        // limit to change), or to be withdrawn.
                        Err(parent) => {
                            drop(guard);
                            if slot_wait.is_none() {
                                slot_wait = Some(self.mark_waiting_for_slot(&parent, session));
                            }
                            tokio::select! {
                                () = moved => {}
                                () = freed => {}
                                () = withdraw.notified() => return Wait::Withdrawn,
                            }
                            continue;
                        }
                    }
                }
                // A stopping daemon starts no turn: the prompt stays queued in the log, and the
                // next daemon runs it (`restore_queues`).
                drop(guard);
                withdraw.notified().await;
                return Wait::Withdrawn;
            }
            drop(guard);
            tokio::select! {
                () = moved => {}
                () = withdraw.notified() => return Wait::Withdrawn,
            }
        }
    }

    /// A failed turn holds the prompts that waited behind it: they were written for a turn that
    /// went well. They go in again by themselves after the hold's wait (`digest.rs`
    /// `retry_held_agent_messages`), or sooner when a client resumes them (`resume_queue`) or sends
    /// one now (`put_next`); a prompt sent meanwhile runs ahead of them. The person's wait for
    /// Resume only once failed turns let them go [`PERSON_RETRIES`] times, or at once while the
    /// person's Retry After Errors is off.
    pub(super) fn pause_queue(self: &Arc<Self>, session: &Arc<Session>, turn_id: &str) {
        // Retry After Errors off (`autoResumeDelaysMs: []`, or `agents.autoRetry.enabled` false):
        // the person's prompts wait for their Resume at once. Read before the queue's lock.
        let retry_off = {
            let configured =
                self.config.try_read().ok().and_then(|c| c.auto_resume_delays_ms.clone());
            super::auto_resume::effective_delays(configured).is_empty()
        };
        let held: Vec<String> = {
            let mut queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let stop_held = session.stop_hold.load(Ordering::SeqCst) != 0;
            let mut retrying = Vec::new();
            let held: Vec<String> = queue
                .iter_mut()
                .filter(|q| !q.held && !q.sent_now)
                .map(|q| {
                    q.held = true;
                    if retry_off && !q.goes_in_by_itself() {
                        q.retries = q.retries.max(PERSON_RETRIES);
                    }
                    if !q.waits_for_resume(stop_held) {
                        retrying.push(q.prompt_id.clone());
                    }
                    q.prompt_id.clone()
                })
                .collect();
            // Logged under the lock that held them (`QUEUE_KINDS`). `retrying`: the held ones
            // that go in again by themselves, so a client says the queue is paused only for the
            // person's (`Session::queue_paused`).
            if !held.is_empty() {
                let msg = json!({"turnId": turn_id, "held": held, "retrying": retrying});
                self.append(session, "mux", "queue_paused", msg);
            }
            held
        };
        if !held.is_empty() {
            self.retry_held_agent_messages(session);
        }
    }

    /// Runs the prompts a failed turn held (`_acpmux/queue_edit` `resume`). False when none was.
    pub(super) fn resume_queue(&self, session: &Arc<Session>) -> bool {
        let mut resumed = false;
        let mut queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        // A person's Stop's hold ends with it (`cancel.rs`), under the lock that begins it.
        session.stop_hold.store(0, Ordering::SeqCst);
        for q in queue.iter_mut() {
            resumed |= std::mem::take(&mut q.held);
        }
        if resumed {
            session.queue_moved.notify_waiters();
            self.append(session, "mux", "queue_resumed", json!({"queued": session.queued()}));
        }
        drop(queue);
        resumed
    }

    /// Runs only the held prompts named in `ids` (the ones one failed turn held, `auto_resume.rs`).
    /// False when none of them was held. While a person's Stop holds the other agents' messages
    /// (`cancel.rs`), those stay held: an automatic release (a failed turn's retry wait, a
    /// continuation's end) never ends that hold; only the person's next turn or a resume does.
    /// Read under the queue's lock, where the hold begins and ends.
    pub(super) fn resume_held(&self, session: &Arc<Session>, ids: &[String]) -> bool {
        let mut released = Vec::new();
        let mut queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let stop_held = session.stop_hold.load(Ordering::SeqCst) != 0;
        for q in queue.iter_mut() {
            if ids.contains(&q.prompt_id)
                && !(stop_held && q.goes_in_by_itself())
                && std::mem::take(&mut q.held)
            {
                released.push(q.prompt_id.clone());
            }
        }
        let resumed = !released.is_empty();
        if resumed {
            session.queue_moved.notify_waiters();
            // Only those it let go: one the Stop still holds stays held, in a client and after a
            // restart (`restore_queue`).
            let msg = json!({"queued": session.queued(), "promptIds": released});
            self.append(session, "mux", "queue_resumed", msg);
        }
        drop(queue);
        resumed
    }

    /// Puts a waiting prompt sent now at the head of the queue; a failed turn no longer holds
    /// it, nor does the turn it stops. False when it no longer waits; `queue.not_author` when
    /// `editor` did not send it (`author.rs`).
    pub(super) fn put_next(
        &self,
        session: &Arc<Session>,
        prompt_id: &str,
        editor: crate::author::Editor<'_>,
    ) -> Result<bool, RpcError> {
        {
            let mut queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let Some(from) = queue.iter().position(|q| q.prompt_id == prompt_id) else {
                return Ok(false);
            };
            let Some(item) = queue.get(from) else { return Ok(false) };
            crate::author::may_change(editor, item.sender())?;
            // Checked under the lock that moves it (`queue_approve.rs`).
            released(item)?;
            // Only the last prompt sent now: one sent before it is a queued prompt again.
            queue.iter_mut().for_each(|q| q.sent_now = false);
            let mut q = queue.remove(from);
            (q.held, q.sent_now) = (false, true);
            queue.insert(0, q);
            let order: Vec<String> = queue.iter().map(|q| q.prompt_id.clone()).collect();
            let msg = json!({"promptId": prompt_id, "order": order, "next": true});
            self.append(session, "mux", "queue_order", msg);
        }
        session.queue_moved.notify_waiters();
        Ok(true)
    }

    /// With the turn lock held, takes a queued prompt out of the queue for its turn, with what it
    /// runs. A prompt `remove_queued` withdrew just as the lock freed (and counted off) gets no
    /// turn: the reply its `session/prompt` answers instead. One that still waits for the owner
    /// stays (`None`), whatever flag let its task out (`queue_approve.rs`): it never runs.
    pub(super) fn take_queued(
        &self,
        session: &Arc<Session>,
        prompt_id: &str,
        turn_id: &str,
    ) -> Result<Option<Arc<PromptRun>>, Value> {
        let run = {
            let mut queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let Some(i) = queue.iter().position(|q| q.turn_id == turn_id) else {
                return Err(withdrawn_reply(prompt_id, turn_id));
            };
            if let Some(q) = queue.get_mut(i).filter(|q| q.awaiting_owner) {
                // Its steer flag goes: once approved it runs in its place, never as a steer.
                q.steer = false;
                return Ok(None);
            }
            session.queued.fetch_sub(1, Ordering::SeqCst);
            let run = queue.remove(i).run;
            self.append(
                session,
                "mux",
                "dequeued",
                json!({"promptId": prompt_id, "turnId": turn_id, "queued": session.queued()}),
            );
            run
        };
        session.queue_moved.notify_waiters();
        Ok(Some(run))
    }

    /// `_acpmux/queue_remove`: `remove_queued`, refused while the chat is being moved.
    /// Only `editor`'s own prompt (`author.rs`), checked as it leaves; with `from_agents_only`
    /// (`acpmux session queue clear --from-agents`), only while it is still another agent's
    /// message, checked under the same lock: an edit that made it the person's keeps it queued.
    pub fn withdraw_queued(
        &self,
        session: &Arc<Session>,
        prompt_id: &str,
        editor: crate::author::Editor<'_>,
        from_agents_only: bool,
    ) -> Result<Withdrawn, RpcError> {
        if session.moving().is_some() {
            return Err(moving_error(session));
        }
        self.remove_queued_by(session, prompt_id, None, editor, from_agents_only, |_| true)
    }

    /// Takes a waiting prompt out of the queue before its turn starts; its `session/prompt` then
    /// answers `cancelled` with `_meta.acpmux.withdrawn`. False when the prompt is not waiting
    /// (it started, ended or was already removed).
    pub fn remove_queued(&self, session: &Arc<Session>, prompt_id: &str) -> bool {
        self.remove_queued_because(session, prompt_id, None)
    }

    /// `remove_queued`, its `queue_removed` record naming why (`withdrawn`: `withdraw.rs`).
    pub(super) fn remove_queued_because(
        &self,
        session: &Arc<Session>,
        prompt_id: &str,
        reason: Option<&str>,
    ) -> bool {
        self.remove_queued_by(session, prompt_id, reason, None, false, |_| true)
            .is_ok_and(|w| w == Withdrawn::Removed)
    }

    /// `remove_queued_because`, only when `editor` sent it (`author.rs`; `None`: the hub's own)
    /// and, with `from_agents_only`, only another agent's message, while `still` holds under the
    /// lock: a restored run's turn (not a newer copy's), the phone sweep's sender still ended.
    pub(super) fn remove_queued_by(
        &self,
        session: &Arc<Session>,
        prompt_id: &str,
        reason: Option<&str>,
        editor: crate::author::Editor<'_>,
        from_agents_only: bool,
        still: impl Fn(&QueuedPrompt) -> bool,
    ) -> Result<Withdrawn, RpcError> {
        // Taken out and logged under one lock (`QUEUE_KINDS`): a change and its record are one
        // step, so nothing rebuilt from the log between them loses it (`log_load.rs`).
        let mut queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(i) = queue.iter().position(|q| q.prompt_id == prompt_id && still(q)) else {
            return Ok(Withdrawn::NotWaiting);
        };
        let Some(item) = queue.get(i) else { return Ok(Withdrawn::NotWaiting) };
        // Who may change it first: a filtered removal tells no one else whose prompt it is.
        crate::author::may_change(editor, item.sender())?;
        if from_agents_only && item.run.agent.is_none() {
            return Ok(Withdrawn::NotFromAgent);
        }
        // Pin the identity before it leaves the queue: its runner may settle it meanwhile.
        let mut ledger = session.prompts.lock().unwrap_or_else(|e| e.into_inner());
        session.queued.fetch_sub(1, Ordering::SeqCst);
        let removed = queue.remove(i);
        let why = reason.map_or_else(|| json!({}), |reason| json!({"reason": reason}));
        if self.at_b749() {
            self.settle_removed(session, removed, &mut ledger, why);
        } else {
            // A removal a restore's hold could not keep on disk is put back and refused (review
            // of #37284 at b7496c3f, F1): b7496c3f answered it removed, and after a crash the
            // prompt waited again and ran.
            let msg = removed_record(session, &removed, why);
            if let Err(e) = self.append_answered(session, "mux", "queue_removed", msg) {
                session.queued.fetch_add(1, Ordering::SeqCst);
                queue.insert(i, removed);
                return Err(e);
            }
            self.settle_removed_logged(session, removed, &mut ledger);
        }
        drop(ledger);
        drop(queue);
        Ok(Withdrawn::Removed)
    }

    /// A prompt taken out of the queue (`remove_queued_because`, `supersede.rs`): its
    /// `queue_removed` record, with the fields of `why`, and its waiting `session/prompt` answers
    /// withdrawn. `ledger` was pinned before it left the queue.
    pub(super) fn settle_removed(
        &self,
        session: &Arc<Session>,
        removed: QueuedPrompt,
        ledger: &mut PromptLedger,
        why: Value,
    ) {
        let msg = removed_record(session, &removed, why);
        self.append(session, "mux", "queue_removed", msg);
        // Finish the best-effort append before settlement can evict the retry identity.
        self.settle_removed_logged(session, removed, ledger);
    }

    /// [`Self::settle_removed`] once its record is appended.
    fn settle_removed_logged(
        &self,
        session: &Arc<Session>,
        removed: QueuedPrompt,
        ledger: &mut PromptLedger,
    ) {
        let prompt_id = removed.prompt_id.as_str();
        if removed.restored {
            // Remove the exact restored identity even after its runner claimed it. `resume` is
            // only the startup hand-off marker; a taken/refused restored run can otherwise leave
            // a stale (prompt_id, turn_id) that poisons a retry with the same prompt id.
            session
                .restored
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .retain(|(id, turn)| id != prompt_id || turn != &removed.turn_id);
            let answer = if removed.declined.load(Ordering::SeqCst) {
                Err(queue_approve::declined_error(prompt_id, &removed.turn_id))
            } else {
                Ok(withdrawn_reply(prompt_id, &removed.turn_id))
            };
            if let Some((_, outcome)) = ledger.iter().find(|(id, _)| id == prompt_id) {
                prompt_ledger::settle_once(outcome, answer);
                super::turns::release_acceptance(session, prompt_id, outcome);
            }
            prompt_ledger::prune(ledger);
        }
        session.queue_moved.notify_waiters();
        // A stored permit: the waiting task sees it even before it polls.
        removed.withdraw.notify_one();
    }

    /// The record kinds `restore_queue` reads; the store parses no other line.
    pub(crate) const QUEUE_KINDS: &[&str] = &[
        // Restore the branch baseline in this same pass, never by rereading at attach.
        "git",
        "queued",
        "transfer_out",
        "transfer_aborted",
        "imported",
        "dequeued",
        "queue_removed",
        "user_message",
        "turn_started",
        "queue_updated",
        "queue_paused",
        "queue_resumed",
        "queue_order",
        // The owner's answer to a prompt that waits for them (`queue_approve.rs`).
        "queue_approved",
        "queue_declined",
        // What settles a dequeued prompt (`lost_start.rs`).
        "turn_result",
        "prompt_refused",
        // A paused agent pair's records (`agent_pairs.rs`).
        "agent_pair_held",
        "agent_pair_released",
        "agent_pair_dropped",
        "agent_pair_paused",
        "agent_pair_resumed",
    ];

    /// One session's queue, from its log (at load, `log_load.rs`, and for a chat moved here,
    /// `transfer_in.rs`): puts back every prompt the log shows queued but never dequeued, started
    /// or removed, in queue order, after any dequeued whose turn never started (`lost_start.rs`).
    /// They run once `resume_restored` starts them; a client that resends one meanwhile waits for
    /// that run (the ledger entry made here).
    /// Logs a `queued` copy, at the head and under the same ids, of each accepted direct prompt
    /// whose turn never started (`unstarted_prompt.rs`), and returns the copies. None while a turn
    /// runs (it may be that prompt's, starting its agent), and none for a prompt the ledger still
    /// waits on, one the log settled meanwhile (a Stop: `logged_prompt`), or one whose blocks
    /// cannot be rebuilt (hidden context, a document): a client resend of those still runs it.
    fn requeue_unstarted(
        &self,
        session: &Arc<Session>,
        left: Vec<EventRecord>,
    ) -> Vec<EventRecord> {
        if left.is_empty() || session.turn().is_some() {
            return Vec::new();
        }
        let mut copies = Vec::new();
        for e in left {
            let field = |k: &str| e.msg.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
            let (prompt_id, turn_id) = (field("promptId"), field("turnId"));
            let pending = {
                let ledger = session.prompts.lock().unwrap_or_else(|e| e.into_inner());
                ledger.iter().any(|(id, o)| *id == prompt_id && o.borrow().is_none())
            };
            if pending || self.logged_prompt(session, &prompt_id).is_some() {
                continue;
            }
            let Some(queued) = self.queued_copy_of(session, &e, &turn_id) else {
                tracing::warn!(session = %session.id, prompt = %prompt_id, "an unstarted prompt cannot be rebuilt; a resend runs it");
                continue;
            };
            let (record, stored) = self.append_logged(session, "mux", "queued", queued, None);
            if stored {
                copies.push(record);
            }
        }
        copies
    }

    /// The `queued` record that puts the prompt logged as `msg` (its `user_message`) back at the
    /// head of the queue under turn `turn_id`, with what it came with that its run checks again
    /// (`requeue_unstarted`, `unread_steer.rs`). None when its blocks cannot be rebuilt (hidden
    /// context, a document).
    pub(super) fn queued_copy(
        &self,
        session: &Session,
        msg: &Value,
        turn_id: &str,
    ) -> Option<Value> {
        let field = |k: &str| msg.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
        let blocks = self.logged_prompt_blocks(session, msg)?;
        let mut queued = json!({
            "text": field("text"),
            "client": msg.get("client").cloned().unwrap_or(json!("acpmux")),
            "position": 0,
            "promptId": field("promptId"),
            "turnId": turn_id,
            "prompt": blocks,
            // Gated as it came: a prompt from the CLI's unix socket never was, so a restart
            // does not hold it on a trust question nobody asked (cmux#37231). The gated ones
            // are checked again, since the folder's trust may have changed across the
            // restart, as is one from a log from before `user_message` recorded its gate.
            "trustGate": msg.get("trustGate").and_then(Value::as_bool).unwrap_or(true),
            "restored": "unstarted",
        });
        for k in unstarted_prompt::KEPT {
            if let Some(v) = msg.get(k) {
                queued.set(k, v.clone());
            }
        }
        Some(queued)
    }

    /// Runs the prompts `restore_queue` put back, each in its place in the queue (after any
    /// turn recovered from an agent host). Called at daemon start, after adoption, and after an
    /// import. A chat whose log is read later resumes its own (`log_load.rs`).
    pub fn resume_queues(self: &Arc<Self>) {
        self.queues_resumed.store(true, Ordering::SeqCst);
        // And what a resumed agent pair still held when the daemon stopped (`agent_pairs.rs`).
        self.resume_agent_pair_drains();
        // A chat whose log is being read holds its load lock for the whole read: waiting for it
        // here put the daemon's ready line behind the background pass (224 ms of 232 ms at 50
        // chats, ~1.8 s at 500). Those chats are settled after, by one background pass that
        // waits for each in turn; a read that began after `queues_resumed` resumes its own.
        let mut busy = Vec::new();
        for session in self.sessions() {
            // Under its load lock: a log read now resumes its own queue (`log_load.rs`).
            let loaded = match session.log_load.try_lock() {
                Ok(loaded) => loaded,
                Err(std::sync::TryLockError::Poisoned(e)) => e.into_inner(),
                Err(std::sync::TryLockError::WouldBlock) => {
                    busy.push(session.clone());
                    continue;
                }
            };
            if *loaded {
                self.resume_restored(std::slice::from_ref(&session));
            }
        }
        if busy.is_empty() {
            return;
        }
        let hub = self.clone();
        let settle = move || {
            for session in busy {
                // Each chat once: a read that ended meanwhile resumed it already (`resume` mark).
                let loaded = session.log_load.lock().unwrap_or_else(|e| e.into_inner());
                if *loaded {
                    hub.resume_restored(std::slice::from_ref(&session));
                }
            }
        };
        if tokio::runtime::Handle::try_current().is_ok() {
            drop(tokio::task::spawn_blocking(settle));
        } else {
            settle();
        }
    }

    /// The daemon start's [`Self::resume_queues`], after its ready line: the queues count as
    /// resumed now (a log read from here on resumes its own chat, and a prompt starts its chat's
    /// restored prompts first, `resume_pending_restored`), and the pass over every chat runs in
    /// the background, so nothing per chat runs before ready
    /// (`docs/design/acpmux-per-chat-startup.md`: a chat's readiness is its own). Inline, the
    /// chats whose logs were read cost 303-1332 ms of `resume queues` at 500 chats on a loaded
    /// host.
    pub(super) fn resume_queues_after_ready(self: &Arc<Self>) {
        self.queues_resumed.store(true, Ordering::SeqCst);
        let hub = self.clone();
        if tokio::runtime::Handle::try_current().is_ok() {
            drop(tokio::task::spawn_blocking(move || hub.resume_queues()));
        } else {
            hub.resume_queues();
        }
    }

    /// Before a new prompt to `session` runs: the chat's restored prompts the startup pass
    /// (`resume_queues`) has not reached yet start first, so the new one never goes ahead of a
    /// prompt queued under the previous daemon. Constant: one look at the chat's queue, and
    /// nothing once its restored prompts started (their `resume` marks).
    pub(super) fn resume_pending_restored(self: &Arc<Self>, session: &Arc<Session>) {
        if !self.queues_resumed.load(Ordering::SeqCst) {
            return;
        }
        let pending = session
            .queue
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .iter()
            .any(|q| q.resume);
        if !pending {
            return;
        }
        // Under its load lock, as the pass does: a log read again meanwhile resumes its own.
        let loaded = session.log_load.lock().unwrap_or_else(|e| e.into_inner());
        if *loaded {
            self.resume_restored(std::slice::from_ref(session));
        }
    }

    /// [`Self::resume_queues`] for one chat that came or woke here (a move's finish, an auto
    /// move's activate): its queue goes on, and the agent pairs' drains. Constant in the
    /// daemon's chats once the queues were resumed: the whole pass inside a move's freeze took
    /// 174 ms at p95 on the super-highway ring (2026-11-29 08:10Z window), on lane VMs holding
    /// hundreds of chats. Before that it is the whole pass, as it always was.
    pub(super) fn resume_queue_of(self: &Arc<Self>, session: &Arc<Session>) {
        if !self.queues_resumed.load(Ordering::SeqCst) {
            self.resume_queues();
            return;
        }
        self.resume_agent_pair_drains();
        let loaded = session.log_load.lock().unwrap_or_else(|e| e.into_inner());
        if *loaded {
            self.resume_restored(std::slice::from_ref(session));
        }
    }

    /// Runs `sessions`' restored prompts not started yet (each once: its `resume` mark). A chat
    /// in a privacy-protected folder that no client shows waits for the person instead
    /// (`protected_hold.rs`).
    pub(super) fn resume_restored(self: &Arc<Self>, sessions: &[Arc<Session>]) {
        self.resume_restored_as(sessions, false);
    }

    /// `resume_restored`; `asked`: the person asked for these chats now, so a protected folder
    /// holds nothing (`release_protected_hold`).
    pub(super) fn resume_restored_as(self: &Arc<Self>, sessions: &[Arc<Session>], asked: bool) {
        for session in sessions {
            if !asked && self.hold_in_protected_folder(session) {
                continue;
            }
            // A copy's first start: no restored wait or held message goes in (`clone_boot.rs`).
            // Its retry wait is settled for good (`restore_auto_resume` writes the skip).
            if self.clone_of().is_some() {
                self.restore_auto_resume(session);
                self.start_restored(session);
                continue;
            }
            // The rate-limit hold, park and strikes its log says it had, before anything of it
            // goes on: its queue then waits for the hold, and its continuation for the park.
            self.restore_rate_hold(session);
            self.restore_auto_resume(session);
            // What the restored inbox holds new goes in as it may (`inbox.rs`).
            {
                let (hub, session) = (self.clone(), session.clone());
                tokio::spawn(async move {
                    hub.wait_startup().await;
                    hub.inbox_review(&session);
                });
            }
            // Agent messages a failed turn held before the restart go in again by themselves.
            self.retry_held_agent_messages(session);
            // Subagents a restart cut off from their retry wait get their next attempt planned.
            self.rearm_subagent_retries(session);
            self.start_restored(session);
        }
    }

    /// Runs the chat's restored prompts not started yet (each once: its `resume` mark), and
    /// nothing else `resume_restored` does.
    pub(super) fn start_restored(self: &Arc<Self>, session: &Arc<Session>) {
        {
            let restored: Vec<QueuedPrompt> = session
                .queue
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .iter_mut()
                .filter_map(|q| std::mem::take(&mut q.resume).then(|| q.clone()))
                .collect();
            for q in restored {
                let hub = self.clone();
                let session = session.clone();
                tokio::spawn(async move {
                    // After the login env and the catalog reload: its harness may need them.
                    hub.wait_startup().await;
                    let opts = PromptOptions {
                        prompt_id: Some(q.prompt_id.clone()),
                        message_id: q.run.message_id.clone(),
                        control: q.run.control,
                        cloud_mobile: q.run.cloud_mobile,
                        trust_gate: q.run.trust_gate,
                        // Who sent it: a queued agent message stays that agent's after a restart.
                        provenance: q.run.provenance.clone(),
                        message_sender: q.run.message_sender.clone(),
                        agent: q.run.agent.clone(),
                        class: q.run.class,
                        display_parts: q.run.display_parts.clone(),
                        ..PromptOptions::default()
                    };
                    let blocks = q.run.blocks.clone();
                    let result = hub.run_prompt(&session, blocks, &q.client, false, opts).await;
                    // A client that resent this prompt id waits on the entry `restore_queues` made.
                    let mut ledger = session.prompts.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some((_, outcome)) = ledger.iter().find(|(id, _)| *id == q.prompt_id) {
                        prompt_ledger::settle_once(outcome, result.clone());
                        super::turns::release_acceptance(&session, &q.prompt_id, outcome);
                    }
                    prompt_ledger::prune(&mut ledger);
                    drop(ledger);
                    hub.settle_restored_run(&session, &q, result);
                });
            }
        }
    }
}

impl Hub {
    /// What a restored prompt's run `result` leaves of its queue entry (`start_restored`).
    ///
    /// Refused before its turn (its harness is gone, or it may not start under the chat's
    /// control): it leaves the queue, so the prompts behind it still run, and its
    /// `prompt_refused` says why, so it never just disappears. Taken without its turn (another
    /// agent's message the chat's inbox, its surge or a hold took): it leaves the queue too,
    /// logged, so the next restore does not run it again. Before, only a refusal took it out:
    /// Mango's 66 background notices went to its inbox again at every daemon start and its queue
    /// never drained (2026-11-25). Only this copy: a turn that ran it took it out already, and
    /// one that ran it and failed may have put it back under a new turn id (`digest.rs`
    /// `requeue_unread`), which waits on.
    pub(super) fn settle_restored_run(
        &self,
        session: &Arc<Session>,
        q: &QueuedPrompt,
        result: Result<Value, RpcError>,
    ) {
        // Check the restored run's identity under the same lock that removes it: an unread
        // turn can requeue this prompt with a new turn id while its old run is settling.
        let remove = |reason| {
            self.remove_queued_by(session, &q.prompt_id, reason, None, false, |r| {
                r.turn_id == q.turn_id
            })
            .is_ok_and(|w| w == Withdrawn::Removed)
        };
        match result {
            Err(e) => {
                if remove(None) {
                    tracing::warn!(session = %session.id, prompt = %q.prompt_id, "restored prompt refused: {}", e.message);
                    let msg = json!({"promptId": q.prompt_id, "turnId": q.turn_id, "client": q.client, "error": e.message, "data": e.data});
                    self.append(session, "mux", "prompt_refused", msg);
                }
            }
            Ok(_) => {
                if remove(Some("taken")) {
                    tracing::info!(session = %session.id, prompt = %q.prompt_id, "restored prompt taken without its turn: it leaves the queue");
                }
            }
        }
    }
}

/// What a queue restore that ended quiet carries into the next one (`Hub::restore_queue_after`,
/// `restore_point.rs`): the branch, the held prompts and the order. Every other part of the read
/// was empty at that seq.
#[derive(Debug, Clone, Default, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct QueueCarry {
    pub(crate) git_branch: Option<String>,
    pub(crate) held: Vec<String>,
    pub(crate) retrying: Vec<String>,
    pub(crate) order: Value,
    /// The pair records a load past the point still reads: held messages still owed and each
    /// peer's last pause or resume (`agent_pairs.rs` `carried_records`). A chat another agent
    /// paused a pair with holds them for weeks; they are carried, not a reason to read its log
    /// whole at every start.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) pairs: Vec<crate::store::EventRecord>,
}

/// The `queue_removed` record of `removed`, with the fields of `why`.
fn removed_record(session: &Session, removed: &QueuedPrompt, why: Value) -> Value {
    let mut msg = json!({"promptId": removed.prompt_id, "turnId": removed.turn_id,
                         "queued": session.queued()});
    if let (Some(msg), Value::Object(why)) = (msg.as_object_mut(), why) {
        msg.extend(why);
    }
    msg
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "queue_resume_tests.rs"]
mod resume_tests;
