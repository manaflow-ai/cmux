//! The reply ledger: every person message of the Chief conversation gets a
//! reply (user 2026-10-21: "make every user message in the Chief DM get a
//! reply, guaranteed").
//!
//! A message joins `HostState::awaiting` when it is queued for a turn and
//! leaves only when the owner takes a post that answers it: a reply that
//! names it (`answers`, or `reply_to` it), or an unaddressed post the Chief
//! makes once its turn has seen the message. The ledger is saved with the host
//! state, so a crash, a host restart or a lost turn keeps it.
//!
//! A turn that ends without such a post (it said `NO_REPLY`, it stopped with
//! nothing sent, it failed before posting, or the owner refused the post)
//! leaves its messages here with a due check. When the check is due and no
//! turn runs, a retry turn starts on a `[no reply]` note that names them and
//! forbids `NO_REPLY`; the waits grow (`REPLY_RETRY_WAITS`). After
//! `MAX_REPLY_TRIES` retries the host posts a short failure note in the
//! message's thread, so the person is never left with silence. Only the
//! owner's own stop (chief.stop) closes a message with no post: the person
//! asked for the silence.

use std::time::{Duration, Instant};

use cmux_conversation::{Message, Op, Part};
use optchat_core::Kind;

use super::{Brain, Phase, Source, now_ms};
use crate::state::Awaiting;

/// The waits before each retry check: after the turn that left a message
/// unanswered ends, and between retries.
pub const REPLY_RETRY_WAITS: [Duration; 3] = [
    Duration::from_secs(5),
    Duration::from_secs(30),
    Duration::from_secs(120),
];

/// Retry turns per message before the failure note posts.
pub const MAX_REPLY_TRIES: u32 = 3;

/// The first word of a retry turn's note.
pub const NO_REPLY_TAG: &str = "[no reply]";

/// Characters of a message kept for the notes.
const PREVIEW_CHARS: usize = 120;

/// Why a turn that ended left its messages unanswered, as the notes say it.
pub(super) const WHY_NO_REPLY: &str = "the turn ended with NO_REPLY";
pub(super) const WHY_SILENT: &str = "the turn ended without a reply";
pub(super) const WHY_UNSTARTED: &str = "its agent could not start";

impl Brain {
    /// An empty child completion or a later tell can finish a pending
    /// report without starting another Chief turn. Do not borrow the
    /// next assignment's text or wake a person's reply watchdog.
    pub(super) fn finish_unclaimed_relays(&mut self) {
        if self.state.relay_waiters.is_empty()
            || self.state.open_answers.is_empty()
            || !self.agents_up
            || !self.ready()
            || !self.is_idle()
            || self.state.turn.is_some()
        {
            return;
        }
        let finished = self
            .state
            .open_answers
            .iter()
            .filter_map(|id| {
                let chat = self.state.relay_waiters.get(id)?;
                if self.state.carry_answers.contains(id)
                    || self.state.resumes.iter().any(|r| r.answers.contains(id))
                    || self.state.spawns.values().any(|s| s.working_for(id))
                {
                    return None;
                }
                Some((id.clone(), chat.clone()))
            })
            .collect::<Vec<_>>();
        if finished.is_empty() {
            return;
        }
        for (id, chat) in finished {
            self.state.relay_waiters.remove(&id);
            self.state.open_answers.retain(|old| old != &id);
            // Both the idempotency key and work label have byte limits.
            let key = format!("relay-done-{:016x}", super::replies::fnv(id.as_bytes()));
            let entry = super::turns::done_entry(chat, &key, vec![id], vec![], key.clone());
            self.state.outbox.push(entry);
        }
        self.save();
        self.flush_outbox();
    }

    /// Person message `message` of the Chief conversation is queued for a
    /// turn: it waits for a reply from now on.
    pub(super) fn await_reply(&mut self, message: &Message, text: &str, requires_approval: bool) {
        if message.id.is_empty() || self.state.awaiting.iter().any(|a| a.id == message.id) {
            return;
        }
        for a in &mut self.state.awaiting {
            if a.notice_retried {
                a.notice_retried = false;
                // Hosts predating notice_generation spent generation zero.
                a.notice_generation = a.notice_generation.max(1);
                a.due_ms = Some(
                    now_ms().saturating_add(
                        self.reply_waits
                            .first()
                            .copied()
                            .unwrap_or_default()
                            .as_millis() as u64,
                    ),
                );
            }
        }
        self.state.awaiting.push(Awaiting {
            sender_checked: true,
            retry_requires_approval: Some(requires_approval),
            id: message.id.clone(),
            seq: message.seq,
            since_ms: now_ms(),
            preview: preview(text),
            ..Awaiting::default()
        });
        self.save();
    }

