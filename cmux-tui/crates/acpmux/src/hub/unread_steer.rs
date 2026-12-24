//! A steer that a restart left unread goes back to the queue.
//!
//! A steer goes into the running turn (`steer_end.rs` `steer_turn`). An agent that ends the turn
//! before it reads the steer answers `STEER_NO_TURN` (Claude Code holds another agent's message
//! for the turn's next tool step, `claude_stdio/steer_batch.rs`), and the daemon that wrote the
//! steer then runs it as the next turn. A daemon that adopted the turn after a restart
//! (`hosts.rs`) has no such task: it waited for the steer's answer only to see whether it ended
//! the turn. The sender was told the message went in, and the agent never got it.
//!
//! Here it goes back at the head of the queue, once, under a new turn id, as the writer's own
//! fallback would have run it. Also when the answer is in the host's log by the time a daemon
//! adopts the turn: the turn ended while no daemon ran, or a shutdown cancelled this daemon's
//! watch of the answer (the hub's scope) before it came. Nothing is written before the answer
//! comes, so a cancelled watch leaves the steer as it was for the next daemon to find. A `queued` record keeps it across a second restart
//! (`restored: "unstarted"`, as `unstarted_prompt.rs` does). Not for a steer that goes into its
//! turn or nowhere: a steer-only one, a turn cap's or a workflow's nudge, a trigger's, and
//! acpmux's own notices (an inbox notice's messages are new again by themselves, `inbox.rs`).

use super::*;
use crate::store::EventRecord;

/// Host request IDs and client prompt IDs can both be reused. A
/// delayed refusal can only apply to a correction already present
/// when that request was recovered. Hidden inputs require an exact
/// receipt even if the host has the same public prompt ID.
#[derive(Clone, Copy)]
enum Receipt {
    PublicThrough(u64),
    Refused(u64),
    Unconfirmed(u64),
    Withdrawn(u64),
}

impl Receipt {
    fn matches(self, event: &EventRecord) -> bool {
        match self {
            Self::PublicThrough(through) => {
                event.seq <= through && event.msg.get("hiddenContext").is_none()
            }
            Self::Refused(seq) | Self::Unconfirmed(seq) | Self::Withdrawn(seq) => event.seq == seq,
        }
    }
}

/// The records that say what became of a steer since its `user_message`.
const STEER_KINDS: &[&str] = &[
    "user_message",
    "queued",
    "steer_read",
    "steer_withdrawn",
    "steer_returned",
    "queue_removed",
    "prompt_refused",
    "turn_result",
    "stopping",
    "turn_stop_requested",
    "steer_stop_requested",
    "prompt_stop_requested",
    "turn_started",
];

impl Hub {
    /// `answer`, the agent's answer to recovered steer `prompt_id`, passed on as it comes. An
    /// answer that found no turn first puts the steer back in the queue.
    pub(super) fn unread_steer_runs_next(
        self: &Arc<Self>,
        session: &Arc<Session>,
        prompt_id: Option<String>,
        answer: tokio::sync::oneshot::Receiver<Result<Value, RpcError>>,
        codex: bool,
        private: Option<(u64, bool)>,
    ) -> tokio::sync::oneshot::Receiver<Result<Value, RpcError>> {
        let prompt_id = prompt_id.filter(|id| !id.is_empty());
        if !codex && prompt_id.is_none() {
            return answer;
        }
        let (tx, rx) = tokio::sync::oneshot::channel();
        let (hub, session) = (self.clone(), session.clone());
        let cancels = session.cancels.load(std::sync::atomic::Ordering::SeqCst);
        let receipt = private.map_or_else(
            || Receipt::PublicThrough(session.seq.load(std::sync::atomic::Ordering::SeqCst)),
            |(seq, _)| Receipt::Refused(seq),
        );
        // Cancelled with the hub (a shutdown, an update): `tx` drops, as a dropped answer drops
        // it, and the answer that comes later is in the host's log for the next daemon
        // (`steer_answered_unread`).
        self.scope.spawn_until_cancelled("unread-steer", async move {
            let unknown=||{
                if let (Some(id),Some((seq,_)))=(&prompt_id,private) {
                    hub.unconfirmed_steer(&session,id,seq);
                }
            };
            let answer = if codex {
                // timeout: after adoption, give the adapter the same window to confirm injection.
                // A missing receipt cannot prove that replaying the correction would be safe.
                let Ok(answer) = tokio::time::timeout(std::time::Duration::from_secs(15), answer).await else { return unknown() };
                answer
            } else {
                answer.await
            };
            let Ok(answer) = answer else { return unknown() };
            let confirmed = private.is_none_or(|(_,read)|answer.as_ref().is_ok_and(|r|received(r,codex,read)));
            let answer = if codex { answer.and_then(super::steer_end::extension_result) } else { answer };
            if let Some(prompt_id) = &prompt_id
                && matches!(&answer, Err(e) if e.message.starts_with(crate::claude_stdio::STEER_NO_TURN))
            {
                if !hub.requeue_unread_steer(&session, prompt_id, Some(cancels), Some(receipt), |e, id| {
                    hub.queued_copy_of(&session, e, id)
                }) { return unknown(); }
            } else if !confirmed {
                unknown();
            }
            let _ = tx.send(answer);
        });
        rx
    }

