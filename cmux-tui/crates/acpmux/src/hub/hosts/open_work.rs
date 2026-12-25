//! Open work carried across host adoption and durable checkpoints.

use super::*;

/// What the session log says about the work in flight under one host
/// incarnation when the previous controller stopped.
#[derive(Debug, Default, Clone, serde::Serialize, serde::Deserialize)]
pub(in crate::hub) struct OpenWork {
    /// `turn_started` without `turn_result`: (seq, turnId, promptId, prompt,
    /// client, control; a Web steer's `turn_control` raises it).
    pub(super) turn: Option<(u64, String, String, String, String, Control)>,
    /// Whether the open turn was started by the Cloud mobile relay.
    pub(super) cloud_mobile_turn: bool,
    /// That turn's line on the summary (`turn_started` `promptLine`, `prompt_line.rs`); `None`
    /// for an older record.
    pub(super) turn_line: Option<String>,
    pub(super) turn_trigger: bool,
    /// That turn went through the trust gate (`turn_started` `trustGate`; an older record's is
    /// gated, the stricter): a continuation of it goes through it too (`auto_resume.rs`).
    pub(super) turn_trust_gate: bool,
    /// That turn was carried on from the turn before (`turn_started` `carried`,
    /// `carried_turn.rs`): its prompt is the hub's own, and a steer is never it.
    pub(super) turn_carried: bool,
    #[serde(default)]
    pub(super) turn_carry_seq: Option<u64>,
    #[serde(default)]
    main_delivered: bool,
    /// The person's own prompt started this turn (`turn_started` `persons`).
    pub(super) turn_persons: bool,
    /// The last turn ended naming the turn it carried into (`turn_result` `carriedTo`, and when),
    /// which never logged its start: the restart came in between.
    pub(super) carry_next: Option<(String, Value, u64)>,
    /// A Web steer raised the turn the open one carried into, before the open one's end was
    /// logged (`turn_control` for another turn): that turn is a Web turn (`carried_turn.rs`).
    pub(super) next_raised: bool,
    /// When that turn started, Unix ms.
    pub(super) turn_at: u64,
    /// The activity and deadline class to restore in `watch_stalled_turn`.
    pub(super) turn_activity: TurnActivity,
    /// That turn's tool calls with no end logged (`stalled_turn.rs`).
    pub(super) open_tools: std::collections::HashSet<String>,
    /// Source of a live call the journal counted in the root activity.
    /// The adapter may send a distinct ID before a child is announced.
    #[serde(default, skip_serializing_if = "std::collections::HashMap::is_empty")]
    pub(super) doing_sources: std::collections::HashMap<String, String>,
    /// A conditional interrupt written by the host for this open turn.
    #[serde(default)]
    pub(super) yielded: bool,
    /// An ordinary Stop fences late or replayed yields for that turn.
    #[serde(default)]
    pub(super) stopped: bool,
    /// Only a durable Stop request has authority to suppress retries.
    /// A bare outbound cancel can also belong to acpmux's retry logic.
    #[serde(default)]
    pub(super) stop_requested: bool,
    /// An exact Stop must be rearmed on the same turn and prompt.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    exact_stop: Option<(String, String, bool)>,
    // Positive evidence from the writer, never inferred from a missing
    // event. A replay can stall while the host already runs a prompt.
    #[serde(default)]
    fenced_before_send: bool,
    // Claude can receive a steer for its successor before that turn's
    // durable start. Keep the logged owner through the handoff.
    #[serde(default, skip_serializing_if = "HashMap::is_empty")]
    future_prompts: HashMap<String, String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    early_writes: Vec<EarlyWrite>,
    /// A native response moved Claude to the successor. Outbound requests
    /// after it use the new wire, even when labelled for an older owner.
    #[serde(default)]
    after_carry: bool,
    /// The `session/prompt` request id written to this host for that turn,
    /// and its answer when it is already logged.
    pub(super) prompt_request: Option<Value>,
    pub(super) prompt_response: Option<Value>,
    /// The steers written into that turn (`_meta.steer`), by request id with
    /// their logged answer. A Claude Code steer is answered `steered` at once
    /// and the turn runs on; a codex-acp turn answers only its last prompt,
    /// so a steer's answer can be the one that ends the turn
    /// (`steer_end.rs`). Never the turn's own prompt (`prompt_request`).
    pub(super) steers: Vec<(Value, Option<Value>)>,
    /// Of those, the hub's prompt id of each (`_meta.promptId`), by request id
    /// (`Value::to_string`): one its agent answers `STEER_NO_TURN` goes back to the queue
    /// (`unread_steer.rs`).
    pub(super) steer_prompts: HashMap<String, String>,
    /// Reverse lookup for settlement. Rebuilt lazily from the two
    /// authoritative maps after a checkpoint, never serialized twice.
    #[serde(skip)]
    by_prompt: Option<HashMap<String, std::collections::HashSet<String>>>,
    /// Extension replies acknowledge an injection and can never end the turn.
    #[serde(default, alias = "codex_steers")]
    pub(super) extension_steers: std::collections::HashSet<String>,
    /// Either ACP wire can send an authoritative refusal after
    /// the associated turn closed. Keep the receipt through admission.
    #[serde(default, alias = "late_codex", alias = "late_extensions")]
    pub(super) late_steers: std::collections::BTreeMap<String, LateSteer>,
    /// Hidden corrections that still need a delivery receipt. Keep
    /// only their sequence and whether an explicit read is required.
    #[serde(default)]
    pub(super) private_steers: HashMap<String, (u64, bool)>,
    /// This turn's still-unanswered requests can outlive its
    /// turn_result. Refuse them even after another restart.
    #[serde(default, skip_serializing_if = "std::collections::HashSet::is_empty")]
    pub(in crate::hub) stopped_requests: std::collections::HashSet<String>,
    /// Agent requests to this host with no logged answer: (id, method,
    /// params, hostSeq).
    pub(super) requests: Vec<(Value, String, Option<Value>, Option<u64>)>,
    /// `permission_request` records by agent request id: (permissionId,
    /// request, logged decision when there is one).
    pub(in crate::hub) permissions: HashMap<String, (String, Value, Option<Value>)>,
    /// When each of those was first asked, and under which turn, by permissionId: the review
    /// index takes them before the ask is reissued, so a restored ask keeps its age and turn.
    pub(in crate::hub) asked_at: HashMap<String, (u64, Option<String>)>,
    /// Of those, the agent request ids whose logged decision an ancestor session gave
    /// (`answeredBy.session`, `subsession_answer.rs`).
    pub(super) ancestor_answers: std::collections::HashSet<String>,
    /// Of those asked (`permissions`), the agent request ids the agent withdrew, before or after
    /// their logged decision: under MDM's off a withdrawn ancestor's answer is never asked again
    /// (review 130 of #23322).
    pub(super) withdrawn_asks: std::collections::HashSet<String>,
    /// Agent request ids withdrawn before their permission request was
    /// recorded. These are scoped to the adopted host incarnation.
    pub(in crate::hub) withdrawn: std::collections::HashSet<String>,
    /// Permission records whose durable withdrawal has not yet been settled
    /// with a `permission_decision` record.
    pub(in crate::hub) cancelled_permissions: std::collections::HashSet<String>,
    /// The receipts of the fenced lines its host took (`QUEUED_METHOD`, protocol 3) that have
    /// no receipt logged (`WRITTEN_METHOD`): its harness may not have them yet.
    pub(in crate::hub) unwritten: std::collections::BTreeSet<u64>,
    /// `unwritten` proves nothing (fail closed): the log could not be read to its end, it has
    /// no start of this incarnation, or one of those notes could not be read.
    pub(in crate::hub) receipts_unproven: bool,
    /// Largest `hostSeq` logged under this incarnation. Every entry kind is
    /// logged in entry order before its ack, so this is the logged prefix.
    pub(in crate::hub) last_host_seq: u64,
    /// The remote floor's marks (`remote_floor.rs`): the turn it cancelled,
    /// who started the last turn, and whether this harness process was given
    /// a lasting grant ("allow always").
    pub(super) floor_cancelled: Option<String>,
    pub(super) last_control: Option<Control>,
    /// The paired device that drove the last Web turn (`turn_started`/`turn_control`
    /// `device`), and the open turn's: a restart keeps the owner's own phone on the floor.
    pub(super) last_device: Option<String>,
    pub(super) turn_device: Option<String>,
    pub(super) harness_grant: bool,
    /// A remote chain's Claude Code session whose current host has no
    /// passed sandbox canary just before it started (`remote_sandbox.rs`).
    pub(super) unsandboxed: bool,
    /// What that turn does, from its logged updates under this incarnation: its tool calls in
    /// flight, its latest tool and its plan step (`hub/activity.rs`).
    pub(super) doing: crate::hub::activity::TurnActivity,
    /// Whether the adopted host's main Claude turn was compacting when the
    /// previous controller stopped. Recovered from its logged `compaction`
    /// updates so Stop keeps the prompt-first path after a restart.
    pub(super) compacting: bool,
    /// The chat's process table as the adoption checkpoint keeps it (`journal.rs`
    /// `keep_processes`): the adoption rebuilds the table from it (`recover_work`).
    #[serde(skip)]
    pub(in crate::hub) processes: Option<crate::hub::processes::SavedProcesses>,
    /// The first record this fold read: past a resumed checkpoint's, or 0 for the whole log.
    #[serde(skip)]
    pub(in crate::hub) read_from: u64,
}