    /// Whether message `id` still waits in the queue, unseen by any turn.
    fn reply_queued(&self, id: &str) -> bool {
        self.unread_inputs().any(|q| {
            q.conversation.is_none()
                && !q.logged
                && matches!(&q.source, Source::Message { id: m, .. } if m == id)
        })
    }

    /// A recovered post must not close the CLI's wait while a child is
    /// still working on the original request. The last child can close it.
    pub(super) fn recovered_pending(&mut self, answers: &[String]) -> Vec<String> {
        let pending: Vec<_> = answers
            .iter()
            .filter(|id| self.state.spawns.values().any(|s| s.working_for(id)))
            .cloned()
            .collect();
        self.state
            .open_answers
            .retain(|id| !answers.contains(id) || pending.contains(id));
        super::turns::add_answers(&mut self.state.open_answers, pending.clone());
        pending
    }

    /// An accepted progress post already closed the ordinary watchdog.
    /// Transfer its remaining obligation to a delivery-only record before
    /// clearing open_answers. A refusal must never start a second command.
    pub(super) fn retain_child_result(
        &mut self,
        answers: &[String],
        text: &str,
        key: &str,
        done: Option<&str>,
    ) {
        self.retain_delivery(answers);
        // A tool-using turn may itself have retained the pending
        // progress post. Transfer that entry to the newer result. Its
        // retry generation belongs to the original post, not the child.
        for a in &mut self.state.awaiting {
            if answers.contains(&a.id)
                && (a.final_notice.is_none() || self.state.open_answers.contains(&a.id))
            {
                if a.notice_key.as_deref() != Some(key) {
                    a.notice_generation = 0;
                    a.notice_retried = false;
                }
                a.notice_key = Some(key.to_owned());
                a.final_notice = Some(text.to_owned());
                a.notice_done_session = done.map(str::to_owned);
            }
        }
        self.rearm_reply_checks();
    }

    fn retain_delivery(&mut self, answers: &[String]) {
        for id in answers {
            if !self.state.awaiting.iter().any(|a| &a.id == id) {
                self.state.awaiting.push(Awaiting {
                    id: id.clone(),
                    since_ms: now_ms(),
                    sender_checked: true,
                    retry_requires_approval: Some(true),
                    ..Awaiting::default()
                });
            }
        }
    }

    /// Record a terminal diagnostic separately from execution retries.
    /// Posting can be refused after the originating session was dropped.
    pub(super) fn retain_notice(&mut self, answers: &[String], notice: &str, key: &str) {
        if let Some(turn) = self.state.turn.as_ref().filter(|t| t.key == key) {
            let progress: Vec<_> = turn
                .sent_progress
                .keys()
                .filter(|id| answers.contains(id))
                .cloned()
                .collect();
            self.retain_delivery(&progress);
        }
        for a in &mut self.state.awaiting {
            if answers.contains(&a.id) && a.final_notice.is_none() {
                a.final_notice = Some(notice.to_owned());
                a.notice_key = Some(key.to_owned());
            }
        }
        self.rearm_reply_checks();
    }

