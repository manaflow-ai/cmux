//! Dialing a peer's service: the plain and asked services, and the acpmux circuit.

use super::*;

impl HubCarrier {
    /// One live path to `daemon`: a relay circuit with the Noise handshake done, its key pinned
    /// to the platform's `peer_key`, as a byte stream. The caller speaks WebSocket over it.
    pub async fn dial(&self, daemon: &str) -> Result<HubStream, String> {
        self.dial_service(daemon, CircuitService::Acpmux).await
    }

    /// Whether a kept circuit to `daemon` on `lane` is open now (relay or direct), so
    /// [`Self::dial_service_on`] that lane opens a stream on it and asks the relay for nothing.
    pub fn kept_live(&self, daemon: &str, lane: CircuitLane) -> bool {
        self.kept.has_live(daemon, lane) || self.direct.kept.has_live(daemon, lane)
    }

    /// [`Self::dial`] to `service` on that machine. A service other than the acpmux listener is
    /// named in the circuit's first record, and the dial returns once the machine answered that
    /// it reached it (or fails with its refusal). A named service rides the machine's kept
    /// circuit as a new stream when the machine serves one (`hub_carrier_mux.rs`): one relay
    /// round trip once the circuit is open, else a plain circuit of its own.
    /// It rides the kept circuit of the service's [`CircuitLane`].
    pub async fn dial_service(
        &self,
        daemon: &str,
        service: CircuitService,
    ) -> Result<HubStream, String> {
        self.dial_service_on(daemon, service, CircuitLane::of(service)).await
    }

    /// [`Self::dial_service`], and where its time went ([`DialReport`]).
    pub async fn dial_service_reported(
        &self,
        daemon: &str,
        service: CircuitService,
    ) -> Result<(HubStream, DialReport), String> {
        self.dial_service_early(daemon, service, &[]).await
    }

    /// [`Self::dial_service_reported`] with the stream's first bytes, `early`, already in hand
    /// (a client that speaks first, as `lane-gh` does to its broker). On a kept circuit they go
    /// right behind the stream's OPEN, so the far service's reply to them comes one round trip
    /// after the dial began instead of two (the OPEN's ANSWER, then the request and its reply).
    /// On any other path they are the stream's first bytes after the answer. A circuit that fails
    /// once they left is not dialed again: the far service may have acted on them. At most
    /// [`Self::EARLY_BYTES`] of them ride with the OPEN; the rest follow as stream bytes.
    pub async fn dial_service_early(
        &self,
        daemon: &str,
        service: CircuitService,
        early: &[u8],
    ) -> Result<(HubStream, DialReport), String> {
        let mut report = DialReport::default();
        let (pipelined, rest) = early.split_at(early.len().min(Self::EARLY_BYTES));
        let mut stream = self
            .dial_service_report_early(
                daemon,
                service,
                CircuitLane::of(service),
                pipelined,
                &mut report,
            )
            .await?;
        if !rest.is_empty() {
            stream.write_all(rest).await.map_err(|e| e.to_string())?;
        }
        Ok((stream, report))
    }

    /// The most bytes [`Self::dial_service_early`] sends behind a stream's OPEN.
    pub const EARLY_BYTES: usize = mux::EARLY_BYTES;

    /// [`Self::dial_service`] on the kept circuit of `lane`, whatever the service's own lane.
    pub async fn dial_service_on(
        &self,
        daemon: &str,
        service: CircuitService,
        lane: CircuitLane,
    ) -> Result<HubStream, String> {
        self.dial_service_report(daemon, service, lane, &mut DialReport::default()).await
    }

    pub(super) async fn dial_service_report(
        &self,
        daemon: &str,
        service: CircuitService,
        lane: CircuitLane,
        report: &mut DialReport,
    ) -> Result<HubStream, String> {
        self.dial_service_report_early(daemon, service, lane, &[], report).await
    }