/// Checkpoints from the extension-only protocol contain the first
/// three fields. Never decode a native prompt result as an extension.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct LateSteer(
    pub(super) Value,
    pub(super) String,
    pub(super) Option<Value>,
    #[serde(default)] pub(super) bool,
);

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
struct EarlyWrite {
    id: Value,
    prompt: String,
    owner: String,
    after_carry: bool,
    extension: bool,
    answer: Option<Value>,
}

impl OpenWork {
    pub(super) fn note_steer_owner(&mut self, prompt: &str, turn: &str) {
        if self.turn.as_ref().is_none_or(|current| current.1 != turn) {
            self.future_prompts.insert(prompt.into(), turn.into());
        }
    }

    pub(super) fn promote_steers(&mut self, owner: &str) {
        self.after_carry = false;
        self.future_prompts.clear();
        for write in std::mem::take(&mut self.early_writes).into_iter().filter(|w| w.owner == owner)
        {
            self.adopt_write(write);
        }
    }

    fn adopt_write(&mut self, write: EarlyWrite) {
        let key = write.id.to_string();
        if write.extension {
            self.extension_steers.insert(key.clone());
        }
        self.steer_prompts.insert(key, write.prompt);
        self.steers.push((write.id, write.answer));
    }

    /// A native steer can name a predecessor when its family check
    /// straddled a carry. It reached the current wire. Only an actual
    /// carry answer followed by a previously unseen turn can instead
    /// name the successor. Resolve this on the read worker, after the
    /// checkpoint copy: a later replay can still include turn_result.
    pub(super) fn resolve_early_owners(&mut self, hub: &Hub, session: &Session) {
        if self.early_writes.is_empty() {
            return;
        }
        let Some((started, ..)) = self.turn.as_ref() else { return };
        let mut candidates: std::collections::HashSet<_> = self
            .early_writes
            .iter()
            .filter(|w| w.after_carry && !w.owner.is_empty())
            .map(|w| w.owner.clone())
            .collect();
        if !candidates.is_empty() {
            // Only this narrow publication gap requires an older ID
            // lookup. Ordinary adoptions still use just the checkpoint.
            let result = hub.store.scan_back_indexed(
                &session.id,
                0,
                *started,
                &|dir, kind| dir != b"mux" || kind != b"turn_started",
                &mut |e| {
                    if e.dir == "mux"
                        && e.kind == "turn_started"
                        && let Some(id) = e.msg.get("turnId").and_then(Value::as_str)
                    {
                        candidates.remove(id);
                    }
                    !candidates.is_empty()
                },
            );
            if result.is_err() || candidates.len() != 1 {
                candidates.clear();
            }
        }
        // Identity and delivery are independent. Recover a known new ID
        // or allocate one, keeping *all* post-answer requests together.
        let successor = candidates.into_iter().next().unwrap_or_default();
        for mut write in std::mem::take(&mut self.early_writes) {
            if write.after_carry {
                write.owner.clone_from(&successor);
                self.early_writes.push(write);
            } else {
                self.adopt_write(write);
            }
        }
    }