    /// Some harnesses call send or reply and repeat that text as the
    /// final assistant message. Only a confirmed post can stand in for
    /// the visible answer, and only in the same Home conversation.
    pub(super) fn note_tool_reply(
        &mut self,
        conversation: &str,
        key: &str,
        op: &Op,
        coverage: Option<&crate::state::PostCoverage>,
        reopened: &[String],
    ) {
        let Some(post) = coverage else { return };
        let Some(source) = post.progress_turn.as_deref() else {
            return;
        };
        if !(key.starts_with("send-") || key.starts_with("reply-"))
            || self.state.conversation.as_deref() != Some(conversation)
        {
            return;
        }
        let turn = self.state.turn.as_mut().filter(|turn| turn.key == source);
        let Op::MessageSend {
            parts, reply_to, ..
        } = op
        else {
            return;
        };
        let [Part::Text { text, .. }] = parts.as_slice() else {
            return;
        };
        if post.seen.is_empty()
            || key.trim_end_matches(":text").ends_with(":top")
            || post.seen.iter().any(|id| reopened.contains(id))
            || reply_to
                .as_ref()
                .is_some_and(|parent| post.seen.len() != 1 || post.seen[0] != parent.message_id)
            || text.trim().is_empty()
            || text == crate::acpmux::UNCONFIRMED
        {
            return;
        }
        let receipt = || crate::state::ToolReply {
            conversation: conversation.to_owned(),
            text: text.clone(),
            answers: post.seen.clone(),
        };
        if let Some(turn) = turn {
            if post.seen == turn.answers {
                turn.tool_reply = Some(receipt());
            }
            return;
        }
        if let Some(adopted) = self
            .state
            .orphan_replies
            .values_mut()
            .find(|v| v.turn_key == source && v.answers == post.seen)
        {
            adopted.tool_reply = Some(receipt());
        }

        // Pacing or a rate rejection can delay the tool until its
        // turn has ended. The conversation outbox is ordered, so its
        // unsent final can still become a receipt. Never rewrite a
        // key that may already be at the owner.
        let Some(entry) = self.state.outbox.iter_mut().find(|e| {
            !e.attempted
                && (e.idempotency_key == source
                    || (crate::pacing::pi_result(&e.idempotency_key)
                        && e.coverage
                            .as_ref()
                            .and_then(|c| c.recovered_turn.as_deref())
                            == Some(source)))
                && e.conversation == conversation
                && e.reopened.is_empty()
                && e.pending_media.is_empty()
        }) else {
            return;
        };
        let Some(session) = entry
            .coverage
            .as_ref()
            .and_then(|c| c.final_session.as_ref())
        else {
            return;
        };
        let Op::MessageSend {
            parts,
            answers,
            answers_pending,
            ..
        } = &entry.op
        else {
            return;
        };
        if *answers == post.seen
            && matches!(parts.as_slice(),[Part::Text{text:body,..}] if text==body)
        {
            // A refused receipt must retry as Done too. Preserve the
            // source key and the exact message and session identities.
            for row in &mut self.state.awaiting {
                if answers.contains(&row.id)
                    && row.notice_key.as_ref() == Some(&entry.idempotency_key)
                    && row.final_notice.as_ref() == Some(text)
                {
                    row.notice_done_session = Some(session.clone());
                }
            }
            let mut receipt = super::turns::done_entry(
                conversation.to_owned(),
                &entry.idempotency_key,
                answers.clone(),
                answers_pending.clone(),
                session.clone(),
            );
            // A non-replayable final may already have a retained
            // notice. Its own receipt must settle exactly those IDs.
            receipt.coverage = entry.coverage.take();
            *entry = receipt;
        }
    }

    pub(super) fn repeats_tool_reply(
        &self,
        key: &str,
        conversation: &str,
        text: &str,
        answers: &[String],
    ) -> bool {
        self.state
            .turn
            .as_ref()
            .filter(|t| t.key == key)
            .and_then(|t| t.tool_reply.as_ref())
            .is_some_and(|p| {
                p.conversation == conversation && p.text == text && p.answers == answers
            })
    }

    /// Save the source before the media or pacing queue can outlive it.
    /// A targeted reply covers just the named request. A send can also
    /// answer the other messages the turn had already seen.
    pub(super) fn record_tool_post(&self, entry: &mut crate::state::OutboxEntry, send: bool) {
        let Some(turn) = &self.state.turn else { return };
        if turn
            .conversation
            .as_ref()
            .or(self.state.conversation.as_ref())
            != Some(&entry.conversation)
        {
            return;
        }
        let seen = match &entry.op {
            _ if send => turn.answers.clone(),
            Op::MessageSend {
                reply_to: Some(parent),
                ..
            } => vec![parent.message_id.clone()],
            _ => Vec::new(),
        };
        entry.coverage = Some(crate::state::PostCoverage {
            recovered_turn: None,
            progress_turn: Some(turn.key.clone()),
            final_session: None,
            seen,
        });
    }

    /// A foreground answer also covers earlier ordinary requests the
    /// Chief saw in context. Freeze that set at enqueue time. The queue
    /// may drain and a later request may start before the owner replies.
    pub(super) fn record_final_post(
        &self,
        entry: &mut crate::state::OutboxEntry,
        final_session: Option<String>,
    ) {
        let Some(turn) = self.state.turn.as_ref() else {
            return;
        };
        if turn.answers.is_empty()
            || self.state.conversation.as_ref() != Some(&entry.conversation)
            || !entry.idempotency_key.starts_with("turn:optchat:")
            || entry
                .idempotency_key
                .starts_with(crate::pacing::BACKGROUND_REPLY)
        {
            return;
        }
        let unseen: std::collections::HashSet<_> = self
            .unread_inputs()
            .filter_map(|q| match &q.source {
                Source::Message { id, .. } if q.conversation.is_none() && !q.logged => {
                    Some(id.as_str())
                }
                _ => None,
            })
            .collect();
        let seen = self
            .state
            .awaiting
            .iter()
            .filter(|a| {
                a.sender_checked && a.final_notice.is_none() && !unseen.contains(a.id.as_str())
            })
            .map(|a| a.id.clone())
            .collect();
        entry.coverage = Some(crate::state::PostCoverage {
            recovered_turn: None,
            progress_turn: None,
            final_session,
            seen,
        });
    }

