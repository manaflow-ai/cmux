//! Messages during an acpmux turn reach the model between its tool calls
//! (parity item 7): the brain steers them into the running session
//! (`AgentPort::steer`, a steered `session/prompt` with `steerOnly`); Claude
//! Code reads them at its next tool boundary, and the turn's one reply
//! answers them too. Messages keep their arrival order. They are
//! logged as `user` once the adapter acknowledges them. A successful write
//! alone cannot distinguish a refusal from a delivered correction.
//! A message too big to go in whole (over the view's
//! budget, or over 20 images: the reference's Memory.whole) is not steered;
//! it waits for the next turn, which builds its node first.
//!
//! A person's message interrupts at once when it cannot go in now (user
//! 2026-10-21: "we need to immediately interrupt and steer"; replaces the
//! 2026-10-09 "a message never stops a turn"), but never kills a tool call
//! that runs (issue 74440: a cut `gh issue create` had filed its issue, and
//! the next turn filed it again). When acpmux refuses its steer, the turn is
//! stopped once no tool call runs (`session/cancel`). When Claude Code has
//! not read it within [`STEER_DEADLINE`] (it reads steers only at tool
//! boundaries), the running call first moves to the background; when it
//! cannot move, the message waits for the call's end, where Claude Code
//! reads it and the same turn answers it; a long think with no call running
//! is stopped at once. A stopped turn's end posts nothing, and the next turn
//! starts with the message and the view of everything the stopped turn did. The host never posts a message of its
//! own about it ("no fake messages": the front desk receipt is gone). A
//! subagent's report never stops a turn: refused, it waits at the head of
//! the queue and the next turn starts the moment this one ends.

use std::time::{Duration, Instant};

use super::{Brain, Input, Phase, Queued, Source};
use crate::acpmux::Family;

/// How long a person's message steered into the running turn may stay
/// unread before the turn is interrupted (the host's default;
/// `OPTCHAT_STEER_DEADLINE_SECONDS`, 0 waits for the next tool boundary).
pub const STEER_DEADLINE: Duration = Duration::from_secs(3);

/// Most images one steer carries (the reference's PICS).
const STEER_IMAGES: usize = 20;

/// One steer on its way: the turn it went to and its messages.
pub(super) struct Steering {
    pub(super) id: u64,
    pub(super) key: String,
    pub(super) items: Vec<Queued>,
    /// Delivery callbacks can arrive in a different order from the writes.
    receipt: Option<Result<(), String>>,
    /// Revisions that were never part of the serialized request.
    pub(super) edited: std::collections::BTreeSet<String>,
}

pub(super) const UNCERTAIN: &str = "I couldn't confirm whether the agent received this follow-up. I didn't resend it because that could repeat the action.";

fn human_messages(items: &[Queued]) -> Vec<(u64, String)> {
    items
        .iter()
        .filter_map(|item| match &item.source {
            Source::Message { seq, id, .. } => Some((*seq, id.clone())),
            _ => None,
        })
        .collect()
}

/// Whether `items` hold a person's message (a report never interrupts).
fn has_person(items: &[Queued]) -> bool {
    items
        .iter()
        .any(|i| matches!(i.source, Source::Message { .. }))
}

fn uncertain(reason: &str) -> bool {
    reason.contains("steer.receipt_unknown")
        || reason.contains("waiting for a steer failed")
        || reason.contains("acpmux connection closed")
}

/// Count whole inputs, including the blank lines between texts.
fn steer_prefix(sizes: impl Iterator<Item = (usize, usize)>, limits: (usize, usize)) -> usize {
    let (mut bytes, mut images) = (0usize, 0usize);
    sizes
        .enumerate()
        .take_while(|(index, (text, pics))| {
            bytes += text + if *index == 0 { 0 } else { 2 };
            images += pics;
            bytes <= limits.0 && images <= limits.1
        })
        .count()
}

