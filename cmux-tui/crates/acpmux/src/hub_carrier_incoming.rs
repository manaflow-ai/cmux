//! Admitting an incoming circuit: the gates each named service passes through.

use super::*;

/// How long the close of a circuit this machine ends may take.
const CLOSE_WAIT: Duration = Duration::from_secs(1);
/// How long a circuit that gets no place has to read why: a round trip.
const REFUSE_WAIT: Duration = Duration::from_secs(1);

impl Incoming {
    /// The connection to this machine's cmux-tui remote daemon on `port`, as its gate admits.
    pub(super) async fn cmux_tui(
        &self,
        port: u16,
    ) -> Result<tokio::net::TcpStream, ServiceRefusal> {
        let gate = self.carrier.cmux_tui_gate().ok_or_else(|| {
            ServiceRefusal::new(
                "service.off",
                "this machine does not serve its cmux-tui remote daemon to its other machines",
            )
        })?;
        let target = gate.admit(port).await?;
        let daemon = tokio::net::TcpStream::connect(target).await.map_err(|e| {
            ServiceRefusal::new(
                "service.unreachable",
                format!("the cmux-tui remote daemon at {target} is not listening: {e}"),
            )
        })?;
        let _ = daemon.set_nodelay(true);
        Ok(daemon)
    }

    /// This machine's end of a machine-call circuit from `from`, or why it may not have one.
    pub(super) async fn machine_call(
        &self,
        from: Option<String>,
    ) -> Result<HubStream, ServiceRefusal> {
        match (self.carrier.machine_call_gate(), from) {
            (Some(gate), Some(from)) => gate.open(&from).await,
            (None, _) => Err(ServiceRefusal::new(
                "service.off",
                "this machine runs no calls for its other machines",
            )),
            (Some(_), None) => Err(ServiceRefusal::new(
                "service.unknown_machine",
                "the circuit's machine key is not one this machine admitted",
            )),
        }
    }

    /// This machine's end of a consent stream from `from` and the consent service's serving of
    /// the other end (the caller runs it beside the stream), or why it may not have one.
    pub(super) async fn consent(
        &self,
        from: Option<String>,
    ) -> Result<(HubStream, impl Future<Output = ()> + Send + use<>), ServiceRefusal> {
        let gate = self.carrier.consent.read().unwrap_or_else(|e| e.into_inner()).clone();
        let (gate, host) = crate::consent_grant_service::admit(gate, from).await?;
        let wait = self.carrier.timings.handshake;
        let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
        Ok((ours, async move {
            crate::consent_grant_service::serve_stream(gate, host, theirs, wait).await;
        }))
    }

    /// This machine's end of a move's page circuit from `from` and the transfer gate's serving
    /// of the other end (the caller runs it beside the stream), or why it may not have one.
    pub(super) async fn transfer(
        &self,
        from: Option<String>,
    ) -> Result<(HubStream, impl Future<Output = ()> + Send + use<>), ServiceRefusal> {
        match (self.carrier.transfer_gate(), from) {
            (Some(gate), Some(from)) => {
                gate.admit(&from).await?;
                let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
                Ok((ours, async move { gate.serve(from, theirs).await }))
            }
            (None, _) => Err(ServiceRefusal::new(
                "service.off",
                "this machine serves no move pages to its other machines",
            )),
            (Some(_), None) => Err(ServiceRefusal::new(
                "service.unknown_machine",
                "the circuit's machine key is not one this machine admitted",
            )),
        }
    }

    /// The session socket a circuit from `from` (its proven key) may reach, as the session gate
    /// admits, and the circuit's place: it ends once the consent it was admitted on is off.
    async fn admit_session(
        &self,
        from: Option<String>,
    ) -> Result<(std::path::PathBuf, live::SessionPlace), ServiceRefusal> {
        match (self.carrier.session_gate(), from) {
            (Some(gate), Some(from)) => {
                let socket = gate.admit(&from).await?;
                let place = self.carrier.session_place();
                // Read again now that the circuit is watched: the consent may have gone off
                // since `admit` read it (it may start a session after).
                if !gate.still_admits().await {
                    return Err(ServiceRefusal::new(
                        crate::session_service::CONSENT_DECLINED,
                        "the person on that machine just turned off workspaces from their other \
                         machines",
                    ));
                }
                Ok((socket, place))
            }
            (None, _) => Err(ServiceRefusal::new(
                "service.off",
                "this machine does not open workspaces for its other machines",
            )),
            (Some(_), None) => Err(ServiceRefusal::new(
                "service.unknown_machine",
                "the circuit's machine key is not one this machine admitted",
            )),
        }
    }
}