    /// The owner took `op` under `key` in `conversation`: the messages it
    /// answers leave the ledger. A post with text (or an attachment) answers
    /// the messages it names or that its own turn had seen. Newer
    /// turns may start before a delayed post reaches the owner.
    pub(super) fn reply_posted(
        &mut self,
        conversation: &str,
        key: &str,
        op: &Op,
        coverage: Option<&crate::state::PostCoverage>,
        reopened: &[String],
    ) {
        if self.state.awaiting.is_empty()
            || self.state.conversation.as_deref() != Some(conversation)
        {
            return;
        }
        let Op::MessageSend {
            parts,
            answers,
            reply_to,
            ..
        } = op
        else {
            return;
        };
        let result = crate::pacing::pi_result(key);
        let echoed = coverage.is_some_and(|c| c.final_session.is_some())
            && matches!(
                parts.as_slice(),
                [Part::Work {
                    status: cmux_conversation::WorkStatus::Done,
                    ..
                }]
            );
        let done = result
            && matches!(
                parts.as_slice(),
                [Part::Work {
                    status: cmux_conversation::WorkStatus::Done,
                    ..
                }]
            );
        if !says_something(parts) && !done && !echoed {
            return;
        }
        // A report from another session can arrive after a newer
        // question was read. Only explicitly named answers count then.
        let source = coverage
            .and_then(|post| post.progress_turn.as_deref())
            .or_else(|| source_turn(conversation, key));
        let seen = coverage.map(|post| &post.seen).or_else(|| {
            let source = source?;
            self.state
                .turn
                .as_ref()
                .filter(|t| t.key == source)
                .map(|t| &t.answers)
                .or_else(|| {
                    self.state
                        .orphan_replies
                        .values()
                        .find(|o| o.turn_key == source)
                        .map(|o| &o.answers)
                })
        });
        let mut named: Vec<String> = answers.clone();
        if let Some(parent) = reply_to {
            named.push(parent.message_id.clone());
        }
        let before = self.state.awaiting.len();
        let awaiting = std::mem::take(&mut self.state.awaiting);
        let mut settled = Vec::new();
        self.state.awaiting = awaiting
            .into_iter()
            .filter(|a| {
                // Kept unless the post names it, or it is the Chief's own
                // post and a turn has seen the message.
                if reopened.contains(&a.id) || (done && a.notice_done_session.is_none()) {
                    return true;
                }
                if let Some(origin) = a.notice_key.as_deref()
                    && !same_delivery(key, origin)
                    && (source.is_some()
                        || coverage.is_some()
                        // Even an attempted warning retry without a child
                        // can be acknowledged after the final was retained.
                        || crate::pacing::pi_result(origin))
                {
                    return true;
                }
                let answered = named.contains(&a.id)
                    || (answers.is_empty()
                        && reply_to.is_none()
                        && !crate::pacing::explicit_target(key)
                        && seen.is_some_and(|ids| ids.contains(&a.id))
                        && a.final_notice.is_none()
                        && !self.reply_queued(&a.id));
                if answered && source.is_some() {
                    settled.push((a.id.clone(), a.seq));
                }
                !answered
            })
            .collect();
        if !settled.is_empty()
            && let Some(source) = source
        {
            if let Some(turn) = self.state.turn.as_mut().filter(|t| t.key == source) {
                settled.retain(|(id, _)| turn.answers.contains(id));
                turn.sent_progress.extend(settled);
            } else if let Some(orphan) = self
                .state
                .orphan_replies
                .values_mut()
                .find(|o| o.turn_key == source)
            {
                settled.retain(|(id, _)| orphan.answers.contains(id));
                orphan.sent_progress.extend(settled);
            }
        }
        if self.state.awaiting.len() != before {
            self.save();
        }
    }

