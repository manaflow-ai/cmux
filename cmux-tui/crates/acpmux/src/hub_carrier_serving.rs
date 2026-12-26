//! Serving this machine's slot: registering on a relay and keeping the registration.

use super::*;

impl HubCarrier {
    /// Register this machine's slot and bridge every admitted circuit to `websocket`, the
    /// daemon's loopback WebSocket listener. Registration retries on its own while the platform
    /// or the relay is down; dropping the returned handle unregisters.
    pub fn serve(self: &Arc<Self>, websocket: SocketAddr) -> HubServe {
        let me = self.clone();
        let task = tokio::spawn(async move { me.serve_until_dropped(websocket).await });
        HubServe { task, lease: None, direct: None, iroh: None }
    }

    /// Serves under the current key; a [`Self::rekey`] ends that registration and starts the
    /// next under the new key. Anything else that ends it (a key replaced outside a rekey, a
    /// relay the ticket names wrongly) ends the carrier.
    pub(super) async fn serve_until_dropped(self: Arc<Self>, websocket: SocketAddr) {
        loop {
            let generation = self.generation.load(Ordering::SeqCst);
            self.clone().serve_once(websocket, generation).await;
            if self.generation.load(Ordering::SeqCst) == generation {
                return;
            }
            tracing::info!("hub carrier: the node key was rotated; registering again");
        }
    }

    pub(super) async fn serve_once(self: Arc<Self>, websocket: SocketAddr, generation: u64) {
        let allowed = self.allowed.clone();
        *allowed.write().unwrap_or_else(|e| e.into_inner()) = peers::Allowed::default();
        let mut wait = Duration::from_secs(1);
        let mut attempts: u64 = 0;
        let mut last_said: Option<tokio::time::Instant> = None;
        // Said before the first ask: one ask may take up to the hub client's call bound
        // (`mesh_http.rs` `CALL_WAIT`, 30 s), and a start's log must show the carrier is asking.
        tracing::info!("hub carrier: asking {} for a register ticket", self.tickets.shown());
        // The first answer names the relay and the slot; each later authentication asks again,
        // which also refreshes the keys let in (a revoked machine is out by the next one).
        let (answer, asked) = loop {
            crate::pause_quiet::awake().await;
            if !self.key_current() {
                tracing::warn!(
                    "hub carrier off: the node key is no longer this machine's; not registering"
                );
                return;
            }
            attempts += 1;
            let asked = Instant::now();
            let got = tokio::select! {
                res = self.tickets.register() => res,
                () = crate::pause_quiet::entered() => continue,
            };
            match got {
                Ok(answer) => break (answer, asked),
                Err(e) => {
                    self.set_serve_reason(Some(OfflineReason::CredentialUnavailable));
                    // The first refusal is the start's answer, a warn. The later ones say at info
                    // where the asking stands, at most once per `REFUSAL_SAID_EVERY`.
                    let now = tokio::time::Instant::now();
                    if attempts == 1 {
                        tracing::warn!(
                            "hub carrier: no register ticket yet, retrying in {}s: {e}",
                            wait.as_secs()
                        );
                        last_said = Some(now);
                    } else if last_said
                        .is_none_or(|said| now.duration_since(said) >= REFUSAL_SAID_EVERY)
                    {
                        tracing::info!(
                            "hub carrier: still no register ticket after {attempts} attempts, next try in {}s: {e}",
                            wait.as_secs()
                        );
                        last_said = Some(now);
                    } else {
                        tracing::debug!("hub carrier: no register ticket yet: {e}");
                    }
                    tokio::select! {
                        () = tokio::time::sleep(wait) => {}
                        () = crate::pause_quiet::entered() => continue,
                    }
                    wait = (wait * 2).min(REGISTER_WAIT_MAX);
                }
            }
        };
        if attempts > 1 {
            tracing::info!("hub carrier: a register ticket came after {attempts} attempts");
        }
        // Re-homing (`hub_carrier_rehome.rs`): the platform's first relay, then, each time a
        // registration stays down past `rehome_after`, the next one it names.
        let relays = rehome::candidates(&answer);
        let Some(mut home) = relays.first().cloned() else {
            tracing::warn!("hub carrier off: the hub named no relay");
            return;
        };
        set_allowed(&allowed, &answer, asked);
        set_peer_services(&self.peer_services, &answer);
        self.set_punch_pop_stun(&answer.stun);
        // Registered: from here the peers' Connect tickets are kept ready (cut 5), once per carrier.
        if !self.preminting.swap(true, Ordering::SeqCst) {
            tickets::scope().spawn_named(
                "hub carrier ticket pre-mint",
                self.ticket_cache.clone().premint_until(Arc::downgrade(&self.alive)),
            );
        }
        crate::pause_quiet::awake().await;
        // Beside it, the nearest placed relay, held as long as this registration lives
        // (`hub_carrier_placed.rs`); none placed, none measured reachable: nothing more.
        // One placed but none reachable yet: the hold measures again until one is.
        self.nearest.nearest(&answer.placed).await;
        let _placed = (!answer.placed.is_empty()).then(|| {
            self.clone().hold_placed(websocket, self.nearest.ranked(&answer.placed), answer.clone())
        });
        let mut first = Some(Zeroizing::new(answer.ticket.clone()));
        let mut full = rehome::Full::default();
        loop {
            let served = self
                .clone()
                .serve_on(websocket, generation, &home, &answer.slot, first.take(), relays.len())
                .await;
            *self.serving_on.write().unwrap_or_else(|e| e.into_inner()) = None;
            if served == Served::Stop {
                return;
            }
            let Some(next) = rehome::next_home(&relays, &home) else { return };
            if let Served::Full(retry_after) = served {
                tracing::warn!("hub carrier: the relay is full; registering on the next one now");
                full.mark(&home, retry_after);
                full.wait_for(&next).await;
            } else {
                tracing::warn!(
                    "hub carrier: the relay stayed down over {}s; registering on the next one",
                    self.timings.rehome_after.as_secs_f32()
                );
            }
            self.stats.rehomes.fetch_add(1, Ordering::Relaxed);
            home = next;
        }
    }