    /// finish_turn publishes the next turn before the previous result
    /// reaches disk. Transfer its already-written steers to exactly one
    /// receiver, retaining even refusals with pending private receipts.
    pub(super) fn take_successor(
        &mut self,
        unclaimed: &mut std::collections::BTreeMap<String, LateSteer>,
    ) -> Option<(String, Box<Self>)> {
        let owner = self.early_writes.first()?.owner.clone();
        let mut next = Box::new(Self {
            early_writes: std::mem::take(&mut self.early_writes),
            ..Default::default()
        });
        next.promote_steers(&owner);
        for (id, prompt) in &next.steer_prompts {
            unclaimed.remove(id);
            if let Some(receipt) = self.private_steers.get(prompt) {
                next.private_steers.insert(prompt.clone(), *receipt);
            }
        }
        let id = if owner.is_empty() { uuid::Uuid::now_v7().to_string() } else { owner };
        Some((id, next))
    }

    pub(super) fn ended_steers(&mut self) {
        let to = self.carry_next.as_ref().and_then(|(_, n, _)| n["turnId"].as_str());
        self.future_prompts.retain(|_, t| Some(t.as_str()) == to);
        self.after_carry = false;
        self.early_writes.retain_mut(|w| {
            if w.after_carry
                && let Some(actual) = to
            {
                w.owner = actual.to_owned();
            }
            Some(w.owner.as_str()) == to
        });
    }

