//! The durable outbox (mux/host rules): ops in conversation order, one at a time. Untried
//! messages to one conversation go as one send, the next agent message waits
//! out the owner's gap, and an `agent_rate` reject is retried under the same
//! key with a growing backoff and never dropped (G11, crate::pacing). Any other
//! reject (`agent_budget` included) is dropped so it never loops (and kept
//! in `refused` until the Chief's next `send` tells it, send.rs), and
//! `actor_mismatch` (the app replaced the token) keeps the entry and
//! reconnects, which binds again.

use std::collections::HashSet;
use std::time::{Duration, Instant};

use cmux_conversation::Op;

use super::{Brain, now_ms};
use crate::daemon::OpError;
use crate::pacing;

impl Brain {
    /// Sends what the outbox holds, then acks the wakes nothing waits for
    /// any more (G9: a woken message is acked after its reply is taken).
    pub(super) fn flush_outbox(&mut self) {
        self.resume_media_uploads();
        self.flush_entries();
        self.settle_acks();
    }

    fn flush_entries(&mut self) {
        loop {
            if self.daemon.is_none() {
                return;
            }
            for (from, into) in pacing::coalesce(&mut self.state.outbox) {
                // A `send` resolves its key through this (send.rs).
                if from.starts_with("send-") {
                    self.merged_sends.insert(from, into);
                }
            }
            // An original may take arbitrarily long to upload. Keep its
            // conversation in order while other conversations can send.
            let mut uploading = HashSet::new();
            let next = self.state.outbox.iter().position(|entry| {
                if !entry.attempted && !entry.pending_media.is_empty() {
                    uploading.insert(entry.conversation.as_str());
                }
                !uploading.contains(entry.conversation.as_str())
            });
            let Some(at) = next else {
                self.outbox_timer = None;
                return;
            };
            // A browser card is not a turn of talk: the owner's agent
            // budget ignores it, so it is not paced either.
            let entry = &self.state.outbox[at];
            let (is_message, not_before, attempted, previews_until) = (
                matches!(entry.op, Op::MessageSend { .. })
                    && !super::browser_card::is_card_key(&entry.idempotency_key),
                entry.not_before,
                entry.attempted,
                entry.previews_until,
            );
            // A reply waiting for its link previews (brain/previews.rs)
            // holds the queue, in order, until they arrive or its hold ends.
            if !attempted
                && let Some(until) = previews_until
                && now_ms() < until
            {
                self.outbox_timer = Some(
                    Instant::now() + Duration::from_millis(until.saturating_sub(now_ms()) + 50),
                );
                return;
            }
            // Cards go after the parts the previews and uploads filled (cards.rs).
            let (conversation, key, op) = (
                entry.conversation.clone(),
                entry.idempotency_key.clone(),
                super::cards::with_cards(&entry.op, &entry.cards),
            );
            let gap_ms = self.settings.agent_gap.as_millis() as u64;
            let now = now_ms();
            let paced = if is_message {
                pacing::gap_wait(self.last_agent_send, gap_ms, now).map(|w| now + w)
            } else {
                None
            };
            if let Some(at) = not_before.into_iter().chain(paced).max()
                && now < at
            {
                // Its one-shot timer flushes it.
                self.outbox_timer = Some(Instant::now() + Duration::from_millis(at - now + 50));
                return;
            }
            if !attempted {
                self.state.outbox[at].attempted = true;
                self.save();
            }
            let Some(daemon) = self.daemon.as_mut() else {
                return;
            };
            match daemon.op(&conversation, &key, &op) {
                Ok(change) => {
                    self.reply_posted(&conversation, &key, &op);
                    if key.starts_with("send-")
                        || key.starts_with("reply-")
                        || key.starts_with("turn:optchat:")
                        || key.starts_with(super::outcome_ledger::HOST_OUTCOME_KEY)
                        || key.starts_with(super::outcome_ledger::HOST_SPAWN_KEY)
                    {
                        self.outcome_posted(&op);
                        // The guard took the Chief's own words (budget_hold.rs).
                        self.note_budget_open(&conversation);
                    }
                    if is_message {
                        self.last_agent_send = Some(now_ms());
                    }
                    if let Some(cmux_conversation::Change::Message { message }) = change {
                        if self.state.conversation.as_deref() == Some(conversation.as_str()) {
                            self.guard_row(&message);
                        }
                        self.home_approval_posted(&conversation, &key, &op, &message);
                        self.note_posted(&conversation, &key, &message);
                        self.sent(&key, &message.id);
                    }
                }
                Err(OpError::Rejected(reason)) if reason.contains("actor_mismatch") => {
                    (self.log)(&format!(
                        "op {key}: binding lost; reconnecting to bind again"
                    ));
                    self.drop_daemon();
                    return;
                }
                Err(OpError::Rejected(reason)) if reason.contains("agent_rate") => {
                    // Never dropped (G11): the same key again after a growing backoff.
                    let head = &mut self.state.outbox[at];
                    head.rate_retried = true;
                    head.rate_attempts += 1;
                    let wait = pacing::backoff(self.settings.agent_gap, head.rate_attempts);
                    head.not_before = Some(now_ms() + wait.as_millis() as u64);
                    let attempt = head.rate_attempts;
                    self.save();
                    (self.log)(&format!(
                        "op {key} inside the agent gap (try {attempt}); retrying after {} ms",
                        wait.as_millis()
                    ));
                    self.outbox_timer = Some(Instant::now() + wait + Duration::from_millis(50));
                    return;
                }
                Err(OpError::Rejected(reason)) if reason.contains("idempotency_conflict") => {
                    // A key reused with other text: a bug, not an owner rule.
                    // Dropped so it never loops, but loudly.
                    (self.log)(&format!(
                        "error: the owner refused op {key} as a reused key with different content ({reason}); the message was not posted"
                    ));
                    self.note_refused(&conversation, &key, &op, &reason);
                }
                Err(OpError::Rejected(reason))
                    if (self.state.outbox[at].plain_text.is_some()
                        || !self.state.outbox[at].cards.is_empty())
                        && has_cards(&op)
                        && refuses_parts(&reason) =>
                {
                    // The owner refused the link cards (an older or stricter
                    // owner): the reply goes as its original text, unchanged,
                    // under a new key, since the refused key is spent; each
                    // other card as a line of it (cards.rs).
                    let head = &mut self.state.outbox[at];
                    let text =
                        super::cards::text_fallback(head.plain_text.take(), &head.op, &head.cards);
                    let mut fallback = super::reply_entry(
                        head.conversation.clone(),
                        &format!("{key}:text"),
                        &text,
                    );
                    // The text answers the same messages in the same thread.
                    if let (
                        Op::MessageSend {
                            reply_to,
                            answers,
                            answers_pending,
                            thread_root,
                            ..
                        },
                        Op::MessageSend {
                            reply_to: to,
                            answers: ans,
                            answers_pending: pending,
                            thread_root: root,
                            ..
                        },
                    ) = (&head.op, &mut fallback.op)
                    {
                        *to = reply_to.clone();
                        *ans = answers.clone();
                        *pending = answers_pending.clone();
                        *root = thread_root.clone();
                    }
                    // A card rejection must not discard originals that
                    // already uploaded successfully alongside the card. A
                    // refusal of the attachments themselves would refuse
                    // the text again: the text then goes without them.
                    let attachments_refused = ["unknown_attachment", "attachment_mismatch"]
                        .iter()
                        .any(|code| reason.contains(code));
                    if !attachments_refused
                        && let (
                            Op::MessageSend { parts, .. },
                            Op::MessageSend {
                                parts: fallback_parts,
                                ..
                            },
                        ) = (&op, &mut fallback.op)
                    {
                        fallback_parts.extend(
                            parts
                                .iter()
                                .filter(|part| {
                                    matches!(part, cmux_conversation::Part::Attachment { .. })
                                })
                                .cloned(),
                        );
                    }
                    *head = fallback;
                    // A refused browser card is not sent again (browser_card.rs).
                    if let Some(card) = self.state.browser_card.as_mut()
                        && card.key == key
                    {
                        card.refused = true;
                        self.browser_cards_refused = true;
                    }
                    self.save();
                    (self.log)(&format!(
                        "op {key}: the owner refused its link cards ({reason}); sending the text"
                    ));
                    continue;
                }
                Err(OpError::Rejected(reason))
                    if super::replies::unthreaded(&op, &reason).is_some() =>
                {
                    // The owner refused the reply's thread: the same reply
                    // goes at the top level under a new key (the refused key
                    // is spent), never dropped.
                    let top = super::replies::unthreaded(&op, &reason).expect("checked above");
                    let head = &mut self.state.outbox[at];
                    let new_key = format!("{key}:top");
                    head.idempotency_key = new_key.clone();
                    head.attempted = false;
                    head.op = match top {
                        Op::MessageSend {
                            parts,
                            answers,
                            answers_pending,
                            ..
                        } => Op::MessageSend {
                            client_msg_id: new_key,
                            parts,
                            reply_to: None,
                            answers,
                            answers_pending,
                            thread_root: None,
                        },
                        other => other,
                    };
                    // `top` already includes the composed cards. A later retry must not append
                    // them a second time (and the text fallback can read these parts directly).
                    head.cards.clear();
                    // Keep card acknowledgements and any later text fallback tied to this key.
                    if let Some(card) = self.state.browser_card.as_mut().filter(|c| c.key == key) {
                        card.key = head.idempotency_key.clone();
                        card.thread = None;
                    }
                    for card in self
                        .state
                        .browser_cards_ending
                        .iter_mut()
                        .filter(|c| c.key == key)
                    {
                        card.key = head.idempotency_key.clone();
                        card.thread = None;
                    }
                    self.save();
                    (self.log)(&format!(
                        "op {key}: the owner refused its thread ({reason}); posting it at the top level"
                    ));
                    continue;
                }
                Err(OpError::Rejected(reason)) => {
                    (self.log)(&format!("dropping rejected op {key}: {reason}"));
                    // The refusal is noted first: a loop-guard refusal holds
                    // a host post's news for the person instead of a turn.
                    self.note_refused(&conversation, &key, &op, &reason);
                    if self.host_post_refused(&key) || self.host_spawn_refused(&key) {
                        self.save();
                    }
                }
                Err(OpError::Transport(e)) => {
                    // Kept: retried on the next connect (the owner dedupes by key).
                    (self.log)(&format!("op {key}: {e}"));
                    self.drop_daemon();
                    return;
                }
            }
            self.state.outbox.remove(at);
            self.save();
        }
    }
}

