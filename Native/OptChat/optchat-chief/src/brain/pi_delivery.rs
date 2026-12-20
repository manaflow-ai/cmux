//! A completed Pi turn can outlive both the harness and the Home connection.
//! Its terminal result owns one delivery, independent of earlier progress.
use super::Brain;

/// An owner acknowledgement of this diagnostic closes the watchdog,
/// but does not deliver any answer recovered from the same turn.
pub(super) fn is_warning(entry: &crate::state::OutboxEntry, source: &str) -> bool {
    super::reply_ledger::same_delivery(&entry.idempotency_key, source)
        && matches!(&entry.op, cmux_conversation::Op::MessageSend { parts, .. }
            if matches!(parts.as_slice(), [cmux_conversation::Part::Text { text, .. }] if text == crate::acpmux::UNCONFIRMED))
}

impl Brain {
    pub(super) fn finish_pi_result(
        &mut self,
        session: &str,
        latest: bool,
        diagnostic: &str,
    ) -> bool {
        let result_key = format!("pi-result-{session}");
        let notice = match diagnostic {
            "1" => NOTICE,
            value => value.strip_prefix("answer:").unwrap_or(value),
        };
        const NOTICE: &str = "Pi retried the request but returned no answer. Check any work already done before retrying.";
        // The execution is over even when a prior send already answered
        // the person. A failure in another chat must leave Home alone.
        let resume = self
            .state
            .resumes
            .iter()
            .position(|r| match r.from_session.as_deref() {
                Some(source) => source == session,
                None => latest && r.conversation.is_none(),
            })
            .map(|index| self.state.resumes.remove(index));
        if let Some(cut) = &resume {
            self.queue.retain(|q| {
                q.conversation != cut.conversation
                    || !matches!(q.source, super::Source::Resume { .. })
            });
        }
        let failed = self.state.orphan_replies.remove(session);
        let silent = diagnostic == "silent";
        let tool_reply = failed.as_ref().and_then(|r| r.tool_reply.clone());
        // A note-only automation has no person ids. Only deliver it while
        // its own resume is outstanding. Already answered people stay closed.
        let note_only = resume
            .as_ref()
            .is_some_and(|r| r.from_session.as_deref() == Some(session) && r.answers.is_empty());
        // A send tool may have closed the watchdog while the turn
        // was still running. Its exact saved resume owns the answer.
        let unfinished = resume
            .as_ref()
            .filter(|r| !silent && r.from_session.as_deref() == Some(session))
            .map(|r| r.answers.clone())
            .unwrap_or_default();
        let sealed = diagnostic.starts_with("answer:");
        let mut progress = Default::default();
        let mut source = String::new();
        let (conversation, mut answers) = match resume {
            Some(cut) if cut.conversation.is_some() => {
                self.state.consume_carried(&cut.answers);
                (cut.conversation, cut.answers)
            }
            _ => {
                let Some(failed) = failed else { return false };
                if self.state.orphan_conversations.get(session) != self.state.conversation.as_ref()
                {
                    return false;
                }
                if failed.final_posted {
                    self.state.consume_carried(&failed.answers);
                    return false;
                }
                source = failed.turn_key;
                progress = failed.sent_progress;
                let mut answers = failed.answers;
                let deliver_note = !silent && note_only && answers.is_empty();
                // A posted progress reply already satisfied the watchdog
                // but its CLI caller is still waiting for the last child.
                answers.retain(|id| {
                    (sealed && failed.warning_only)
                        || (unfinished.contains(id) && progress.contains_key(id))
                        || self.state.open_answers.contains(id)
                        || (!silent && self.state.awaiting.iter().any(|a| a.id == *id))
                });
                self.state.consume_carried(&answers);
                if answers.is_empty() && !deliver_note {
                    return false;
                }
                (self.state.conversation.clone(), answers)
            }
        };
        let Some(conversation) = conversation else {
            return false;
        };
        // A live worker may already have saved a failure diagnosis
        // before the first successful recovery read. Keep that answer.
        let had_ids = !answers.is_empty();
        let warning = |entry: &crate::state::OutboxEntry| sealed && is_warning(entry, &source);
        for entry in &self.state.outbox {
            if entry.conversation == conversation
                && entry
                    .coverage
                    .as_ref()
                    .and_then(|post| post.progress_turn.as_deref())
                    .or_else(|| {
                        super::reply_ledger::source_turn(&conversation, &entry.idempotency_key)
                    })
                    != Some(source.as_str())
                && let cmux_conversation::Op::MessageSend {
                    answers: covered,
                    answers_pending,
                    reply_to,
                    ..
                } = &entry.op
            {
                // A delayed progress post explicitly leaves the child
                // open. It cannot stand in for the final result.
                // A missing receipt can enqueue a warning under the
                // live turn's key before the actual answer is read.
                if warning(entry) {
                    continue;
                }
                let same_final =
                    super::reply_ledger::same_delivery(&entry.idempotency_key, &source);
                answers.retain(|id| {
                    entry.reopened.contains(id)
                        || (!same_final && answers_pending.contains(id))
                        || (!covered.contains(id)
                            && !reply_to.as_ref().is_some_and(|p| p.message_id == *id))
                });
            }
        }
        if had_ids && answers.is_empty() {
            return false;
        }
        if silent {
            answers.retain(|id| self.state.open_answers.contains(id));
            if answers
                .iter()
                .all(|id| self.state.spawns.values().any(|s| s.working_for(id)))
            {
                return false;
            }
        }
        if sealed {
            // Drop an untried warning only if this answer covers it
            // completely. Never rewrite or forget an attempted op.
            self.state.outbox.retain(|entry| {
                entry.attempted || entry.conversation != conversation || !warning(entry)
                    || !matches!(&entry.op, cmux_conversation::Op::MessageSend { answers: ids, .. }
                        if !ids.is_empty() && ids.iter().all(|id| answers.contains(id) && !entry.reopened.contains(id)))
            });
            if self.state.conversation.as_deref() == Some(&conversation) {
                for row in &mut self.state.awaiting {
                    if answers.contains(&row.id)
                        && row.final_notice.as_deref() == Some(crate::acpmux::UNCONFIRMED)
                        && row
                            .notice_key
                            .as_deref()
                            .is_some_and(|key| super::reply_ledger::same_delivery(key, &source))
                    {
                        row.final_notice = None;
                    }
                }
            }
        }
        // A duplicate still owes a Done marker. Decide only after
        // filtering the exact original set of questions for delivery.
        let silent = silent
            || (sealed
                && tool_reply.is_some_and(|p| {
                    p.conversation == conversation && p.answers == answers && p.text == notice
                }));
        if self.state.conversation.as_deref() == Some(&conversation) {
            self.retain_child_result(&answers, notice, &result_key, silent.then_some(session));
            for row in &mut self.state.awaiting {
                if row.seq == 0
                    && answers.contains(&row.id)
                    && let Some(seq) = progress.get(&row.id)
                {
                    row.seq = *seq;
                }
            }
        }
        let pending = self.recovered_pending(&answers);
        let entry = if silent {
            super::turns::done_entry(
                conversation,
                &result_key,
                answers,
                pending,
                session.to_owned(),
            )
        } else {
            let mut entry =
                super::answer_entry(conversation, &result_key, notice, answers, pending);
            if sealed && !source.is_empty() {
                entry.coverage = Some(crate::state::PostCoverage {
                    recovered_turn: Some(source),
                    progress_turn: None,
                    final_session: Some(session.to_owned()),
                    seen: Vec::new(),
                });
            }
            entry
        };
        self.state.outbox.push(entry);
        true
    }

