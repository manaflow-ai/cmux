//! Part of `Hub` (`hub/mod.rs`): prompts awaiting a turn, durable in `queued` records;
//! a new daemon runs them (`restore_queues`, `resume_queues`).

use super::queue_admission::QueueLimits;
use super::subsession_runs::{ClaimedTurn, TurnGuard, WaitMark};
use super::*;
use cmux_json::JsonSet as _;
use std::sync::atomic::Ordering;

/// Retires the queue count if an admission deadline drops the lock wait.
struct TurnLockWait<'a>(Option<&'a std::sync::atomic::AtomicU64>);

impl Drop for TurnLockWait<'_> {
    fn drop(&mut self) {
        if let Some(count) = self.0 {
            count.fetch_sub(1, Ordering::SeqCst);
        }
    }
}

// Dequeued, unstarted: back at the head.
#[path = "lost_start.rs"]
mod lost_start;
// Unstarted direct prompt: back at head.
#[path = "unstarted_prompt.rs"]
mod unstarted_prompt;
// The waiting records and the order a restore reads, indexed (`restore_queue`).
#[path = "queue_waiting.rs"]
mod queue_waiting;
// A new daemon rebuilds each queue from its log (`restore_queue`).
#[path = "queue_restore.rs"]
mod queue_restore;

// A person's prompt awaits the owner's OK.
#[path = "queue_approve.rs"]
mod queue_approve;
pub use queue_approve::Approver;
pub(crate) use queue_approve::approved_prompts_error;
pub(super) use queue_approve::{HeldFold, approved_error, declined_error, released};

// Replaces sender's queued prompt by key.
#[path = "supersede.rs"]
pub(super) mod supersede;

/// Ids and outcomes (`prompt_ledger.rs`).
pub(super) type PromptLedger = std::collections::VecDeque<(String, PromptOutcome)>;

/// What `_acpmux/queue_remove` did with one prompt (`Hub::withdraw_queued`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Withdrawn {
    Removed,
    /// Not in the queue: it started, ended or was already removed.
    NotWaiting,
    /// Kept: only agent messages asked, and this is the person's or person-edited.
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
    /// Answers the waiting prompt withdrawn.
    pub(super) withdraw: Arc<Notify>,
    /// What it runs when its turn comes: an edit (`queue_edit.rs`) replaces it.
    pub(super) run: Arc<PromptRun>,
    /// Rebuilt from the log at daemon start (`restore_queues`).
    pub(super) restored: bool,
    /// Rebuilt, and no task runs it yet (`resume_queues`).
    pub(super) resume: bool,
    /// Steer now (`queue_edit.rs`).
    pub(super) steer: bool,
    /// A steer queued before the held turn showed; steers in once it does (Leo, 2026-11-14:
    /// "but all my things should be steer by default in the app?").
    pub(super) steer_on_start: bool,
    /// Held by a failed turn until resumed.
    pub(super) held: bool,
    /// Awaits the owner (`queue_approve.rs`): skipped, never steered.
    pub(super) awaiting_owner: bool,
    /// Version: +1 per author edit; `_acpmux/queue_approve` names it.
    pub(super) revision: u64,
    /// Declined: answers `queue.declined`.
    pub(super) declined: Arc<std::sync::atomic::AtomicBool>,
    /// Sent now (`put_next`): a turn that fails as it stops does not hold it.
    pub(super) sent_now: bool,
    /// Joined an agent turn (`digest.rs`): answers with it, requeues if it failed.
    pub(super) joined: Arc<StdMutex<Option<super::digest::Joined>>>,
    /// Requeued once (`requeue_joined`).
    pub(super) requeued: bool,
    /// Holds that released it; each next hold waits longer.
    pub(super) retries: usize,
}

impl QueuedPrompt {
    /// The person who sent it (`author.rs`), `None` for the owner or an agent.
    pub(super) fn sender(&self) -> Option<&str> {
        crate::author::of_provenance(self.run.provenance.as_ref())
    }

    /// Held by a failed turn or the owner.
    pub(super) fn aside(&self) -> bool {
        self.held || self.awaiting_owner
    }

    /// Another agent's message, or acpmux's inbox notice of such messages (`inbox.rs`): no
    /// prompt of the person's, so a failed turn's hold lets it go by itself (`digest.rs`
    /// `retry_held_agent_messages`) and never waits for the person's Resume. A notice held
    /// as the person's prompt sat under "Paused after an error" until Resume (Leo, 2026-11-05:
    /// "Why is the thing still queued? ... don't show these kinds of things").
    pub(super) fn goes_in_by_itself(&self) -> bool {
        self.run.agent.is_some() || super::inbox::is_notice(self.run.provenance.as_ref())
    }

