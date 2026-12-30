//! Kept circuits: opening, reopening and cutting the circuits a carrier keeps to each peer.

use super::*;

impl HubCarrier {
    /// A stream on the `lane` kept circuit to `daemon`, opening that circuit first if there is
    /// none. A circuit that fails under the open is dropped and opened again, once.
    pub(super) async fn kept_open(
        &self,
        daemon: &str,
        lane: CircuitLane,
        hello: Bytes,
        early: &[u8],
        report: &mut DialReport,
        path: Path,
    ) -> KeptOpen {
        let slot = match path {
            Path::Relay => self.kept.slot(daemon, lane),
            Path::Direct(_) | Path::Punched => self.direct.kept.slot(daemon, lane),
            Path::Iroh => self.iroh.kept.slot(daemon, lane),
        };
        let mut why = String::new();
        for _ in 0..2 {
            let mux = {
                let mut kept = slot.lock().await;
                match kept.live.clone().filter(|mux| !mux.is_closed()) {
                    Some(mux) => mux,
                    None => {
                        if kept.no_mux_until.is_some_and(|until| Instant::now() < until) {
                            return KeptOpen::Plain("the machine keeps no circuits".into());
                        }
                        // Parallel dials wait here on this one open, not on one each. Never a
                        // plain dial beside it: a service hello can ask the far machine's owner
                        // for consent, and one dial asks once. Gate relay allocations under the
                        // slot lock so queued waiters see an active cooldown immediately without
                        // bursting the relay or double-bumping the shared streak.
                        if matches!(path, Path::Relay)
                            && self.capacity.remaining(daemon, lane, Instant::now()).is_some()
                        {
                            return KeptOpen::Failed(capacity::COOLDOWN_ACTIVE_ERR.into());
                        }
                        let (mux, said, mut stages) = match self.open_kept(daemon, lane, path).await
                        {
                            Ok(opened) => {
                                if matches!(path, Path::Relay) {
                                    self.capacity.record_success(daemon, lane);
                                }
                                opened
                            }
                            Err(e) => {
                                if matches!(path, Path::Relay) && capacity::capacity_refusal(&e) {
                                    self.capacity.record_refusal(
                                        daemon,
                                        lane,
                                        &capacity::CAPACITY_WAITS,
                                        Instant::now(),
                                    );
                                }
                                return KeptOpen::Failed(e);
                            }
                        };
                        // This dial's OPEN goes right behind the `mux` hello, not after its
                        // answer: a new kept circuit costs no more round trips than a plain one.
                        let asked = Instant::now();
                        let wait = self.timings.handshake;
                        let (first, said) = tokio::join!(
                            mux.open(hello.clone(), early, wait),
                            crate::timeout(wait, said)
                        );
                        stages.answer = asked.elapsed();
                        stages.log(daemon, lane.name());
                        *report = DialReport {
                            kept: false,
                            circuit: Some(stages),
                            stream: Duration::ZERO,
                            via: direct::Via::Hub,
                            early: early.len(),
                        };
                        let early_out = first.as_ref().err().is_some_and(|e| e.early_out);
                        match said {
                            Ok(Ok(Ok(()))) => {
                                self.stats.kept_circuits.fetch_add(1, Ordering::Relaxed);
                                if kept.held {
                                    mux.hold();
                                }
                                kept.live = Some(mux.clone());
                                kept.path = Some(path);
                                kept.reopen_at = None;
                                kept.saved_since = None;
                            }
                            // The far machine refused the `mux` hello before reading any
                            // stream: early bytes behind it were never read.
                            Ok(Ok(Err(refusal))) => {
                                mux.close().await;
                                tracing::debug!(
                                    "hub carrier: the machine keeps no circuits: {refusal}"
                                );
                                kept.no_mux_until = Some(Instant::now() + mux::NO_MUX_ASK_AGAIN);
                                return KeptOpen::Plain("the machine keeps no circuits".into());
                            }
                            Ok(Err(_)) | Err(_) => {
                                mux.close().await;
                                let why = mux.ended().unwrap_or_else(|| {
                                    "the machine did not answer the kept circuit's hello".into()
                                });
                                return if early_out {
                                    KeptOpen::Lost(why)
                                } else {
                                    KeptOpen::Failed(why)
                                };
                            }
                        }
                        if unanswered_retries(&hello, early, &first) {
                            return KeptOpen::Plain(UNANSWERED_FRESH.into());
                        }
                        match first {
                            Ok(Ok(stream)) => {
                                record_call(lane, false);
                                return KeptOpen::Stream(stream);
                            }
                            Ok(Err(refusal)) => return KeptOpen::Refused(refusal),
                            Err(e) if e.early_out => {
                                mux.close().await;
                                return KeptOpen::Lost(e.why);
                            }
                            Err(e) => {
                                mux.close().await;
                                why = e.why;
                                continue;
                            }
                        }
                    }
                }
            };
            let asked = Instant::now();
            // No early bytes: past `KEPT_HEDGE` of silence a fresh circuit races the old one
            // (`hub_carrier_kept_hedge.rs`).
            let opened = if early.is_empty() {
                match self.open_or_replace(&mux, &slot, daemon, lane, path, hello.clone()).await {
                    hedge::Hedged::Old(opened) => opened,
                    hedge::Hedged::Replaced => continue,
                    hedge::Hedged::Failed(e) => {
                        mux.close().await;
                        return KeptOpen::Failed(e);
                    }
                }
            } else {
                mux.open(hello.clone(), early, self.timings.handshake).await
            };
            *report = DialReport {
                kept: true,
                circuit: None,
                stream: asked.elapsed(),
                via: direct::Via::Hub,
                early: early.len(),
            };
            // Alive, but its service never answered the open: one fresh circuit for this dial
            // (the caller's plain dial), the kept circuit and its other streams left as they are.
            if unanswered_retries(&hello, early, &opened) {
                tracing::info!(
                    "hub carrier: a kept circuit's open went unanswered; dialing a fresh circuit"
                );
                return KeptOpen::Plain(UNANSWERED_FRESH.into());
            }
            if matches!(opened, Ok(Ok(_))) {
                crate::gauges::carrier::global().kept_stream(report.stream);
                record_call(lane, true);
            }
            match opened {
                Ok(Ok(stream)) => return KeptOpen::Stream(stream),
                Ok(Err(refusal)) => return KeptOpen::Refused(refusal),
                Err(e) if e.early_out => {
                    tracing::info!(
                        "hub carrier: a kept circuit failed after a stream's first bytes left \
                         ({}); not sent again",
                        e.why
                    );
                    mux.close().await;
                    return KeptOpen::Lost(e.why);
                }
                Err(e) => {
                    let e = e.why;
                    tracing::info!(
                        "hub carrier: a kept circuit failed under a dial ({e}); opening it again"
                    );
                    mux.close().await;
                    why = e;
                }
            }
        }
        KeptOpen::Plain(format!("the kept circuit failed twice: {why}"))
    }