impl Incoming {
    /// This machine's own session daemon for a circuit from `from`, and the circuit's place, or
    /// why it may not have them.
    pub(super) async fn open_session(
        &self,
        from: Option<String>,
    ) -> Result<
        (impl AsyncRead + AsyncWrite + Send + Unpin + 'static + use<>, live::SessionPlace),
        ServiceRefusal,
    > {
        let (socket, place) = self.admit_session(from).await?;
        let local = connect_session(&socket).await.map_err(|e| {
            ServiceRefusal::new(
                "service.unreachable",
                format!("this machine's cmux-tui session is not running: {e}"),
            )
        })?;
        Ok((local, place))
    }
}

#[async_trait]
impl RelayIncoming for Incoming {
    async fn incoming(self: Arc<Self>, link: Box<dyn FrameLink>) {
        self.accept(link, NetworkPeer::Relay).await;
    }
}

impl Incoming {
    /// A circuit from the relay or a direct connection (`peer`): the Noise handshake against
    /// the admitted keys, then the service its first record names.
    pub(super) async fn accept(self: Arc<Self>, link: Box<dyn FrameLink>, peer: NetworkPeer) {
        // Where the circuit came from, as its link names it ("hub carrier direct from ADDR"):
        // every refused, timed-out or admitted circuit's line carries it. Fire 62, 2026-12-06:
        // about a thousand scanner connections to *:47791 were refused, and no log said from where.
        let via = link.description().to_owned();
        let keys = PeerKeys {
            carrier: self.carrier.clone(),
            proved: Mutex::new(None),
            knock: self.carrier.live.knocks.knock(peer == NetworkPeer::Relay),
        };
        let identity = self.carrier.identity();
        // timeout: the handshake's own bound; dropped past it.
        let accepted = tokio::time::timeout(self.carrier.timings.handshake, async {
            tokio::select! {
                accepted = accept_secure_link(
                    link,
                    &identity,
                    &keys,
                    InboundAuthEvidence::Network(peer),
                ) => Some(accepted),
                () = keys.knock.over() => None,
            }
        })
        .await;
        let accepted = match accepted {
            Ok(Some(Ok(accepted))) => accepted,
            // Both are said at info: the dialer sees only "link closed during handshake", so
            // this line is the one place a refused move's real reason shows (session-move-gcp,
            // 2026-11-30 19:09Z).
            Ok(None) => {
                tracing::info!(
                    peer = ?peer,
                    via = %via,
                    "hub carrier: a circuit that proved no key made room for newer ones"
                );
                return;
            }
            Ok(Some(Err(e))) => {
                tracing::info!(peer = ?peer, via = %via, "hub carrier: a circuit was refused: {e}");
                if matches!(peer, NetworkPeer::Relay)
                    && super::slot_faults::is_slot_fault(&e.to_string())
                {
                    self.carrier.slot_faults.fault(&via);
                }
                return;
            }
            Err(_) => {
                tracing::info!(
                    peer = ?peer,
                    via = %via,
                    "hub carrier: a circuit's handshake took over {} ms; dropped",
                    self.carrier.timings.handshake.as_millis()
                );
                return;
            }
        };
        if matches!(peer, NetworkPeer::Relay) {
            // A circuit joined this slot: the refusals counted before it were dialers that left,
            // not a slot that stopped carrying circuits (hub_carrier_slot_faults.rs).
            self.carrier.slot_faults.joined(&via);
        }
        // The dialer's key as the handshake proved it (its grant names the key's fingerprint).
        let proved = *keys.proved.lock().unwrap_or_else(|e| e.into_inner());
        let proved =
            proved.filter(|(key, _)| public_key_fingerprint(key) == accepted.grant.device_id);
        let Some((key, listed)) = proved else {
            let _ = accepted.link.close().await;
            return;
        };
        let from = Some(base64::engine::general_purpose::STANDARD.encode(key));
        if self.carrier.target_only(&key) {
            tracing::warn!(
                target: "audit",
                peer = ?peer,
                via = %via,
                key = %accepted.grant.device_id,
                "hub carrier: a circuit was refused: its machine is target only"
            );
            self.refuse(Arc::new(accepted.link), target_only::refusal()).await;
            return;
        }
        if peer != NetworkPeer::Relay {
            // A direct (TCP or iroh) circuit is rare next to the relay's: say each one admitted,
            // with the machine key that proved itself, beside the refused ones above.
            tracing::info!(
                peer = ?peer,
                via = %via,
                key = %accepted.grant.device_id,
                "hub carrier: a circuit was admitted"
            );
        }
        let link = match self.carrier.seat(Arc::new(accepted.link), key, listed) {
            Ok(link) => link,
            Err(link) => {
                tracing::warn!(
                    via = %via,
                    key = %accepted.grant.device_id,
                    "hub carrier: a circuit was refused: its machine holds {} already",
                    live::CIRCUITS_PER_MACHINE
                );
                let busy =
                    "this machine holds as many circuits from the asking machine as it takes";
                self.refuse(link, ServiceRefusal::new("service.busy", busy)).await;
                return;
            }
        };
        // Seated: it no longer counts as waiting.
        drop(keys);
        let seat = link.seat().clone();
        tokio::select! {
            biased;
            why = seat.ended() => {
                tracing::info!(
                    target: "audit",
                    via = %via,
                    key = %accepted.grant.device_id,
                    "hub carrier: a live circuit was ended: {why}"
                );
                // timeout: the circuit is over either way; a far end that takes no close is dropped.
                let _ = tokio::time::timeout(CLOSE_WAIT, link.close()).await;
            }
            () = self.serve_admitted(link.clone(), from) => {}
        }
    }

