//! One circuit: opening it on a relay and its Noise client handshake.

use super::*;

impl HubCarrier {
    /// One relay circuit to `daemon` with the Noise handshake done, its key pinned to the
    /// platform's `peer_key`, and how long each step took.
    pub(crate) async fn open_circuit(
        &self,
        daemon: &str,
    ) -> Result<(cmux_remote::crypto::SecureLink, DialStages), String> {
        match self.open_circuit_with(daemon, true).await {
            // The relay answered an early Connect with no inline circuit (no Standby free) or
            // refused it: the classic dial, which reads each answer before sending on, handles
            // every such case (a fresh ticket, the next relay, the two-hop join).
            Err(e) if e.contains(EARLY_CONNECT_NOT_INLINE) => {
                self.open_circuit_with(daemon, false).await
            }
            other => other,
        }
    }

    /// [`Self::open_circuit`], an early Connect allowed when `early` (and
    /// `CMUX_RELAY_EARLY_CONNECT=1`).
    pub(super) async fn open_circuit_with(
        &self,
        daemon: &str,
        early: bool,
    ) -> Result<(cmux_remote::crypto::SecureLink, DialStages), String> {
        let mut stages = DialStages::default();
        let step = Instant::now();
        // No ticket is `credential-unavailable` on the peer's link (`peer_carrier::reason`), unless
        // the hub has no carrier for it at all ([`ticket_refusal`]).
        let answer = self.tickets.connect(daemon).await.map_err(|e| {
            if e.contains("machine.not_found") {
                ticket_refusal(daemon, e)
            } else if hub_unavailable(&e) {
                format!(
                    "{} {} no relay ticket: {e}",
                    crate::protocol::peer_state::HUB_DOWN,
                    crate::protocol::peer_state::CREDENTIAL_UNAVAILABLE
                )
            } else {
                format!(
                    "{} no relay ticket: {e}",
                    crate::protocol::peer_state::CREDENTIAL_UNAVAILABLE
                )
            }
        })?;
        stages.ticket = step.elapsed();
        let pinned = key_bytes(answer.peer_key.as_deref().ok_or("the hub named no key to pin")?)
            .ok_or("the hub's peer key is not 32 bytes of base64")?;
        if pinned != key_bytes(daemon).unwrap_or(pinned) {
            return Err("the hub's peer key is not the one asked for".into());
        }
        // The relay that last carried this machine first, then the platform's order: a relay the
        // host left answers `slot-offline` at once, so following a moved host is one fast refusal
        // per relay passed (`hub_carrier_rehome.rs`). A failure past the circuit (the handshake)
        // is the far machine's answer and is the same on every relay.
        // The nearest placed relay goes before them, never waiting on its measurement
        // (`hub_carrier_placed.rs`); an answer with none placed leaves the order as it was.
        // `ACPMUX_HUB_REGISTER_ALL=1`: the daemon holds every placed relay, so every one it
        // measured reachable goes first, nearest first.
        let nearest = self.nearest.now(&answer.placed);
        let first = if placed::register_all() {
            let ranked = self.nearest.ranked(&answer.placed);
            if ranked.is_empty() { nearest.into_iter().collect() } else { ranked }
        } else {
            nearest.into_iter().collect::<Vec<_>>()
        };
        let order =
            placed::dial_order(first, self.homes.order(daemon, rehome::candidates(&answer)));
        let mut last = String::from("the hub named no relay");
        let mut found = None;
        for relay in order {
            match self.circuit_on(daemon, &relay, &answer, early, &mut stages).await {
                Ok(circuit) => {
                    self.homes.carried(daemon, &relay);
                    found = Some(circuit);
                    break;
                }
                Err(e) => last = e,
            }
        }
        let (link, session) = found.ok_or(last)?;
        let step = Instant::now();
        // The service hello rides behind the last Noise message; its first receive checks the
        // daemon's welcome (the key is pinned, and enrolled auth never waits on a human).
        let mut handshake = self.client_handshake(pinned, self.timings.handshake)?;
        handshake.session = session;
        let secure =
            initiate_secure_link_pipelined(link, handshake).await.map_err(|e| e.to_string())?;
        stages.noise = step.elapsed();
        Ok((secure, stages))
    }

    /// One relay circuit to `daemon`'s slot on `relay`, before the handshake: the relay's
    /// allocation and the far machine's join, timed into `stages`.
    pub(super) async fn circuit_on(
        &self,
        daemon: &str,
        relay: &str,
        answer: &CarrierAnswer,
        early: bool,
        stages: &mut DialStages,
    ) -> Result<(Box<dyn FrameLink>, SessionId), String> {
        let endpoint = relay_url(relay)?;
        // The ticket in hand first; a later relay authentication asks the platform again. A
        // placed relay takes its own ticket, never the platform relays' (`hub_carrier_placed.rs`).
        // One attempt authenticates twice with the same ticket (the socket's upgrade, then its
        // Connect); only a retry after a refusal asks the platform again (`CircuitTicket`).
        let ticket = Arc::new(CircuitTicket::new(
            self.tickets.clone(),
            daemon,
            relay,
            placed::ticket_on(answer, relay),
        ));
        let credentials = RelayCredentialSource::callback(move || {
            let ticket = ticket.clone();
            async move { ticket.next().await }
        });
        let provider = RelayProvider::with_credentials(
            RelayClientConfig {
                slot: answer.slot.clone(),
                ticket: String::new(),
                maximum_frame_bytes: MAX_FRAME_BYTES,
                control_timeout: self.timings.control,
            },
            credentials,
        )
        .map_err(|e| e.to_string())?;
        // Off unless `CMUX_RELAY_EARLY_CONNECT=1`: with it, Noise msg1 rides behind the Connect
        // and the far machine's join is timed in `stages.noise`, not `stages.peer_join`.
        let provider = if early { provider } else { provider.with_early_connect(false) };
        let session = SessionId(random_16()?);
        let step = Instant::now();
        let group = provider
            .connect(ConnectRequest {
                endpoint,
                session,
                lane_policy: LanePolicy::Single,
                routing: BTreeMap::new(),
            })
            .await
            .map_err(|e| relay_refusal(e.to_string(), self.timings.peer_join))?;
        stages.relay = step.elapsed();
        let step = Instant::now();
        let opened = tokio::time::timeout(
            self.timings.peer_join,
            group.open(LinkRequest { lane: Lane::Control, generation: 0 }),
        )
        .await;
        // The circuit is its own socket: the allocation socket is not needed past this.
        let _ = group.close().await;
        let link = opened
            .map_err(|_| carrier_not_serving(self.timings.peer_join))?
            .map_err(|e| relay_refusal(e.to_string(), self.timings.peer_join))?;
        stages.peer_join = step.elapsed();
        Ok((link, session))
    }

