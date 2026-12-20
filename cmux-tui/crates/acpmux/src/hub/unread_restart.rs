//! A dead agent host can leave a durable refusal with no daemon
//! around to run its fallback. A text yield may also mean there is
//! deliberately no parent continuation. Replay the decision alone.

use super::*;
use std::collections::HashMap;

impl Hub {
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
        const PROMPT: &str = crate::rpc::method::SESSION_PROMPT;
        const STEERING: &str = crate::protocol::SESSION_STEERING;
        const KINDS: &[&str] = &[
            "host_started",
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
        let mut requests = HashMap::new();
        let mut accepted = HashMap::new();
        let mut refused = HashMap::new();
        let result = self.scan_for_rebuild_after(session, after, KINDS, &mut |e| {
            let kind = e.kind.strip_suffix(".replay").unwrap_or(&e.kind);
            match (e.dir.as_str(), kind) {
                ("mux", "host_started") => {
                    requests.clear();
                    accepted.retain(|p, _| refused.contains_key(p));
                }
                ("mux", _) => {
                    if let Some(id) = e.msg.get("promptId").and_then(Value::as_str) {
                        accepted.remove(id);
                        refused.remove(id);
                        if kind == "user_message" && e.msg.get("steer") == Some(&Value::Bool(true))
                        {
                            accepted.insert(id.to_owned(), e.seq);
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
                            && let Some(&seq) = accepted.get(prompt)
                        {
                            requests.insert(id.clone(), (prompt.to_owned(), seq, extension));
                        }
                    }
                }
                ("in", "response") => {
                    if let Some((prompt, seq, extension)) =
                        e.msg.get("id").and_then(|id| requests.remove(id))
                        && accepted.get(&prompt) == Some(&seq)
                    {
                        if super::refused(&e.msg, extension) {
                            refused.insert(prompt, seq);
                        } else {
                            accepted.remove(&prompt);
                        }
                    }
                }
                _ => {}
            }
            true
        });
        if result.is_err() || self.shutting_down() {
            return false;
        }
        if !recover {
            return accepted.is_empty();
        }
        let mut corrections: Vec<_> = refused.into_iter().collect();
        corrections.sort_unstable_by_key(|(_, seq)| *seq);
        for (prompt, seq) in corrections {
            let decision = self.store_unread_steer(session, &prompt, None, |steer, id| {
                if steer.seq != seq {
                    return None;
                }
                self.queued_copy_of(session, steer, id)
            });
            if decision.is_none() {
                return false;
            }
        }
        true
    }
}
