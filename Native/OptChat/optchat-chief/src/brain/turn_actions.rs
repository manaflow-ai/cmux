//! Explicit owner actions reopen reply obligations without posting another
//! person message. The brain serializes them with incoming messages and turns.

use cmux_chief::rules;
use cmux_conversation::Message;
use serde_json::json;

use super::{Brain, Phase, Source};

fn has_waking_queue<'a>(queue: impl IntoIterator<Item = &'a super::Queued>) -> bool {
    queue.into_iter().any(super::Queued::wakes)
}

/// Retry and Continue read historic rows, so the original wake
/// decision cannot establish pairing for a restored device.
pub(super) fn retry_owner(
    membership: &crate::membership::Membership,
    summary: &cmux_conversation::Summary,
    message: &Message,
) -> bool {
    membership.is_owner_message(summary, message)
        && message.retracted_at.is_none()
        && crate::wake::chief_wakes(
            &cmux_chief::rules::WakeRule {
                group: cmux_chief::rules::GroupWake::Every,
                ..membership.rule(false)
            },
            summary,
            message,
            |_| false,
        )
}

impl Brain {
    /// Older hosts could stop a whole batch of unverified messages.
    /// Read each occupied history page once, even for an unsorted batch.
    /// A missing, changed or unpaired row keeps the entire turn restricted.
    pub(super) fn check_owner_history(
        &mut self,
        messages: &[crate::state::Awaiting],
    ) -> Result<bool, crate::daemon::OpError> {
        let mut pending: Vec<_> = messages.iter().filter(|a| !a.sender_checked).collect();
        if pending.is_empty() {
            return Ok(true);
        }
        let (Some(daemon), Some(main), Some(summary)) =
            (&mut self.daemon, &self.state.conversation, &self.summary)
        else {
            return Ok(false);
        };
        pending.sort_unstable_by_key(|a| a.seq);
        while let Some(newest) = pending.last() {
            let last = newest.seq;
            // Cloud clamps history calls even when a local owner could
            // return the entire range in one page.
            let window = rules::PAGE.min(crate::cloud::port::HISTORY_LIMIT);
            let first = last.saturating_sub(u64::from(window) - 1);
            let start = pending.partition_point(|a| a.seq < first);
            let limit = (last - pending[start].seq + 1) as u32;
            let page = daemon.history(main, last.saturating_add(1), limit)?;
            let rows: std::collections::HashMap<_, _> = page.iter().map(|m| (m.seq, m)).collect();
            if !pending[start..].iter().all(|a| {
                rows.get(&a.seq).is_some_and(|m| {
                    m.conversation == *main
                        && m.id == a.id
                        && m.edited_at.is_none()
                        && retry_owner(&self.settings.membership, summary, m)
                })
            }) {
                return Ok(false);
            }
            pending.truncate(start);
        }
        Ok(true)
    }

    pub(super) fn owner_continue(&mut self) -> serde_json::Value {
        if self.phase != Phase::Idle
            || has_waking_queue(&self.queue)
            || self.resume_at.is_some()
            || self.orphan_wait.is_some()
        {
            return json!({"continued": false, "reason": "busy"});
        }
        let Some(stopped) = self.state.stopped_reply.take() else {
            return json!({"continued": false});
        };
        let mut ids = Vec::new();
        let requires_approval = stopped.requires_approval
            || !self.check_owner_history(&stopped.messages).unwrap_or(false);
        for mut awaiting in stopped.messages {
            awaiting.sender_checked |= !requires_approval;
            awaiting.retry_requires_approval =
                Some(requires_approval || awaiting.retry_requires_approval == Some(true));
            ids.push(awaiting.id.clone());
            awaiting.tries = 0;
            awaiting.due_ms = None;
            awaiting.why = None;
            if !self.state.awaiting.iter().any(|a| a.id == awaiting.id) {
                self.state.awaiting.push(awaiting);
            }
        }
        self.reopen_answers(&ids);
        self.state.carry(&ids, requires_approval);
        self.save();
        self.queue(
            "[continue] The person pressed Continue after stopping you; pick up where you left off and answer the stopped messages.".into(),
            Source::OwnerAction { requires_approval },
        );
        json!({"continued": true})
    }