    /// The person messages the running turn has seen that nothing answers
    /// yet: in the ledger, out of the queue, and no post of this Chief that
    /// would answer them waits in the outbox. `stop` and `sleep` refuse to
    /// end the turn over them (brain/wakes.rs): one reply now is cheaper
    /// than the `[no reply]` retry turn it would cost.
    pub(super) fn unanswered_in_turn(&self) -> Vec<&Awaiting> {
        let pending_post = |id: &str| {
            self.state.outbox.iter().any(|entry| {
                if self.state.conversation.as_ref() != Some(&entry.conversation) {
                    return false;
                }
                let key = &entry.idempotency_key;
                let Op::MessageSend {
                    parts,
                    answers,
                    reply_to,
                    ..
                } = &entry.op
                else {
                    return false;
                };
                says_something(parts)
                    && (key.starts_with("send-") || key.starts_with("reply-"))
                    && (answers.iter().any(|a| a == id)
                        || reply_to
                            .as_ref()
                            .is_some_and(|parent| parent.message_id == id)
                        || (answers.is_empty()
                            && reply_to.is_none()
                            && !crate::pacing::explicit_target(key)
                            && key.starts_with("send-")
                            && entry
                                .coverage
                                .as_ref()
                                .is_some_and(|post| post.seen.iter().any(|m| m == id))))
            })
        };
        self.state
            .awaiting
            .iter()
            // Do not feed an unverified historical preview into an
            // unrelated owner turn before the watchdog reads its source.
            .filter(|a| {
                a.sender_checked
                    && a.final_notice.is_none()
                    && !self.reply_queued(&a.id)
                    && !pending_post(&a.id)
            })
            .collect()
    }

    /// A retraction also removes the pending work marker. Stop or a
    /// reaction can leave a child running and still owe its completion.
    pub(super) fn reply_retracted(&mut self, ids: &[String]) {
        self.forget_reply(ids, true, true);
    }

    /// Messages the person retracted, or whose turn the owner stopped
    /// (chief.stop: the person asked for the silence), need no reply.
    pub(super) fn reply_not_needed(&mut self, ids: &[String]) {
        self.forget_reply(ids, false, true);
    }

    /// A tapback clears the human reminder, but an ACP client still
    /// needs an answer ID to know the report's turn has ended.
    pub(super) fn acknowledged(&mut self, ids: &[String]) {
        self.forget_reply(ids, false, false);
    }

    fn forget_reply(&mut self, ids: &[String], retracted: bool, clear_waiters: bool) {
        let before = self.state.awaiting.len();
        self.state.awaiting.retain(|a| !ids.contains(&a.id));
        // Nor does a turn carry it on (a start that stalled carried it).
        let carried = self.state.carry_answers.len();
        self.state.consume_carried(ids);
        let mut changed = carried != self.state.carry_answers.len();
        if clear_waiters {
            let waiting = self.state.relay_waiters.len();
            self.state.relay_waiters.retain(|id, _| !ids.contains(id));
            changed |= self.state.relay_waiters.len() != waiting;
        }
        if retracted {
            let open = self.state.open_answers.len();
            self.state.open_answers.retain(|id| !ids.contains(id));
            changed |= open != self.state.open_answers.len();
        }
        for sent in self
            .state
            .turn
            .iter_mut()
            .map(|t| &mut t.sent_progress)
            .chain(
                self.state
                    .orphan_replies
                    .values_mut()
                    .map(|r| &mut r.sent_progress),
            )
        {
            let n = sent.len();
            sent.retain(|id, _| !ids.contains(id));
            changed |= n != sent.len();
        }
        if changed || self.state.awaiting.len() != before {
            self.save();
        }
    }

    /// A turn ended (or was cut): every message it saw that is still
    /// unanswered gets a check after the wait of its tries. `why` is how the
    /// turn ended without answering.
    pub(super) fn schedule_reply_checks(&mut self, why: &str) {
        if self.state.awaiting.is_empty() {
            return;
        }
        let now = now_ms();
        let waits = self.reply_waits.clone();
        let queued: Vec<bool> = self
            .state
            .awaiting
            .iter()
            .map(|a| self.reply_queued(&a.id))
            .collect();
        for (a, queued) in self.state.awaiting.iter_mut().zip(queued) {
            if queued || a.notice_retried {
                continue;
            }
            a.due_ms = Some(now + wait_of(&waits, a.tries).as_millis() as u64);
            a.why = Some(why.to_owned());
        }
        self.save();
    }

    /// A host that starts again: a message whose check was not set yet (its
    /// turn was cut by the stop) gets the longest wait, so the resume turn
    /// answers it first.
    pub(super) fn rearm_reply_checks(&mut self) {
        let now = now_ms();
        let long = self.reply_waits.last().copied().unwrap_or_default();
        for a in self
            .state
            .awaiting
            .iter_mut()
            .filter(|a| a.due_ms.is_none() && !a.notice_retried)
        {
            a.due_ms = Some(now + long.as_millis() as u64);
        }
    }

    /// The messages still waiting for a reply, oldest first.
    pub fn awaiting_replies(&self) -> Vec<Awaiting> {
        self.state.awaiting.clone()
    }

    /// Posts a host notice, as a compactor fault or a stuck line does (tests).
    #[doc(hidden)]
    pub fn notice_for_test(&mut self, key: &str, text: &str) {
        self.notice(key.to_owned(), text.to_owned());
    }

