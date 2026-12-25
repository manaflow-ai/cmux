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
        // The nearest placed relay goes before them. A dial waits on its measurement only while
        // none was ever taken (a daemon that just started reopens its kept circuits at once, and
        // one opened the platform's way stayed there: `Nearest::for_dial`); an answer with none
        // placed leaves the order as it was.
        // A relay held down after it took no socket goes last (`hub_carrier_relay_hold.rs`).
        let (order, demoted) = self.relay_hold.order(placed::dial_order(
            self.nearest.for_dial(&answer.placed).await,
            self.homes.order(daemon, rehome::candidates(&answer)),
        ));
        let mut last = String::from("the hub named no relay");
        let mut found = None;
        let mut first: Option<(String, String)> = None;
        let relays = order.len();
        for (at, relay) in order.into_iter().enumerate() {
            // Every relay but the last gets [`FALLBACK_RELAY_CONNECT`] to take the socket; the
            // last keeps the provider's own bound.
            let bound = (at + 1 < relays).then_some(FALLBACK_RELAY_CONNECT);
            match self.circuit_on(daemon, &relay, &answer, early, bound, &mut stages).await {
                Ok(circuit) => {
                    self.homes.carried(daemon, &relay);
                    self.relay_hold.carried(&relay);
                    // Past a held relay is a fallback too: the circuit is moved back once the
                    // hold ends (`hub_carrier_kept_fallback.rs`).
                    if demoted && !self.relay_hold.is_held(&relay) {
                        stages.fell_back = true;
                    }
                    // Which relay a circuit rides, when it is not the first in its order, and
                    // why the first did not carry: the path a slow circuit took, in the log.
                    if let Some((skipped, why)) = &first {
                        stages.fell_back = true;
                        tracing::info!(
                            daemon,
                            relay = %relay,
                            first = %skipped,
                            "hub carrier: a circuit rides a fallback relay; the first did not carry: {why}"
                        );
                    }
                    found = Some(circuit);
                    break;
                }
                Err(e) => {
                    if relay_hold::is_no_socket(&e) {
                        self.relay_hold.failed(&relay);
                    }
                    if first.is_none() {
                        first = Some((relay.clone(), e.clone()));
                    }
                    last = e;
                }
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
        connect_bound: Option<Duration>,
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
        let connect = provider.connect(ConnectRequest {
            endpoint,
            session,
            lane_policy: LanePolicy::Single,
            routing: BTreeMap::new(),
        });
        let connected = match connect_bound {
            Some(bound) => tokio::time::timeout(bound, connect).await.map_err(|_| {
                format!(
                    "the relay took no socket within {} ms; the next relay is tried",
                    bound.as_millis()
                )
            })?,
            None => connect.await,
        };
        let group = connected.map_err(|e| relay_refusal(e.to_string(), self.timings.peer_join))?;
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

/// How long a relay with another after it in the dial order gets to take a circuit's socket
/// (WebSocket, TLS and the relay's allocation answer) before the dial moves on. The provider's own
/// bound is 10 s, and a dial walked the order one relay at a time: when the nearest placed relay
/// stopped answering its WebSocket, every fresh circuit spent 10 s on it before the fallback
/// carried. `acpmux machine broker-forward` gives an owner 5 s to answer a ping, so every owner
/// behind that relay read "down: no ping answer within 5 s" and the forwarded socket answered
/// nothing (2026-12-11), though the fallback relay carried at once. A healthy relay takes the
/// socket in 60-100 ms.
/// Detector: `fallback_relay_connect_bound_is_under_the_broker_ping`.
pub(crate) const FALLBACK_RELAY_CONNECT: Duration = Duration::from_millis(2_000);

#[cfg(all(test, acpmux_tests_rest))]
mod fallback_relay_connect_tests {
    use super::*;

    /// A dial that falls back leaves the broker-forward ping (5 s) time for the next relay.
    #[test]
    fn fallback_relay_connect_bound_is_under_the_broker_ping() {
        assert!(FALLBACK_RELAY_CONNECT * 2 < Duration::from_secs(5));
        assert!(FALLBACK_RELAY_CONNECT >= Duration::from_millis(1_000));
    }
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

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_circuit_ticket_tests.rs"]
mod circuit_ticket_tests;