    /// The direct path's answer for a dial to `daemon` (`hub_carrier_direct.rs`), when it
    /// decides it: a stream on the kept direct circuit, or the far machine's own refusal. None
    /// (no direct address, or the path failed, which holds the machine off it a while): the
    /// relay.
    pub(super) async fn direct_open(
        &self,
        daemon: &str,
        lane: CircuitLane,
        hello: Bytes,
        early: &[u8],
        report: &mut DialReport,
    ) -> Option<KeptOpen> {
        // A private route first; else a punched connection (`hub_carrier_punch.rs`), which a
        // first dial never waits for: it starts one and rides the relay.
        // A bulk dial may ride the calls lane's punched circuit (`PUNCHED_LANE`).
        let (path, lane) = match self.direct_address(daemon).await {
            Some(address) => (Path::Direct(address), lane),
            None => self.punch_path(daemon, lane)?,
        };
        let address = path;
        let miss = |carrier: &Self| match path {
            Path::Punched => carrier.direct.punch.miss(daemon),
            _ => carrier.direct.miss(daemon),
        };
        match self.kept_open(daemon, lane, hello, early, report, path).await {
            KeptOpen::Stream(stream) => {
                report.via = direct::Via::Direct;
                Some(KeptOpen::Stream(stream))
            }
            KeptOpen::Refused(refusal) if refusal.reason != "service.unknown" => {
                Some(KeptOpen::Refused(refusal))
            }
            // The far service may have read the early bytes: no relay dial repeats them.
            KeptOpen::Lost(why) => {
                tracing::info!("hub carrier direct: {address:?} failed ({why}) after early bytes");
                miss(self);
                Some(KeptOpen::Lost(why))
            }
            KeptOpen::Refused(refusal) => {
                tracing::debug!("hub carrier direct: {address:?} refused: {refusal}; the relay");
                miss(self);
                *report = DialReport::default();
                None
            }
            KeptOpen::Failed(why) | KeptOpen::Plain(why) => {
                tracing::info!("hub carrier direct: {address:?} failed ({why}); the relay");
                miss(self);
                *report = DialReport::default();
                None
            }
        }
    }