    /// Recovered steer `prompt_id`, whose answer `logged` (the agent's response record) the
    /// host's log already holds: one answered `STEER_NO_TURN` goes back to the queue, as
    /// [`Hub::unread_steer_runs_next`] puts it. A second call finds it queued and does nothing.
    #[cfg(test)]
    pub(super) fn steer_answered_unread(
        self: &Arc<Self>,
        session: &Arc<Session>,
        prompt_id: Option<&str>,
        logged: &Value,
        codex: bool,
    ) {
        self.recovered_answer(session, prompt_id, logged, codex, None);
    }

    pub(super) fn recovered_answer(
        self: &Arc<Self>,
        session: &Arc<Session>,
        prompt_id: Option<&str>,
        logged: &Value,
        codex: bool,
        seq: Option<u64>,
    ) -> bool {
        let Some(prompt_id) = prompt_id.filter(|id| !id.is_empty()) else { return true };
        if refused(logged, codex) {
            let receipt = seq.map_or_else(
                || Receipt::PublicThrough(session.seq.load(std::sync::atomic::Ordering::SeqCst)),
                Receipt::Refused,
            );
            return self.requeue_unread_steer(session, prompt_id, None, Some(receipt), |e, id| {
                self.queued_copy_of(session, e, id)
            });
        }
        true
    }

    /// A live host with no usable delivery receipt must not silently
    /// turn a partial input into a new command. Leave an explicit
    /// receipt unless another outcome already settled this sequence.
    pub(super) fn unconfirmed_steer(&self, session: &Arc<Session>, prompt: &str, seq: u64) {
        let _ = self.store_unread_steer(
            session,
            prompt,
            None,
            Some(Receipt::Unconfirmed(seq)),
            |_, _| Ok(None),
        );
    }

    /// A local Stop raced the steer or its fallback. Only settle the
    /// original admission, under the same lock as a late adapter receipt.
    pub(super) fn withdraw_stopped_steer(&self, session: &Arc<Session>, prompt: &str, seq: u64) {
        let _ = self.store_unread_steer(
            session,
            prompt,
            None,
            Some(Receipt::Withdrawn(seq)),
            |_, _| Ok(None),
        );
    }

    fn steer_scan_boundary(&self, session: &Session) -> u64 {
        // An allocated sequence can still be inside append. Wait until the
        // record at the high-water mark is actually visible to the first scan.
        self.settled_seq(session)
    }

    /// Puts steer `prompt_id` back at the head of the queue and runs it after the turn, when its
    /// `user_message` is the last record about it and it is a steer that runs as the next turn.
    fn requeue_unread_steer(
        self: &Arc<Self>,
        session: &Arc<Session>,
        prompt_id: &str,
        cancels: Option<u64>,
        expected: Option<Receipt>,
        rebuild: impl FnOnce(&EventRecord, &str) -> Result<Option<Value>, crate::rpc::RpcError>,
    ) -> bool {
        let Some(queued) = self.store_unread_steer(session, prompt_id, cancels, expected, rebuild)
        else {
            return false;
        };
        if queued {
            self.restore_queue_only(session, Some(prompt_id));
            if !self.hold_in_protected_folder(session) {
                self.start_restored(session);
            }
        }
        true
    }