    /// One registration of this machine's slot on `relay`, until the carrier stops
    /// ([`Served::Stop`]) or, when the platform names `relays` > 1, the registration stays down
    /// past `rehome_after` ([`Served::Rehome`]). `first` is the Register ticket in hand.
    pub(super) async fn serve_on(
        self: Arc<Self>,
        websocket: SocketAddr,
        generation: u64,
        relay: &str,
        slot: &str,
        first: Option<Zeroizing<String>>,
        relays: usize,
    ) -> Served {
        let allowed = self.allowed.clone();
        let endpoint = match relay_url(relay) {
            Ok(endpoint) => endpoint,
            Err(e) => {
                tracing::warn!("hub carrier off: {e}");
                return Served::Stop;
            }
        };
        let first = Arc::new(Mutex::new(first));
        let incoming = Arc::new(Incoming { carrier: self.clone(), websocket });
        // Direct circuits are admitted as this registration's relay circuits are.
        self.direct.set_incoming(&incoming);
        'serve: loop {
            if crate::pause_quiet::quiet() {
                tokio::select! {
                    () = crate::pause_quiet::awake() => {}
                    () = self.rekeyed.notified() => {}
                }
                if self.generation.load(Ordering::SeqCst) != generation {
                    return Served::Stop;
                }
                if !self.key_current() {
                    tracing::warn!("hub carrier: the node key was replaced; unregistering");
                    return Served::Stop;
                }
                continue;
            }
            let credentials = {
                let first = first.clone();
                let tickets = self.tickets.clone();
                let allowed = allowed.clone();
                let services = self.peer_services.clone();
                RelayCredentialSource::callback(move || {
                    let first = first.lock().unwrap_or_else(|e| e.into_inner()).take();
                    let tickets = tickets.clone();
                    let allowed = allowed.clone();
                    let services = services.clone();
                    async move {
                        if let Some(ticket) = first {
                            return Ok(ticket.to_string());
                        }
                        let asked = Instant::now();
                        let answer = tickets
                            .register()
                            .await
                            .inspect_err(|e| log_ticket_renewal_failure("Register", e))?;
                        set_allowed(&allowed, &answer, asked);
                        set_peer_services(&services, &answer);
                        Ok::<_, String>(answer.ticket)
                    }
                })
            };
            let registration = spawn_relay_daemon_registration(
                incoming.clone(),
                RelayDaemonConfig {
                    endpoint: endpoint.clone(),
                    slot: slot.to_owned(),
                    ticket: String::new(),
                    maximum_frame_bytes: MAX_FRAME_BYTES,
                    control_timeout: self.timings.control,
                },
                credentials,
                "acpmux hub carrier",
            );
            let registration: RelayDaemonRegistration = match registration {
                Ok(registration) => registration,
                Err(e) => {
                    tracing::warn!("hub carrier off: {e}");
                    return Served::Stop;
                }
            };
            tracing::info!(
                "hub carrier: serving on the relay as {}",
                self.identity().fingerprint()
            );
            // Held until this task is aborted ([`HubServe`]'s drop), the machine pauses
            // (`pause_quiet.rs`), or the key is replaced, which closes the relay sockets cleanly.
            let mut state = registration.state();
            let mut every = key_check_interval(self.key_check.is_some(), self.timings.key_check);
            // False once the registration's task ended (only at shutdown, which the drop does).
            let mut reporting = true;
            // Since when the relay has not held the registration (a refusal, no answer, or the first
            // attempt still running); a missing ticket is the platform's, never the relay's.
            let mut down_since = Some(tokio::time::Instant::now());
            loop {
                let now = state.borrow_and_update().clone();
                self.set_serve_reason(now.reason().map(|_| OfflineReason::CredentialUnavailable));
                match now {
                    RegistrationState::Registered => {
                        down_since = None;
                        *self.serving_on.write().unwrap_or_else(|e| e.into_inner()) =
                            Some(relay.to_owned());
                    }
                    RegistrationState::CredentialUnavailable { .. } => down_since = None,
                    // Busy (503, 429) is full, not down: with another relay to go to, go there now.
                    RegistrationState::RelayBusy { retry_after, .. } if relays > 1 => {
                        *self.serving_on.write().unwrap_or_else(|e| e.into_inner()) = None;
                        return Served::Full(retry_after);
                    }
                    RegistrationState::Registering
                    | RegistrationState::RelayUnavailable { .. }
                    | RegistrationState::RelayBusy { .. } => {
                        *self.serving_on.write().unwrap_or_else(|e| e.into_inner()) = None;
                        down_since.get_or_insert_with(tokio::time::Instant::now);
                    }
                }
                // Handing over (`hub_carrier_handover.rs`): the relay dropped this registration, as it
                // does when the next daemon's registers the slot. Registering again would take the
                // slot back from it, so this carrier stops here.
                if self.handover.on() && !matches!(now, RegistrationState::Registered) {
                    tracing::info!("hub carrier: the next daemon's registration replaced this one");
                    self.handover.end();
                    return Served::Stop;
                }
                let rehome_at = down_since
                    .filter(|_| relays > 1)
                    .map(|since| since + self.timings.rehome_after);
                tokio::select! {
                    () = crate::pause_quiet::entered() => {
                        *self.serving_on.write().unwrap_or_else(|e| e.into_inner()) = None;
                        tracing::info!("hub carrier: closing relay registration while machine pauses");
                        let _ = tokio::time::timeout(
                            // timeout: best-effort close of a registration the pause already abandons; it re-registers on wake, so a slow close is cut at 300 ms
                            Duration::from_millis(300),
                            registration.shutdown(),
                        )
                        .await;
                        continue 'serve;
                    }
                    () = sleep_until_some(rehome_at), if rehome_at.is_some() => return Served::Rehome,
                    () = tick_interval_some(every.as_mut()), if every.is_some() => {}
                    () = self.rekeyed.notified() => {}
                    changed = state.changed(), if reporting => {
                        reporting = changed.is_ok();
                        continue;
                    }
                }
                if self.generation.load(Ordering::SeqCst) != generation {
                    return Served::Stop;
                }
                if !self.key_current() {
                    tracing::warn!("hub carrier: the node key was replaced; unregistering");
                    return Served::Stop;
                }
            }
        }
    }

    /// This machine's slot registered on the placed relay `relay` too, with that relay's own
    /// tickets; dropping it unregisters. The platform relay's registration ([`Self::serve_on`])
    /// stays the one that re-homes and reports; this one only adds the nearer path.
    pub(super) fn register_placed(
        self: Arc<Self>,
        websocket: SocketAddr,
        relay: &str,
        answer: &CarrierAnswer,
    ) -> Option<RelayDaemonRegistration> {
        let endpoint = match relay_url(relay) {
            Ok(endpoint) => endpoint,
            Err(e) => {
                tracing::warn!("hub carrier: not registering on the placed relay: {e}");
                return None;
            }
        };
        let allowed = self.allowed.clone();
        let first = Arc::new(Mutex::new(Some(Zeroizing::new(placed::ticket_on(answer, relay)))));
        let credentials = {
            let tickets = self.tickets.clone();
            let allowed = allowed.clone();
            let on = relay.to_owned();
            RelayCredentialSource::callback(move || {
                let first = first.lock().unwrap_or_else(|e| e.into_inner()).take();
                let tickets = tickets.clone();
                let allowed = allowed.clone();
                let on = on.clone();
                async move {
                    if let Some(ticket) = first {
                        return Ok(ticket.to_string());
                    }
                    let asked = Instant::now();
                    let answer = tickets.register().await?;
                    set_allowed(&allowed, &answer, asked);
                    // A platform that stopped placing this relay gives no ticket for it.
                    answer
                        .placed
                        .iter()
                        .find(|p| p.relay == on)
                        .map(|p| p.ticket.clone())
                        .ok_or_else(|| "the platform no longer places this relay".to_owned())
                }
            })
        };
        let incoming = Arc::new(Incoming { carrier: self.clone(), websocket });
        match spawn_relay_daemon_registration(
            incoming,
            RelayDaemonConfig {
                endpoint,
                slot: answer.slot.clone(),
                ticket: String::new(),
                maximum_frame_bytes: MAX_FRAME_BYTES,
                control_timeout: self.timings.control,
            },
            credentials,
            "acpmux hub carrier (placed relay)",
        ) {
            Ok(registration) => {
                tracing::info!(
                    "hub carrier: serving on the nearest placed relay too ({})",
                    cmux_remote::provider::sanitized_route_text(relay)
                );
                Some(registration)
            }
            Err(e) => {
                tracing::warn!("hub carrier: not registering on the placed relay: {e}");
                None
            }
        }
    }

    /// The relay this machine's own slot is registered on now, if it is.
    pub fn serving_relay(&self) -> Option<String> {
        self.serving_on.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// The relay that last carried a circuit to `daemon`.
    pub fn relay_of(&self, daemon: &str) -> Option<String> {
        self.homes.of(daemon)
    }
}

/// Only arm the periodic `key_check` timer when a key check is actually configured; otherwise
/// `serve_on` wakes only on registration state changes, rekey signals, pause, or rehome timers.
fn key_check_interval(has_key_check: bool, period: Duration) -> Option<tokio::time::Interval> {
    has_key_check.then(|| {
        let mut interval = tokio::time::interval(period);
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        interval
    })
}

async fn tick_interval_some(every: Option<&mut tokio::time::Interval>) {
    match every {
        Some(interval) => {
            interval.tick().await;
        }
        None => std::future::pending().await,
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod key_check_interval_tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn absent_key_check_parks_with_zero_ticks_and_present_key_check_ticks() {
        let mut none = key_check_interval(false, Duration::from_secs(30));
        assert!(none.is_none());
        let timed_out =
            tokio::time::timeout(Duration::from_secs(300), tick_interval_some(none.as_mut()))
                .await
                .is_err();
        assert!(timed_out, "absent key_check must never wake");

        let mut some = key_check_interval(true, Duration::from_secs(30));
        assert!(some.is_some());
        assert!(
            tokio::time::timeout(Duration::from_secs(35), tick_interval_some(some.as_mut()))
                .await
                .is_ok(),
            "configured key_check must still tick on schedule"
        );
    }
}