    /// Sets the waits between retry checks (tests shorten them).
    pub fn set_reply_retry_waits(&mut self, waits: Vec<Duration>) {
        self.reply_waits = waits;
    }

    /// When the next retry check is due, on the brain's clock.
    pub(super) fn next_reply_due(&self) -> Option<Instant> {
        let at = self.state.awaiting.iter().filter_map(|a| a.due_ms).min()?;
        Some(Instant::now() + Duration::from_millis(at.saturating_sub(now_ms())))
    }

    /// Runs every retry check due at `now` (ms since the epoch): a running
    /// turn moves it later; else a retry turn starts for the due messages,
    /// or the failure note posts for those out of tries.
    pub fn fire_reply_checks_at(&mut self, now: u64) {
        if !self
            .state
            .awaiting
            .iter()
            .any(|a| a.due_ms.is_some_and(|d| d <= now))
        {
            return;
        }
        let first = self.reply_waits.first().copied().unwrap_or_default();
        // A turn runs (it sees them), a cut turn waits out its backoff (it
        // runs again on them), or a reply waits in the outbox for the owner
        // (it may answer them): later. Items queued while idle are turns that
        // cannot start (acpmux is down): the tries count, so the failure
        // note still comes.
        let main = self.state.conversation.clone();
        let reply_waits = self.state.outbox.iter().any(|e| {
            Some(&e.conversation) == main.as_ref() && matches!(e.op, Op::MessageSend { .. })
        });
        let busy = self.phase != Phase::Idle || self.resume_at.is_some() || reply_waits;
        if busy {
            for a in self.state.awaiting.iter_mut() {
                if a.due_ms.is_some_and(|d| d <= now) {
                    a.due_ms = Some(now + first.as_millis() as u64);
                }
            }
            self.save();
            return;
        }
        let mut failed = self.recheck_saved_senders(now);
        let waits = self.reply_waits.clone();
        let mut retry: Vec<Awaiting> = Vec::new();
        // The owner fingerprints the whole operation, including its
        // reply target and every answer id. A fresh message can share
        // a refused post with an older retry whose deadline is later.
        // The earliest deadline owns the entire post, in ledger order.
        let due_groups: std::collections::HashSet<_> = self
            .state
            .awaiting
            .iter()
            .filter(|a| a.final_notice.is_some() && a.due_ms.is_some_and(|d| d <= now))
            .filter_map(|a| a.notice_key.clone())
            .collect();
        for a in self.state.awaiting.iter_mut() {
            let group_due = a.final_notice.is_some()
                && a.notice_key
                    .as_ref()
                    .is_some_and(|k| due_groups.contains(k));
            if !group_due && a.due_ms.is_none_or(|d| d > now) {
                continue;
            }
            // An adopted command still owns this request. Do not
            // enqueue a competing retry or count the wait as a failure.
            if a.final_notice.is_none()
                && self
                    .state
                    .orphan_replies
                    .values()
                    .any(|r| r.answers.contains(&a.id))
            {
                a.due_ms = Some(now.saturating_add(first.as_millis() as u64));
                continue;
            }
            if a.final_notice.is_some() || a.tries >= MAX_REPLY_TRIES {
                // Save a final notice until the owner actually accepts
                // it. A second refusal parks it until new input.
                if a.final_notice.is_some() {
                    a.notice_retried = true;
                    a.due_ms = None;
                }
                failed.push(a.clone());
                continue;
            }
            a.tries += 1;
            // Due again if the retry turn cannot start or ends silent too.
            a.due_ms = Some(now + wait_of(&waits, a.tries).as_millis() as u64);
            retry.push(a.clone());
        }
        let failed_ids: Vec<String> = failed
            .iter()
            .filter(|a| a.final_notice.is_none())
            .map(|a| a.id.clone())
            .collect();
        self.state.awaiting.retain(|a| !failed_ids.contains(&a.id));
        // A turn can answer more than one message. One accepted post
        // finishes the group, retaining its idempotency key even when
        // delivery takes several attempts.
        let mut sent = std::collections::HashSet::new();
        for a in &failed {
            if let Some(key) = &a.notice_key
                && !sent.insert(key)
            {
                continue;
            }
            let answers = failed
                .iter()
                .filter(|b| {
                    b.id == a.id || (a.notice_key.is_some() && b.notice_key == a.notice_key)
                })
                .map(|b| b.id.clone())
                .collect();
            self.post_reply_failure(a, answers);
        }
        if !retry.is_empty() {
            let text = self.nudge_text(&retry);
            (self.log)(&format!(
                "{} message(s) got no reply ({}); starting a retry turn",
                retry.len(),
                retry
                    .iter()
                    .map(|a| a.id.as_str())
                    .collect::<Vec<_>>()
                    .join(", ")
            ));
            // One retry note waits at a time; a newer one replaces it.
            self.queue.retain(|q| !is_nudge(q));
            self.save();
            let requires_approval = retry
                .iter()
                .any(|a| a.retry_requires_approval.unwrap_or(true));
            let answers = retry.into_iter().map(|a| a.id).collect();
            self.queue(
                text,
                Source::ReplyCheck {
                    answers,
                    requires_approval,
                },
            );
        } else {
            self.save();
        }
        if !failed.is_empty() {
            self.flush_outbox();
        }
    }