/// Whether the owner refused a send for its parts (cards it cannot take),
/// not for its thread or its pace: only then does the text go instead.
fn refuses_parts(reason: &str) -> bool {
    // `unsupported_*`: an owner without a part's kind (`unsupported_link_preview`).
    [
        "invalid_parts",
        "unknown_attachment",
        "attachment_mismatch",
        "unsupported_",
    ]
    .iter()
    .any(|code| reason.contains(code))
}

/// A message the owner refused and the outbox dropped, until the Chief is
/// told (`send`'s answer, send.rs): nothing of it was posted.
#[derive(Clone, Debug)]
pub(super) struct Refused {
    /// Its idempotency key.
    pub key: String,
    /// Its text, as sent (empty for a message of files only).
    pub text: String,
    /// The owner's reject code (`agent_budget`, ...).
    pub reason: String,
}

/// The most refusals kept for the Chief: older ones are only in the log.
const REFUSED_KEPT: usize = 20;

impl Brain {
    /// Keeps a dropped message's refusal for the Chief (a message send only:
    /// a refused cursor or reaction is the host's own business).
    fn note_refused(&mut self, conversation: &str, key: &str, op: &Op, reason: &str) {
        let Op::MessageSend { parts, .. } = op else {
            return;
        };
        // The loop guard: the nags to tell wait for the person (budget_hold.rs).
        self.note_budget_refusal(conversation, reason);
        let text = parts
            .iter()
            .filter_map(|p| match p {
                cmux_conversation::Part::Text { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect::<Vec<_>>()
            .join("\n");
        self.refused.push(Refused {
            key: key.to_owned(),
            text,
            reason: reason.to_owned(),
        });
        let over = self.refused.len().saturating_sub(REFUSED_KEPT);
        self.refused.drain(..over);
    }

    /// Takes every refusal the Chief has not been told yet, oldest first.
    pub(super) fn take_all_refused(&mut self) -> Vec<Refused> {
        std::mem::take(&mut self.refused)
    }
}

/// Whether `op` sends link cards (a reply the preview thread filled).
/// Whether a send carries parts an owner may refuse where text would pass:
/// link cards, or an approval card (a `question` part).
fn has_cards(op: &Op) -> bool {
    use cmux_conversation::Part;
    let Op::MessageSend { parts, .. } = op else {
        return false;
    };
    parts.iter().any(|p| {
        matches!(
            p,
            Part::LinkPreview { .. } | Part::Question(_) | Part::Card(_)
        )
    })
}
