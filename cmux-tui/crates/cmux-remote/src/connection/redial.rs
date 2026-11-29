//! Redial: take the reconnect owner, dial fresh routes (racing alternates and standbys) and
//! commit the winner as the session's new link. Split from `connection.rs`.

use super::*;

impl ClientConnection {
    /// Acquire the single reconnect owner while remaining interruptible by
    /// shutdown. A Tokio mutex queues waiters, so subscribing before the lock
    /// avoids making a waiter sit behind cleanup after close has started.
    pub(super) async fn lock_reconnecting(
        &self,
        close_state: &mut watch::Receiver<CloseState>,
    ) -> Result<tokio::sync::OwnedMutexGuard<()>, ConnectionError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(ConnectionError::Closed);
        }
        let lock = self.reconnecting.clone().lock_owned();
        tokio::pin!(lock);
        tokio::select! {
            biased;
            _ = close_state.changed() => Err(ConnectionError::Closed),
            guard = &mut lock => {
                if self.closed.load(Ordering::Acquire) {
                    drop(guard);
                    Err(ConnectionError::Closed)
                } else {
                    Ok(guard)
                }
            }
        }
    }

    /// Replace a failed provider group while preserving reliable application
    /// sequence numbers and replaying only frames the daemon did not ack.
    pub async fn reconnect(&self, group: Arc<dyn LinkGroup>) -> Result<(), ConnectionError> {
        let mut close_state = self.close_state.subscribe();
        let _reconnecting = self.lock_reconnecting(&mut close_state).await?;
        if self.session_unavailable() {
            return Err(ConnectionError::SessionUnavailable);
        }
        let previous_state = self.diagnostics_state();
        self.set_diagnostics_state(ConnectionState::Reconnecting);
        let result = tokio::select! {
            biased;
            _ = close_state.changed() => Err(ConnectionError::Closed),
            result = self.reconnect_once(group) => result,
        };
        let gone = matches!(result, Err(ConnectionError::SessionUnavailable));
        if gone {
            self.session_unavailable.store(true, Ordering::Release);
            self.retire_gone_session().await;
        }
        // Explicit route replacement preserves the previously published
        // carrier when setup or replay of the candidate fails, unless the
        // daemon said the session itself is gone.
        if !self.closed.load(Ordering::Acquire) {
            self.set_diagnostics_state(if result.is_ok() {
                ConnectionState::Connected
            } else if gone {
                ConnectionState::Disconnected
            } else {
                previous_state
            });
        }
        result
    }

    pub(super) async fn reconnect_once(
        &self,
        group: Arc<dyn LinkGroup>,
    ) -> Result<(), ConnectionError> {
        let round = self.begin_redial().await?;
        let established = self.establish_redial(&round, group.clone(), true).await?;
        self.commit_redial(&round, group, established).await
    }

    /// Starts one redial round: burns its generation and fixes what every handshake of the
    /// round carries. A round may dial several routes at once ([`Self::race_redial`]); they
    /// share the generation, so the daemon keeps exactly one of them (it registers one link
    /// group per session and generation, and closes a second).
    pub(super) async fn begin_redial(&self) -> Result<RedialRound, ConnectionError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(ConnectionError::Closed);
        }
        let current = self.session.read().await.clone();
        // Allocate, rather than derive, the generation. A timed-out or
        // cancelled attempt may already have committed remotely. Burning its
        // number lets the next attempt move both peers forward instead of
        // retrying a generation the daemon now considers stale.
        let generation = self
            .next_generation
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |generation| {
                generation.checked_add(1)
            })
            .map_err(|_| ConnectionError::GenerationExhausted)?;
        let mut config = self.config.clone();
        config.expected_daemon = Some(self.daemon_public_key);
        config.auth = match config.auth {
            ClientAuthMode::Invitation { .. } => ClientAuthMode::Enrolled,
            other => other,
        };
        let takes_ik = self.daemon_takes_ik.load(Ordering::Acquire);
        let early_facts = LinkFacts {
            invitation: false,
            pinned_peer: true,
            peer_takes_ik: takes_ik,
            // A resume re-admits the same key with no grant (`crypto::complete_handshake`).
            carries_bearer_secret: false,
        };
        let early = if cmux_braid_session::may_send_early(
            early_facts,
            generation,
            self.daemon_takes_early_data.load(Ordering::Acquire),
        ) {
            current.early_replay(generation, cmux_braid_session::EARLY_DATA_MAX_BYTES)
        } else {
            Vec::new()
        };
        Ok(RedialRound { current, generation, config, takes_ik, early })
    }

    /// One route's handshake in a redial round: transport, Noise and link-ready on every lane.
    /// Changes nothing the session reads, so a racer that loses is dropped with no trace here.
    /// Only the `lead` racer carries the round's early data: a racer started behind it replays
    /// after the commit, as a redial without early data does.
    pub(super) async fn establish_redial(
        &self,
        round: &RedialRound,
        group: Arc<dyn LinkGroup>,
        lead: bool,
    ) -> Result<Established, ConnectionError> {
        let early = if lead { round.early.clone() } else { Vec::new() };
        let established = establish_physical_links(
            group,
            &round.config,
            round.generation,
            round.current.resume_cursors(),
            round.takes_ik,
            early,
        )
        .await;
        match established {
            Ok(established) => Ok(established),
            Err(error) => {
                // A carrier that would not open says nothing about the daemon; anything past
                // it might be a daemon that no longer takes IK.
                if !matches!(error, ConnectionError::Provider(_)) {
                    self.daemon_takes_ik.store(false, Ordering::Release);
                    self.daemon_takes_early_data.store(false, Ordering::Release);
                }
                Err(error)
            }
        }
    }

    /// Publishes the handshake that won a redial round as the session's new generation.
    pub(super) async fn commit_redial(
        &self,
        round: &RedialRound,
        group: Arc<dyn LinkGroup>,
        established: Established,
    ) -> Result<(), ConnectionError> {
        let current = round.current.clone();
        let generation = round.generation;
        let Established {
            link,
            daemon_key,
            daemon_resume,
            daemon_takes_ik,
            daemon_takes_early_data,
        } = established;
        self.daemon_takes_ik.store(daemon_takes_ik, Ordering::Release);
        self.daemon_takes_early_data.store(daemon_takes_early_data, Ordering::Release);
        if self.closed.load(Ordering::Acquire) {
            return Err(ConnectionError::Closed);
        }
        if daemon_key != self.daemon_public_key {
            return Err(ConnectionError::Crypto(CryptoError::DaemonKeyMismatch {
                expected: crate::crypto::public_key_fingerprint(&self.daemon_public_key),
                actual: crate::crypto::public_key_fingerprint(&daemon_key),
            }));
        }
        let lane_bindings = lane_bindings(self.config.lane_policy, group.capabilities());
        let physical_link_count = lane_bindings.len();
        let transport = group.transport_snapshot().await;
        // Keep the connection publication locks while preparing the candidate,
        // but do not mutate shared reliability state until shutdown owns the
        // publication gate below. A dropped preparation therefore leaves the
        // old session fully usable.
        let mut active_group = self.group.write().await;
        let mut active_session = self.session.write().await;
        if self.closed.load(Ordering::Acquire) {
            return Err(ConnectionError::Closed);
        }
        if active_session.generation() != current.generation() {
            return Err(ConnectionError::GenerationChanged {
                expected: current.generation(),
                actual: active_session.generation(),
            });
        }
        let prepared =
            current.prepare_reconnect_to(Arc::new(link), &daemon_resume, generation).await?;
        // The transaction has not changed shared reliability state yet. Once
        // this gate is acquired, `commit` and all wrapper publication below
        // contain no await points, so close cannot observe a half-published
        // generation and cancellation cannot strand one.
        let shutdown_gate = self.shutdown_gate.lock().await;
        if self.closed.load(Ordering::Acquire) {
            return Err(ConnectionError::Closed);
        }
        let next = prepared.commit()?;
        let generation = next.generation();
        let previous = std::mem::replace(&mut *active_group, group.clone());
        *active_session = next;
        self.mark_received();
        self.generation.send_replace(generation);
        {
            let mut diagnostics =
                self.diagnostics.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            diagnostics.generation = generation;
            diagnostics.lane_bindings = lane_bindings;
            diagnostics.physical_link_count = physical_link_count;
            diagnostics.transport = transport;
            // Generation, topology, and Connected form one committed
            // diagnostic snapshot. The best-effort retirement of the old
            // carrier below is cancellation-sensitive, so an aborted caller
            // must not leave a fully published replacement labeled as
            // Reconnecting forever.
            if !self.closed.load(Ordering::Acquire) {
                diagnostics.state = ConnectionState::Connected;
                self.state.send_replace(ConnectionState::Connected);
            }
        }
        drop(shutdown_gate);
        drop(active_session);
        drop(active_group);
        // Publishing the replacement first lets blocked readers recover onto
        // it when closing the prior carrier wakes them. The provider group may
        // be reused across generations, so close the old session link even
        // when the group identity did not change. Keep this bounded retirement
        // in an owned task. If the caller is cancelled after publication, the
        // dropped JoinHandle detaches a task that still owns both old carriers
        // and closes them instead of leaking the displaced group.
        let close_previous_group = !Arc::ptr_eq(&previous, &group);
        let retirement = tokio::spawn(async move {
            let _ = tokio::time::timeout(TERMINAL_SHUTDOWN_TIMEOUT, async {
                if close_previous_group {
                    let _ = tokio::join!(current.close(), previous.close());
                } else {
                    let _ = current.close().await;
                }
            })
            .await;
        });
        let _ = retirement.await;
        Ok(())
    }

    /// One racer of a redial round: its group, how long its handshake took, and how it ended.
    /// `bound` ends a racer early (a warm standby found dead must cost little).
    pub(super) async fn redial_racer(
        &self,
        round: &RedialRound,
        group: Arc<dyn LinkGroup>,
        lead: bool,
        bound: Option<Duration>,
    ) -> (Arc<dyn LinkGroup>, Duration, Result<Established, ConnectionError>) {
        let began = tokio::time::Instant::now();
        let handshake = self.establish_redial(round, group.clone(), lead);
        let result = match bound {
            Some(bound) => tokio::time::timeout(bound, handshake)
                .await
                .unwrap_or(Err(ConnectionError::ReconnectAttemptTimedOut { timeout: bound })),
            None => handshake.await,
        };
        (group, began.elapsed(), result)
    }

    /// One redial round, raced (RFD 0164 Braid, slice B1: "first authenticated reply wins").
    /// The `lead` group dials at once. While no route has connected, the source's next route
    /// starts `stagger` after the one before it, or at once when one fails, at most
    /// [`REDIAL_RACERS`] in flight and never more than the source has routes
    /// ([`ReconnectGroupSource::alternates`]). The first whose handshake finishes (transport, Noise,
    /// link-ready on every lane) is committed; the rest are dropped, which closes them.
    ///
    /// Before this a redial dialed one route for the whole attempt timeout (15 s by default)
    /// and asked for another only after it failed, so a route that accepts a connection and
    /// never answers (a captive portal, a black hole, UDP blocked under QUIC) cost the link
    /// that long per dead route.
    ///
    /// Why two handshakes of one session are safe: every racer carries the round's generation
    /// and its own connection attempt id, and the daemon registers one link group per session
    /// and generation, so it keeps exactly one. A racer that loses has changed nothing here
    /// ([`Self::establish_redial`]). The daemon answers link-ready on a group's last link just
    /// before it registers the group, so two racers finishing within a round trip of each other
    /// can both look connected; if the one committed here is the one the daemon closed, its
    /// link fails at once and the next round redials, as after any lost link.
    ///
    /// Waves. A route that says nothing leaves its dial waiting on its transport's backoff: a
    /// TCP SYN is sent again after 1, 2, 4 and 8 s, a QUIC Initial likewise, so a network that
    /// comes back with no change event (a tunnel, a lift, 8 s of loss) carried the link 2.7 to
    /// 3.8 s later on the routes bench. So while the round has no winner, every
    /// [`REDIAL_WAVE`] the source runs one more pass, and the route it opens races the ones
    /// still hanging: a fresh dial, the same route included. A network change starts a wave at
    /// once and no longer ends the round (the round's dials on the network that stayed were
    /// dropped with it). At most [`REDIAL_WAVE_PASSES`] passes and [`REDIAL_WAVE_RACERS`]
    /// handshakes are in flight; the oldest makes room. `CMUX_REMOTE_REDIAL_WAVE_MS=0` turns
    /// waves off.
    ///
    /// `stagger: None` dials the lead alone (no source, or `CMUX_REMOTE_REDIAL_RACE=0`).
    /// `resolved` gets the last route the source handed over, for the caller's next round.
    pub(super) async fn race_redial<'a>(
        &'a self,
        lead: Arc<dyn LinkGroup>,
        lead_bound: Option<Duration>,
        stagger: Option<Duration>,
        resolved: &StdMutex<Option<Arc<dyn LinkGroup>>>,
    ) -> Result<(), ConnectionError> {
        let round = self.begin_redial().await?;
        let source = self.reconnect_groups.as_deref().filter(|_| stagger.is_some());
        let wave = source.and(redial_wave());
        let stagger = stagger.unwrap_or_default();
        let resolution_bound = self.config.reconnect.attempt_timeout;
        let racers = REDIAL_RACERS.min(self.redial_alternates().saturating_add(1));
        let mut network = self.network.subscribe();
        network.borrow_and_update();
        // One racer: abortable, so a wave can take the oldest one's place.
        let racer = |group: Arc<dyn LinkGroup>, lead: bool, bound: Option<Duration>| {
            let (handle, registration) = AbortHandle::new_pair();
            (handle, Abortable::new(self.redial_racer(&round, group, lead, bound), registration))
        };
        // One pass of the source: the stagger chain's (`wave: false`) or a wave's.
        let pass = |source: &'a dyn ReconnectGroupSource, wave: bool| {
            let (handle, registration) = AbortHandle::new_pair();
            let pass =
                async move { (wave, resolve_reconnect_group(source, resolution_bound).await) };
            (handle, Abortable::new(Box::pin(pass), registration))
        };
        // Every group this round dialed (the winner's losers are closed), and the ones whose
        // handshake is still in flight, oldest first.
        let mut racing = vec![lead.clone()];
        let mut flying = std::collections::VecDeque::new();
        let mut handshakes = FuturesUnordered::new();
        let (handle, first) = racer(lead.clone(), true, lead_bound);
        flying.push_back((lead, handle));
        handshakes.push(first);
        let mut passes = FuturesUnordered::new();
        let mut wave_passes = std::collections::VecDeque::new();
        let mut chain_pending = false;
        let mut sourced_out = source.is_none();
        let mut next_at = Some(tokio::time::Instant::now() + stagger);
        let mut wave_at = wave.map(|wave| tokio::time::Instant::now() + wave);
        let mut last_error = None;
        loop {
            let may_start = !sourced_out && !chain_pending && racing.len() < racers;
            if flying.is_empty() && !chain_pending {
                if !may_start {
                    // Every route answered with a failure: the caller's backoff decides when
                    // to try again. Waves are for routes that say nothing.
                    return Err(last_error.unwrap_or(ConnectionError::ReconnectAttemptTimedOut {
                        timeout: resolution_bound,
                    }));
                }
                // Every racer failed: the next route starts now, not at its stagger.
                next_at = Some(tokio::time::Instant::now());
            }
            tokio::select! {
                biased;
                Some(ended) = handshakes.next(), if !handshakes.is_empty() => {
                    // An aborted racer: a wave took its place.
                    let Ok((group, took, result)) = ended else { continue };
                    flying.retain(|(racer, _)| !Arc::ptr_eq(racer, &group));
                    match result {
                        Ok(established) => {
                            // Closed now, not when its last handle drops: until then a
                            // loser's transport may keep a dead path selected for the peer.
                            for loser in racing.iter().filter(|racer| !Arc::ptr_eq(racer, &group)) {
                                loser.abandon();
                            }
                            *self
                                .last_handshake
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(took);
                            return self.commit_redial(&round, group, established).await;
                        }
                        // A failure no other route cures (the session is gone, the daemon's
                        // key changed) ends the round, as it ended the single redial.
                        Err(error) if !retryable_connection_error(&error) => return Err(error),
                        Err(error) => {
                            last_error = Some(error);
                            // A failed route frees its place: the next one starts at once.
                            next_at = Some(tokio::time::Instant::now());
                        }
                    }
                }
                Some(ended) = passes.next(), if !passes.is_empty() => {
                    match ended {
                        // The oldest wave pass, dropped for a newer one.
                        Err(_) => {}
                        Ok((false, found)) => {
                            chain_pending = false;
                            match found {
                                Some(group)
                                    if !racing.iter().any(|racer| same_route(racer, &group)) =>
                                {
                                    *resolved
                                        .lock()
                                        .unwrap_or_else(std::sync::PoisonError::into_inner) =
                                        Some(group.clone());
                                    racing.push(group.clone());
                                    let (handle, next) = racer(group.clone(), false, None);
                                    flying.push_back((group, handle));
                                    handshakes.push(next);
                                    next_at = Some(tokio::time::Instant::now() + stagger);
                                }
                                // The source has no other route (it handed back one already
                                // racing), or found none in time.
                                _ => sourced_out = true,
                            }
                        }
                        // A wave's pass opened a route just now, so the network carries it
                        // now: it races whatever is still hanging, the same route too (a dial
                        // from before a drop waits out its transport's backoff). The same
                        // group handed back is no fresh dial.
                        Ok((true, Some(group)))
                            if !flying.iter().any(|(racer, _)| Arc::ptr_eq(racer, &group)) =>
                        {
                            if flying.len() >= REDIAL_WAVE_RACERS
                                && let Some((oldest, handle)) = flying.pop_front()
                            {
                                handle.abort();
                                oldest.abandon();
                            }
                            *resolved.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                                Some(group.clone());
                            racing.push(group.clone());
                            let (handle, next) = racer(group.clone(), false, None);
                            flying.push_back((group, handle));
                            handshakes.push(next);
                        }
                        Ok((true, _)) => {}
                    }
                }
                // A network change is a wave now, not the end of the round: what is in flight
                // on the network that stayed keeps going, and a fresh pass dials on the new one.
                Ok(()) = network.changed(), if wave.is_some() => {
                    wave_at = Some(tokio::time::Instant::now());
                }
                () = sleep_until_or_never(next_at), if may_start => {
                    if let Some(source) = source {
                        let (_, next) = pass(source, false);
                        passes.push(next);
                        chain_pending = true;
                    }
                }
                () = sleep_until_or_never(wave_at), if wave.is_some() => {
                    if let (Some(source), Some(wave)) = (source, wave) {
                        if wave_passes.len() >= REDIAL_WAVE_PASSES
                            && let Some(oldest) = wave_passes.pop_front()
                        {
                            AbortHandle::abort(&oldest);
                        }
                        let (handle, next) = pass(source, true);
                        wave_passes.push_back(handle);
                        passes.push(next);
                        wave_at = Some(tokio::time::Instant::now() + wave);
                    }
                }
            }
        }
    }

    /// When a redial's second route starts beside its first: a warm standby's own stagger, else
    /// Braid's one stagger rule on the last winning handshake (RFD 0164 A2,
    /// `cmux_braid_path::stagger_for`, the same as the first connect's race). `None`: the redial is not raced (its source has no other
    /// route to hand over, or `CMUX_REMOTE_REDIAL_RACE=0`).
    pub(super) fn redial_stagger(&self, standby: Option<Duration>) -> Option<Duration> {
        if self.redial_alternates() == 0 || !redial_race_enabled() {
            return None;
        }
        if standby.is_some() {
            return standby;
        }
        let last = *self.last_handshake.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        Some(cmux_braid_path::stagger_for(last))
    }

    /// The routes a redial may race behind its first ([`ReconnectGroupSource::alternates`]).
    pub(super) fn redial_alternates(&self) -> usize {
        self.reconnect_groups.as_ref().and_then(|source| source.alternates()).unwrap_or(0)
    }
}
