//! Restore, resume and drain held messages in order after a pair pauses.
use super::*;

impl Hub {
    /// Delivers what the pairs `restore_agent_pairs` found mid-resume still hold (`queue.rs`
    /// `resume_queues`, after the daemon's startup).
    pub(in crate::hub) fn resume_agent_pair_drains(self: &Arc<Self>) {
        let keys = std::mem::take(&mut self.pairs_state().restored_drains);
        for key in keys {
            let hub = self.clone();
            self.scope.spawn_named("agent-pair-recover", async move {
                hub.wait_startup().await;
                hub.drain_pair(key).await;
            });
        }
    }

    /// After a restart, before the guard checks an agent's message: the sender's log too. A
    /// pause the restart keeps may be only there (what the pair held for the sender), and the
    /// receiver's log is read already (`turns/prompt_entry.rs` `prompt_with`, `log_load.rs`).
    /// Whether `pair_logs` will block to load or rehydrate the sender chat's log.
    pub(in crate::hub) fn pair_logs_needs_load(&self, provenance: Option<&Value>) -> bool {
        !self.logs_loaded()
            && self.agent_message_sender(provenance).is_some_and(|sender| {
                !self.session_log_loaded(&sender) || sender.read_meta(|m| m.cold.is_some())
            })
    }

    pub(in crate::hub) async fn pair_logs(self: &Arc<Self>, provenance: Option<&Value>) {
        if self.logs_loaded() {
            return;
        }
        if let Some(sender) = self.agent_message_sender(provenance) {
            self.session_log(&sender).await;
        }
    }

    /// After a restart, before a pair of `session` is resumed: its log and its peers' logs, so
    /// every pause it is in is restored with what both sides held (immediate once every log is
    /// read).
    pub(crate) async fn pair_peer_logs(self: &Arc<Self>, session: &Arc<Session>) {
        self.session_log(session).await;
        if self.logs_loaded() {
            return;
        }
        let peers: Vec<String> =
            self.pairs_state().peers.get(&session.id).into_iter().flatten().cloned().collect();
        for peer in peers {
            if let Ok(s) = self.resolve(&peer) {
                self.session_log(&s).await;
            }
        }
    }

    /// The person prompted `session`: every pair it is in starts over, and a paused one is
    /// resumed.
    pub fn agent_pair_person_prompt(self: &Arc<Self>, session: &Session) {
        self.agent_pair_resume_inner(&session.id, None, "person");
    }

    /// Every chat log is read: no pair needs a peer's log read first (`log_load.rs`).
    pub(in crate::hub) fn forget_pair_peers(&self) {
        self.pairs_state().peers.clear();
    }

    /// `_acpmux/agent_pair_resume {sessionId, peerSessionId?}`: resumes the paused pairs of
    /// `sessionId` (only the one with `peerSessionId` when given) and delivers what they held.
    pub fn agent_pair_resume(self: &Arc<Self>, session: &str, peer: Option<&str>) -> Value {
        let (resumed, delivered) = self.agent_pair_resume_inner(session, peer, "request");
        json!({"sessionId": session, "resumed": resumed, "delivered": delivered})
    }

    /// The refusal of a resume from a connection that is not the person.
    pub fn agent_pair_resume_refused() -> RpcError {
        RpcError::new(-32000, "only the person resumes a paused agent pair (`hub/person.rs`)")
            .with_data(json!({"reason": RESUME_REFUSED}))
    }