    /// One try of [`Self::dial_service_report_early`]: its answer, a capacity refusal included.
    pub(super) async fn dial_service_once(
        &self,
        daemon: &str,
        service: CircuitService,
        lane: CircuitLane,
        early: &[u8],
        report: &mut DialReport,
    ) -> Result<HubStream, String> {
        if !self.key_current() {
            return Err("the node key was replaced; this carrier is stopped".into());
        }
        self.refuse_removed(daemon)?;
        if let Some(refusal) = self.advertised_off(daemon, service) {
            return Err(refusal.to_string());
        }
        let after_answer = |mut stream: HubStream| async move {
            if !early.is_empty() {
                stream.write_all(early).await.map_err(|e| e.to_string())?;
            }
            Ok::<_, String>(stream)
        };
        let Some(hello) = service_hello(service) else {
            return after_answer(self.dial_acpmux(daemon, lane).await?).await;
        };
        match self.direct_open(daemon, lane, hello.clone(), early, report).await {
            Some(KeptOpen::Stream(stream)) => return Ok(stream),
            Some(KeptOpen::Refused(refusal)) => return Err(refusal.to_string()),
            Some(KeptOpen::Lost(e)) => return Err(e),
            _ => {}
        }
        match self.iroh_open(daemon, lane, hello.clone(), early, report).await {
            Some(KeptOpen::Stream(stream)) => return Ok(stream),
            Some(KeptOpen::Refused(refusal)) => return Err(refusal.to_string()),
            Some(KeptOpen::Lost(e)) => return Err(e),
            _ => {}
        }
        match self.kept_open(daemon, lane, hello.clone(), early, report, Path::Relay).await {
            KeptOpen::Stream(stream) => return Ok(stream),
            KeptOpen::Refused(refusal) => return Err(refusal.to_string()),
            KeptOpen::Failed(e) | KeptOpen::Lost(e) => return Err(e),
            KeptOpen::Plain(why) => {
                tracing::debug!("hub carrier: a plain circuit for this dial: {why}");
            }
        }
        if self.capacity.remaining(daemon, lane, Instant::now()).is_some() {
            return Err(capacity::COOLDOWN_ACTIVE_ERR.into());
        }
        match self.plain_service(daemon, hello, report).await {
            Ok(Ok(secure)) => {
                self.capacity.record_success(daemon, lane);
                record_call(lane, false);
                after_answer(self.carry_plain(daemon, secure)).await
            }
            Ok(Err(refusal)) => Err(refusal.to_string()),
            Err(e) => {
                if capacity::capacity_refusal(&e) {
                    self.capacity.record_refusal(
                        daemon,
                        lane,
                        &capacity::CAPACITY_WAITS,
                        Instant::now(),
                    );
                }
                Err(e)
            }
        }
    }

    /// `service.off`, when the last Register ticket named `daemon`'s services and left `service`
    /// out: refused here, as `machine.unknown` is, with no dial. The acpmux listener is always
    /// dialed (a machine's own listener is how it is reached at all).
    pub(super) fn advertised_off(
        &self,
        daemon: &str,
        service: CircuitService,
    ) -> Option<ServiceRefusal> {
        if service == CircuitService::Acpmux {
            return None;
        }
        let known = self.peer_services.read().unwrap_or_else(|e| e.into_inner());
        let served = known.get(daemon)?;
        let name = service_name(service);
        (!served.contains(name)).then(|| {
            ServiceRefusal::new(
                "service.off",
                format!("the machine's registration lists no {name} service; not dialed"),
            )
        })
    }