/// A relay waiting for an ask-policy turn must not block an owner
/// correction. Leave reports together and respect other conversations,
/// owner actions and resumes. The read cursor stays behind this gap.
/// log_items records the delivered IDs in logged_ahead until it closes.
fn priority_start(queue: &std::collections::VecDeque<Queued>, side: Option<&str>) -> usize {
    let mut restricted = false;
    for (index, q) in queue.iter().enumerate() {
        if q.conversation.as_deref() != side {
            break;
        }
        if q.is_owner_message() {
            return if restricted { index } else { 0 };
        }
        // Routine notifications can arrive between a report and an
        // owner edit. Keep them queued together. An urgent note at the
        // front keeps its place, as do actions and resumes.
        if restricted && matches!(q.source, Source::Note | Source::Scheduled) {
            continue;
        }
        if !matches!(
            q.source,
            Source::Message { .. } | Source::Peer { .. } | Source::Spawn(_) | Source::Child { .. }
        ) {
            break;
        }
        restricted |= q.requires_approval();
    }
    // Do not send just the eligible prefix of a blocked group. A
    // pending owner steer can still be refused and must return behind
    // the entire group. The next ask-policy turn takes them together.
    if restricted { queue.len() } else { 0 }
}

impl Brain {
    /// ACP steers and native tool boundaries must draw from the same
    /// inputs. An owner turn cannot absorb a report needing an ask floor.
    fn live_inputs<'a>(
        &'a self,
        side: Option<&'a str>,
    ) -> (usize, impl Iterator<Item = &'a Queued>) {
        let skip = if self.turn_ask {
            0
        } else {
            priority_start(&self.queue, side)
        };
        let eligible = self
            .queue
            .iter()
            .skip(skip)
            .take_while(move |q| q.conversation.as_deref() == side)
            .take_while(move |q| {
                self.turn_ask || (!q.requires_approval() && (skip == 0 || q.is_owner_message()))
            });
        (skip, eligible)
    }

    /// Read one complete batch before the model can act. A receipt may
    /// wait until turn end, so the next write is too late for a correction
    /// already behind a report. Oversized batches stay queued together.
    pub(super) fn take_live_inputs(
        &mut self,
        side: Option<&str>,
        limits: Option<(usize, usize)>,
    ) -> Vec<Queued> {
        let mut items = Vec::new();
        loop {
            let (skip, inputs) = self.live_inputs(side);
            let take = inputs.count();
            if take == 0 {
                break;
            }
            items.extend(self.queue.drain(skip..skip + take));
        }
        let Some(limits) = limits else { return items };
        let sizes = |q: &Queued| (q.text.len(), q.images.len());
        let prefix = steer_prefix(items.iter().map(sizes), limits);
        if items[prefix..].iter().any(Queued::is_owner_message) {
            // An ordinary note or child report must not crowd out a
            // correction. Keep urgent notes and action barriers in place.
            let can_wait = |q: &Queued| {
                q.arrival != 0
                    && matches!(
                        q.source,
                        Source::Note | Source::Scheduled | Source::Child { .. } | Source::Spawn(_)
                    )
            };
            let needed = items.iter().filter(|q| !can_wait(q));
            if steer_prefix(needed.clone().map(sizes), limits) == needed.count() {
                let (now, later): (Vec<_>, Vec<_>) = items.into_iter().partition(|q| !can_wait(q));
                for q in later {
                    self.restore_input(q);
                }
                return now;
            }
            // Do not deliver a superseded edit without its correction.
            for q in items {
                self.restore_input(q);
            }
            return Vec::new();
        }
        for q in items.drain(prefix..) {
            self.restore_input(q);
        }
        items
    }

    /// How long a person's steered message may stay unread before the turn
    /// is interrupted; None or zero: it waits for the next tool boundary
    /// (the default; the host sets it).
    pub fn set_steer_deadline(&mut self, deadline: Option<Duration>) {
        self.steer_deadline = deadline.filter(|d| !d.is_zero());
    }

    /// Steers what is queued for the running turn's conversation into its
    /// session, now: the request is written on the brain thread, so steers
    /// keep their order, and its answer is awaited off it. False: this turn
    /// cannot take them now (its session not started yet, an item of
    /// another conversation is ahead (G9: it is never passed), or the head
    /// message is too big to go in whole); they wait for the next turn.
    pub(super) fn try_steer(&mut self) -> bool {
        let Some(turn) = self.state.turn.as_ref() else {
            return false;
        };
        // A harness can still acknowledge a steer after Chief has
        // called stop or sleep. Cancellation is already in flight, so
        // give the new message its own turn.
        if self.tool_stopped || self.denial_stopped.is_some() {
            return false;
        }
        // The reused session can be finishing another agent's turn.
        if turn.session_id.is_some() && self.state.kept_session == turn.session_id {
            // A correction can be the first wake after a missed start,
            // even if the other task ran beyond the short startup checks.
            if !self.queue.is_empty() {
                self.interrupt.await_correction();
            }
            return false;
        }
        // A pending update lets this turn finish. Leave new input unread
        // for the replacement host, even if a steer would be refused.
        if self.handoff_at.is_some()
            || self.stop_wanted
            || self.owner_stopped
            || self.deferred_turn_end.is_some()
        {
            return false;
        }
        let (key, session) = (turn.key.clone(), turn.session_id.clone());
        let side = self.turn_side();
        // A scheduled wake may still be starting its first prompt. Give a person their
        // own turn and budget, even if the harness is capable of taking live input.
        if self.wake_run.is_some()
            && self
                .queue
                .iter()
                .any(|q| q.is_owner_message() && q.conversation == side)
        {
            self.interrupt_for_person("a person took over from a scheduled wake");
            return false;
        }
        let family = self
            .turn_engine
            .as_ref()
            .map(|e| self.family_of(&e.harness));
        // The Codex bridges can refuse a steer after the write. Claude
        // has its own unread-message deadline. Other ACP adapters, such
        // as OpenCode and Antigravity, may hold every receipt until the
        // combined turn ends. Serialize their writes, not their replies.
        if family != Some(Family::Other) && self.steering.iter().any(|s| s.key == key) {
            return false;
        }
        // Unread steers of this turn are being taken back; the turn is cut
        // when they are, and the next turn takes the queue.
        if self.withdrawing.as_deref() == Some(key.as_str()) {
            return false;
        }
        // Any harness: acpmux steers when the session's harness says it can
        // (Claude Code through its adapter, codex-acp), else refuses.
        let Some(session) = session else {
            return false;
        };
        let target = if self.state.earlier_work.contains_key(&session) {
            let Some(id) = self.interrupt.admitted_prompt() else {
                return false;
            };
            Some(id)
        } else {
            None
        };
        let items =
            self.take_live_inputs(side.as_deref(), Some((optchat_core::VIEW, STEER_IMAGES)));
        if items.is_empty() {
            return false;
        }
        let mut blocks: Vec<serde_json::Value> = items
            .iter()
            .flat_map(|i| i.images.iter())
            .filter_map(super::images::TurnImage::block)
            .collect();
        let texts: Vec<&str> = items.iter().map(|i| i.text.as_str()).collect();
        blocks.push(serde_json::json!({"type": "text", "text": texts.join("\n\n")}));
        self.steer_seq += 1;
        let id = self.steer_seq;
        let prompt_id = format!("optchat-steer:{key}:{id}");
        let pending = human_messages(&items);
        if !pending.is_empty()
            && let Some(turn) = self.state.turn.as_mut()
        {
            let previous = turn.pending_steer.len();
            turn.pending_steer.extend(pending);
            if let Err(e) = self.file.save(&self.state) {
                if let Some(turn) = self.state.turn.as_mut() {
                    turn.pending_steer.truncate(previous);
                }
                for q in items {
                    self.restore_input(q);
                }
                (self.log)(&format!("saving the pending correction failed: {e}"));
                self.interrupt_for_person("could not save the pending correction");
                return false;
            }
        }
        // Their people join the turn before their words reach it, so the
        // rights hook holds the turn's next call to them too.
        self.add_turn_people(&items);
        let started = if let Some(target) = target {
            self.agents
                .start_targeted_steer(&session, blocks, &prompt_id, &target)
        } else {
            self.agents.start_steer(&session, blocks, &prompt_id)
        };
        // Claude Code says when it read the message: one it has not read by
        // the deadline interrupts the turn (`on_steer_deadline`).
        if family == Some(Family::Claude)
            && started.is_ok()
            && has_person(&items)
            && self.steer_due.is_none()
            && let Some(deadline) = self.steer_deadline
        {
            self.steer_due = Some((Instant::now() + deadline, key.clone()));
        }
        self.steering.push(Steering {
            id,
            key,
            items,
            receipt: None,
            edited: Default::default(),
        });
        let wait = match started {
            Ok(wait) => wait,
            Err(e) => {
                self.steered(id, Err(e));
                return true;
            }
        };
        let tx = self.tx.clone();
        let spawned = std::thread::Builder::new()
            .name("steer".into())
            .spawn(move || {
                let _ = tx.send(Input::Steered { id, result: wait() });
            });
        if let Err(e) = spawned {
            self.steered(id, Err(format!("waiting for a steer failed: {e}")));
        }
        true
    }

    /// A steer's outcome. Read: its messages are logged as `user` (in the
    /// running turn's batches when it still runs). Not delivered: they go
    /// back to the head of the queue, and a turn that still runs is stopped
    /// so the next one answers them.
    pub(super) fn steered(&mut self, id: u64, result: Result<(), String>) {
        let overlapping = self.steering.len() > 1;
        let Some(sent) = self
            .steering
            .iter_mut()
            .find(|s| s.id == id && s.receipt.is_none())
        else {
            return;
        };
        let refused = result.as_ref().is_err_and(|e| !uncertain(e)) && has_person(&sent.items);
        if let Some(turn) = self.state.turn.as_mut().filter(|t| t.key == sent.key) {
            if refused {
                // The original is ahead of the read cursor. A proven refusal
                // must remain replayable even if other receipts are lost.
                let rejected = human_messages(&sent.items);
                turn.pending_steer.retain(|entry| !rejected.contains(entry));
            } else if overlapping && result.is_ok() {
                for q in &sent.items {
                    if let Source::Message { seq, .. } = q.source {
                        turn.confirmed_steer
                            .insert(seq, (super::turns::item(q), q.text.clone()));
                    }
                }
            }
        }
        sent.receipt = Some(result);
        // Hold out-of-order callbacks behind earlier writes. A refused
        // batch returns ahead of later input, including another refusal.
        if self.steering.iter().any(|s| s.receipt.is_none()) {
            self.save();
            if refused {
                // Do not cancel a final receipt timer if the worker ended.
                if self.deferred_turn_end.is_none() {
                    self.interrupt_for_person("steer refused");
                }
            }
            return;
        }
        let mut refused = false;
        while !self.steering.is_empty() {
            let mut steer = self.steering.remove(0);
            if let Some(result) = steer.receipt.take() {
                refused |= result.as_ref().is_err_and(|e| !uncertain(e)) && !steer.items.is_empty();
                self.apply_receipt(steer, result);
            }
        }
        if !refused && self.phase == Phase::Running {
            self.try_steer();
        }
        self.maybe_start_turn();
    }

    /// Restore each input by its own arrival. When a skipped relay is
    /// retracted, one later write can contain both an older child report
    /// and a newer correction. Neither write order nor batch order is
    /// then the original queue order. Urgent notes retain priority (0).
    fn restore_input(&mut self, item: Queued) {
        let at = self
            .queue
            .iter()
            .rposition(|q| q.arrival <= item.arrival)
            .map_or(0, |i| i + 1);
        self.queue.insert(at, item);
    }

    fn apply_receipt(&mut self, mut steer: Steering, result: Result<(), String>) {
        let id = steer.id;
        if let Some(turn) = self.state.turn.as_mut().filter(|t| t.key == steer.key) {
            let answered = human_messages(&steer.items);
            for (seq, _) in &answered {
                turn.confirmed_steer.remove(seq);
            }
            turn.pending_steer.retain(|entry| !answered.contains(entry));
        }
        let current = self.phase == Phase::Running
            && self.state.turn.as_ref().is_some_and(|t| t.key == steer.key);
        if steer.items.is_empty() {
            // Retracted while awaiting a receipt. Neither a late success nor
            // a late refusal can put those words back in the conversation.
            return;
        }
        if let Err(reason) = &result
            && uncertain(reason)
        {
            // A transport failure after handoff is not proof of refusal.
            // Replaying may repeat an external action. Retain the person's
            // words, tell them which delivery was uncertain, and never let
            // an automatic reply retry resubmit the instruction.
            let mut ids: Vec<_> = human_messages(&steer.items)
                .into_iter()
                .map(|(_, id)| id)
                .collect();
            // A child result can be the only outstanding reply for an
            // earlier assignment. Read its original ids before log_items
            // consumes its receipt. A quiet update is never a final.
            for item in &steer.items {
                if matches!(&item.source,Source::Spawn(r) if !r.quiet) {
                    for answer in self.answers_of(std::slice::from_ref(item)) {
                        // Let the assigning turn finish its own reply. A
                        // second final here can strand the real answer.
                        if !ids.contains(&answer)
                            && !self
                                .state
                                .turn
                                .as_ref()
                                .is_some_and(|turn| turn.answers.contains(&answer))
                        {
                            ids.push(answer);
                        }
                    }
                }
            }
            let conversation = steer
                .items
                .first()
                .and_then(|item| item.conversation.clone())
                .or_else(|| self.state.conversation.clone());
            let committed = self.log_items(&steer.items, |next, _| {
                next.awaiting.retain(|a| !ids.contains(&a.id));
                next.consume_carried(&ids);
                if let Some(conversation) = conversation.filter(|_| !ids.is_empty()) {
                    let pending: Vec<_> = ids
                        .iter()
                        .filter(|id| next.spawns.values().any(|s| s.working_for(id)))
                        .cloned()
                        .collect();
                    next.open_answers
                        .retain(|id| !ids.contains(id) || pending.contains(id));
                    for id in &pending {
                        if !next.open_answers.contains(id) {
                            next.open_answers.push(id.clone());
                        }
                    }
                    next.relay_waiters.retain(|id, chat| {
                        chat != &conversation || !ids.contains(id) || pending.contains(id)
                    });
                    next.outbox.push(super::answer_entry(
                        conversation,
                        &format!("unconfirmed-{}-{id}", steer.key),
                        UNCERTAIN,
                        ids,
                        pending,
                    ));
                }
            });
            if committed.is_some() {
                self.set_cursor(self.state.logged_seq);
                self.flush_outbox();
            }
            return;
        }
        match result {
            Ok(()) => {
                let mut revisions = Vec::new();
                steer.items.retain(|item| {
                    if matches!(&item.source, Source::Message { id,.. } if steer.edited.contains(id)) {
                        let mut update = item.clone();
                        update.text = format!("Correction to the preceding message. Use this revised request and account for work already done:\n{}",update.text);
                        revisions.push(update);
                        false
                    } else { true }
                });
                for revision in revisions {
                    self.restore_input(revision);
                }
                if current {
                    // Read: a later message may move the next long call too.
                    self.backgrounded = None;
                    if !steer.items.is_empty() {
                        self.log_delivered(&steer.items);
                    }
                } else {
                    // The turn read them and ended before this arrived.
                    self.log_items(&steer.items, |_, _| {});
                    self.set_cursor(self.state.logged_seq);
                }
            }
            Err(e) => {
                // The messages go back to the head of the queue. A person's
                // stops the turn now, and the next turn takes it; a report
                // waits for this turn's end.
                let person = current
                    && (has_person(&steer.items)
                        || (self
                            .queue
                            .iter()
                            .any(|q| q.is_owner_message() && q.conversation == self.turn_side())));
                (self.log)(&format!(
                    "turn {}: the message could not reach the running turn ({e}); {}",
                    steer.key,
                    if person {
                        "interrupting the turn"
                    } else {
                        "it waits for the next turn"
                    }
                ));
                // A steer a stop ended after it was written may still wait
                // unread in the harness (acpmux's `stopped_unread`).
                if e.contains("stopped before the agent read it") {
                    self.steer_left = Some(steer.key.clone());
                }
                for item in steer.items {
                    self.restore_input(item);
                }
                self.save();
                if person {
                    self.interrupt_for_person("steer refused");
                }
            }
        }
    }

    pub(super) fn release_turn_end(&mut self) {
        if !self.steering.is_empty() {
            return;
        }
        if let Some((key, outcome)) = self.deferred_turn_end.take() {
            self.turn_ended(&key, *outcome);
        }
    }

    /// An explicit Stop covers corrections accepted for this turn up to
    /// this event, including ones waiting behind an earlier receipt. Leave
    /// other conversations, work reports and post-Stop input alone.
    pub(super) fn stop_turn_input(&mut self) {
        let Some(turn) = &self.state.turn else { return };
        let side = self.turn_side();
        let (stopped, rest): (Vec<_>, Vec<_>) = std::mem::take(&mut self.steering)
            .into_iter()
            .partition(|s| s.key == turn.key);
        self.steering = rest;
        let mut items: Vec<_> = stopped.into_iter().flat_map(|s| s.items).collect();
        let (queued, rest): (std::collections::VecDeque<_>, _) = std::mem::take(&mut self.queue)
            .into_iter()
            .partition(|q| q.conversation == side && q.is_owner_message());
        self.queue = rest;
        items.extend(queued);
        self.steer_due = None;
        if !items.is_empty() {
            self.record_turn_input(&items);
        }
    }

    /// The steer deadline passed: a person's message Claude Code has not
    /// read yet. First the turn's running work moves to the background, so
    /// the message is read at once (`steer_backgrounded`); when nothing
    /// moves, or the message is still unread at the next deadline, it
    /// interrupts the turn. Its unread steers go back to the head of the
    /// queue (an answer that comes later is dropped), so the next turn
    /// takes them; one read just before the stop is read again, which
    /// costs a line, never a lost message.
    pub(super) fn on_steer_deadline(&mut self, now: Instant) {
        if self.steer_due.as_ref().is_none_or(|(at, _)| *at > now) {
            return;
        }
        let Some((_, key)) = self.steer_due.take() else {
            return;
        };
        let current =
            self.phase == Phase::Running && self.state.turn.as_ref().is_some_and(|t| t.key == key);
        if !current {
            return;
        }
        if self.deferred_turn_end.is_some() {
            let missing: Vec<_> = self
                .steering
                .iter()
                .filter(|s| s.key == key && s.receipt.is_none())
                .map(|s| s.id)
                .collect();
            for id in missing {
                self.steered(
                    id,
                    Err("steer.receipt_unknown: turn ended before receipt".into()),
                );
            }
            self.release_turn_end();
            return;
        }
        let (unread, kept): (Vec<_>, Vec<_>) = std::mem::take(&mut self.steering)
            .into_iter()
            .partition(|s| s.key == key);
        self.steering = kept;
        if !unread.iter().any(|s| has_person(&s.items)) {
            self.steering.extend(unread);
            return;
        }
        // First, once a turn: Claude Code reads a steer only when its step
        // ends, and the step is usually a long tool call. Move that call to
        // the background (Ctrl-B) instead of cutting the turn: the call runs
        // on and its result still comes, and the message is read now, as
        // Claude desktop does with a message sent during a long command.
        // Before, the cut killed the call and the earlier ask was never
        // answered (responsiveness bench, steer probe, 3 of 3 rounds).
        let session = self.state.turn.as_ref().and_then(|t| t.session_id.clone());
        if self.backgrounded.as_deref() != Some(key.as_str())
            && let Some(session) = session.clone()
        {
            self.backgrounded = Some(key.clone());
            self.steering.extend(unread);
            let agents = self.agents.clone();
            let tx = self.tx.clone();
            let asked = key.clone();
            // The runner waits for this answer before it decides the session
            // (`Interrupt::settled_moved_work`): the brain hears it on its
            // queue, which may be after the turn ended.
            let interrupt = self.interrupt.clone();
            interrupt.ask_move();
            let answer = interrupt.clone();
            let spawned = std::thread::Builder::new()
                .name("steer-background".into())
                .spawn(move || {
                    let moved = agents.background_work(&session) == Ok(true);
                    answer.answer_move(moved);
                    let _ = tx.send(Input::SteerBackgrounded { key: asked, moved });
                });
            match spawned {
                Ok(_) => return,
                Err(e) => {
                    interrupt.answer_move(false);
                    (self.log)(&format!(
                        "moving the turn's work to the background failed: {e}"
                    ));
                    let (unread2, kept2): (Vec<_>, Vec<_>) = std::mem::take(&mut self.steering)
                        .into_iter()
                        .partition(|s| s.key == key);
                    self.steering = kept2;
                    return self.withdraw_and_cut(&key, unread2);
                }
            }
        }
        // A tool call still runs and did not move: Claude Code reads the
        // message when it ends, and this turn answers it. Cutting now would
        // kill the call mid-run (issue 74440), so the deadline starts again.
        if self.interrupt.tool_running()
            && let Some(deadline) = self.steer_deadline
        {
            if self.waiting_tool.as_deref() != Some(key.as_str()) {
                self.waiting_tool = Some(key.clone());
                (self.log)(&format!(
                    "turn {key}: a new message waits for the running tool call to end; it is read then"
                ));
            }
            self.steering.extend(unread);
            self.steer_due = Some((now + deadline, key));
            return;
        }
        self.withdraw_and_cut(&key, unread);
    }

    /// The deadline's background move answered: when work moved, Claude
    /// Code reads the message at its next step, so the deadline starts once
    /// more; else the unread steers are taken back and the turn is cut.
    pub(super) fn steer_backgrounded(&mut self, key: &str, moved: bool) {
        let current =
            self.phase == Phase::Running && self.state.turn.as_ref().is_some_and(|t| t.key == key);
        if !current {
            return;
        }
        if !self.steering.iter().any(|s| s.key == key) {
            return;
        }
        if moved {
            self.moved = Some(key.to_owned());
            self.interrupt.set_moved_work();
            (self.log)(&format!(
                "turn {key}: moved its running work to the background so a new message is read now"
            ));
            if let Some(deadline) = self.steer_deadline {
                self.steer_due = Some((Instant::now() + deadline, key.to_owned()));
            }
            return;
        }
        self.steer_due = Some((Instant::now(), key.to_owned()));
        self.on_steer_deadline(Instant::now());
    }

    /// The unread steers of turn `key` go back to the queue, are taken back
    /// from the harness, and the turn is cut.
    fn withdraw_and_cut(&mut self, key: &str, unread: Vec<Steering>) {
        let key = key.to_owned();
        // Take them back from the harness first (Claude Code drops a line it
        // has not read), then cut the turn: a session that holds no unread
        // message is kept, and the next turn goes on in it with the messages
        // (turns.rs `keep_turn_session`). The cut waits for the answers, off
        // the brain thread; a harness that cannot take one back leaves it in
        // the session, which is then not kept.
        let prompts: Vec<String> = unread
            .iter()
            .map(|s| format!("optchat-steer:{}:{}", s.key, s.id))
            .collect();
        for steer in unread {
            for item in steer.items {
                self.restore_input(item);
            }
        }
        // Written to the harness and unread: the session may still hold them
        // until the withdraw says otherwise. No new steer goes in meanwhile
        // (`withdrawing`): it would take the requeued messages again.
        self.steer_left = Some(key.clone());
        self.withdrawing = Some(key.clone());
        let session = self.state.turn.as_ref().and_then(|t| t.session_id.clone());
        let (Some(session), true) = (session, !prompts.is_empty()) else {
            self.interrupt_for_person("steer unread past the deadline");
            return;
        };
        let agents = self.agents.clone();
        let tx = self.tx.clone();
        let asked_key = key.clone();
        let spawned = std::thread::Builder::new()
            .name("steer-withdraw".into())
            .spawn(move || {
                let all = prompts
                    .iter()
                    .all(|p| agents.withdraw_steer(&session, p) == Ok(true));
                let _ = tx.send(Input::SteersWithdrawn {
                    key: asked_key,
                    all,
                });
            });
        if let Err(e) = spawned {
            (self.log)(&format!("taking back unread steers failed: {e}"));
            self.interrupt_for_person("steer unread past the deadline");
        }
    }

    /// The unread steers of turn `key` were asked back: cut the turn now (it
    /// still runs), keeping its session when every one was dropped unread.
    pub(super) fn steers_withdrawn(&mut self, key: &str, all: bool) {
        let current =
            self.phase == Phase::Running && self.state.turn.as_ref().is_some_and(|t| t.key == key);
        if self.withdrawing.as_deref() != Some(key) {
            return;
        }
        self.withdrawing = None;
        if all && self.steer_left.as_deref() == Some(key) {
            self.steer_left = None;
            // The original message remains behind the durable read cursor.
            // A restart during cancellation must deliver this proven-unread
            // correction instead of treating its dispatch as ambiguous.
            if let Some(turn) = self.state.turn.as_mut().filter(|t| t.key == key) {
                turn.pending_steer.clear();
                self.save();
            }
        }
        if current {
            self.interrupt_for_person("steer unread past the deadline");
        }
    }

    /// Stops the running turn for a person's message it cannot take now:
    /// at once, or when its running tool call ends (never killing it); its
    /// end posts nothing, and the next turn starts with the message.
    fn interrupt_for_person(&mut self, why: &str) {
        if self.phase != Phase::Running || self.stop_wanted {
            return;
        }
        let key = self.state.turn.as_ref().map(|t| t.key.clone());
        (self.log)(&format!(
            "turn {}: a new message cannot reach it ({why}); interrupting",
            key.as_deref().unwrap_or("?")
        ));
        if self.trace.is_on() {
            self.trace.emit(
                "turn.interrupt",
                serde_json::json!({"turn": key, "why": why}),
            );
        }
        self.stop_wanted = true;
        self.steer_due = None;
        // The next turn prompts this same session with the message (its work
        // so far stays in its context and its cache), as a person who stops
        // an agent and writes again does; never a new session that reads the
        // whole view uncached and starts the work over. Not hard: the runner
        // lets a running tool call finish first, so the message never kills
        // in-flight work (issue 74440).
        self.interrupt.request_resumable();
    }

    /// Another person's text delivered to a running turn keeps that turn's
    /// local effects refused until it ends.
    pub(super) fn taint_approval(&mut self, items: &[Queued]) {
        // Its people join the turn's (rights_gate.rs): the hook holds the
        // rest of the turn to every one of them.
        self.add_turn_people(items);
        self.forget_authors(items);
        if items.iter().any(Queued::requires_approval) {
            // Untrusted text, or other-person text in an owner's turn, ends
            // a trusted agent's tell and spawn for the rest of the turn.
            self.turn_relay = match (self.turn_ask, self.turn_relay.take()) {
                (true, Some(before)) => trusted_relays(items).map(|now| {
                    if before.split(", ").any(|n| n == now) {
                        before
                    } else {
                        format!("{before}, {now}")
                    }
                }),
                _ => None,
            };
            self.turn_ask = true;
            self.last_turn_ask = true;
            self.interrupt.set_gate(true);
        }
    }
}