    /// Resumes and resets the pairs; how many were paused, and how many messages they held. A
    /// person's prompt (`by` = `person`) leaves paused the pairs a taken-over chat holds
    /// (`agent_hold.rs`): only Hand back or an explicit resume delivers those.
    pub(in crate::hub) fn agent_pair_resume_inner(
        self: &Arc<Self>,
        session: &str,
        peer: Option<&str>,
        by: &str,
    ) -> (usize, usize) {
        let mine = |(a, b): &PairKey| {
            let other = if a == session {
                b
            } else if b == session {
                a
            } else {
                return false;
            };
            peer.is_none_or(|p| p == other)
        };
        let kept: HashSet<PairKey> = if by == "person" {
            let keys: Vec<PairKey> =
                self.pairs_state().pairs.keys().filter(|k| mine(k)).cloned().collect();
            keys.into_iter().filter(|(a, b)| self.pair_taken_over(a, b)).collect()
        } else {
            HashSet::new()
        };
        let mut resumed: Vec<(PairKey, usize)> = Vec::new();
        {
            let mut state = self.pairs_state();
            // A pair not paused starts over; a paused one drains, then starts over.
            state.pairs.retain(|key, pair| !mine(key) || pair.paused.is_some());
            for (key, pair) in
                state.pairs.iter_mut().filter(|(key, _)| mine(key) && !kept.contains(*key))
            {
                if let Some(paused) = pair.paused.as_mut()
                    && !paused.draining
                {
                    paused.draining = true;
                    resumed.push((key.clone(), paused.held.len()));
                }
            }
        }
        let pairs = resumed.len();
        let mut delivered = 0;
        for ((a, b), held) in resumed {
            delivered += held;
            let note = |peer: &str| json!({"peer": peer, "by": by, "delivered": held});
            if let Ok(s) = self.resolve(&a) {
                self.append(&s, "mux", "agent_pair_resumed", note(&b));
            }
            if let Ok(s) = self.resolve(&b) {
                self.append(&s, "mux", "agent_pair_resumed", note(&a));
            }
            let hub = self.clone();
            self.scope.spawn_named("agent-pair-drain", async move { hub.drain_pair((a, b)).await });
        }
        (pairs, delivered)
    }