    /// Whether a hold waits for Resume: agent messages only under Stop (`cancel.rs`), the
    /// person's after [`PERSON_RETRIES`] (Leo, 2026-11-05: "Don't have it work this kind of way").
    pub(super) fn waits_for_resume(&self, stop_held: bool) -> bool {
        if self.goes_in_by_itself() { stop_held } else { self.retries >= PERSON_RETRIES }
    }
}

/// Self-releases of a person's held prompt before it waits for Resume.
pub(super) const PERSON_RETRIES: usize = 3;

/// A queued prompt and the rules it runs under.
#[derive(Debug, Clone)]
pub(super) struct PromptRun {
    pub(super) blocks: Vec<Value>,
    /// Sanitized display metadata per ACP block; transcript only, never sent to the agent.
    pub(super) display_parts: Option<Value>,
    pub(super) control: Control,
    pub(super) cloud_mobile: bool,
    pub(super) trust_gate: bool,
    /// Sender (`prompt_provenance.rs`); edits add the editor.
    pub(super) provenance: Option<Value>,
    /// Agent sender (`digest.rs`); `None` if person's or edited.
    pub(super) agent: Option<String>,
    /// Agent class (`prompt_class.rs`); `None` if person's/edited.
    pub(super) class: Option<crate::prompt_class::PromptClass>,
    /// Its `_meta.acpmux.supersede` key (`supersede.rs`); an edit drops it.
    pub(super) supersede: Option<String>,
    /// Full-access machine of the sender; kept only by its edits.
    pub(super) full_access_device: Option<String>,
    /// Delivery metadata, normalized or restored.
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
    /// `_meta.acpmux.interrupt`: head of queue, turn stops.
    pub(super) interrupt: bool,
    /// The turn `interrupt` targets; no other turn stops.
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
    /// Prompts it replaced (`enqueue`).
    pub(super) replaced: &'a std::sync::OnceLock<Vec<String>>,
    /// `PromptOptions::no_queue`.
    pub(super) no_queue: bool,
    /// `PromptOptions::admitted`.
    pub(super) admitted: bool,
    /// Auto-continuation (`auto_resume.rs`): never queues; waits for the lock, then `check_cut`.
    pub(super) after_turn: bool,
    /// [`QueuedPrompt::steer_on_start`]: steer sent early.
    pub(super) steer_on_start: bool,
    /// Answer deadline (`prompt_admission.rs`): past it, queues. None: waits.
    pub(super) answer_due: Option<tokio::time::Instant>,
}

/// A queued task's waits: withdrawal, joined turn, decline.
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