    /// Adoption can precede Home catch-up. Check the original messages
    /// before sending a saved answer, including a delivery retry. The
    /// owner may have deleted one while this host was disconnected.
    pub(super) fn pi_delivery_needed(
        &mut self,
        conversation: &str,
        op: &cmux_conversation::Op,
    ) -> Result<bool, crate::daemon::OpError> {
        let cmux_conversation::Op::MessageSend { answers, .. } = op else {
            return Ok(true);
        };
        if answers.is_empty() || self.state.conversation.as_deref() != Some(conversation) {
            return Ok(true);
        }
        let Some(daemon) = &mut self.daemon else {
            return Ok(true);
        };
        // Usually one row. A shared reply is still owed if any of
        // its original questions remains. Old child ledgers lack seq.
        let mut old = std::collections::HashSet::new();
        for id in answers {
            let seq = self
                .state
                .awaiting
                .iter()
                .find(|a| &a.id == id)
                .map_or(0, |a| a.seq);
            if seq == 0 {
                old.insert(id.as_str());
            } else if daemon
                .history(conversation, seq.saturating_add(1), 1)?
                .iter()
                .any(|m| {
                    m.id == *id
                        && m.seq == seq
                        && m.conversation == conversation
                        && m.retracted_at.is_none()
                })
            {
                return Ok(true);
            }
        }
        // Old child records carry ids only. Read each older page once,
        // even if a Cloud owner has clamped the requested snapshot size.
        if !old.is_empty() {
            let mut page = daemon.snapshot(conversation, cmux_chief::rules::PAGE)?.1;
            let mut before = u64::MAX;
            loop {
                for row in &page {
                    if row.conversation == conversation
                        && old.remove(row.id.as_str())
                        && row.retracted_at.is_none()
                    {
                        return Ok(true);
                    }
                }
                let Some(first) = page.iter().map(|m| m.seq).min() else {
                    break;
                };
                if old.is_empty() || first <= 1 || first >= before {
                    break;
                }
                before = first;
                page = daemon.history(conversation, before, cmux_chief::rules::PAGE)?;
            }
        }
        self.reply_retracted(answers);
        Ok(false)
    }
}