    /// Delivers what a resumed pair holds, oldest first; each stays held until its receiver
    /// accepts it (queued or started), however long that takes, and only then is the next sent.
    /// Messages held meanwhile follow. Once it is empty the pair starts over. A message that
    /// fails before acceptance stays held and pauses the pair again; one that fails
    /// [`RELEASE_TRIES`] times is dropped, in both logs.
    async fn drain_pair(self: Arc<Self>, key: PairKey) {
        // After a restart, both receivers' held messages, merged in the order they were held,
        // before the first is chosen: `log_load.rs` reads each log on its own.
        for id in [&key.0, &key.1] {
            if let Ok(s) = self.resolve(id) {
                self.session_log(&s).await;
            }
        }
        loop {
            let next = {
                let mut state = self.pairs_state();
                let next = state
                    .pairs
                    .get(&key)
                    .and_then(|p| p.paused.as_ref())
                    .and_then(|p| p.held.front().cloned());
                match &next {
                    Some(h) => {
                        state.releasing.insert(h.prompt_id.clone());
                    }
                    None => {
                        state.pairs.remove(&key);
                    }
                }
                next
            };
            let Some(h) = next else { return };
            let Ok(session) = self.resolve(&h.to) else {
                // Its receiver is gone: nothing can take it.
                self.pairs_state().releasing.remove(&h.prompt_id);
                self.settle_held(&key, &h.prompt_id);
                crate::attach::held_dropped(&h.to, &h.prompt_id);
                continue;
            };
            let (tx, mut rx) = mpsc::unbounded_channel::<Result<(), RpcError>>();
            let accepted = tx.clone();
            let took = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let took_it = took.clone();
            // A held prompt's durable provenance carries the original outbox
            // delivery id. Releasing it must reuse that id so the receiver's
            // and sender's message projections remain one delivery after a
            // pause, restart, and retry.
            let mut opts = PromptOptions {
                prompt_id: Some(h.prompt_id.clone()),
                on_accepted: Some(Box::new(move |_| {
                    took_it.store(true, Ordering::SeqCst);
                    let _ = accepted.send(Ok(()));
                })),
                // A message a restart rebuilt may have run before: the log answers it.
                resend: true,
                control: h.control,
                trust_gate: h.trust_gate,
                // The moment to steer has passed: a released message waits its turn, and
                // stops nothing (the turn running now may be the person's own prompt).
                steer_only: false,
                interrupt: false,
                provenance: Some(h.provenance.clone()),
                class: h.class,
                ..PromptOptions::default()
            };
            // Held provenance is durable state, so restore the original delivery id and (for a
            // peer-origin message) its sender identity before retrying the prompt.
            crate::hub::message_events::restore_message_options(&mut opts, Some(&h.provenance));
            let hub = self.clone();
            let (blocks, client, steer) = (h.blocks.clone(), h.client.clone(), false);
            let target = session.clone();
            let prompt_id = h.prompt_id.clone();
            self.scope.spawn_named("agent-pair-deliver", async move {
                let done = hub.prompt_with(&target, blocks, &client, steer, opts).await;
                let _ = tx.send(done.map(|_| ()));
                // Taken and answered: its files stay if it ran (`attach.rs`).
                if took.load(Ordering::SeqCst) {
                    crate::attach::held_released(&hub, &target.id, &prompt_id).await;
                }
            });
            // Both ends gone with no word (the delivery task died): not accepted.
            let outcome = rx
                .recv()
                .await
                .unwrap_or_else(|| Err(RpcError::internal("the release ended unanswered")));
            self.pairs_state().releasing.remove(&h.prompt_id);
            match outcome {
                Ok(()) => {
                    self.append(
                        &session,
                        "mux",
                        "agent_pair_released",
                        json!({"promptId": h.prompt_id, "peer": h.from}),
                    );
                    self.settle_held(&key, &h.prompt_id);
                }
                Err(e) if h.failures + 1 >= RELEASE_TRIES => {
                    tracing::warn!(session = %session.id, "held agent message dropped: {}", e.message);
                    let note = |peer: &str| json!({"promptId": h.prompt_id, "peer": peer, "error": e.message});
                    self.append(&session, "mux", "agent_pair_dropped", note(&h.from));
                    if let Ok(sender) = self.resolve(&h.from) {
                        self.append(&sender, "mux", "agent_pair_dropped", note(&h.to));
                    }
                    self.settle_held(&key, &h.prompt_id);
                    crate::attach::held_dropped(&h.to, &h.prompt_id);
                }
                Err(e) => {
                    tracing::warn!(session = %session.id, "held agent message not released: {}", e.message);
                    {
                        let mut state = self.pairs_state();
                        if let Some(paused) =
                            state.pairs.get_mut(&key).and_then(|p| p.paused.as_mut())
                        {
                            paused.draining = false;
                            if let Some(front) =
                                paused.held.iter_mut().find(|x| x.prompt_id == h.prompt_id)
                            {
                                front.failures += 1;
                            }
                        }
                    }
                    let note = |peer: &str, peer_name: &str| {
                        json!({"peer": peer, "peerName": peer_name, "reason": "release_failed",
                               "promptId": h.prompt_id, "error": e.message,
                               "resume": method::MUX_AGENT_PAIR_RESUME})
                    };
                    let sender = self.resolve(&h.from).ok();
                    let sender_name = sender
                        .as_ref()
                        .map(|s| s.read_meta(|m| m.name.clone()))
                        .unwrap_or_default();
                    self.append(&session, "mux", "agent_pair_paused", note(&h.from, &sender_name));
                    self.mark_unread(&session);
                    if let Some(sender) = sender {
                        let receiver_name = session.read_meta(|m| m.name.clone());
                        self.append(
                            &sender,
                            "mux",
                            "agent_pair_paused",
                            note(&h.to, &receiver_name),
                        );
                        self.mark_unread(&sender);
                    }
                    return;
                }
            }
        }
    }

    /// Whether either session of a pair holds the other's messages for the person.
    fn pair_taken_over(&self, a: &str, b: &str) -> bool {
        let (Ok(a), Ok(b)) = (self.resolve(a), self.resolve(b)) else { return false };
        Self::held_for_person(&a, &b) || Self::held_for_person(&b, &a)
    }

    /// Takes a released (or dropped) message off its pair's held queue.
    fn settle_held(&self, key: &PairKey, prompt_id: &str) {
        let mut state = self.pairs_state();
        if let Some(paused) = state.pairs.get_mut(key).and_then(|p| p.paused.as_mut()) {
            paused.settle(prompt_id);
        }
    }
}