    /// Older daemons also recorded the parent turn for a client
    /// cancelling just one steer. Only its own prompt can stop it.
    pub(super) fn stops_turn(&self, e: &crate::store::EventRecord) -> bool {
        self.turn.as_ref().is_some_and(|t| {
            e.msg.get("turnId").and_then(Value::as_str) == Some(t.1.as_str())
                && (e.kind == "stopping"
                    || e.msg.get("promptId").and_then(Value::as_str).is_none_or(|p| {
                        super::super::auto_resume::split_attempt(p).0
                            == super::super::auto_resume::split_attempt(&t.2).0
                    }))
        })
    }

    pub(super) fn observe_prompt(&mut self, e: &crate::store::EventRecord) {
        let id = e.msg.get("id").cloned();
        // A steer into the running turn is not the turn's prompt: its
        // answer (Claude Code's `steered`) does not end the turn.
        let steer = e.msg.pointer("/params/_meta/steer").and_then(Value::as_bool) == Some(true);
        let extension = e.kind == crate::protocol::SESSION_STEERING;
        if extension || steer {
            // A copy to the child can finish after turn_result.
            // Its refusal still belongs to the accepted steer.
            let prompt = e.msg.pointer("/params/_meta/promptId").and_then(Value::as_str);
            if let (Some(id), Some(prompt)) = (&id, prompt) {
                self.pending_steer(id, prompt, !extension);
                let named = self.future_prompts.remove(prompt);
                let published =
                    self.carry_next.as_ref().and_then(|(_, next, _)| next["turnId"].as_str());
                if named.is_some() || published.is_some() || self.after_carry {
                    self.early_writes.push(EarlyWrite {
                        id: id.clone(),
                        owner: published.map(str::to_owned).or(named).unwrap_or_default(),
                        after_carry: self.after_carry,
                        prompt: prompt.into(),
                        extension,
                        answer: None,
                    });
                    return;
                }
            }
            if self.turn.is_some()
                && let Some(id) = id
            {
                if extension {
                    self.extension_steers.insert(id.to_string());
                }
                if let Some(prompt) = prompt {
                    self.steer_prompts.insert(id.to_string(), prompt.to_owned());
                }
                self.steers.push((id, None));
            }
        } else if self.turn.is_some() {
            self.prompt_request = id;
            // A carried turn's steers may go in before its prompt.
            if !self.turn_carried
                && e.msg.pointer("/params/_meta/carried").and_then(Value::as_bool) != Some(true)
            {
                self.steers.clear();
                self.clear_current_steers();
                self.extension_steers.clear();
            }
        }
    }