    pub(super) fn owner_retry(&mut self, id: &str) -> serde_json::Value {
        if self.phase != Phase::Idle
            || has_waking_queue(&self.queue)
            || self.resume_at.is_some()
            || self.orphan_wait.is_some()
        {
            return json!({"retried": false, "reason": "busy"});
        }
        let message = match self.retry_message(id) {
            Ok(Some(message)) => message,
            Ok(None) => return json!({"retried": false, "reason": "invalid_message"}),
            Err(()) => return json!({"retried": false, "reason": "unavailable"}),
        };
        let text = rules::message_text(&message);
        let Some(daemon) = self.daemon.as_mut() else {
            return json!({"retried": false, "reason": "unavailable"});
        };
        let images = super::images::read_images(daemon.as_mut(), &message);
        let files =
            super::files::read_files(daemon.as_mut(), &message, &self.file.attachments_dir());
        let contents =
            super::files::logged_text(&super::images::logged_text(&text, &images), &files);
        self.reopen_answers(std::slice::from_ref(&message.id));
        self.state.awaiting.retain(|a| a.id != id);
        self.await_reply(&message, &text, false);
        self.state.carry(std::slice::from_ref(&message.id), false);
        self.state.stopped_reply = None;
        self.save();
        self.queue_with_images(
            format!("[retry] The person pressed Retry Reply for message {id}. Re-answer that message now, using its current contents:\n{contents}"),
            images,
            Source::OwnerAction { requires_approval: false },
        );
        json!({"retried": true})
    }

    /// An old entry can still post after Retry/Continue, including
    /// through a restart or a new transport key on a thread fallback.
    fn reopen_answers(&mut self, ids: &[String]) {
        // A late journal can still supply the old result after the
        // owner has explicitly opened a new attempt for the same ID.
        for (session, pending) in &mut self.state.orphan_replies {
            if self.state.orphan_conversations.get(session) == self.state.conversation.as_ref() {
                pending.answers.retain(|id| !ids.contains(id));
                pending.sent_progress.retain(|id, _| !ids.contains(id));
            }
        }
        for entry in &mut self.state.outbox {
            if self.state.conversation.as_ref() == Some(&entry.conversation)
                && matches!(entry.op, cmux_conversation::Op::MessageSend { .. })
            {
                super::turns::add_answers(&mut entry.reopened, ids.to_vec());
            }
        }
    }

    /// Read from the conversation owner, including older pages: an arbitrary
    /// message ID must never select another conversation or a retracted post.
    fn retry_message(&mut self, id: &str) -> Result<Option<Message>, ()> {
        if id.trim().is_empty() {
            return Ok(None);
        }
        let conversation = self.state.conversation.as_deref().ok_or(())?;
        let daemon = self.daemon.as_mut().ok_or(())?;
        let (summary, mut page) = daemon.snapshot(conversation, rules::PAGE).map_err(|_| ())?;
        loop {
            if let Some(message) = page.iter().find(|m| m.id == id) {
                return Ok((message.conversation == conversation
                    && retry_owner(&self.settings.membership, &summary, message))
                .then(|| message.clone()));
            }
            let Some(before) = page.iter().map(|m| m.seq).min().filter(|n| *n > 1) else {
                return Ok(None);
            };
            page = daemon
                .history(conversation, before, rules::PAGE)
                .map_err(|_| ())?;
            if page.iter().any(|m| m.seq >= before) {
                return Err(());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn queued(source: Source) -> super::super::Queued {
        super::super::Queued {
            arrival: 0,
            text: String::new(),
            source,
            images: Vec::new(),
            conversation: None,
            logged: false,
        }
    }

    #[test]
    fn a_quiet_stopped_report_does_not_block_owner_actions() {
        let quiet = queued(Source::Spawn(crate::state::SpawnRef {
            spawn: "spawn".into(),
            subs: vec![("a1".into(), 1)],
            requires_approval: false,
            quiet: true,
        }));
        assert!(!has_waking_queue(&[quiet]));
    }
}