    /// An acpmux link to `daemon`: a stream on the pair's kept circuit, so the peer link and its
    /// hub probe share one circuit; else a plain circuit with no hello, as every acpmux dial was
    /// before. A machine whose kept circuits predate acpmux streams refuses the stream
    /// (`service.unknown`); the dialer then goes plain to it for [`mux::NO_MUX_ASK_AGAIN`]
    /// without asking again. A machine that keeps no circuits at all gets plain ones too.
    pub(super) async fn dial_acpmux(
        &self,
        daemon: &str,
        lane: CircuitLane,
    ) -> Result<HubStream, String> {
        if self.acpmux_streams.load(Ordering::SeqCst) {
            let slot = self.kept.slot(daemon, lane);
            let refused_until = slot.lock().await.no_acpmux_until;
            if refused_until.is_none_or(|until| Instant::now() >= until) {
                let hello = hello_record(CircuitService::Acpmux);
                let mut report = DialReport::default();
                if let Some(KeptOpen::Stream(stream)) =
                    self.direct_open(daemon, lane, hello.clone(), &[], &mut report).await
                {
                    return Ok(stream);
                }
                if let Some(KeptOpen::Stream(stream)) =
                    self.iroh_open(daemon, lane, hello.clone(), &[], &mut report).await
                {
                    return Ok(stream);
                }
                match self.kept_open(daemon, lane, hello, &[], &mut report, Path::Relay).await {
                    KeptOpen::Stream(stream) => return Ok(stream),
                    KeptOpen::Refused(refusal) => {
                        tracing::debug!(
                            "hub carrier: the machine takes no acpmux streams: {refusal}"
                        );
                        if refusal.reason == mux::HANDED_OVER {
                            // The daemon is moving. A fresh circuit now still reaches it (the
                            // relay holds its registration until the next daemon's replaces it)
                            // and is bridged through a process about to exit, so the dial waits
                            // for its kept circuit to close: the next daemon registered, or the
                            // hand-over's bound passed.
                            let live = slot.lock().await.live.clone();
                            if let Some(live) = live {
                                live.closed_within(handover::HANDOVER_BOUND).await;
                            }
                        }
                        if refusal.reason == "service.unknown" {
                            slot.lock().await.no_acpmux_until =
                                Some(Instant::now() + mux::NO_MUX_ASK_AGAIN);
                        }
                    }
                    // The circuit did not open: a plain one would not either, and a second
                    // dial here would double the dials of a host whose links all dropped.
                    KeptOpen::Failed(e) | KeptOpen::Lost(e) => return Err(e),
                    KeptOpen::Plain(why) => {
                        tracing::debug!("hub carrier: a plain circuit for this acpmux dial: {why}");
                    }
                }
            }
        }
        if self.capacity.remaining(daemon, lane, Instant::now()).is_some() {
            return Err(capacity::COOLDOWN_ACTIVE_ERR.into());
        }
        crate::gauges::bump(&crate::gauges::links().hub_plain_dials);
        let (secure, stages) = match self.open_circuit(daemon).await {
            Ok(opened) => {
                self.capacity.record_success(daemon, lane);
                opened
            }
            Err(e) => {
                if capacity::capacity_refusal(&e) {
                    self.capacity.record_refusal(
                        daemon,
                        lane,
                        &capacity::CAPACITY_WAITS,
                        Instant::now(),
                    );
                }
                return Err(e);
            }
        };
        stages.log(daemon, "plain");
        record_call(lane, false);
        Ok(self.carry_plain(daemon, secure))
    }

    /// A plain circuit to `daemon` whose `hello` was answered: the circuit, else the refusal
    /// (its circuit closed).
    pub(super) async fn plain_service(
        &self,
        daemon: &str,
        hello: Bytes,
        report: &mut DialReport,
    ) -> Result<Result<cmux_remote::crypto::SecureLink, ServiceRefusal>, String> {
        crate::gauges::bump(&crate::gauges::links().hub_plain_dials);
        let (secure, mut stages) = self.open_circuit(daemon).await?;
        let answered = Instant::now();
        let answer = Self::ask_service(&secure, hello, self.timings.handshake).await;
        stages.answer = answered.elapsed();
        stages.log(daemon, "plain");
        *report = DialReport {
            kept: false,
            circuit: Some(stages),
            stream: Duration::ZERO,
            via: direct::Via::Hub,
            early: 0,
        };
        match answer {
            Ok(Ok(())) => Ok(Ok(secure)),
            Ok(Err(refusal)) => {
                let _ = secure.close().await;
                Ok(Err(refusal))
            }
            Err(e) => {
                let _ = secure.close().await;
                Err(e)
            }
        }
    }

    /// Send `hello` as a circuit's first record and read the answer.
    pub(super) async fn ask_service(
        secure: &cmux_remote::crypto::SecureLink,
        hello: Bytes,
        wait: Duration,
    ) -> Result<Result<(), ServiceRefusal>, String> {
        secure.send(hello).await.map_err(|e| e.to_string())?;
        let answer = tokio::time::timeout(wait, secure.receive())
            .await
            .map_err(|_| "the machine did not answer the service hello in time".to_owned())?
            .map_err(|e| e.to_string())?
            .ok_or_else(|| "the machine closed the circuit before answering".to_owned())?;
        Ok(read_service_answer(&answer))
    }

    pub(super) fn carry_plain(
        &self,
        daemon: &str,
        secure: cmux_remote::crypto::SecureLink,
    ) -> HubStream {
        let link = self.dialed(daemon, secure);
        self.stats.dials.fetch_add(1, Ordering::Relaxed);
        let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
        let stats = self.stats.clone();
        tokio::spawn(async move {
            let seat = link.seat().clone();
            tokio::select! {
                biased;
                why = seat.ended() => {
                    tracing::info!("hub carrier: a circuit this machine opened was ended: {why}");
                    let _ = link.close().await;
                }
                () = pump(Box::new(link.clone()), theirs, &stats) => {}
            }
        });
        ours
    }
}