    /// During log recovery the queue itself is restored only after
    /// every durable decision is written. Never start it inside the fold.
    /// None means the read or write was incomplete. Some(false) means
    /// there is no fallback left to publish.
    fn store_unread_steer(
        &self,
        session: &Arc<Session>,
        prompt_id: &str,
        cancels: Option<u64>,
        expected: Option<Receipt>,
        rebuild: impl FnOnce(&EventRecord, &str) -> Result<Option<Value>, crate::rpc::RpcError>,
    ) -> Option<bool> {
        if session.read_meta(|m| m.status) == SessionStatus::Closed {
            return Some(false);
        }
        use std::sync::atomic::Ordering::SeqCst;
        // A recovered answer has no epoch from the old daemon. It must
        // still observe a Stop that races this daemon's scan or rebuild.
        let epoch = cancels.unwrap_or_else(|| session.cancels.load(SeqCst));
        let before = self.steer_scan_boundary(session);
        let mut steer: Option<EventRecord> = None;
        let mut stopped = false;
        let mut withdrawn = false;
        let mut parent = None;
        let mut active_turn = None;
        // A local withdrawal already knows both its decision and exact
        // receipt. Inspect only that receipt and any superseding records.
        let after = match expected {
            Some(Receipt::Withdrawn(seq)) => seq.saturating_sub(1),
            _ => 0,
        };
        let scanned = crate::qos::off_worker(|| {
            self.scan_for_rebuild_after(session, after, STEER_KINDS, &mut |e: EventRecord| {
                if e.dir == "mux" && e.kind == "turn_started" {
                    active_turn = e
                        .msg
                        .get("turnId")
                        .and_then(Value::as_str)
                        .zip(e.msg.get("promptId").and_then(Value::as_str))
                        .map(|(t, p)| (t.to_owned(), p.to_owned()));
                }
                // Requesting cancellation is not a delivery receipt. A later
                // terminal withdrawal must still be published exactly once.
                if e.kind == "prompt_stop_requested" {
                    withdrawn |= prompt_cancelled(&e, prompt_id);
                    return true;
                }
                if e.dir == "mux"
                    && matches!(
                        e.kind.as_str(),
                        "turn_result" | "stopping" | "turn_stop_requested" | "steer_stop_requested"
                    )
                {
                    if let Some(active) = &steer
                        && active.msg.get("turnId").is_some()
                        && active.msg.get("turnId") == e.msg.get("turnId")
                    {
                        stopped |= stops_steer(&e, prompt_id, parent.as_deref());
                    }
                } else if e.dir == "mux"
                    && e.msg.get("promptId").and_then(Value::as_str) == Some(prompt_id)
                {
                    // Queued, run, read, taken back, returned or refused since: settled.
                    stopped = false;
                    // A targeted Stop fences this prompt across dequeue and delivery.
                    parent = active_turn
                        .as_ref()
                        .filter(|(t, _)| {
                            Some(t.as_str()) == e.msg.get("turnId").and_then(Value::as_str)
                        })
                        .map(|(_, p)| p.clone());
                    steer = (e.kind == "user_message"
                        && e.msg.get("steer") == Some(&Value::Bool(true)))
                    .then_some(e);
                }
                true
            })
        });
        scanned.ok()?;
        let Some(steer) = steer else { return Some(false) };
        if expected.is_some_and(|receipt| !receipt.matches(&steer)) {
            return Some(false);
        }
        let provenance = crate::prompt_provenance::recorded(&steer.msg);
        let declared = steer.msg.get("fromAgent").and_then(Value::as_str);
        let agent = steer.msg.get("sendNow") != Some(&Value::Bool(true))
            && super::digest::agent_sender(provenance.as_ref(), declared).is_some();
        stopped |= session.cancelled_since(epoch, steer.msg.get("turnId").and_then(Value::as_str));
        // Live and replay receivers can observe the same refusal. All
        // outcomes, including withdrawal, share one locked recheck below.
        withdrawn |= matches!(expected, Some(Receipt::Withdrawn(_)))
            || !runs_next(&steer.msg)
            || (stopped && !agent);
        let turn_id = uuid::Uuid::now_v7().to_string();
        let unconfirmed = matches!(expected, Some(Receipt::Unconfirmed(_)));
        let mut queued =
            if unconfirmed || withdrawn { None } else { rebuild(&steer, &turn_id).ok()? };
        if let Some(copy) = &mut queued {
            if let Some(name) = declared.filter(|_| agent) {
                crate::no_panic::JsonExt::set(copy, "fromAgent", json!(name));
            }
            crate::no_panic::JsonExt::set(copy, "recoveredSteerSeq", json!(steer.seq));
        }
        // Rebuilding may read files. Keep it outside the journal lock.
        // Serialize only the final check and publication with Stop and
        // with a second refusal receipt from the same adopted host.
        let stored = {
            let _order =
                session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            self.catch_up_locked(session, false);
            let mut settled = false;
            if before < session.seq.load(SeqCst) {
                let result = self.store.scan_back(
                    &session.id,
                    before,
                    u64::MAX,
                    &|_, kind| !STEER_KINDS.iter().any(|k| k.as_bytes() == kind),
                    &mut |e| {
                        if e.dir != "mux" || e.seq <= steer.seq {
                            return true;
                        }
                        if e.kind == "prompt_stop_requested" {
                            withdrawn |= prompt_cancelled(&e, prompt_id);
                            return true;
                        }
                        if matches!(
                            e.kind.as_str(),
                            "turn_result"
                                | "stopping"
                                | "turn_stop_requested"
                                | "steer_stop_requested"
                        ) {
                            if e.msg.get("turnId").is_some()
                                && e.msg.get("turnId") == steer.msg.get("turnId")
                            {
                                stopped |= stops_steer(&e, prompt_id, parent.as_deref());
                            }
                        } else if e.msg.get("promptId").and_then(Value::as_str) == Some(prompt_id) {
                            settled = true;
                            return false;
                        }
                        true
                    },
                );
                result.ok()?;
                if settled {
                    return Some(false);
                }
            }
            if withdrawn
                || (!agent
                    && (stopped
                        || session.cancelled_since(
                            epoch,
                            steer.msg.get("turnId").and_then(Value::as_str),
                        )))
            {
                let stored = self.append_at_locked(
                    session,
                    "mux",
                    "steer_withdrawn",
                    json!({"promptId":prompt_id, "turnId":steer.msg.get("turnId"),"steerSeq":steer.seq}),
                    None,
                    None,
                    false,
                    true,
                );
                return stored.1.then_some(false);
            }
            let Some(queued) = queued else {
                // The log deliberately omits some content. Never execute
                // a partial correction or block unrelated later ones.
                let (code, message) = if unconfirmed {
                    (
                        "correction_unconfirmed",
                        "The correction may have run. Check the result before sending it again.",
                    )
                } else {
                    (
                        "correction_incomplete",
                        "The correction could not be restored in full. Please resend it.",
                    )
                };
                let failure = json!({
                    "promptId":prompt_id, "steerTurnId":steer.msg.get("turnId"), "steerSeq":steer.seq,
                    "rerunOnResend":!unconfirmed, "status":"failed", "errorCode":code, "error":message
                });
                return self
                    .append_at_locked(
                        session,
                        "mux",
                        "prompt_refused",
                        failure,
                        None,
                        None,
                        false,
                        true,
                    )
                    .1
                    .then_some(false);
            };
            self.append_at_locked(session, "mux", "queued", queued, None, None, false, true).1
        };
        if !stored {
            return None;
        }
        if agent && session.stop_hold.load(std::sync::atomic::Ordering::SeqCst) != 0 {
            self.append(
                session,
                "mux",
                "queue_paused",
                json!({
                    "stoppedTurnId":steer.msg.get("turnId"), "held":[prompt_id], "reason":"stop"
                }),
            );
        }
        Some(true)
    }
}