    /// Open the `lane` kept circuit to `daemon` on the punched connection that just connected,
    /// while the far side still waits for its handshake. The far side's acceptor gives a punched
    /// connection `timings.handshake` (10 s) and drops it unhandshaken. Parked for the next dial,
    /// which on a kept lane whose relay circuit is live comes minutes later, it was dead by then:
    /// the far side logged "a circuit's handshake took over 10000 ms; dropped", the dial's open
    /// failed, the miss held the machine off the punch (doubling to an hour), and every call rode
    /// the relay although the punch had connected.
    pub(super) async fn keep_punched(&self, daemon: &str, lane: CircuitLane) {
        let slot = self.direct.kept.slot(daemon, lane);
        let mut kept = slot.lock().await;
        if kept.live.as_ref().is_some_and(|mux| !mux.is_closed()) {
            // Drop any newly parked punched socket immediately instead of leaving it idle until
            // `PENDING_KEEP` while the far answerer waits out its handshake timeout.
            drop(self.direct.punch.take_pending(daemon, lane));
            return;
        }
        // A dial that took the punched connection first opened it already.
        let (mux, said, _stages) = match self.open_kept(daemon, lane, Path::Punched).await {
            Ok(opened) => opened,
            Err(e) => {
                tracing::info!("hub carrier punch: {daemon}'s kept circuit not opened now ({e})");
                return;
            }
        };
        match crate::timeout(self.timings.handshake, said).await {
            Ok(Ok(Ok(()))) => {
                tracing::info!("hub carrier punch: {daemon}'s {} circuit kept direct", lane.name());
                self.stats.kept_circuits.fetch_add(1, Ordering::Relaxed);
                if kept.held {
                    mux.hold();
                }
                kept.live = Some(mux);
                kept.path = Some(Path::Punched);
                kept.reopen_at = None;
                kept.saved_since = None;
            }
            _ => {
                mux.close().await;
                self.direct.punch.miss(daemon);
            }
        }
    }

    /// The iroh path's answer for a dial to `daemon` (`hub_carrier_iroh.rs`), once its kept
    /// circuit is open: a stream on it, or the far machine's own refusal. None (iroh off, the
    /// circuit still opening beside this dial, or the path failed, which holds the machine off
    /// it a while): the relay.
    pub(super) async fn iroh_open(
        &self,
        daemon: &str,
        lane: CircuitLane,
        hello: Bytes,
        early: &[u8],
        report: &mut DialReport,
    ) -> Option<KeptOpen> {
        if !self.iroh_ready(daemon, lane).await {
            return None;
        }
        match self.kept_open(daemon, lane, hello, early, report, Path::Iroh).await {
            KeptOpen::Stream(stream) => {
                report.via = self.iroh.via(daemon);
                Some(KeptOpen::Stream(stream))
            }
            KeptOpen::Refused(refusal) if refusal.reason != "service.unknown" => {
                Some(KeptOpen::Refused(refusal))
            }
            KeptOpen::Lost(why) => {
                tracing::info!("hub carrier iroh: failed ({why}) after early bytes");
                self.iroh.miss(daemon);
                Some(KeptOpen::Lost(why))
            }
            KeptOpen::Refused(refusal) => {
                tracing::debug!("hub carrier iroh: refused: {refusal}; the relay");
                self.iroh.service_off(daemon);
                *report = DialReport::default();
                None
            }
            KeptOpen::Failed(why) | KeptOpen::Plain(why) => {
                tracing::info!("hub carrier iroh: failed ({why}); the relay");
                self.iroh.miss(daemon);
                *report = DialReport::default();
                None
            }
        }
    }