    /// The retry turn's note: which messages wait, why, and that a reply in
    /// words is required.
    fn nudge_text(&self, due: &[Awaiting]) -> String {
        let main = self.state.conversation.clone().unwrap_or_default();
        let lines: Vec<String> = due
            .iter()
            .map(|a| {
                let line = self
                    .chat
                    .logged_id(&format!("{main}#{}", a.seq))
                    .map(|id| format!("line {id}"))
                    .unwrap_or_else(|| format!("message {}", a.id));
                format!(
                    "- {line} \"{}\" ({}; retry {} of {MAX_REPLY_TRIES})",
                    a.preview,
                    a.why.as_deref().unwrap_or(WHY_SILENT),
                    a.tries
                )
            })
            .collect();
        format!(
            "{NO_REPLY_TAG} These messages of the user got no reply:\n{}\nReply to each now, in words (send, reply, or your final text), or with a like reaction (react) to one that only acknowledges. NO_REPLY and a stop with nothing sent are not allowed for a person's message in this chat. If you cannot do what it asks, say so and why.",
            lines.join("\n")
        )
    }

    /// Older versions registered every CLI message, including silent agent
    /// reports. The preview alone is insufficient to authorize a retry.
    fn recheck_saved_senders(&mut self, now: u64) -> Vec<Awaiting> {
        let mut unverifiable = Vec::new();
        let mut removed = Vec::new();
        let mut budget = 8;
        for a in &mut self.state.awaiting {
            if a.sender_checked || a.due_ms.is_none_or(|at| at > now) {
                continue;
            }
            let later = now.saturating_add(5000);
            let (Some(daemon), Some(main), Some(summary)) =
                (&mut self.daemon, &self.state.conversation, &self.summary)
            else {
                a.due_ms = Some(later);
                continue;
            };
            if budget == 0 {
                a.due_ms = Some(later);
                continue;
            }
            budget -= 1;
            let Ok(rows) = daemon.history(main, a.seq.saturating_add(1), 1) else {
                a.due_ms = Some(later);
                continue;
            };
            let message = rows.iter().find(|m| m.id == a.id && m.seq == a.seq);
            if message.is_some_and(|m| cmux_conversation::agent_sender::of_message(m).is_some()) {
                removed.push(a.id.clone());
                continue;
            }
            // Never reissue an unverifiable preview as the owner. Finish
            // through the ordinary delivery-only failure path instead.
            if !message.is_some_and(|m| {
                m.edited_at.is_none()
                    && super::turn_actions::retry_owner(&self.settings.membership, summary, m)
            }) {
                // Keep the true attempt count. A sender mismatch is a
                // terminal result, not evidence that more retries ran.
                a.why = Some(
                    "I couldn’t verify the original sender and message after the update".into(),
                );
                a.due_ms = None;
                unverifiable.push(a.clone());
                continue;
            }
            a.sender_checked = true;
            a.retry_requires_approval.get_or_insert(false);
        }
        if !removed.is_empty() {
            self.state.awaiting.retain(|a| !removed.contains(&a.id));
            self.state.consume_carried(&removed);
        }
        unverifiable
    }