    pub(super) fn pending_steer(&mut self, id: &Value, prompt: &str, native: bool) {
        if let Some(index) = &mut self.by_prompt {
            index.entry(prompt.to_owned()).or_default().insert(id.to_string());
        }
        self.late_steers
            .insert(id.to_string(), LateSteer(id.clone(), prompt.to_owned(), None, native));
    }

    pub(super) fn late_answer(&mut self, id: Option<&Value>, message: &Value, closed: bool) {
        if message.pointer("/result/_meta/claude/carried/seq").and_then(Value::as_u64).is_some()
            && self.turn.is_some()
            && id.is_some_and(|id| {
                // The closed-turn fast path elides its main request.
                // Its turn_result must still publish a real carry for
                // these requests to survive ended_steers.
                closed
                    || self.prompt_request.as_ref() == Some(id)
                    || self.steers.iter().any(|(i, _)| i == id)
                    || self.early_writes.iter().any(|w| &w.id == id)
            })
        {
            self.after_carry = true;
        }
        if self.late_steers.is_empty() {
            return;
        }
        let Some(id) = id else {
            return;
        };
        let key = id.to_string();
        if let Some(write) = self.early_writes.iter_mut().find(|w| &w.id == id) {
            write.answer = Some(message.clone());
        }
        if let Some(LateSteer(_, _, answer, native)) = self.late_steers.get_mut(&key) {
            if super::super::unread_steer::refused(message, !*native) {
                *answer = Some(message.clone());
            } else if let Some(old) = self.late_steers.remove(&key) {
                if let Some(&(_, read)) = self.private_steers.get(&old.1)
                    && message
                        .get("result")
                        .is_some_and(|r| super::super::unread_steer::received(r, !old.3, read))
                {
                    self.private_steers.remove(&old.1);
                }
                if !self.steer_prompts.contains_key(&key) {
                    self.forget_request(&old.1, &key);
                }
            }
        }
    }

    fn forget_request(&mut self, prompt: &str, request: &str) {
        if let Some(index) = &mut self.by_prompt
            && let Some(ids) = index.get_mut(prompt)
        {
            ids.remove(request);
            if ids.is_empty() {
                index.remove(prompt);
            }
        }
    }

    pub(super) fn clear_current_steers(&mut self) {
        for (id, prompt) in std::mem::take(&mut self.steer_prompts) {
            if !self.late_steers.contains_key(&id) {
                self.forget_request(&prompt, &id);
            }
        }
    }

    pub(super) fn reset_steers(&mut self) {
        self.after_carry = false;
        self.early_writes.clear();
        self.future_prompts.clear();
        self.late_steers.clear();
        self.private_steers.clear();
        self.steer_prompts.clear();
        self.by_prompt = None;
    }