    /// Open a kept circuit to `daemon`: a circuit whose first record is the `mux` hello, its
    /// dialer's end running. The answer comes on `said` (a machine whose acpmux predates kept
    /// circuits refuses it, `service.unknown`, and closes the circuit).
    pub(super) async fn open_kept(
        &self,
        daemon: &str,
        lane: CircuitLane,
        path: Path,
    ) -> Result<(Arc<mux::Mux>, mux::HelloAnswer, DialStages), String> {
        crate::gauges::bump(&crate::gauges::links().hub_kept_dials);
        let (secure, stages) = match path {
            Path::Relay => self.open_circuit(daemon).await?,
            Path::Direct(address) => self.open_direct(daemon, address).await?,
            Path::Iroh => self.open_iroh(daemon).await?,
            Path::Punched => self.open_punched(daemon, lane).await?,
        };
        secure.send(mux::mux_hello()).await.map_err(|e| e.to_string())?;
        let (mux, said) = mux::start_dialer(
            Box::new(secure),
            self.stats.clone(),
            Arc::downgrade(&self.alive),
            self.timings.keepalive,
            self.timings.kept_idle,
        );
        if stages.fell_back {
            mux.fell_back(kept_fallback::REHOME_FIRST);
        }
        Ok((mux, said, stages))
    }

    /// Keep every kept circuit open (Leo, 2026-11-25: "small, chatty calls stay on whichever
    /// machine holds the files, batched over one always-open connection, never a new connection
    /// per call"): every [`REOPEN_SCAN`], open again each kept circuit that ended under this
    /// carrier (the far machine restarted, the relay or the hub dropped it, the keepalive heard
    /// nothing), rather than leave the next dial a whole new circuit (0.5 to 0.9 s against a
    /// stream's 0.07 s). Ends with the carrier. A circuit closed on purpose (no stream for
    /// `kept_idle`) is not opened again, and one whose machine stays away is given up once it
    /// would have idled out anyway.
    pub fn keep_reopening(self: &Arc<Self>) {
        let carrier = Arc::downgrade(self);
        mux::spawn_reopening(async move {
            loop {
                tokio::time::sleep(REOPEN_SCAN).await;
                let Some(carrier) = carrier.upgrade() else { return };
                carrier.reopen_closed().await;
            }
        });
    }

    /// One pass of [`Self::keep_reopening`]: every machine at once, each slot locked while its
    /// circuit opens, so a dial to that machine waits on this open rather than racing it.
    pub async fn reopen_closed(&self) -> usize {
        // While this VM is pausing (`pause_quiet.rs`), never reopen closed dialer circuits:
        // outbound handshakes mid-pause prep would leave sockets open to wake the frozen VM.
        if crate::pause_quiet::quiet() {
            return 0;
        }
        // Machines with nothing kept go first, so the map is only those with something to keep.
        self.kept.prune();
        self.direct.kept.prune();
        self.iroh.kept.prune();
        let slots: Vec<_> = self
            .kept
            .to_reopen()
            .into_iter()
            .chain(self.direct.kept.to_reopen())
            .chain(self.iroh.kept.to_reopen())
            .collect();
        let opened =
            futures::future::join_all(slots.into_iter().map(|(daemon, lane, slot)| async move {
                self.reopen(&daemon, lane, &slot).await
            }))
            .await;
        // A live circuit on a fallback relay, due a try at moving back: one pass, beside the
        // reopens (`hub_carrier_kept_fallback.rs`).
        let moved =
            futures::future::join_all(self.kept.to_rehome().into_iter().map(
                |(daemon, lane, slot)| async move { self.rehome(&daemon, lane, &slot).await },
            ))
            .await;
        opened.into_iter().chain(moved).filter(|opened| *opened).count()
    }