/// Error while the chat moves (`transfer_out.rs`); a committed move keeps its mark
/// (`MOVED_AWAY`), answering where it went.
pub(super) fn moving_error(session: &Session) -> RpcError {
    // Auto mode froze it (`auto_hold.rs`): no move is under way.
    if session.moving().as_deref() == Some(super::AUTO_AWAY) {
        return super::auto_hold::away_error(session);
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

/// Reply when `take_queued` missed it: the inbox digest's answer (`inbox_digest.rs` takes
/// lock-free), else `withdrawn`.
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

/// [`gone_reply`], unless declined (`queue_approve.rs`), which wins.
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

/// Restored approved prompts run under the stricter rules (`queue_approve.rs`); none named
/// means the Web's.
fn approved_rules(run: PromptRun, approval: Option<&Value>) -> PromptRun {
    let Some(approval) = approval else { return run };
    let control = Control::from_recorded(approval.get("control").and_then(Value::as_str));
    let trust_gate = approval.get("trustGate").and_then(Value::as_bool).unwrap_or(true);
    run.restricted(control, trust_gate, None)
}

/// Whether an unheld prompt waits (queue lock).
pub(super) fn queue_waits(session: &Session) -> bool {
    let queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    queue.iter().any(|q| !q.aside())
}

/// [`queue_waits`] at start; persons ignore gathers (`digest.rs` `AGENT_GATHER_MS`).
fn queue_waits_for(session: &Session, agent: bool) -> bool {
    let gather = if agent { None } else { super::digest::open_gather(session) };
    let queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    queue.iter().any(|q| !q.aside() && gather.as_ref().is_none_or(|t| *t != q.turn_id))
}

impl Hub {
    /// Gets a prompt its turn, at once or after queueing (`accept` hears `queued`, plus
    /// `waitsForSlot` when a sub-session's parent slots are full: `subsession_runs.rs`).
    /// Returns turn id, waited, lock with slot, (maybe edited) run; `Err` if dequeued.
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
        // Under the queue lock: agent turns join only claimed restored ones.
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
            // Withdrawn meanwhile: never runs.
            Some((turn_id, Some(waits))) => (turn_id, Some(waits)),
            Some((turn_id, None)) => return Err(Ok(withdrawn_reply(p.prompt_id, &turn_id))),
            // Nothing is awaited from this check to the commit below.
            None => {
                if let Some(refused) = self.takes_no_prompt(session, &p) {
                    return Err(Err(refused));
                }
                // Reuse the prepared Cloud turn's id so the platform fence covers it.
                let turn_id = session
                    .prepared_turn_id(p.prompt_id)
                    .unwrap_or_else(|| uuid::Uuid::now_v7().to_string());
                // Agent messages wait behind held ones to join them (`digest.rs`), held under Stop
                // (`cancel.rs`).
                let stop_held =
                    p.agent.is_some() && (session.stop_hold.load(Ordering::SeqCst) != 0);
                if p.agent.is_some() && !stop_held {
                    // A Stop since the read above keeps them: the release checks under the lock.
                    self.release_held_agent_messages(session, 0);
                }
                // One step under `admit`: of two simultaneous prompts, the second queues and is accepted
                // at once (fuzz row g, g1). Nothing is awaited.
                let awaiting_owner = crate::author::awaits_owner(p.provenance);
                let waiting = loop {
                    // Admit only once a journal restore settles (`journal_restore.rs`).
                    let done = session.restore_done.notified();
                    tokio::pin!(done);
                    done.as_mut().enable();
                    if session.restoring.load(Ordering::SeqCst) {
                        // Restore owns the journal to its last page; retry after it.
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
                    // Held (`pause_queue`) and owner-awaiting (`author.rs`) prompts
                    // don't count; those always queue.
                    let mut held = session.queue().iter().filter(|q| q.aside()).count() as u64;
                    // A person's prompt skips gather waits (`digest.rs` `AGENT_GATHER_MS`).
                    if p.agent.is_none() && super::digest::open_gather(session).is_some() {
                        held += 1;
                    }
                    // Compaction jumps rate-held prompts (`rate_hold.rs`, `compact_first.rs`)
                    let rate_compaction = p.after_turn
                        && (super::auto_resume::rate_compaction_runs(session)
                            || super::cold_wake::goes_ahead_of_batch(session, p.provenance));
                    // A claim not yet shown (`start_turn` awaits) is a turn; a prompt
                    // counts in `queued` until it claims.
                    let waiting = stop_held
                        || (session.queued() > held && !rate_compaction)
                        || (session.turn_claimed() && !p.after_turn)
                        || session.turn().is_some()
                        || awaiting_owner;
                    // Never queues: busy if it'd wait; rechecked under the lock below.
                    if p.no_queue && waiting {
                        return Err(Err(super::auto_resume::retry_turn::busy()));
                    }
                    // Idle chat: agent messages batch (`digest.rs` `gathers`).
                    let gather = !waiting && super::digest::gathers(session, &p);
                    if gather {
                        // Wait a burst past the cold batch's deadline (`cold_wake.rs`): its
                        // notice leads (`take_joined`). Time-watch wakes don't.
                        let wait = self.cold_batch_wait(session, p.provenance, now_ms());
                        let until = tokio::time::Instant::now()
                            + std::time::Duration::from_millis(
                                wait + super::digest::AGENT_GATHER_MS,
                            );
                        *session.gathering.lock().unwrap_or_else(|e| e.into_inner()) =
                            Some((turn_id.clone(), until));
                    }
                    // Person's prompt to a held chat batches (`person_hold.rs`).
                    let hold =
                        !waiting && !gather && hold_ms.is_some() && super::person_hold::holds(&p);
                    if let Some(ms) = hold_ms.filter(|_| hold) {
                        super::person_hold::open(session, &turn_id, ms);
                    }
                    session.queued.fetch_add(1, Ordering::SeqCst);
                    break waiting || gather || hold;
                };
                let withdraw = if waiting {
                    // Retakes `admit`: no restore between final check and queued record.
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
                    // A small model triages them: urgent ends the hold.
                    if hold_ms.is_some()
                        && super::person_hold::holds(&p)
                        && super::person_hold::is_open(session)
                    {
                        self.triage_held(session, p.text.to_owned());
                    }
                    // Person's prompt unparks it once queued (`rate_hold.rs`).
                    self.persons_prompt_unparks(session, p.agent, p.provenance);
                    Some(waits)
                } else {
                    None
                };
                (turn_id, withdraw)
            }
        };
        // Counted as awaiting a run slot once queued, so the `queued` summary says so.
        let (withdraw, _slot_wait): (_, Option<WaitMark<'_>>) = match withdraw {
            Some(withdraw) => (withdraw, None),
            None => 'run: {
                let guard = if p.no_queue {
                    // The lock may be held by a prompt with no turn yet. A turn or queued
                    // prompt (read under lock) still means busy.
                    let guard = session.turn_lock.try_lock().ok();
                    // Restore: busy too (#37284 at 4dcbe192, F3).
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
                    // A restore that took the lock first may postdate this admission (review of
                    // #37284 at 4dcbe192, F3): wait until it ends or lapses, never touching its
                    // seqs. Wait until the sender's due (`prompt_admission.rs`) or
                    // `TURN_LOCK_WAIT`: a lock still held then (unshown turn, lost call) gives
                    // None; it queues. Waiting longer frees nothing.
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
                    // `waiting` predates the lock: prompts approved/resumed since stay ahead
                    // (`queue_approve.rs`). A rate-held chat starts only its compaction
                    // (`rate_hold.rs`).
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
                    return Err(Err(closing_error()));
                }
                // Moved meanwhile (`transfer_out.rs`).
                if session.moving().is_some() {
                    return Err(Err(moving_error(session)));
                }
                // A turn whose task locks later (`carried_turn.rs`, host-recovered): this
                // prompt queues behind it.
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
                            session.accept_prepared(p.prompt_id, &turn_id);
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
                            session.accept_prepared(p.prompt_id, &turn_id);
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
        // An untakeable steer goes next and stops the running turn, unless its target ended.
        if p.interrupt {
            let running = session.turn().map(|t| t.turn_id);
            if self.put_next(session, p.prompt_id, None).is_ok_and(|next| next)
                && let Some(running) = running
                && p.interrupt_turn.is_none_or(|aimed| aimed == running)
            {
                self.cancel_turn_for_replacement(session, &running, p.prompt_id).await;
            }
        }
        // Withdrawals answer now. A lane report behind its parent's close is
        // refused (`turns.rs`): no reopen.
        let (guard, run) = loop {
            match self.queue_turn(session, &turn_id, &withdraw).await {
                Wait::Turn(guard) => match self.take_queued(session, p.prompt_id, &turn_id) {
                    Ok(Some(run)) => break (guard, run),
                    // It still waits for the owner, whatever let it out (`queue_approve.rs`).
                    Ok(None) => drop(guard),
                    // Withdrawn, declined, or in an inbox digest (`inbox_digest.rs`). Free the
                    // turn for the digest; if requeued (`requeue_joined`), wait again.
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
                // Joined an agent turn (`digest.rs`); if requeued (`requeue_joined`), wait.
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
                    let on_start = session
                        .queue
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .iter()
                        .any(|q| q.turn_id == turn_id && q.steer_on_start && !q.steer);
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
                    let answer =
                        self.steer_queued(session, run, p.client, p.prompt_id, on_start).await;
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

    /// Runs a queued prompt sent now (`queue_edit.rs` `send_now`) as a steer under its id;
    /// if the turn ended, it goes next. `on_start` ([`QueuedPrompt::steer_on_start`]): it
    /// stops nothing and requeues.
    pub(super) async fn steer_queued(
        self: &Arc<Self>,
        session: &Arc<Session>,
        run: Arc<PromptRun>,
        client: &str,
        prompt_id: &str,
        on_start: bool,
    ) -> Answer {
        let (control, trust_gate) = (run.control, run.trust_gate);
        let digest = super::digest::inbox_digest::is_digest(run.provenance.as_ref());
        // Send now marks it in `steer_now.step`.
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
            // A late digest queues after the person's; stops no turn.
            interrupt: !digest && !on_start,
            provenance,
            message_sender: run.message_sender.clone(),
            agent: run.agent.clone(),
            class: run.class,
            display_parts: run.display_parts.clone(),
            full_access_device: run.full_access_device.clone(),
            // Send now is the person's; agent digests skip capped turns (`turn_cap.rs`).
            send_now: !digest || persons,
            // Taken out of the queue to steer: if it waits again, it waited already.
            admitted: true,
            ..Default::default()
        };
        Box::pin(self.run_prompt(session, run.blocks.clone(), client, true, opts)).await
    }

    /// Stops `turn_id` only if still running, not a later one.
    pub(super) async fn cancel_turn(self: &Arc<Self>, session: &Arc<Session>, turn_id: &str) {
        if session.turn().is_some_and(|t| t.turn_id == turn_id)
            && let Err(e) = self.cancel(session).await
        {
            tracing::warn!(session = %session.id, "interrupt for a steer: {}", e.message);
        }
    }

    /// Stops it, keeping the replacing prompt.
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

    /// Queues a prompt behind the running turn, telling every client. `Notify` fires when
    /// `remove_queued` withdraws it or it joins an agent turn (`joined`, `digest.rs`). Returns
    /// its insert place (1: next) for `inbox_digest.rs`. Refused: uncounted, and
    /// `session/prompt` answers that.
    pub(super) fn enqueue_or_refuse(
        &self,
        session: &Arc<Session>,
        p: &Slot<'_>,
        turn_id: &str,
        limits: QueueLimits,
    ) -> Result<(Waits, u64), Answer> {
        // Waits may outrun the cut check: a queuing continuation has lost its cut.
        if p.after_turn {
            session.queued.fetch_sub(1, Ordering::SeqCst);
            return Err(Err(super::auto_resume::superseded()));
        }
        self.enqueue(session, p, turn_id, limits, false, |_, waits| waits).map_err(Err)
    }

    /// Why the chat takes no prompt now, for [`Self::queue_slot`] and deferral.
    pub(super) fn takes_no_prompt(&self, session: &Session, p: &Slot<'_>) -> Option<RpcError> {
        // A chat being moved takes no prompt: its new daemon does (`transfer_out.rs`).
        if session.moving().is_some() {
            return Some(moving_error(session));
        }
        // A watched chat takes no prompt until it is taken over (`watch.rs`).
        if session.read_meta(|m| m.watching.clone()).is_some() {
            return Some(super::watch::read_only());
        }
        // The terminal takes prompts now (`release_to_watch.rs`).
        if session.releasing.load(Ordering::SeqCst) {
            return Some(super::release_to_watch::releasing_error());
        }
        // Lane report, closing parent (`lane_reports.rs`).
        if refuses_closing(p) && closing(session) {
            return Some(closing_error());
        }
        // Nor once a shutdown began: no agent may start from then on (`shutdown.rs`).
        if refuses_closing(p) && self.shutting_down() {
            return Some(super::shutdown::shutting_down_error());
        }
        None
    }

    /// Puts `p` in the queue; without room (`queue_admission.rs`), changes nothing.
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

    /// [`Self::enqueue`] with `session.admit` already held, so admission checks and
    /// inserts atomically without relocking.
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
        // Lets a new daemon run it (`restore_queues`); built before the queue lock
        // so big images don't hold it.
        let mut queued = json!({"text": p.text, "client": p.client, "promptId": p.prompt_id, "turnId": turn_id, "prompt": p.blocks, "control": p.control.as_str(), "trustGate": p.trust_gate, "cloudMobile": p.cloud_mobile});
        if let Some(agent) = p.agent {
            queued.set("fromAgent", json!(agent));
        }
        if let Some(class) = p.class {
            queued.set("class", json!(class));
        }
        if let Some(key) = p.supersede {
            queued.set("supersede", json!(key));
        }
        // Bubble, not queue row (Leo: "my message passes through the composer
        // hat/composer area and it looks like it goes through the queue and THEN goes
        // properly").
        if p.steer_on_start {
            queued.set("steerOnStart", json!(true));
        }
        // It waits for the owner (`queue_approve.rs`); a restart keeps it waiting.
        if awaiting_owner {
            queued.set("awaitingOwner", json!(true));
            queued.set("revision", json!(0));
        }
        // Kept now so its queued row shows them.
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
        // First: `mark_pasted` reads provenance.
        let mut queued = crate::prompt_provenance::marked(queued, p.provenance);
        super::session::mark_pasted(&mut queued, p.blocks);
        // A restore may have started meanwhile; admission is held so the receipt is durable.
        if session.restoring.load(Ordering::SeqCst)
            || session.restore_token.load(Ordering::SeqCst) != 0
        {
            session.queued.fetch_sub(1, Ordering::SeqCst);
            return Err(super::prompt_admission::restore_deadline());
        }
        let mut queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        // Checked and inserted under one lock. A refusal precedes any side effect
        // and releases the reservation.
        let refused = |_: &RpcError| {
            session.queued.fetch_sub(1, Ordering::SeqCst);
        };
        if awaiting_owner {
            queue_approve::held_cap(&queue, p.provenance).inspect_err(refused)?;
        }
        // Prompts it replaces leave as it enters, so they don't count against room.
        let replaces = |q: &QueuedPrompt| {
            p.supersede.is_some_and(|key| supersede::superseded(q, key, p.agent, p.prompt_id))
        };
        if !p.admitted {
            // Others waiting, queued or about to (`Session::queued` counts them).
            let others = session.queued.load(Ordering::SeqCst).saturating_sub(1);
            // A digest's taken messages, out of the queue until `take_joined` or requeue:
            // charge read under the queue lock.
            let taken = session.digest_bytes.load(Ordering::SeqCst);
            super::queue_admission::room(&queue, others, taken, size, replaces, limits)
                .inspect_err(refused)?;
        }
        // Superseded ones leave under this lock, ledger pinned first (`supersede.rs`).
        let superseded = p.supersede.map(|key| {
            let gone = supersede::take(session, &mut queue, key, p.agent, p.prompt_id);
            (gone, session.prompts.lock().unwrap_or_else(|e| e.into_inner()))
        });
        // New prompts go ahead of held ones. The person's go ahead of everything else
        // but the person's own and sent-now ones (`queue_origin::person_place`); inbox
        // digests behind the person's. Under a Stop, agent messages wait held
        // (`cancel.rs` `hold_agent_messages`).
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
        // Register before withdrawal or supersede can take the row; ledger guard freed.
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
        // Logged under the inserting lock, like approvals and edits, so none precede
        // its `queued` record (review of #26747).
        drop(queue);
        Ok((registration, position))
    }

    /// Waits for `turn_id` at the head with no turn running and returns the turn lock, or
    /// until withdrawn or sent now. A host-recovered turn runs first.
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
            // Enabled first: no freed slot is missed.
            let freed = self.run_slots_changed();
            tokio::pin!(freed);
            freed.as_mut().enable();
            // Enabled first: no restore end is missed.
            let done = session.restore_done.notified();
            tokio::pin!(done);
            done.as_mut().enable();
            // An early steer waits for its turn's prompt to be written (`steer_end.rs`);
            // never into a verified trigger turn (`turns.rs`).
            let turn_runs = session.turn().is_some_and(|t| {
                !t.trigger
                    && session
                        .unwritten_prompt
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .as_ref()
                        .is_none_or(|(unwritten, _)| *unwritten != t.turn_id)
            });
            let steer =
                session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner).iter().any(
                    |q| {
                        q.turn_id == turn_id
                            && (q.steer || (q.steer_on_start && turn_runs && !q.held))
                            && !q.awaiting_owner
                    },
                );
            // A chat being moved sends nothing into its turn; an abort lets it steer again.
            if steer && session.moving().is_none() {
                return Wait::Steer;
            }
            // Agent message to an idle chat waits its gather window (`digest.rs` `gathers`).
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
            // Waits out the person hold unless triage ends it (`person_hold.rs`).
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
            // A journal restore holds the chat across tries (review of #37284 at
            // 91b1343d, F2): wait until it ends or lapses.
            if self.restore_holds(session) {
                drop(guard);
                tokio::select! {
                    () = done.as_mut() => continue,
                    () = withdraw.notified() => return Wait::Withdrawn,
                }
            }
            // The first unheld prompt is next; read under lock, as the ended turn may
            // hold this one. Rate-held: only the continuation runs (`rate_hold.rs`).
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
                        // Parent's run slots full: wait for one, or withdrawal.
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
                // Stopping daemon: the next one runs it (`restore_queues`).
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

    /// Holds prompts behind a failed turn; they retry after a wait (`digest.rs`
    /// `retry_held_agent_messages`), `resume_queue` or `put_next`; newer go first.
    /// The person's await Resume after [`PERSON_RETRIES`] fails, at once if retry is off.
    pub(super) fn pause_queue(self: &Arc<Self>, session: &Arc<Session>, turn_id: &str) {
        // Retry off (`autoResumeDelaysMs: []` or `agents.autoRetry.enabled` false).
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
            // Logged under the lock. `retrying`: held ones that retry alone
            // (`Session::queue_paused`).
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

    /// Resumes held prompts; false if none.
    pub(super) fn resume_queue(&self, session: &Arc<Session>) -> bool {
        let mut resumed = false;
        let mut queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        // Ends a Stop's hold (`cancel.rs`).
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

    /// Releases held prompts in `ids` (`auto_resume.rs`); false if none was held. Those a
    /// person's Stop holds (`cancel.rs`) stay held until the person's next turn or a resume.
    /// Read under the queue lock.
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
            // Only those released; Stop-held ones stay held.
            self.append(
                session,
                "mux",
                "queue_resumed",
                json!({"queued": session.queued(), "promptIds": released}),
            );
        }
        drop(queue);
        resumed
    }

    /// Sends a waiting prompt next, unheld. False if not waiting; `queue.not_author`
    /// unless `editor` sent it.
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

    /// Under the turn lock, takes a queued prompt for its turn. One withdrawn as the lock freed
    /// gets its reply instead; one awaiting the owner stays (`None`, `queue_approve.rs`).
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

    /// `_acpmux/queue_remove`; refused mid-move. Only `editor`'s own (`author.rs`); with
    /// `from_agents_only`, only while still an agent's message, checked under the lock.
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
        self.remove_queued_by(session, prompt_id, None, editor, from_agents_only, None)
    }

    /// Withdraws a waiting prompt (answers `cancelled`, `_meta.acpmux.withdrawn`);
    /// false if not waiting.
    pub fn remove_queued(&self, session: &Arc<Session>, prompt_id: &str) -> bool {
        self.remove_queued_because(session, prompt_id, None)
    }

    /// Names why in `queue_removed`.
    pub(super) fn remove_queued_because(
        &self,
        session: &Arc<Session>,
        prompt_id: &str,
        reason: Option<&str>,
    ) -> bool {
        self.remove_queued_by(session, prompt_id, reason, None, false, None)
            .is_ok_and(|w| w == Withdrawn::Removed)
    }

    /// Only `editor`'s (`author.rs`; `None`: hub), agents' with `from_agents_only`;
    /// `expected_turn_id` spares a newer copy.
    fn remove_queued_by(
        &self,
        session: &Arc<Session>,
        prompt_id: &str,
        reason: Option<&str>,
        editor: crate::author::Editor<'_>,
        from_agents_only: bool,
        expected_turn_id: Option<&str>,
    ) -> Result<Withdrawn, RpcError> {
        // Removed and logged under one lock (`QUEUE_KINDS`, `log_load.rs`).
        let mut queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(i) = queue.iter().position(|q| {
            q.prompt_id == prompt_id && expected_turn_id.is_none_or(|turn| q.turn_id == turn)
        }) else {
            return Ok(Withdrawn::NotWaiting);
        };
        let Some(item) = queue.get(i) else { return Ok(Withdrawn::NotWaiting) };
        // Author check first: hides whose it is.
        crate::author::may_change(editor, item.sender())?;
        if from_agents_only && item.run.agent.is_none() {
            return Ok(Withdrawn::NotFromAgent);
        }
        // Pin first: its runner may settle it.
        let mut ledger = session.prompts.lock().unwrap_or_else(|e| e.into_inner());
        session.queued.fetch_sub(1, Ordering::SeqCst);
        let removed = queue.remove(i);
        let why = reason.map_or_else(|| json!({}), |reason| json!({"reason": reason}));
        if self.at_b749() {
            self.settle_removed(session, removed, &mut ledger, why);
        } else {
            // Removal not durable in a restore: put back, refused (review of
            // #37284 at b7496c3f, F1).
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

    /// Logs `queue_removed` with `why` and answers its prompt withdrawn; `ledger`
    /// was pinned first.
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
            // Remove this exact restored identity even once claimed: a stale (prompt_id, turn_id)
            // poisons a same-id retry.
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

    /// One session's queue from its log (`log_load.rs`, `transfer_in.rs`): prompts queued but never
    /// dequeued, started or removed, in order, after dequeued ones never started (`lost_start.rs`);
    /// `resume_restored` runs them. Logs and returns a head `queued` copy (same ids) of each
    /// unstarted direct prompt (`unstarted_prompt.rs`), except while a turn runs, one the ledger
    /// awaits, one the log settled (`logged_prompt`), or unrebuildable blocks.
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
            let Some(queued) = self.queued_copy(session, &e.msg, &turn_id) else {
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

    /// Head `queued` record re-queuing logged `msg` under `turn_id`, with what its run rechecks.
    /// None if blocks can't be rebuilt.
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
            // CLI socket prompts stay ungated (cmux#37231); gated ones and pre-gate logs recheck
            // trust, which may have changed across the restart.
            "trustGate": msg.get("trustGate").and_then(Value::as_bool).unwrap_or(true),
            "restored": "unstarted",
        });
        for k in ["control", "cloudMobile", "images", "inlineParts", "pasted", "_meta"] {
            if let Some(v) = msg.get(k) {
                queued.set(k, v.clone());
            }
        }
        Some(queued)
    }

    /// Runs `restore_queue`'s prompts in place; at start, adoption, import. Later-read logs
    /// resume their own (`log_load.rs`).
    pub fn resume_queues(self: &Arc<Self>) {
        self.queues_resumed.store(true, Ordering::SeqCst);
        // Agent pairs' drains (`agent_pairs.rs`).
        self.resume_agent_pair_drains();
        for session in self.sessions() {
            // Under its load lock: a log read now resumes its own queue (`log_load.rs`).
            let loaded = session.log_load.lock().unwrap_or_else(|e| e.into_inner());
            if *loaded {
                self.resume_restored(std::slice::from_ref(&session));
            }
        }
    }

    /// [`Self::resume_queues`] for one chat that moved or woke here. Once queues resumed, constant
    /// in chat count: the full pass in a move's freeze hit 174 ms p95 on lane VMs (2026-11-29).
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

    /// Runs unstarted restored prompts once; unshown protected chats wait (`protected_hold.rs`).
    pub(super) fn resume_restored(self: &Arc<Self>, sessions: &[Arc<Session>]) {
        self.resume_restored_as(sessions, false);
    }

    /// `asked`: the person asked now, so no protected hold.
    pub(super) fn resume_restored_as(self: &Arc<Self>, sessions: &[Arc<Session>], asked: bool) {
        for session in sessions {
            if !asked && self.hold_in_protected_folder(session) {
                continue;
            }
            // Copy's first start (`clone_boot.rs`): no restored wait, retry skipped.
            if self.clone_of().is_some() {
                self.restore_auto_resume(session);
                self.start_restored(session);
                continue;
            }
            // Rate hold, park, strikes first: queue waits on hold, continuation on park.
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
            // Held by a failed turn pre-restart.
            self.retry_held_agent_messages(session);
            self.rearm_subagent_retries(session);
            self.start_restored(session);
        }
    }

    /// Only the start part of `resume_restored`.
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
    /// What a restored run's `result` leaves of its entry (`start_restored`).
    ///
    /// Refused before its turn (harness gone, or not allowed): it leaves the queue so later
    /// prompts run, with `prompt_refused` saying why. Taken without a turn (inbox, surge, hold):
    /// it leaves too, logged; else Mango's 66 notices re-ran every start (2026-11-25). Only this
    /// copy: a failed run may have requeued it under a new turn id (`digest.rs` `requeue_unread`).
    pub(super) fn settle_restored_run(
        &self,
        session: &Arc<Session>,
        q: &QueuedPrompt,
        result: Result<Value, RpcError>,
    ) {
        // Check identity under the removing lock: an unread turn may requeue it anew.
        let remove = |reason| {
            self.remove_queued_by(session, &q.prompt_id, reason, None, false, Some(&q.turn_id))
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

/// Whether the prompt is one a closing session refuses: a lane's report.
fn refuses_closing(p: &Slot<'_>) -> bool {
    is_lane_report(p.provenance)
}

pub(super) fn is_lane_report(provenance: Option<&Value>) -> bool {
    provenance.and_then(|v| v.get("kind")).and_then(Value::as_str)
        == Some(super::lane_reports::KIND)
}

pub(super) fn refuses_closing_run(session: &Session, provenance: Option<&Value>) -> bool {
    is_lane_report(provenance) && closing(session)
}

/// `kill` sets `closing` first.
pub(super) fn closing(session: &Session) -> bool {
    session.closing.load(Ordering::SeqCst) || session.status() == SessionStatus::Closed
}

/// The refusal of a lane's report to a session whose close has begun.
pub(super) fn closing_error() -> RpcError {
    RpcError::invalid_params("the session is closing or closed: it takes no prompt")
        .with_data(json!({"reason": "session.closing", "closing": true}))
}

/// What a quiet queue restore carries to the next (`restore_point.rs`): branch, held
/// prompts, order; all else was empty.
#[derive(Debug, Clone, Default, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct QueueCarry {
    pub(crate) git_branch: Option<String>,
    pub(crate) held: Vec<String>,
    pub(crate) retrying: Vec<String>,
    pub(crate) order: Value,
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