fn prompt_cancelled(e: &EventRecord, prompt: &str) -> bool {
    e.dir == "mux"
        && e.kind == "prompt_stop_requested"
        && e.msg.get("promptId").and_then(Value::as_str)
            == Some(super::auto_resume::split_attempt(prompt).0)
}

/// A conditional text yield cancels the old response without retracting
/// an accepted correction. A real Stop still wins.
fn stops_steer(e: &EventRecord, prompt: &str, parent: Option<&str>) -> bool {
    if e.kind == "turn_stop_requested"
        && let Some(target) = e.msg.get("promptId").and_then(Value::as_str)
    {
        return [Some(prompt), parent].into_iter().flatten().any(|p| {
            super::auto_resume::split_attempt(p).0 == super::auto_resume::split_attempt(target).0
        });
    }
    let yielded = e.msg.get("textYield") == Some(&Value::Bool(true))
        && e.msg.get("stopCause").and_then(Value::as_str) == Some("requested");
    e.kind != "turn_result"
        || (!yielded
            && (e.msg.get("stopReason").and_then(Value::as_str) == Some("cancelled")
                || e.msg.get("status").and_then(Value::as_str) == Some("cancelled")))
}

/// A positive response is enough only when this adapter does not
/// require a separate read receipt. A read settles the steer itself.
pub(super) fn received(result: &Value, extension: bool, read: bool) -> bool {
    if extension {
        !read && result.get("outcome").and_then(Value::as_str) == Some("injected")
    } else {
        result.get("stopReason").and_then(Value::as_str).is_some()
    }
}

pub(super) fn refused(logged: &Value, codex: bool) -> bool {
    let message = logged.pointer("/error/message").and_then(Value::as_str);
    let refused = codex && logged.get("result").is_some_and(|value| {
            matches!(super::steer_end::extension_result(value.clone()), Err(e) if e.message.starts_with(crate::claude_stdio::STEER_NO_TURN))
        });
    refused || message.is_some_and(|m| m.starts_with(crate::claude_stdio::STEER_NO_TURN))
}

/// Whether the steer logged as `msg` runs as the next turn when its turn ends unread, as
/// `steer_turn`'s fallback runs it.
fn runs_next(msg: &Value) -> bool {
    let provenance = crate::prompt_provenance::recorded(msg);
    let p = provenance.as_ref();
    msg.get("steerOnly") != Some(&Value::Bool(true))
        && msg.get("client").and_then(Value::as_str) != Some("workflow")
        && !crate::prompt_provenance::is_trigger(p)
        && !super::inbox::is_notice(p)
        && !super::prompt_line::is_notice(p)
        && !super::turn_cap::is_notice(p)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "unread_steer_tests.rs"]
mod tests;

#[path = "unread_restart.rs"]
mod restart;