    pub(super) fn settle_steer(&mut self, prompt: &str) {
        self.private_steers.remove(prompt);
        self.future_prompts.remove(prompt);
        self.early_writes.retain(|w| w.prompt != prompt);
        if self.late_steers.is_empty() && self.steer_prompts.is_empty() {
            return;
        }
        let index = self.by_prompt.get_or_insert_with(|| {
            let mut index = HashMap::<String, std::collections::HashSet<String>>::new();
            for (id, sent) in &self.steer_prompts {
                index.entry(sent.clone()).or_default().insert(id.clone());
            }
            for (id, pending) in &self.late_steers {
                index.entry(pending.1.clone()).or_default().insert(id.clone());
            }
            index
        });
        if let Some(ids) = index.remove(prompt) {
            for id in ids {
                if self.late_steers.get(&id).is_some_and(|s| s.1 == prompt) {
                    self.late_steers.remove(&id);
                }
                // Keep the handoff slots in wire order. An old request
                // cannot claim the new echo when a sender reuses the id.
                if self.steer_prompts.get(&id).is_some_and(|p| p == prompt) {
                    self.steer_prompts.remove(&id);
                }
            }
        }
    }
}

impl OpenWork {
    pub(super) fn can_end_replayed_host(&self) -> bool {
        !self.receipts_unproven
            && self.turn.is_none()
            && self.carry_next.is_none()
            && self.requests.is_empty()
            && self.late_steers.is_empty()
            && self.private_steers.is_empty()
            && self.unwritten.is_empty()
            && !self.compacting
    }
}

impl OpenWork {
    /// Called only with a complete replay. Pending requests still have
    /// live receivers, but a missing tap or ambiguous response has no
    /// one to notify the sender. Never retry an incomplete message.
    pub(super) fn settle_private_steers(&self, hub: &Hub, session: &Arc<Session>) -> bool {
        if self.receipts_unproven || self.private_steers.is_empty() {
            return false;
        }
        let mut attempted = false;
        let pending: std::collections::HashSet<_> =
            self.late_steers.values().map(|v| v.1.as_str()).collect();
        for (prompt, &(seq, _)) in &self.private_steers {
            if !pending.contains(prompt.as_str()) {
                hub.unconfirmed_steer(session, prompt, seq);
                attempted = true;
            }
        }
        attempted
    }
}

impl Hub {
    /// The remote floor's marks of an adopted host (`open_work`).
    pub(super) fn recover_floor(session: &Session, work: &OpenWork) {
        session.floor.harness_grant.store(work.harness_grant, Ordering::SeqCst);
        session.floor.unsandboxed.store(work.unsandboxed, Ordering::SeqCst);
        session
            .floor
            .mark_last_turn(work.last_control == Some(Control::Web), work.last_device.clone());
        session.floor.cloud_mobile_turn.store(work.cloud_mobile_turn, Ordering::SeqCst);
        if let Some((_, turn_id, ..)) = &work.turn
            && work.floor_cancelled.as_ref() == Some(turn_id)
        {
            *session.floor.floor_cancelled_turn.lock().unwrap_or_else(|e| e.into_inner()) =
                Some(turn_id.clone());
        }
    }
}

impl OpenWork {
    pub(super) fn restore_interrupt(&self, session: &Session, turn: &str) {
        if self.yielded || self.stopped {
            use super::super::stop_cause::{StopCause, note_installed};
            let cause = if self.stop_requested {
                StopCause::RestoredStop
            } else if self.yielded {
                StopCause::TextYield
            } else {
                StopCause::Requested
            };
            note_installed(session, turn, cause);
        }
    }
}

impl OpenWork {
    pub(super) fn note_stop(&mut self, e: &crate::store::EventRecord) {
        if !self.stops_turn(e) {
            return;
        }
        self.stop_requested = true;
        self.stopped = true;
        if e.kind == "stopping"
            && e.msg.get("promptScoped").and_then(Value::as_bool) == Some(true)
            && let Some((_, turn, prompt, ..)) = &self.turn
            && e.msg.get("promptId").and_then(Value::as_str) == Some(prompt.as_str())
        {
            self.main_delivered = false;
            self.fenced_before_send =
                e.msg.get("fencedBeforeSend").and_then(Value::as_bool) == Some(true);
            let main_only = e.msg.get("mainOnly").and_then(Value::as_bool) == Some(true);
            self.exact_stop = Some((turn.clone(), prompt.clone(), main_only));
        }
    }