    /// Posts the failure note in the original thread.
    fn post_reply_failure(&mut self, a: &Awaiting, answers: Vec<String>) {
        // Its failure note answers it: no later turn carries it on.
        self.state.consume_carried(&answers);
        let Some(conversation) = self.state.conversation.clone() else {
            return;
        };
        let why = a.why.as_deref().unwrap_or(WHY_SILENT);
        let text = if let Some(notice) = &a.final_notice {
            notice.clone()
        } else if a.sender_checked {
            failure_text(&a.preview, why, a.tries)
        } else {
            format!("{why}. Please send it again if you still need a reply.")
        };
        (self.log)(&format!(
            "message {} got no reply after {} retries ({why}); posting the failure note",
            a.id, a.tries
        ));
        let key = match &a.notice_key {
            Some(origin) => {
                // The cloud owner remembers definitive rejections. Allocate
                // the next generation with the group, never per transport try.
                let generation = self
                    .state
                    .awaiting
                    .iter()
                    .filter(|b| answers.contains(&b.id))
                    .map(|b| b.notice_generation)
                    .max()
                    .unwrap_or_default();
                for b in self
                    .state
                    .awaiting
                    .iter_mut()
                    .filter(|b| answers.contains(&b.id))
                {
                    b.notice_generation = generation.saturating_add(1);
                }
                if generation == 0 {
                    format!("delivery-{origin}")
                } else {
                    format!("delivery-{generation}-{origin}")
                }
            }
            None => format!("no-reply-{}", a.id),
        };
        let pending = self.recovered_pending(&answers);
        if let Some(session) = &a.notice_done_session {
            self.state.outbox.push(super::turns::done_entry(
                conversation,
                &key,
                answers,
                pending,
                session.clone(),
            ));
            return;
        }
        let mut entry = super::answer_entry(conversation, &key, &text, answers, pending);
        if !crate::pacing::pi_result(&key)
            && let Op::MessageSend { reply_to, .. } = &mut entry.op
        {
            *reply_to = Some(cmux_conversation::PartRef {
                message_id: a.id.clone(),
                part_index: 0,
            });
        }
        self.state.outbox.push(entry);
        // A retained diagnostic already has its own execution record.
        // Delivery can still be refused. Do not invent another turn.
        if a.final_notice.is_some() {
            return;
        }
        let note = format!(
            "the host queued a failure note for message {}: no turn answered it after {} retries ({why}); answer it only if the user asks again",
            a.id, a.tries
        );
        if let Err(e) = self.chat.append(Kind::Note, &note) {
            (self.log)(&format!("logging the failure note failed: {e}"));
        }
    }
}

/// The text the person sees when no turn could answer a message.
pub fn failure_text(preview: &str, why: &str, tries: u32) -> String {
    format!(
        "I could not answer your message \"{preview}\". I tried {} times and {why}. Please send it again.",
        tries + 1
    )
}

/// Whether `q` is a retry turn's note.
pub(super) fn is_nudge(q: &super::Queued) -> bool {
    matches!(q.source, Source::ReplyCheck { .. })
}

/// Whether a post shows the person something: text, or an attachment.
fn says_something(parts: &[Part]) -> bool {
    parts.iter().any(|p| match p {
        Part::Text { text, .. } => !text.trim().is_empty(),
        Part::Attachment { .. } => true,
        Part::LinkPreview { url, .. } => !url.trim().is_empty(),
        _ => false,
    })
}

fn wait_of(waits: &[Duration], tries: u32) -> Duration {
    waits
        .get(tries as usize)
        .or(waits.last())
        .copied()
        .unwrap_or_default()
}

fn preview(text: &str) -> String {
    let line = text
        .lines()
        .find(|l| !l.trim().is_empty())
        .unwrap_or_default()
        .trim();
    let mut out: String = line.chars().take(PREVIEW_CHARS).collect();
    if line.chars().count() > PREVIEW_CHARS {
        out.push('…');
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn waits_grow_and_stay_at_the_last() {
        let w = REPLY_RETRY_WAITS.to_vec();
        assert_eq!(wait_of(&w, 0), Duration::from_secs(5));
        assert_eq!(wait_of(&w, 2), Duration::from_secs(120));
        assert_eq!(wait_of(&w, 9), Duration::from_secs(120));
    }

    #[test]
    fn a_done_marker_is_no_reply() {
        assert!(!says_something(&[Part::Text {
            text: "  ".into(),
            runs: None
        }]));
        assert!(says_something(&[Part::Text {
            text: "ok".into(),
            runs: None
        }]));
    }

    #[test]
    fn the_failure_note_names_the_message() {
        let t = failure_text("deploy it", WHY_NO_REPLY, 3);
        assert!(t.contains("\"deploy it\""), "{t}");
        assert!(t.contains("4 times"), "{t}");
    }
}

/// The owner can reject the original thread, the preview, or both.
/// Accepted fallbacks still belong to that exact final answer.
pub(super) fn same_delivery(key: &str, origin: &str) -> bool {
    !origin.is_empty()
        && matches!(
            crate::pacing::delivery_origin(key).strip_prefix(origin),
            Some("" | ":text" | ":top" | ":text:top" | ":top:text")
        )
}

/// A send token embeds its originating turn and ends with a fingerprint.
pub(super) fn source_turn<'a>(conversation: &str, key: &'a str) -> Option<&'a str> {
    let (turn, _) = key
        .strip_prefix(&format!("send-{conversation}-"))?
        .rsplit_once('-')?;
    (!turn.is_empty()).then_some(turn)
}