    /// End a circuit that gets no place. It is told why without a wait for what it is for; then
    /// it has one round trip, as its own hello may still be on the way.
    async fn refuse(&self, link: Arc<dyn FrameLink>, refusal: ServiceRefusal) {
        let refuse = async {
            if link.send(service_answer(&Err(refusal))).await.is_ok() {
                let _ = link.receive().await;
            }
        };
        // timeout: `REFUSE_WAIT`, then the close's own bound.
        let _ = tokio::time::timeout(REFUSE_WAIT, refuse).await;
        // timeout: a far end that takes no close is dropped.
        let _ = tokio::time::timeout(CLOSE_WAIT, link.close()).await;
    }

    /// Serve an admitted circuit until it ends.
    async fn serve_admitted(self: Arc<Self>, link: live::SeatedLink, from: Option<String>) {
        // The acpmux listener is reached at once, as before services were named: a circuit with
        // no hello may send nothing for a while, and its listener counts it from the start. A
        // session circuit never uses it, so one that fails to connect refuses only the others.
        let listener = tokio::net::TcpStream::connect(self.websocket).await.ok();
        if let Some(listener) = &listener {
            let _ = listener.set_nodelay(true);
        }
        // The first record says which service the circuit is for: a hello names one, anything
        // else is the acpmux listener's own first bytes (a WebSocket upgrade).
        let first = match link.receive().await {
            Ok(Some(first)) => first,
            _ => {
                let _ = link.close().await;
                return;
            }
        };
        if named_service(&first) == Some(Ok(CircuitService::Consent)) {
            drop(listener);
            let gate = self.carrier.consent.read().unwrap_or_else(|e| e.into_inner()).clone();
            let wait = self.carrier.timings.handshake;
            crate::consent_grant_service::serve(gate, from, Box::new(link), wait).await;
            return;
        }
        if mux::is_mux_hello(&first) && self.carrier.serves_kept.load(Ordering::SeqCst) {
            // A kept circuit: each stream names its own service and is admitted on its own.
            drop(listener);
            if link.send(service_answer(&Ok(()))).await.is_err() {
                let _ = link.close().await;
                return;
            }
            let stats = self.carrier.stats.clone();
            mux::serve(link, self, from, stats).await;
            return;
        }
        if named_service(&first) == Some(Ok(CircuitService::MachineCall)) {
            // A machine-call circuit is answered in this process; the acpmux listener's
            // connection closes unused.
            drop(listener);
            let local = match self.machine_call(from).await {
                Ok(local) => local,
                Err(refusal) => {
                    tracing::info!("hub carrier: a machine-call circuit was refused: {refusal}");
                    let _ = link.send(service_answer(&Err(refusal))).await;
                    let _ = link.close().await;
                    return;
                }
            };
            if link.send(service_answer(&Ok(()))).await.is_err() {
                let _ = link.close().await;
                return;
            }
            self.carrier.stats.accepted.fetch_add(1, Ordering::Relaxed);
            pump(Box::new(link), local, &self.carrier.stats).await;
            return;
        }
        if named_service(&first) == Some(Ok(CircuitService::CmuxTuiSession)) {
            // A session circuit reaches the cmux-tui session socket; the acpmux listener's
            // connection closes unused.
            drop(listener);
            let (local, place) = match self.open_session(from).await {
                Ok(local) => local,
                Err(refusal) => {
                    tracing::info!("hub carrier: a session circuit was refused: {refusal}");
                    let _ = link.send(service_answer(&Err(refusal))).await;
                    let _ = link.close().await;
                    return;
                }
            };
            if link.send(service_answer(&Ok(()))).await.is_err() {
                let _ = link.close().await;
                return;
            }
            self.carrier.stats.accepted.fetch_add(1, Ordering::Relaxed);
            tokio::select! {
                biased;
                () = place.withdrawn() => {
                    tracing::info!(target: "audit", "hub carrier: a session circuit was ended: its consent is off");
                    let _ = link.close().await;
                }
                () = pump(Box::new(link.clone()), local, &self.carrier.stats) => {}
            }
            return;
        }
        if named_service(&first) == Some(Ok(CircuitService::Echo)) {
            // The echo is answered in this process; the acpmux listener's connection closes unused.
            drop(listener);
            if link.send(service_answer(&Ok(()))).await.is_err() {
                let _ = link.close().await;
                return;
            }
            pump(Box::new(link), echo_stream(), &self.carrier.stats).await;
            return;
        }
        if named_service(&first) == Some(Ok(CircuitService::TransferSource)) {
            // A move's pages: served in process, never through the WebSocket listener.
            drop(listener);
            let admitted = match (self.carrier.transfer_gate(), from.as_deref()) {
                (Some(gate), Some(from)) => gate.admit(from).await.map(|()| gate),
                (None, _) => Err(ServiceRefusal::new(
                    "service.off",
                    "this machine serves no move pages to its other machines",
                )),
                (Some(_), None) => Err(ServiceRefusal::new(
                    "service.unknown_machine",
                    "the circuit's machine key is not one this machine admitted",
                )),
            };
            let gate = match admitted {
                Ok(gate) => gate,
                Err(refusal) => {
                    tracing::info!("hub carrier: a transfer circuit was refused: {refusal}");
                    let _ = link.send(service_answer(&Err(refusal))).await;
                    let _ = link.close().await;
                    return;
                }
            };
            if link.send(service_answer(&Ok(()))).await.is_err() {
                let _ = link.close().await;
                return;
            }
            self.carrier.stats.accepted.fetch_add(1, Ordering::Relaxed);
            let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
            let from = from.unwrap_or_default();
            // Both end together: the link's end shuts `ours`, which ends the server's reads, and
            // the server's end drops `theirs`, which ends the pump's.
            tokio::join!(gate.serve(from, theirs), pump(Box::new(link), ours, &self.carrier.stats));
            return;
        }
        let Some(mut local) = listener else {
            let _ = link.close().await;
            return;
        };
        let started = match named_service(&first) {
            None => local.write_all(&first).await.map_err(|e| e.to_string()),
            Some(named) => {
                let reached = match named {
                    Ok(CircuitService::Acpmux) => Ok(local),
                    Ok(CircuitService::CmuxTui { port }) => self.cmux_tui(port).await,
                    // Served above; never reaches a TCP target. A held pipe and the broker
                    // ride only a kept circuit's stream, whose mux serves them.
                    Ok(
                        CircuitService::CmuxTuiResume { .. }
                        | CircuitService::CmuxTuiSession
                        | CircuitService::Consent
                        | CircuitService::MachineCall
                        | CircuitService::TransferSource
                        | CircuitService::Echo
                        | CircuitService::LaneGhBroker
                        | CircuitService::LaneGhBrokerResume { .. }
                        | CircuitService::DirectOffer
                        | CircuitService::IrohAddr,
                    ) => Err(ServiceRefusal::new("service.unknown", "no such service")),
                    Err(refusal) => Err(refusal),
                };
                match reached {
                    // For cmux-tui, the acpmux listener's connection closes unused.
                    Ok(reached) => {
                        local = reached;
                        link.send(service_answer(&Ok(()))).await.map_err(|e| e.to_string())
                    }
                    Err(refusal) => {
                        tracing::info!("hub carrier: a circuit's service was refused: {refusal}");
                        let _ = link.send(service_answer(&Err(refusal))).await;
                        let _ = link.close().await;
                        return;
                    }
                }
            }
        };
        if started.is_err() {
            let _ = link.close().await;
            return;
        }
        self.carrier.stats.accepted.fetch_add(1, Ordering::Relaxed);
        pump(Box::new(link), local, &self.carrier.stats).await;
    }
}