    pub(super) async fn reopen(
        &self,
        daemon: &str,
        lane: CircuitLane,
        slot: &tokio::sync::Mutex<mux::Kept>,
    ) -> bool {
        let mut kept = slot.lock().await;
        // The quiet time of what is to open: a circuit that ended under this carrier, or one
        // from before its restart that did not open at start.
        let quiet = match kept.live.clone() {
            Some(old) if old.wants_reopen() => old.quiet_for(),
            None if kept.saved_waiting() => {
                kept.saved_since.map_or(Duration::MAX, |at| at.elapsed())
            }
            _ => return false,
        };
        if kept.reopen_at.is_some_and(|at| Instant::now() < at) {
            return false;
        }
        let Some(path) = kept.path else { return false };
        if matches!(path, Path::Punched) {
            // A punched circuit cannot be reopened without a fresh offer and simultaneous open;
            // forward any clean far-close signal to punch churn tracking and clear the slot so the
            // reopen loop never retries `open_punched` into "no punched connection waits".
            if kept.live.as_ref().is_some_and(|mux| mux.is_closed() && mux.far_closed()) {
                self.direct.punch.far_closed(daemon, lane);
            }
            kept.live = None;
            kept.saved_since = None;
            kept.reopen_at = None;
            return false;
        }
        if quiet >= self.timings.kept_idle {
            kept.live = None;
            kept.saved_since = None;
            return false;
        }
        if matches!(path, Path::Relay)
            && let Some(rem) = self.capacity.remaining(daemon, lane, Instant::now())
        {
            kept.reopen_at = Some(Instant::now() + rem);
            return false;
        }
        let why = match self.open_kept(daemon, lane, path).await {
            Ok((mux, said, _)) => match crate::timeout(self.timings.handshake, said).await {
                Ok(Ok(Ok(()))) => {
                    if matches!(path, Path::Relay) {
                        self.capacity.record_success(daemon, lane);
                    }
                    self.stats.kept_circuits.fetch_add(1, Ordering::Relaxed);
                    self.stats.kept_reopens.fetch_add(1, Ordering::Relaxed);
                    tracing::info!(daemon, ?path, "hub carrier: opened a kept circuit again");
                    if kept.held {
                        mux.hold();
                    }
                    mux.preserve_quiet(quiet);
                    kept.live = Some(mux);
                    kept.saved_since = None;
                    kept.reopen_at = None;
                    kept.reopen_wait = Duration::ZERO;
                    return true;
                }
                Ok(Ok(Err(refusal))) => {
                    mux.close().await;
                    kept.live = None;
                    kept.saved_since = None;
                    kept.no_mux_until = Some(Instant::now() + mux::NO_MUX_ASK_AGAIN);
                    tracing::info!(
                        daemon,
                        "hub carrier: the machine keeps no circuits now: {refusal}"
                    );
                    return false;
                }
                Ok(Err(_)) | Err(_) => {
                    mux.close().await;
                    mux.ended().unwrap_or_else(|| "no answer to the `mux` hello".into())
                }
            },
            Err(e) => {
                if matches!(path, Path::Relay) && capacity::capacity_refusal(&e) {
                    self.capacity.record_refusal(
                        daemon,
                        lane,
                        &capacity::CAPACITY_WAITS,
                        Instant::now(),
                    );
                }
                e
            }
        };
        kept.reopen_wait =
            (kept.reopen_wait * 2).clamp(mux::REOPEN_BACKOFF_MIN, mux::REOPEN_BACKOFF_MAX);
        kept.reopen_at = Some(Instant::now() + kept.reopen_wait);
        tracing::debug!(
            daemon,
            "hub carrier: a kept circuit did not open again ({why}); next try in {:?}",
            kept.reopen_wait
        );
        false
    }

    /// `false` answers a kept circuit's hello as an acpmux that predates kept circuits does
    /// (`service.unknown`), so a test can check that a dialer falls back to plain circuits.
    #[doc(hidden)]
    pub fn serve_kept_circuits(&self, on: bool) {
        self.serves_kept.store(on, Ordering::SeqCst);
    }

    /// `false` dials and serves acpmux links as a daemon from before they rode kept circuits:
    /// dials go plain with no hello, and a kept circuit's acpmux stream is refused
    /// `service.unknown`. Tests use it to check that new and old daemons still talk both ways.
    #[doc(hidden)]
    pub fn acpmux_streams(&self, on: bool) {
        self.acpmux_streams.store(on, Ordering::SeqCst);
    }

    /// Whether a kept circuit to `daemon` is open now, and how many streams ride its kept
    /// circuits (the cheap one and the bulk one).
    pub fn kept_streams(&self, daemon: &str) -> Option<usize> {
        let live = self.kept.live(daemon);
        (!live.is_empty()).then(|| live.iter().map(|mux| mux.streams()).sum())
    }

    /// How many kept circuits to `daemon` are open now (at most one per lane).
    pub fn kept_circuits(&self, daemon: &str) -> usize {
        self.kept.live(daemon).len()
    }