    /// The Noise XX dialer's side, its far key pinned to `pinned`, with a session of its own.
    pub(crate) fn client_handshake(
        &self,
        pinned: [u8; 32],
        handshake_timeout: Duration,
    ) -> Result<ClientHandshake, String> {
        Ok(ClientHandshake {
            identity: self.identity(),
            expected_daemon: Some(pinned),
            auth: ClientAuthMode::Enrolled,
            device_name: DEVICE_NAME.into(),
            session: SessionId(random_16()?),
            lane: Lane::Control,
            lanes: vec![Lane::Control],
            generation: 0,
            connection_attempt: ConnectionAttemptId(random_16()?),
            resume: BTreeMap::new(),
            daemon_takes_ik: false,
            early: Vec::new(),
            handshake_timeout,
        })
    }

    /// The probe hook: a full dial to `daemon` (ticket, relay, handshake), closed at once.
    /// Answers how long it took, the cost a set of live paths ranks this path by.
    pub async fn probe(&self, daemon: &str) -> Result<Duration, String> {
        let started = Instant::now();
        let stream = self.dial(daemon).await?;
        drop(stream);
        Ok(started.elapsed())
    }
}

/// Use [`CircuitTicket::next`] for each relay authentication of one circuit to a far machine.
///
/// The relay provider asks its credential source once per authentication, and one attempt
/// authenticates twice: the control socket's upgrade, then its Connect message. The source used
/// to hand out the ticket in hand once, so every dial's Connect asked the platform for a fresh
/// ticket (`connect_fresh`, which also dropped the kept one): the Connect ticket cache saved
/// nothing, every dial was a `POST /v1/mesh/carrier`, and a hub answering 503
/// `mesh.authority_unavailable` failed dials whose kept ticket was still good. Each failure was a
/// `Connect ticket renewal failed` warn, and the failed dial a redial: 2,773 of them in 20,000
/// lines of one Mac's daemon log (2026-11-30).
///
/// Now a ticket serves [`USES_PER_TICKET`] authentications (one attempt's upgrade and Connect);
/// the relay checks HMAC, scope and expiry and keeps no nonce, so reuse is what it expects.
/// Only a further authentication, a retry after the relay refused or dropped the attempt, asks
/// the platform afresh, and that fresh ticket serves the retry's two.
pub(crate) struct CircuitTicket {
    tickets: Arc<dyn Tickets>,
    peer: String,
    relay: String,
    state: Mutex<(Option<Zeroizing<String>>, u8)>,
}

/// Relay authentications one Connect ticket serves within one circuit's attempt.
pub(crate) const USES_PER_TICKET: u8 = 2;

impl CircuitTicket {
    pub(crate) fn new(tickets: Arc<dyn Tickets>, peer: &str, relay: &str, first: String) -> Self {
        Self {
            tickets,
            peer: peer.to_owned(),
            relay: relay.to_owned(),
            state: Mutex::new((Some(Zeroizing::new(first)), 0)),
        }
    }

    /// The ticket for the next relay authentication.
    pub(crate) async fn next(&self) -> Result<String, String> {
        {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(ticket) = state.0.as_ref().filter(|_| state.1 < USES_PER_TICKET) {
                let ticket = ticket.to_string();
                state.1 += 1;
                return Ok(ticket);
            }
            state.0 = None;
        }
        // The relay refused the ticket in hand (or the attempt failed past its Connect): a fresh one.
        let answer = self
            .tickets
            .connect_fresh(&self.peer)
            .await
            .inspect_err(|e| log_ticket_renewal_failure("Connect", e))?;
        let ticket = placed::ticket_on(&answer, &self.relay);
        *self.state.lock().unwrap_or_else(|e| e.into_inner()) =
            (Some(Zeroizing::new(ticket.clone())), 1);
        Ok(ticket)
    }
}

/// The hub did not answer a ticket ask, or answered that it cannot now (408, 429, 5xx: the
/// `mesh_http` refusal set), so the link's `cause` is `hubDown`, not the peer.
pub(crate) fn hub_unavailable(error: &str) -> bool {
    if error.starts_with("the hub: ") {
        return true;
    }
    let Some(rest) = error.strip_prefix("the hub answered ") else { return false };
    let status: u16 = rest.split_whitespace().next().and_then(|s| s.parse().ok()).unwrap_or(0);
    status == 408 || status == 429 || (500..600).contains(&status)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_circuit_ticket_tests.rs"]
mod circuit_ticket_tests;