    pub(super) fn note_main_delivery(&mut self, e: &crate::store::EventRecord) {
        if self.exact_stop_active()
            && let Some((t, p, true)) = &self.exact_stop
            && e.msg.get("turnId").and_then(Value::as_str) == Some(t.as_str())
            && e.msg.get("promptId").and_then(Value::as_str) == Some(p.as_str())
        {
            self.main_delivered = true;
        }
    }

    pub(super) fn stopped_before_send(&self) -> bool {
        self.exact_stop_active() && self.fenced_before_send
    }

    pub(super) fn exact_stop_active(&self) -> bool {
        matches!((&self.turn,&self.exact_stop), (Some((_,turn,prompt,..)),Some((t,p,_))) if turn==t && prompt==p)
    }

    pub(in crate::hub) fn resume_interrupt(
        &self,
        hub: &Arc<Hub>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        turn: &str,
    ) {
        self.restore_interrupt(session, turn);
        if self.stop_requested
            && let Some((owner, prompt, main_only)) = &self.exact_stop
            && owner == turn
            && session.turn().is_some_and(|t| t.turn_id == *owner && t.prompt_id == *prompt)
        {
            hub.resume_prompt_stop(session, child, turn, *main_only, self.main_delivered);
        }
    }
}

impl Hub {
    pub(super) fn settle_unwritten_stop(&self, session: &Session, work: &OpenWork) {
        let Some((seq, turn, prompt, ..)) = &work.turn else { return };
        self.append(
            session,
            "mux",
            "turn_end",
            json!({"stopReason":"cancelled","turnId":turn,"turnSeq":seq}),
        );
        self.append_stamped_turn_result(session,json!({"status":"cancelled","stopReason":"cancelled","stopCause":"requested","turnId":turn,"turnSeq":seq,"promptId":prompt,"trigger":work.turn_trigger}));
        self.save_meta(session);
    }

    pub(super) fn recover_unwritten_carry(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        work: &mut OpenWork,
    ) -> bool {
        // A carried turn the restart cut before its prompt went out (or before it started):
        // the agent runs it still, and it goes on (`carried_turn.rs`).
        if let Some((turn_seq, turn_id, prompt_id, prompt, client, control)) = work.turn.clone()
            && work.turn_carried
            && !work.exact_stop_active()
            && work.prompt_request.is_none()
        {
            let mut turn = match &work.turn_line {
                Some(line) => {
                    TurnInfo::prompted_as(&client, &prompt, &turn_id, &prompt_id, control, line)
                }
                None => TurnInfo::prompted(&client, &prompt, &turn_id, &prompt_id, control),
            };
            turn.trigger = work.turn_trigger;
            turn.turn_seq = turn_seq;
            turn.device = self.logged_phone(control, work.turn_device.as_deref(), work.turn_at);
            if work.turn_at > 0 {
                turn.started_at = work.turn_at;
            }
            // Its continuation, should an outage cut it, goes through the gate its start did.
            let continues = crate::hub::carried_turn::Continues {
                trust_gate: work.turn_trust_gate,
                trigger: work.turn_trigger,
                ..Default::default()
            };
            super::turn_answer::restore_steers(session, &turn_id, work, false);
            self.recover_carried(session, child, turn, None, continues, work);
        } else if work.turn.is_none()
            && let Some((from, record, at)) = &work.carry_next
            && let Some(next) = crate::hub::carried_turn::NextTurn::from_record(record, self, *at)
        {
            let crate::hub::carried_turn::NextTurn { carried, next, continues } = next;
            let begin = Some((from.clone(), carried));
            work.promote_steers(&next.turn_id);
            super::turn_answer::restore_steers(session, &next.turn_id, work, false);
            self.recover_carried(session, child, next, begin, continues, work);
        } else {
            return false;
        }
        true
    }
}