    /// Cut the kept circuit to `daemon` under its streams, as a relay drop would (tests, and a
    /// caller that knows the path changed).
    pub async fn cut_kept(&self, daemon: &str) -> bool {
        let live = self.kept.live(daemon);
        for mux in &live {
            mux.close().await;
        }
        !live.is_empty()
    }

    /// A link to `daemon` that rode a kept circuit ended after `silent` with no byte in (a peer
    /// link dropped for silence): close each kept circuit to `daemon` that heard nothing in that
    /// window either. The link pinged across it the whole time, so it is dead, and the redial
    /// opens a fresh circuit at once instead of spending [`mux::ANSWER_SUSPECT`] on an OPEN that
    /// cannot be answered. A circuit that heard anything in the window (another stream's bytes,
    /// a keepalive PONG) is alive and kept. Under `ANSWER_SUSPECT` of silence the link proved no
    /// more than an OPEN would, so nothing is closed. Returns how many circuits it closed.
    pub async fn close_kept_silent_for(&self, daemon: &str, silent: Duration) -> usize {
        if silent < mux::ANSWER_SUSPECT {
            return 0;
        }
        let dead: Vec<_> = [&self.kept, &self.direct.kept, &self.iroh.kept]
            .into_iter()
            .flat_map(|kept| kept.silent_for(daemon, silent))
            .collect();
        for mux in &dead {
            tracing::info!(
                "hub carrier: a link on a kept circuit heard nothing for {}ms, nor did the circuit; closing it so the redial opens a new one",
                silent.as_millis()
            );
            mux.close().await;
        }
        dead.len()
    }

    /// [`Self::dial`] for a replacement of a link that heard nothing for `silent`: a plain
    /// circuit of its own when a kept circuit to `daemon` heard nothing in that window either.
    /// That circuit's transport is the stalled one the silent link rides; a new stream on it
    /// would queue its OPEN, answer and replay behind the old stream's unread bytes (up to its
    /// window) and the transport's retransmits. The kept circuit stays open: the old link still
    /// reads on it until the replacement opens. Under [`mux::ANSWER_SUSPECT`] of silence this is
    /// [`Self::dial`].
    pub async fn dial_past_silent(
        &self,
        daemon: &str,
        silent: Duration,
    ) -> Result<HubStream, String> {
        let stalled = silent >= mux::ANSWER_SUSPECT
            && [&self.kept, &self.direct.kept, &self.iroh.kept]
                .into_iter()
                .any(|kept| !kept.silent_for(daemon, silent).is_empty());
        if !stalled {
            return self.dial(daemon).await;
        }
        tracing::info!(
            "hub carrier: a replacement for a link silent {}ms; its kept circuit heard nothing either, so the replacement opens a circuit of its own",
            silent.as_millis()
        );
        crate::gauges::bump(&crate::gauges::links().hub_plain_dials);
        let (secure, stages) = self.open_circuit(daemon).await?;
        stages.log(daemon, "plain past a silent kept circuit");
        record_call(CircuitLane::of(CircuitService::Acpmux), false);
        Ok(self.carry_plain(secure))
    }
}

/// Whether a kept circuit's open that came to `opened` is dialed once more on a fresh circuit.
/// Only when the far service never answered at all ([`mux::UNANSWERED`]): no refusal, no error,
/// no admission. Only with no early bytes, so nothing the stream sent can reach the service
/// twice. And only for a service whose admission asks no person (the acpmux listener, echo, the
/// iroh address, a punch's offer): a fresh open of any other service could ask the far
/// machine's owner for consent a second time, so its unanswered open stays the dial's answer.
pub(super) fn unanswered_retries(
    hello: &[u8],
    early: &[u8],
    opened: &Result<Result<HubStream, ServiceRefusal>, mux::OpenFailed>,
) -> bool {
    let unanswered = matches!(
        opened,
        Ok(Err(refusal)) if refusal.reason == "service.bad_answer" && refusal.message == mux::UNANSWERED
    );
    unanswered
        && early.is_empty()
        && matches!(
            named_service(hello),
            Some(Ok(CircuitService::Acpmux
                | CircuitService::Echo
                | CircuitService::IrohAddr
                | CircuitService::DirectOffer))
        )
}

/// Why a dial left its kept circuit for a fresh one after [`unanswered_retries`].
pub(super) const UNANSWERED_FRESH: &str = "the kept circuit's open went unanswered";