/// The trusted agent sessions behind `items`' other-person text, joined
/// with `, `, when every item that takes the ask floor is a trusted agent's
/// message (`relay.trustedAgents`); None when any is not, or none is.
pub(super) fn trusted_relays(items: &[Queued]) -> Option<String> {
    let mut names: Vec<&str> = Vec::new();
    for item in items.iter().filter(|i| i.requires_approval()) {
        let name = item.trusted_relay()?;
        if !names.contains(&name) {
            names.push(name);
        }
    }
    (!names.is_empty()).then(|| names.join(", "))
}

#[test]
fn owner_priority_keeps_reports_together_without_passing_another_chat_or_action() {
    let message = |seq, requires_approval| Queued {
        arrival: seq,
        text: String::new(),
        source: Source::Message {
            seq,
            id: format!("m{seq}"),
            remote: None,
            requires_approval,
            report: requires_approval,
            agent_fyi: false,
            relay: None,
        },
        images: Vec::new(),
        conversation: None,
        logged: false,
    };
    let mut queue = std::collections::VecDeque::from([
        message(1, true),
        Queued {
            source: Source::Spawn(crate::state::SpawnRef {
                spawn: "task".into(),
                subs: vec![],
                requires_approval: false,
                quiet: false,
            }),
            ..message(2, false)
        },
        message(3, false),
    ]);
    assert_eq!(priority_start(&queue, None), 2);
    // An adapter may accept multiple writes before it replies. While
    // the owner steer waits, another relay must not cause a second
    // write for the report the owner passed. Refusal requeues in
    // write order, which would put this older report after the owner.
    let mut waiting = queue.clone();
    waiting.swap(0, 1);
    waiting.remove(2);
    waiting.push_back(message(4, true));
    assert_eq!(priority_start(&waiting, None), waiting.len());
    waiting.push_back(message(5, false));
    assert_eq!(priority_start(&waiting, None), 3);
    let mut notes = queue.clone();
    for source in [Source::Note, Source::Scheduled] {
        notes[1].source = source;
        assert_eq!(priority_start(&notes, None), 2);
    }
    notes.swap(0, 1);
    notes[0].arrival = 0;
    assert_eq!(priority_start(&notes, None), 0);
    queue[1].conversation = Some("team".into());
    assert_eq!(priority_start(&queue, None), queue.len());
    queue[1].conversation = None;
    queue[1].source = Source::OwnerAction {
        requires_approval: true,
    };
    assert_eq!(priority_start(&queue, None), queue.len());
    queue[1] = message(2, false);
    assert_eq!(priority_start(&queue, None), 1);
    queue[0] = message(1, false);
    assert_eq!(priority_start(&queue, None), 0);
}

#[test]
fn owner_priority_fits_images_and_text_without_splitting_a_message() {
    let budget = (optchat_core::VIEW, STEER_IMAGES);
    assert_eq!(
        steer_prefix([(1, 19), (1, 1), (0, 1)].into_iter(), budget),
        2
    );
    assert_eq!(steer_prefix([(0, 21)].into_iter(), budget), 0);
    assert_eq!(
        steer_prefix([(budget.0 - 3, 0), (1, 0)].into_iter(), budget),
        2
    );
    assert_eq!(
        steer_prefix([(budget.0 - 2, 0), (1, 0)].into_iter(), budget),
        1
    );
}
