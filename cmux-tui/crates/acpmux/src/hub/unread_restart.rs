//! A dead agent host can leave a durable refusal with no daemon
//! around to run its fallback. A text yield may also mean there is
//! deliberately no parent continuation. Replay the decision alone.

use super::*;
use std::collections::HashMap;

struct Receipts {
    /// Positive delivery evidence for the queried incarnation only.
    delivered: bool,
    accepted: HashMap<String, (u64, bool)>,
    refused: HashMap<String, u64>,
    unconfirmed: HashMap<String, u64>,
}

impl Hub {
    /// On restore only a hidden input that reached this turn makes the
    /// whole turn eligible for a complete resend. A refused correction
    /// owns its own retry. Its receipt may have just been written.
    pub(in crate::hub) fn kept_hidden_input(
        &self,
        session: &Arc<Session>,
        start: u64,
        hidden: Vec<u64>,
    ) -> Option<bool> {
        if hidden.iter().any(|seq| *seq <= start) {
            return Some(true);
        }
        let mut hidden: std::collections::HashSet<_> = hidden.into_iter().collect();
        self.scan_for_rebuild_after(
            session,
            start,
            &["prompt_refused", "steer_withdrawn"],
            &mut |event| {
                if event.dir == "mux"
                    && let Some(seq) = event.msg.get("steerSeq").and_then(Value::as_u64)
                {
                    hidden.remove(&seq);
                }
                !hidden.is_empty()
            },
        )
        .ok()?;
        Some(!hidden.is_empty())
    }

    /// Run before constructing the continuation, so a queued correction
    /// cannot also be quoted by the recovered turn. The existing queue
    /// replay handles the new record, including across a second restart.
    /// A read-only pass checks that a quiet point can safely skip
    /// this prefix. Only dead-host recovery may enqueue anything.
    pub(in crate::hub) fn settle_steer_receipts(
        &self,
        session: &Arc<Session>,
        after: u64,
        recover: bool,
    ) -> bool {
        let Some(Receipts { accepted, refused, unconfirmed, .. }) =
            self.steer_receipts(session, after, None)
        else {
            return false;
        };
        if !recover {
            return accepted.is_empty();
        }
        let mut corrections: Vec<_> = refused
            .into_iter()
            .map(|(id, seq)| (id, seq, true))
            .chain(unconfirmed.into_iter().map(|(id, seq)| (id, seq, false)))
            .collect();
        corrections.sort_unstable_by_key(|(_, seq, _)| *seq);
        for (prompt, seq, confirmed) in corrections {
            let decision = self.store_unread_steer(
                session,
                &prompt,
                None,
                Some(if confirmed { Receipt::Refused(seq) } else { Receipt::Unconfirmed(seq) }),
                |steer, id| self.queued_copy_of(session, steer, id),
            );
            if decision.is_none() {
                return false;
            }
        }
        true
    }

    /// Duplicate suppression and promptOutcome consult the very same
    /// wire receipts as restart. A parent can end while a private steer
    /// still has a host request outstanding.
    pub(in crate::hub) fn waiting_for_steer(&self, session: &Session, id: &str, seq: u64) -> bool {
        // A newer refusal, withdrawal or admission can land between
        // the prompt index read and this scan. Its disappearance from
        // "accepted" is not an acknowledgement of the earlier input.
        crate::qos::off_worker(|| {
            self.steer_receipts(session, seq.saturating_sub(1), Some((id, seq)))
        })
        .is_none_or(|seen| !seen.delivered)
    }

    fn steer_receipts(
        &self,
        session: &Session,
        after: u64,
        tracked: Option<(&str, u64)>,
    ) -> Option<Receipts> {
        let mut delivered = false;
        const PROMPT: &str = crate::rpc::method::SESSION_PROMPT;
        const STEERING: &str = crate::protocol::SESSION_STEERING;
        const KINDS: &[&str] = &[
            "host_started",
            "turn_result",
            "user_message",
            "queued",
            "steer_read",
            "steer_withdrawn",
            "steer_returned",
            "prompt_refused",
            PROMPT,
            STEERING,
            "response",
        ];
        use super::super::steer_end::{SteerWire, steer_wire};
        // Older records did not say whether "injected" alone was enough.
        let requires_read =
            session.read_meta(|m| steer_wire(m.agent_info.as_deref()) == SteerWire::OpenCode);
        let mut requests = HashMap::new();
        let mut accepted = HashMap::new();
        let mut refused = HashMap::new();
        // The host sends before its tap is durable. A missing write
        // or response cannot establish whether the harness ran it.
        let mut unconfirmed = HashMap::new();
        let result = self.scan_for_rebuild_after(session, after, KINDS, &mut |e| {
            let kind = e.kind.strip_suffix(".replay").unwrap_or(&e.kind);
            match (e.dir.as_str(), kind) {
                // The parent may finish before the steer is answered.
                // Neither that result nor a new host proves delivery.
                ("mux", "turn_result") => {}
                ("mux", "host_started") => {
                    requests.clear();
                    accepted.retain(|p, _| refused.contains_key(p) || unconfirmed.contains_key(p));
                }
                ("mux", _) => {
                    if let Some(id) = e.msg.get("promptId").and_then(Value::as_str) {
                        if let Some((watch, seq)) = tracked
                            && watch == id
                        {
                            if kind == "steer_read" {
                                delivered |= accepted.get(id).is_some_and(|&(s, _)| s == seq);
                            } else {
                                delivered = false;
                            }
                        }
                        accepted.remove(id);
                        refused.remove(id);
                        unconfirmed.remove(id);
                        if kind == "user_message" && e.msg.get("steer") == Some(&Value::Bool(true))
                        {
                            let read = e
                                .msg
                                .get("requiresSteerRead")
                                .and_then(Value::as_bool)
                                .unwrap_or(requires_read);
                            accepted.insert(id.to_owned(), (e.seq, read));
                            if e.msg.get("hiddenContext").is_some() {
                                unconfirmed.insert(id.to_owned(), e.seq);
                            }
                        }
                    }
                }
                ("out", PROMPT | STEERING) => {
                    if let Some(id) = e.msg.get("id") {
                        requests.remove(id);
                        let extension = kind == STEERING;
                        if (extension
                            || (kind == PROMPT
                                && e.msg.pointer("/params/_meta/steer")
                                    == Some(&Value::Bool(true))))
                            && let Some(prompt) =
                                e.msg.pointer("/params/_meta/promptId").and_then(Value::as_str)
                            && let Some(&(seq, read)) = accepted.get(prompt)
                        {
                            requests.insert(id.clone(), (prompt.to_owned(), seq, extension, read));
                        }
                    }
                }
                ("in", "response") => {
                    if let Some((prompt, seq, extension, read)) =
                        e.msg.get("id").and_then(|id| requests.remove(id))
                        && accepted.get(&prompt) == Some(&(seq, read))
                    {
                        if super::refused(&e.msg, extension) {
                            unconfirmed.remove(&prompt);
                            refused.insert(prompt, seq);
                        } else if e
                            .msg
                            .get("result")
                            .is_some_and(|r| super::received(r, extension, read))
                        {
                            delivered |= tracked == Some((prompt.as_str(), seq));
                            unconfirmed.remove(&prompt);
                            accepted.remove(&prompt);
                        } else if !unconfirmed.contains_key(&prompt) {
                            accepted.remove(&prompt);
                        }
                    }
                }
                _ => {}
            }
            true
        });
        if result.is_err() || self.shutting_down() {
            return None;
        }
        Some(Receipts { delivered, accepted, refused, unconfirmed })
    }
}
