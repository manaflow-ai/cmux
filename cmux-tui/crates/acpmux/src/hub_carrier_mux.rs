//! One kept, multiplexed circuit per machine pair (`HubCarrier::dial_service`). Leo, 2026-11-23:
//! "we should make our own better ssh."
//!
//! A named-service dial (`_acpmux/remote.pipe`, `tools/carrier-pipe`, a session circuit) used to
//! open a whole new circuit every time: a platform ticket call, a relay allocation, the far
//! machine joining, Noise XX, then the service hello and its answer. Now the first such dial to a
//! machine opens one circuit whose hello names the `mux` service, and the daemon keeps it. Each
//! dial after that is a new stream on it: one OPEN record carrying the service hello, one ANSWER
//! back, so a second dial to the same machine costs about one relay round trip. Twenty dials at
//! once share the one circuit (the first opens it, the rest wait on that open, not on twenty).
//!
//! Wire (each one Noise record on the circuit): `kind u8`, `stream u32` big-endian, payload.
//! - OPEN (dialer's odd ids): the service hello a plain circuit's first record would carry.
//! - ANSWER: the hello's answer record (`{"ok":true}` or the refusal), as on a plain circuit.
//! - DATA: stream bytes. WINDOW: `u32` bytes the receiver wrote on, the sender's credit back.
//!   Each stream starts with [`WINDOW_BYTES`] of credit, so a slow reader stalls only its stream
//!   and the bytes held for it stay bounded.
//! - FIN: the sender is done writing (a half close, as TCP's). RESET: the stream ends now.
//! - PING / PONG (stream 0): the dialer's keepalive. A PONG whose payload is [`PAUSING_NOTE`],
//!   sent unasked by the serving machine just before its VM pauses (`_acpmux/watchdog_hold`,
//!   [`announce_pausing`]), tells the dialer to send nothing more on the circuit and not to reopen
//!   it if it ends, until a real dial needs it: every packet resumes a paused Freestyle VM. Any
//!   other record from the far side clears it. An older dialer reads it as a PONG and ignores it.
//!
//! Liveness is by event. The circuit is dropped when the relay or the far machine closes it, when
//! a record does not parse, when the dialer's keepalive hears nothing for two periods, and when
//! an OPEN gets no answer and nothing else came back after it (the dialer sends a PING with every
//! OPEN, so a slow admission on a live circuit is told apart from a dead one). The next dial then
//! opens a new kept circuit, once; past that it takes the plain path. A circuit with no stream
//! for [`Timings::kept_idle`] closes itself.
//!
//! A machine whose acpmux predates this answers the `mux` hello `service.unknown` (its
//! `named_service` knows no such service): that dial takes a plain circuit, and the carrier dials
//! that machine the plain way, asking again only after [`NO_MUX_ASK_AGAIN`]. No plain circuit
//! is dialed beside the ask: a service hello can ask the far owner for consent, once per dial.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant};

use bytes::{BufMut, Bytes, BytesMut};
use cmux_remote::link::FrameLink;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{Notify, Semaphore, mpsc, oneshot};

use super::{
    CHUNK_BYTES, DUPLEX_BYTES, HubStream, Incoming, SERVICE_HELLO, ServiceRefusal, Stats,
    connect_session, named_service, read_service_answer, service_answer,
};
use super::{CircuitLane as Lane, CircuitService, broker};

const OPEN: u8 = 1;
const ANSWER: u8 = 2;
const DATA: u8 = 3;
const WINDOW: u8 = 4;
const FIN: u8 = 5;
const RESET: u8 = 6;
const PING: u8 = 7;
const PONG: u8 = 8;
const HEADER: usize = 5;

#[path = "hub_carrier_quiet.rs"]
mod quiet;
#[cfg(test)]
pub(crate) use quiet::IDLE_KEEPALIVE;
#[cfg(all(test, acpmux_tests_rest))]
use quiet::close_idle_dialers;
pub(crate) use quiet::{
    KeepaliveTick, PAUSING_NOTE, announce_pausing, close_idle_dialer_circuits, keepalive_tick,
};
use quiet::{dialing, serving};

/// The refusal of an acpmux stream by a daemon that handed its listeners to the one replacing it
/// (RFD 0082 path 5). Its kept circuit closes once that daemon registered the slot.
pub(crate) const HANDED_OVER: &str = "service.handed_over";

/// Each stream's credit: bytes a sender may have in flight before the receiver wrote them on.
pub(crate) const WINDOW_BYTES: u32 = 256 * 1024;
/// The service a kept circuit's hello names.
pub(crate) const MUX_SERVICE: &str = "mux";
/// How long a machine that answered the `mux` hello `service.unknown` is dialed the plain way
/// before it is asked again (its acpmux may have updated since).
pub(crate) const NO_MUX_ASK_AGAIN: Duration = Duration::from_secs(600);
/// How long an OPEN waits for its answer before the circuit is suspected: past it, the circuit
/// counts as dead only if nothing at all came back since the OPEN (its PING's PONG included).
pub(crate) const ANSWER_SUSPECT: Duration = Duration::from_secs(3);

/// The refusal an OPEN comes to when its circuit is alive (it heard the far machine after the
/// OPEN left) but the far service never answered it before the dial's wait ran out: nothing was
/// admitted, nothing refused, and the stream was reset unread.
pub(crate) const UNANSWERED: &str = "the machine did not answer the service hello in time";

/// The owner of every kept circuit's tasks. Each ends on its own: a stream when both its
/// directions end or it is reset, a circuit's reader when the circuit ends, its keepalive when
/// the circuit closes or the carrier that kept it is gone.
fn scope() -> &'static cmux_scope::Scope {
    static SCOPE: std::sync::OnceLock<cmux_scope::Scope> = std::sync::OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("hub carrier kept circuits"))
}

/// The hello record of a kept circuit.
pub(crate) fn mux_hello() -> Bytes {
    let mut record = SERVICE_HELLO.to_vec();
    record.extend_from_slice(
        serde_json::json!({"service": MUX_SERVICE, "version": 1}).to_string().as_bytes(),
    );
    Bytes::from(record)
}

/// Whether a circuit's first record asks for a kept, multiplexed circuit.
pub(crate) fn is_mux_hello(first: &[u8]) -> bool {
    first.strip_prefix(SERVICE_HELLO).is_some_and(|body| {
        serde_json::from_slice::<serde_json::Value>(body).is_ok_and(|hello| {
            hello.get("service").and_then(serde_json::Value::as_str) == Some(MUX_SERVICE)
        })
    })
}

fn record(kind: u8, id: u32, payload: &[u8]) -> Bytes {
    let mut out = BytesMut::with_capacity(HEADER + payload.len());
    out.put_u8(kind);
    out.put_u32(id);
    out.put_slice(payload);
    out.freeze()
}

fn parse(record: &Bytes) -> Option<(u8, u32, Bytes)> {
    let kind = *record.first()?;
    let id = u32::from_be_bytes(record.get(1..HEADER)?.try_into().ok()?);
    Some((kind, id, record.slice(HEADER..)))
}

enum Event {
    Data(Bytes),
    Fin,
}

struct Entry {
    events: mpsc::UnboundedSender<Event>,
    credit: Arc<Semaphore>,
    answer: Option<oneshot::Sender<Result<(), ServiceRefusal>>>,
    /// `gauges.links.keptStreamsOpen`, given back when the stream leaves the circuit.
    _open: crate::gauges::Held,
}

/// Which end of a kept circuit this is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Role {
    Dialer,
    Server,
}

/// One kept circuit and its streams.
pub(crate) struct Mux {
    link: Arc<dyn FrameLink>,
    role: Role,
    streams: Mutex<HashMap<u32, Entry>>,
    next: AtomicU32,
    closed: AtomicBool,
    closing: Notify,
    /// When the last record came in, any kind.
    heard: Mutex<Instant>,
    /// When the last stream ended (or the circuit opened), for the idle close.
    quiet_since: Mutex<Instant>,
    stats: Arc<Stats>,
    /// The dialer's: where the answer to its `mux` hello goes, the circuit's first record back.
    hello: Mutex<Option<oneshot::Sender<Result<(), ServiceRefusal>>>>,
    /// Why the circuit ended before its `mux` hello was answered (the far machine's welcome
    /// refusal, say), for the dialer's error.
    ended: Mutex<Option<String>>,
    /// `gauges.links.hubKeptOpen`: given back at `close`, or when the circuit drops unclosed.
    open: Mutex<Option<crate::gauges::Held>>,
    /// Cleared when the dialer closed the circuit on purpose (no stream for `kept_idle`, its
    /// carrier gone): any other end (the far machine restarted, the relay or the hub dropped it,
    /// the keepalive heard nothing) has the carrier open it again at once (`reopen_closed`).
    reopen: AtomicBool,
    /// A held circuit (`hub_carrier_hold.rs`): it never idles out, so the next dial to the
    /// machine is a stream on it however long nobody dialed.
    held: AtomicBool,
    /// The dialer's: the far machine said it is pausing ([`PAUSING_NOTE`]) and nothing came from
    /// it since. No keepalive goes out, and a close does not reopen the circuit.
    far_pausing: AtomicBool,
    /// The far machine closed the circuit (its end of the link ended cleanly: its acpmux
    /// stopped or restarted, or it closed the circuit itself), as against a link that failed
    /// (silence, a timeout, a relay drop). A close that reached this machine says the path
    /// carried it, so a punched circuit that ended so is no sign the punch did not last
    /// (`punch::Punches::far_closed`).
    far_closed: AtomicBool,
    /// The dialer's: the circuit rode a fallback relay ([`super::DialStages::fell_back`]), and
    /// when to try moving it back onto the first in its dial order, with the wait after that
    /// (`hub_carrier_kept_fallback.rs`). `None`: it rides the first, nothing to move.
    rehome: Mutex<Option<(Instant, Duration)>>,
}

/// The most early bytes a stream open carries behind its OPEN ([`Mux::open`]): well inside a
/// stream's first window, so they never wait on credit.
pub(crate) const EARLY_BYTES: usize = 64 * 1024;
const _: () = assert!(EARLY_BYTES < WINDOW_BYTES as usize);

/// Why a stream open failed under it.
#[derive(Debug)]
pub(crate) struct OpenFailed {
    pub(crate) why: String,
    /// The stream's early bytes left this machine: the far service may have read and acted on
    /// them, so the dial must not be sent again on another circuit (a broker call that pushed
    /// or merged would run twice). The caller reports the failure instead.
    pub(crate) early_out: bool,
}

/// The answer to a kept circuit's `mux` hello.
pub(crate) type HelloAnswer = oneshot::Receiver<Result<(), ServiceRefusal>>;

impl Mux {
    fn new(link: Box<dyn FrameLink>, role: Role, stats: Arc<Stats>) -> Arc<Self> {
        Arc::new(Self {
            link: Arc::from(link),
            role,
            streams: Mutex::new(HashMap::new()),
            next: AtomicU32::new(1),
            closed: AtomicBool::new(false),
            closing: Notify::new(),
            heard: Mutex::new(Instant::now()),
            quiet_since: Mutex::new(Instant::now()),
            stats,
            hello: Mutex::new(None),
            ended: Mutex::new(None),
            open: Mutex::new(Some(crate::gauges::Held::on(&crate::gauges::links().hub_kept_open))),
            reopen: AtomicBool::new(role == Role::Dialer),
            held: AtomicBool::new(false),
            far_pausing: AtomicBool::new(false),
            far_closed: AtomicBool::new(false),
            rehome: Mutex::new(None),
        })
    }

    /// The circuit rides a fallback relay: try moving it back after `first`.
    pub(crate) fn fell_back(&self, first: Duration) {
        *self.rehome.lock().unwrap_or_else(|e| e.into_inner()) =
            Some((Instant::now() + first, first));
    }

    /// The circuit rides a fallback relay and its next try at moving back is due.
    pub(crate) fn rehome_due(&self) -> bool {
        !self.is_closed()
            && self
                .rehome
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .is_some_and(|(at, _)| Instant::now() >= at)
    }

    /// A try at moving back found the first relay still not carrying: the next try waits twice
    /// as long, up to `most`.
    pub(crate) fn rehome_later(&self, most: Duration) {
        let mut rehome = self.rehome.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((at, wait)) = rehome.as_mut() {
            *wait = (*wait * 2).clamp(Duration::from_millis(1), most);
            *at = Instant::now() + *wait;
        }
    }

    pub(crate) fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }

    /// How many streams ride the circuit now.
    pub(crate) fn streams(&self) -> usize {
        self.streams.lock().unwrap_or_else(|e| e.into_inner()).len()
    }

    /// How long since a record of any kind came in on this circuit.
    pub(crate) fn heard_age(&self) -> Duration {
        self.heard().elapsed()
    }

    /// Hold the circuit: no idle close and no idle give-up on reopen (`hub_carrier_hold.rs`).
    pub(crate) fn hold(&self) {
        self.held.store(true, Ordering::SeqCst);
    }

    pub(crate) fn is_held(&self) -> bool {
        self.held.load(Ordering::SeqCst)
    }

    /// How long the circuit has had no stream (since its last one ended, or it opened); zero
    /// while it is held.
    pub(crate) fn quiet_for(&self) -> Duration {
        if self.streams() > 0 || self.is_held() {
            return Duration::ZERO;
        }
        self.quiet_since.lock().unwrap_or_else(|e| e.into_inner()).elapsed()
    }

    /// Whether the far machine closed the circuit ([`Mux::far_closed`]'s field).
    pub(crate) fn far_closed(&self) -> bool {
        self.far_closed.load(Ordering::SeqCst)
    }

    /// Why the circuit ended before its `mux` hello was answered, if it did.
    pub(crate) fn ended(&self) -> Option<String> {
        self.ended.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Whether the circuit heard a record of any kind after `at`.
    pub(crate) fn heard_since(&self, at: Instant) -> bool {
        self.heard() > at
    }

    fn heard(&self) -> Instant {
        *self.heard.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Set when the circuit last heard a record (tests: a circuit silent for a while).
    #[cfg(test)]
    pub(crate) fn heard_at(&self, at: Instant) {
        *self.heard.lock().unwrap_or_else(|e| e.into_inner()) = at;
    }

    async fn send(&self, kind: u8, id: u32, payload: &[u8]) -> Result<(), String> {
        if self.is_closed() {
            return Err("the kept circuit closed".into());
        }
        self.link.send(record(kind, id, payload)).await.map_err(|e| e.to_string())
    }

    /// Close the circuit and end every stream on it (their readers see the end, their writers an
    /// error, an open waiting on its answer an error).
    /// Waits, at most `bound`, for the circuit to close: true once it has.
    pub(crate) async fn closed_within(&self, bound: Duration) -> bool {
        let closed = async {
            loop {
                let next = self.closing.notified();
                if self.is_closed() {
                    return;
                }
                next.await;
            }
        };
        // timeout: the caller's bound (`handover::HANDOVER_BOUND`).
        tokio::time::timeout(bound, closed).await.is_ok()
    }

    pub(crate) async fn close(&self) {
        if self.closed.swap(true, Ordering::SeqCst) {
            return;
        }
        let streams = std::mem::take(&mut *self.streams.lock().unwrap_or_else(|e| e.into_inner()));
        for entry in streams.into_values() {
            entry.credit.close();
        }
        self.open.lock().unwrap_or_else(|e| e.into_inner()).take();
        // A hello still waiting hears the close now, not at its timeout.
        self.hello.lock().unwrap_or_else(|e| e.into_inner()).take();
        self.closing.notify_waiters();
        let _ = self.link.close().await;
    }

    fn remove(&self, id: u32) {
        let mut streams = self.streams.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = streams.remove(&id) {
            entry.credit.close();
        }
        if streams.is_empty() {
            *self.quiet_since.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now();
        }
    }

    fn register(
        &self,
        id: u32,
        answer: Option<oneshot::Sender<Result<(), ServiceRefusal>>>,
    ) -> Option<(mpsc::UnboundedReceiver<Event>, Arc<Semaphore>)> {
        let (events, received) = mpsc::unbounded_channel();
        let credit = Arc::new(Semaphore::new(WINDOW_BYTES as usize));
        let mut streams = self.streams.lock().unwrap_or_else(|e| e.into_inner());
        // Checked under the lock `close` takes the streams under: none is added after it.
        if self.is_closed() || streams.contains_key(&id) {
            return None;
        }
        let _open = crate::gauges::Held::on(&crate::gauges::links().kept_streams_open);
        streams.insert(id, Entry { events, credit: credit.clone(), answer, _open });
        Some((received, credit))
    }

    /// Read the circuit's records until it ends, then close it. `incoming` (the serving side)
    /// answers each OPEN.
    async fn read(self: Arc<Self>, incoming: Option<Serving>) {
        loop {
            let record = match self.link.receive().await {
                Ok(Some(record)) => record,
                Ok(None) => {
                    self.far_closed.store(true, Ordering::SeqCst);
                    self.end_before_hello("the machine closed the circuit before answering");
                    break;
                }
                Err(e) => {
                    tracing::info!(role = ?self.role, "hub carrier: a kept circuit ended: {e}");
                    self.end_before_hello(&e.to_string());
                    break;
                }
            };
            *self.heard.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now();
            let hello = self.hello.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(hello) = hello {
                let answer = read_service_answer(&record);
                let refused = answer.is_err();
                let _ = hello.send(answer);
                if refused {
                    break;
                }
                continue;
            }
            let Some((kind, id, payload)) = parse(&record) else { break };
            if self.role == Role::Dialer {
                let pausing = kind == PONG && id == 0 && payload.as_ref() == PAUSING_NOTE;
                if self.far_pausing.swap(pausing, Ordering::SeqCst) != pausing {
                    tracing::info!(
                        pausing,
                        "hub carrier: the far machine of a kept circuit {}",
                        if pausing { "is pausing: no keepalive to it" } else { "is back" }
                    );
                }
            }
            match kind {
                PING => {
                    if self.send(PONG, 0, &[]).await.is_err() {
                        break;
                    }
                }
                PONG => {}
                OPEN => {
                    // Only the dialer opens streams, on odd ids.
                    let Some(Serving { incoming, from, seat }) = incoming.as_ref() else { break };
                    if id % 2 == 0 {
                        break;
                    }
                    let Some(place) = incoming.carrier.stream_place(seat) else {
                        let refusal = ServiceRefusal::new(
                            "service.busy",
                            "this machine holds as many streams from the asking machine as it takes",
                        );
                        if self.send(ANSWER, id, &service_answer(&Err(refusal))).await.is_err() {
                            break;
                        }
                        continue;
                    };
                    let Some((events, credit)) = self.register(id, None) else { break };
                    let mux = self.clone();
                    let (incoming, from, seat) = (incoming.clone(), from.clone(), seat.clone());
                    scope().spawn_named("hub carrier kept stream (serving)", async move {
                        let _place = place;
                        // An ended circuit ends its streams where they stand: one that waits to
                        // write to a service here would not hear the circuit close.
                        tokio::select! {
                            biased;
                            _ = seat.ended() => {}
                            () = mux.serve_open(incoming, from, id, payload, events, credit) => {}
                        }
                    });
                }
                ANSWER => {
                    let answer = read_service_answer(&payload);
                    let waiting = self
                        .streams
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .get_mut(&id)
                        .and_then(|entry| entry.answer.take());
                    let refused = answer.is_err();
                    if let Some(waiting) = waiting {
                        let _ = waiting.send(answer);
                    }
                    if refused {
                        self.remove(id);
                    }
                }
                DATA | FIN => {
                    let streams = self.streams.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(entry) = streams.get(&id) {
                        let event = if kind == DATA { Event::Data(payload) } else { Event::Fin };
                        let _ = entry.events.send(event);
                    }
                }
                WINDOW => {
                    let Some(granted) = payload.get(..4).and_then(|b| b.try_into().ok()) else {
                        break;
                    };
                    let granted = u32::from_be_bytes(granted) as usize;
                    let streams = self.streams.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(entry) = streams.get(&id) {
                        // A peer granting past the window is broken; the credit stays bounded.
                        let room = (WINDOW_BYTES as usize)
                            .saturating_sub(entry.credit.available_permits());
                        entry.credit.add_permits(granted.min(room));
                    }
                }
                RESET => self.remove(id),
                _ => break,
            }
        }
        self.close().await;
    }

    /// Keep why the circuit ended when its `mux` hello is still unanswered: a pipelined
    /// handshake's refusal (`not one of this person's machines`) arrives as the first receive's
    /// error, and the dialer reports it rather than a hello timeout.
    fn end_before_hello(&self, why: &str) {
        if self.hello.lock().unwrap_or_else(|e| e.into_inner()).is_some() {
            *self.ended.lock().unwrap_or_else(|e| e.into_inner()) = Some(why.to_owned());
        }
    }

    /// The serving side of one OPEN: admit the service as a plain circuit's hello is admitted,
    /// answer, then carry the stream.
    async fn serve_open(
        self: Arc<Self>,
        incoming: Arc<Incoming>,
        from: Option<String>,
        id: u32,
        hello: Bytes,
        events: mpsc::UnboundedReceiver<Event>,
        credit: Arc<Semaphore>,
    ) {
        let named = named_service(&hello).unwrap_or_else(|| {
            Err(ServiceRefusal::new("service.unknown", "a kept circuit's stream named no service"))
        });
        let refuse = |refusal: ServiceRefusal| {
            let mux = self.clone();
            async move {
                tracing::info!("hub carrier: a kept circuit's stream was refused: {refusal}");
                let _ = mux.send(ANSWER, id, &service_answer(&Err(refusal))).await;
                mux.remove(id);
            }
        };
        match named {
            Ok(CircuitService::CmuxTui { port }) => match incoming.cmux_tui(port).await {
                Ok(local) => self.carry_admitted(id, local, events, credit).await,
                Err(refusal) => refuse(refusal).await,
            },
            Ok(CircuitService::CmuxTuiResume { port }) => {
                match resume::open(&incoming, from, port).await {
                    Ok((local, serving)) => {
                        tokio::join!(serving, self.carry_admitted(id, local, events, credit));
                    }
                    Err(refusal) => refuse(refusal).await,
                }
            }
            Ok(CircuitService::CmuxTuiSession) => {
                let local = match incoming.admit_session(from).await {
                    Ok((socket, place)) => match connect_session(&socket).await {
                        Ok(local) => Ok((local, place)),
                        Err(e) => Err(ServiceRefusal::new(
                            "service.unreachable",
                            format!("this machine's cmux-tui session is not running: {e}"),
                        )),
                    },
                    Err(refusal) => Err(refusal),
                };
                match local {
                    Ok((local, place)) => tokio::select! {
                        biased;
                        () = place.withdrawn() => {
                            tracing::info!(
                                target: "audit",
                                "hub carrier: a session stream was ended: its consent is off"
                            );
                            let _ = self.send(RESET, id, &[]).await;
                            self.remove(id);
                        }
                        () = self.clone().carry_admitted(id, local, events, credit) => {}
                    },
                    Err(refusal) => refuse(refusal).await,
                }
            }
            Ok(CircuitService::MachineCall) => match incoming.machine_call(from).await {
                Ok(local) => self.carry_admitted(id, local, events, credit).await,
                Err(refusal) => refuse(refusal).await,
            },
            Ok(CircuitService::Echo) => {
                self.carry_admitted(id, super::echo_stream(), events, credit).await
            }
            Ok(CircuitService::LaneGhBrokerResume { .. }) => {
                match resume::open_broker(incoming.carrier.lane_gh_broker_gate(), from).await {
                    Ok((local, serving)) => {
                        tokio::join!(serving, self.carry_admitted(id, local, events, credit));
                    }
                    Err(refusal) => refuse(refusal).await,
                }
            }
            Ok(CircuitService::LaneGhBroker) => {
                match broker::open(incoming.carrier.lane_gh_broker_gate(), from).await {
                    Ok(local) => self.carry_admitted(id, local, events, credit).await,
                    Err(refusal) => refuse(refusal).await,
                }
            }
            // A punch's candidates (`hub_carrier_punch.rs`): served while this machine listens
            // for punched connections, else refused as a daemon from before it refuses it.
            Ok(CircuitService::DirectOffer) if incoming.carrier.punch_listening() => {
                let (ours, theirs) = tokio::io::duplex(super::DUPLEX_BYTES);
                let carrier = incoming.carrier.clone();
                tokio::join!(
                    carrier.serve_offer(theirs),
                    self.carry_admitted(id, ours, events, credit)
                );
            }
            Ok(CircuitService::DirectOffer) => {
                refuse(ServiceRefusal::new("service.unknown", "no such service")).await
            }
            Ok(CircuitService::TransferSource) => match incoming.transfer(from).await {
                Ok((local, serving)) => {
                    tokio::join!(serving, self.carry_admitted(id, local, events, credit));
                }
                Err(refusal) => refuse(refusal).await,
            },
            // This machine's iroh address, one record, then the stream ends.
            Ok(CircuitService::IrohAddr) => match incoming.carrier.iroh_addr_record() {
                Some(record) => {
                    let (mut ours, theirs) = tokio::io::duplex(record.len().max(1));
                    use tokio::io::AsyncWriteExt;
                    let _ = ours.write_all(&record).await;
                    drop(ours);
                    self.carry_admitted(id, theirs, events, credit).await
                }
                None => {
                    refuse(ServiceRefusal::new("service.off", "iroh is off on this machine")).await
                }
            },
            Ok(CircuitService::Consent) => match incoming.consent(from).await {
                Ok((local, serving)) => {
                    tokio::join!(serving, self.carry_admitted(id, local, events, credit));
                }
                Err(refusal) => refuse(refusal).await,
            },
            // A daemon that handed its listeners to the one replacing it (RFD 0082 path 5)
            // takes no new acpmux stream: one would ride this daemon's circuit to the listener
            // and end with it as it exits, mid-handshake. The dialer, refused so, waits for this
            // circuit to close (`HubCarrier::dial_acpmux`): the relay keeps this daemon's
            // registration until the next one's replaces it, so a fresh circuit before then
            // would reach this daemon too.
            Ok(CircuitService::Acpmux) if incoming.carrier.handover.on() => {
                refuse(ServiceRefusal::new(
                    HANDED_OVER,
                    "this daemon handed its listeners to the one replacing it",
                ))
                .await
            }
            // The acpmux listener, reached as a plain circuit with no hello reaches it: the
            // peer link and its hub probe ride the pair's one kept circuit.
            Ok(CircuitService::Acpmux)
                if incoming.carrier.acpmux_streams.load(Ordering::SeqCst) =>
            {
                match tokio::net::TcpStream::connect(incoming.websocket).await {
                    Ok(local) => {
                        let _ = local.set_nodelay(true);
                        self.carry_admitted(id, local, events, credit).await
                    }
                    Err(e) => {
                        refuse(ServiceRefusal::new(
                            "service.unreachable",
                            format!("this machine's acpmux listener is not reachable: {e}"),
                        ))
                        .await
                    }
                }
            }
            // A daemon from before acpmux streams answered this way; its dialers go plain.
            Ok(CircuitService::Acpmux) => {
                refuse(ServiceRefusal::new("service.unknown", "no such service")).await
            }
            Err(refusal) => refuse(refusal).await,
        }
    }

    async fn carry_admitted<S>(
        self: Arc<Self>,
        id: u32,
        local: S,
        events: mpsc::UnboundedReceiver<Event>,
        credit: Arc<Semaphore>,
    ) where
        S: AsyncRead + AsyncWrite + Send + Unpin + 'static,
    {
        if self.send(ANSWER, id, &service_answer(&Ok(()))).await.is_err() {
            self.remove(id);
            return;
        }
        self.stats.accepted.fetch_add(1, Ordering::Relaxed);
        self.carry(id, local, events, credit).await;
    }

    /// Carry one stream between `io` and the circuit until both directions ended or either side
    /// reset it.
    async fn carry<S>(
        self: Arc<Self>,
        id: u32,
        io: S,
        mut events: mpsc::UnboundedReceiver<Event>,
        credit: Arc<Semaphore>,
    ) where
        S: AsyncRead + AsyncWrite + Send + Unpin,
    {
        let (mut read, mut write) = tokio::io::split(io);
        let chunk = self.link.maximum_frame_bytes().saturating_sub(HEADER).clamp(1, CHUNK_BYTES);
        let up = async {
            let mut buf = vec![0u8; chunk];
            loop {
                let n = read.read(&mut buf).await.map_err(|e| e.to_string())?;
                if n == 0 {
                    return self.send(FIN, id, &[]).await;
                }
                let permits = u32::try_from(n).map_err(|e| e.to_string())?;
                credit.acquire_many(permits).await.map_err(|e| e.to_string())?.forget();
                let bytes = buf.get(..n).ok_or("the read overran its buffer")?;
                self.send(DATA, id, bytes).await?;
                self.stats.sent.fetch_add(n as u64, Ordering::Relaxed);
                self.stats.records.fetch_add(1, Ordering::Relaxed);
            }
        };
        let down = async {
            while let Some(event) = events.recv().await {
                match event {
                    Event::Data(bytes) => {
                        write.write_all(&bytes).await.map_err(|e| e.to_string())?;
                        self.stats.received.fetch_add(bytes.len() as u64, Ordering::Relaxed);
                        self.stats.records.fetch_add(1, Ordering::Relaxed);
                        let granted = u32::try_from(bytes.len()).unwrap_or(u32::MAX);
                        self.send(WINDOW, id, &granted.to_be_bytes()).await?;
                    }
                    Event::Fin => {
                        let _ = write.shutdown().await;
                        return Ok::<_, String>(());
                    }
                }
            }
            Err("the stream was reset".to_owned())
        };
        // The two directions end in this block, so `write` is free for the close after it.
        let clean = {
            tokio::pin!(up, down);
            let (mut up_done, mut down_done) = (false, false);
            loop {
                tokio::select! {
                    ended = &mut up, if !up_done => match ended {
                        Ok(()) => up_done = true,
                        Err(_) => break false,
                    },
                    ended = &mut down, if !down_done => match ended {
                        Ok(()) => down_done = true,
                        Err(_) => break false,
                    },
                }
                if up_done && down_done {
                    break true;
                }
            }
        };
        if !clean {
            let _ = self.send(RESET, id, &[]).await;
        }
        let _ = write.shutdown().await;
        self.remove(id);
    }

    /// Open one stream naming `hello`'s service. `Ok(Err)` is the far machine's refusal;
    /// `Err` says the circuit failed under the open (the caller drops it and dials again, unless
    /// [`OpenFailed::early_out`]).
    ///
    /// `early` is the stream's first bytes (at most [`EARLY_BYTES`]), sent as DATA right behind
    /// the OPEN instead of after its ANSWER, so a request-and-reply stream (the lane-gh broker's)
    /// costs one round trip, not two. The serving side takes them as any DATA: it registered the
    /// stream on its OPEN, so they wait in the stream's queue until the service is admitted, and
    /// a refusal drops them unread. Nothing on the serving side changes, so a machine on an older
    /// acpmux takes them too.
    pub(crate) async fn open(
        self: &Arc<Self>,
        hello: Bytes,
        early: &[u8],
        answer_wait: Duration,
    ) -> Result<Result<HubStream, ServiceRefusal>, OpenFailed> {
        let id = self.next.fetch_add(2, Ordering::SeqCst);
        // A dial that stops waiting (a hedge that took a fresh circuit, a caller's timeout)
        // gives its stream back: no entry stays behind on a circuit that lives on.
        let mut abandon = Abandon(Some((Arc::downgrade(self), id)));
        let opened = self.open_as(id, hello, early, answer_wait).await;
        abandon.0 = None;
        opened
    }

    /// [`Mux::open`] as stream `id`.
    async fn open_as(
        self: &Arc<Self>,
        id: u32,
        hello: Bytes,
        early: &[u8],
        answer_wait: Duration,
    ) -> Result<Result<HubStream, ServiceRefusal>, OpenFailed> {
        let unsent = |why: String| OpenFailed { why, early_out: false };
        let (answered, answer) = oneshot::channel();
        let (events, credit) = self
            .register(id, Some(answered))
            .ok_or_else(|| unsent("the kept circuit closed".into()))?;
        let sent_at = Instant::now();
        if let Err(e) = self.send(OPEN, id, &hello).await {
            self.remove(id);
            return Err(unsent(e));
        }
        let early_out = !early.is_empty();
        let failed = |why: String| OpenFailed { why, early_out };
        if early_out {
            let chunk =
                self.link.maximum_frame_bytes().saturating_sub(HEADER).clamp(1, CHUNK_BYTES);
            for piece in early.chunks(chunk) {
                // Within the stream's first window (`EARLY_BYTES` < `WINDOW_BYTES`): no wait.
                let permits = u32::try_from(piece.len()).unwrap_or(u32::MAX);
                let sent = match credit.try_acquire_many(permits) {
                    Ok(permit) => {
                        permit.forget();
                        self.send(DATA, id, piece).await
                    }
                    Err(_) => Err("a stream's early bytes overran its window".to_owned()),
                };
                if let Err(e) = sent {
                    self.remove(id);
                    return Err(failed(e));
                }
                self.stats.sent.fetch_add(piece.len() as u64, Ordering::Relaxed);
                self.stats.records.fetch_add(1, Ordering::Relaxed);
            }
        }
        // A PING with every OPEN: if anything comes back, the circuit is alive.
        let _ = self.send(PING, 0, &[]).await;
        tokio::pin!(answer);
        let answered = match tokio::time::timeout(ANSWER_SUSPECT, &mut answer).await {
            Ok(answered) => answered,
            // Alive but slow to admit (a loaded machine reading its consent), or this machine
            // did not run for a whole suspect window (its timer fired that late, so its reader
            // had no turn to hear the far side either, cmux#52200): wait it out.
            Err(_) if self.heard() > sent_at || sent_at.elapsed() >= ANSWER_SUSPECT * 2 => {
                match tokio::time::timeout(answer_wait.saturating_sub(ANSWER_SUSPECT), answer).await
                {
                    Ok(answered) => answered,
                    Err(_) => {
                        let _ = self.send(RESET, id, &[]).await;
                        self.remove(id);
                        return Ok(Err(ServiceRefusal::new("service.bad_answer", UNANSWERED)));
                    }
                }
            }
            Err(_) => {
                self.remove(id);
                return Err(failed("the kept circuit went silent".into()));
            }
        };
        match answered {
            Err(_) => Err(failed("the kept circuit closed before the stream was answered".into())),
            Ok(Err(refusal)) => Ok(Err(refusal)),
            Ok(Ok(())) => {
                self.stats.kept_opens.fetch_add(1, Ordering::Relaxed);
                crate::gauges::bump(&crate::gauges::links().kept_stream_opens);
                let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
                let mux = self.clone();
                scope().spawn_named("hub carrier kept stream", async move {
                    mux.carry(id, theirs, events, credit).await
                });
                Ok(Ok(ours))
            }
        }
    }

    /// The dialer's keepalive and idle close, until the circuit closes or `owner` (the carrier)
    /// is gone. A circuit carrying a stream, or held (`hub_carrier_hold.rs`), is pinged every
    /// `every`; an idle one only every [`IDLE_KEEPALIVE`] ([`keepalive_tick`]), so a paused far
    /// machine is not woken twice a minute. A held circuit that dies closes here and the reopen
    /// loop opens it again before the next dial needs it.
    async fn keep(self: Arc<Self>, owner: Weak<()>, every: Duration, idle: Duration) {
        let mut pinged = Instant::now();
        loop {
            tokio::select! {
                _ = tokio::time::sleep(every) => {}
                _ = self.closing.notified() => return,
            }
            if self.is_closed() {
                return;
            }
            let quiet = self.quiet_for() >= idle;
            // A paused far machine hears nothing from here, and while this machine is pausing
            // (`pause_quiet.rs`) no outbound keepalive leaves either.
            let tick = if self.far_pausing() || crate::pause_quiet::quiet() {
                KeepaliveTick::Wait
            } else {
                // A held circuit is pinged like a busy one: it exists so the next dial finds it
                // live, and on the 9 min idle ping a far end that went away was found only by a
                // dial, which then hedged 0.5 s and opened a fresh circuit (1.5-2 s first byte;
                // 33 hedges in 3 min on cherry-chi-2, 2026-11-30). A paused far machine still
                // hears nothing (`far_pausing` above).
                keepalive_tick(
                    self.streams() > 0
                        || self.is_held()
                        || self.quiet_since().elapsed() < every * 2,
                    self.heard().elapsed(),
                    pinged.elapsed(),
                    every,
                )
            };
            // Every close says why at info: a kept circuit that ends early costs the next dial a
            // whole new handshake (0.6 s against 0.07 s), and the reason was debug-only.
            let why = if owner.upgrade().is_none() {
                self.reopen.store(false, Ordering::SeqCst);
                Some("its carrier is gone".to_owned())
            } else if quiet {
                self.reopen.store(false, Ordering::SeqCst);
                Some(format!("no stream for {} s", idle.as_secs()))
            } else if tick == KeepaliveTick::Dead {
                Some(format!("nothing heard for {} s", self.heard().elapsed().as_secs()))
            } else {
                None
            };
            if let Some(why) = why {
                tracing::info!("hub carrier: closing a kept circuit: {why}");
                self.close().await;
                return;
            }
            if tick != KeepaliveTick::Ping {
                continue;
            }
            pinged = Instant::now();
            if let Err(e) = self.send(PING, 0, &[]).await {
                tracing::info!("hub carrier: closing a kept circuit: its keepalive failed: {e}");
                self.close().await;
                return;
            }
        }
    }

    /// Take the circuit out of use without cutting what rides it: a hedge put a fresh circuit in
    /// its slot because one dial heard nothing on it for `KEPT_HEDGE`, but its other streams may
    /// be working, only slow; closing it failed them as "closed before the stream was answered".
    /// Closed now when no stream rides it, else once its last one ends. One that died meanwhile
    /// still closes on its keepalive (`keep`), and its waiting opens give up at [`ANSWER_SUSPECT`].
    pub(crate) fn retire(self: &Arc<Self>) {
        self.reopen.store(false, Ordering::SeqCst);
        let mux = self.clone();
        scope().spawn_named("hub carrier retired kept circuit", async move {
            loop {
                let next = mux.closing.notified();
                if mux.is_closed() {
                    return;
                }
                if mux.streams() == 0 {
                    tracing::info!(
                        "hub carrier: closing a retired kept circuit: its last stream ended"
                    );
                    mux.close().await;
                    return;
                }
                tokio::select! {
                    () = tokio::time::sleep(RETIRED_CHECK) => {}
                    () = next => {}
                }
            }
        });
    }

    fn quiet_since(&self) -> Instant {
        *self.quiet_since.lock().unwrap_or_else(|e| e.into_inner())
    }
}

/// How often a retired circuit ([`Mux::retire`]) looks whether its last stream ended.
const RETIRED_CHECK: Duration = Duration::from_millis(250);

/// A stream open still waiting on its answer: dropped mid-wait, it takes its stream off the
/// circuit and tells the far machine (RESET), so the circuit carries no stream nobody reads.
struct Abandon(Option<(std::sync::Weak<Mux>, u32)>);

impl Drop for Abandon {
    fn drop(&mut self) {
        let Some((mux, id)) = self.0.take() else {
            return;
        };
        let Some(mux) = mux.upgrade() else {
            return;
        };
        mux.remove(id);
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                let _ = mux.send(RESET, id, &[]).await;
            });
        }
    }
}

/// Run the carrier's reopen loop ([`super::HubCarrier::keep_reopening`]) under this scope.
pub(crate) fn spawn_reopening(task: impl std::future::Future<Output = ()> + Send + 'static) {
    scope().spawn_named("hub carrier kept circuit reopen", task);
}

/// Start the dialer's end of a kept circuit whose `mux` hello was just sent: streams may open on
/// it at once, and the hello's answer comes on the returned receiver.
pub(crate) fn start_dialer(
    link: Box<dyn FrameLink>,
    stats: Arc<Stats>,
    owner: Weak<()>,
    every: Duration,
    idle: Duration,
) -> (Arc<Mux>, HelloAnswer) {
    let mux = Mux::new(link, Role::Dialer, stats);
    dialing(&mux);
    let (said, answer) = oneshot::channel();
    *mux.hello.lock().unwrap_or_else(|e| e.into_inner()) = Some(said);
    scope().spawn_named("hub carrier kept circuit reader", mux.clone().read(None));
    scope().spawn_named("hub carrier kept circuit keepalive", mux.clone().keep(owner, every, idle));
    (mux, answer)
}

/// Serve a kept circuit whose `mux` hello this machine answered, until it ends.
pub(crate) async fn serve(
    link: super::live::SeatedLink,
    incoming: Arc<Incoming>,
    from: Option<String>,
    stats: Arc<Stats>,
) {
    let seat = link.seat().clone();
    let mux = Mux::new(Box::new(link), Role::Server, stats);
    debug_assert!(mux.role == Role::Server);
    serving(&mux);
    // The caller drops this future to end the circuit; its streams end with it.
    let _closed = CloseOnDrop(mux.clone());
    mux.read(Some(Serving { incoming, from, seat })).await;
}

/// What the serving side of a kept circuit answers each OPEN with: this machine's services, the
/// dialer's key as the handshake proved it, and the circuit's place.
struct Serving {
    incoming: Arc<Incoming>,
    from: Option<String>,
    seat: Arc<super::live::Seat>,
}

struct CloseOnDrop(Arc<Mux>);

impl Drop for CloseOnDrop {
    fn drop(&mut self) {
        if !self.0.is_closed() {
            let mux = self.0.clone();
            scope().spawn_named("hub carrier kept circuit end", async move { mux.close().await });
        }
    }
}

/// The kept circuit to one machine, or why there is none.
#[derive(Default)]
pub(crate) struct Kept {
    pub(crate) live: Option<Arc<Mux>>,
    /// Set when the machine answered the `mux` hello `service.unknown`.
    pub(crate) no_mux_until: Option<Instant>,
    /// Set when the machine's kept circuit refused an acpmux stream `service.unknown` (it
    /// predates them): acpmux dials go plain to it until then.
    pub(crate) no_acpmux_until: Option<Instant>,
    /// The path `live` runs on, so a circuit that ends under it is opened again on the same one.
    pub(crate) path: Option<super::Path>,
    /// A failed reopen waits until then, doubling to [`REOPEN_BACKOFF_MAX`].
    pub(crate) reopen_at: Option<Instant>,
    pub(crate) reopen_wait: Duration,
    /// The slot is held (`hub_carrier_hold.rs`): every circuit opened on it is held.
    pub(crate) held: bool,
    /// A kept circuit from before this daemon's restart that did not open again at start
    /// (`hub_carrier_kept_saved.rs`), as the instant its last stream ended: the reopen pass
    /// keeps trying it on `path`, backing off as for a circuit that ended under it, until it
    /// would have idled out. Before, one failed try at start lost it for good, and the next call
    /// to that machine paid a whole new circuit (2026-11-27: 17 of 84 after one restart).
    pub(crate) saved_since: Option<Instant>,
}

impl Kept {
    /// A saved circuit still to open: no circuit in the slot, and one waiting from before.
    pub(crate) fn saved_waiting(&self) -> bool {
        self.live.is_none() && self.saved_since.is_some() && self.path.is_some()
    }
}

/// The longest wait between two tries to open a kept circuit again that ended under its dialer.
pub(crate) const REOPEN_BACKOFF_MAX: Duration = Duration::from_secs(60);
/// The first wait after a failed reopen.
pub(crate) const REOPEN_BACKOFF_MIN: Duration = Duration::from_secs(1);

/// Every kept circuit of a carrier, by machine (`daemonId`) and [`Lane`](super::CircuitLane).
#[derive(Default)]
pub(crate) struct KeptCircuits {
    by_machine: Mutex<HashMap<(String, Lane), Arc<tokio::sync::Mutex<Kept>>>>,
}

impl KeptCircuits {
    pub(crate) fn slot(&self, daemon: &str, lane: Lane) -> Arc<tokio::sync::Mutex<Kept>> {
        self.by_machine
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry((daemon.to_owned(), lane))
            .or_default()
            .clone()
    }

    /// Whether a kept circuit to `daemon` on `lane` is open now, so a stream on it costs the
    /// relay no new circuit. A slot mid-open (locked) counts as not open; no slot is made.
    pub(crate) fn has_live(&self, daemon: &str, lane: Lane) -> bool {
        let slot = {
            let by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
            match by_machine.get(&(daemon.to_owned(), lane)) {
                Some(slot) => slot.clone(),
                None => return false,
            }
        };
        slot.try_lock().is_ok_and(|kept| kept.live.as_ref().is_some_and(|mux| !mux.is_closed()))
    }

    /// Drop every kept circuit (a rekey: the far machines pinned the old key).
    pub(crate) fn clear(&self) {
        let all = std::mem::take(&mut *self.by_machine.lock().unwrap_or_else(|e| e.into_inner()));
        for slot in all.into_values() {
            if let Ok(kept) = slot.try_lock()
                && let Some(mux) = kept.live.clone()
            {
                scope().spawn_named(
                    "hub carrier kept circuit close",
                    async move { mux.close().await },
                );
            }
        }
    }

    /// Machines with a slot, live circuit or not.
    #[cfg(test)]
    pub(crate) fn slots(&self) -> usize {
        self.by_machine.lock().unwrap_or_else(|e| e.into_inner()).len()
    }

    /// Drop every slot that holds nothing a dial would read: no circuit, or one closed for good
    /// (idled out, its carrier gone: never opened again), no hold, and no refusal or reopen wait
    /// still running. A slot a dial holds now (locked, or its `Arc` taken) stays.
    ///
    /// Without it a slot stayed for every machine ever dialed, its closed circuit and that
    /// circuit's link with it: on a daemon that brokers for short-lived VMs, every VM ever made
    /// is one (2026-11-27: a control host's daemon at 2.5 GB, VMs recreated all day). A dropped slot is
    /// made again, empty, by the next dial, as the first dial made it, so nothing but memory
    /// changes. Returns how many went.
    pub(crate) fn prune(&self) -> usize {
        let now = Instant::now();
        let mut by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
        let before = by_machine.len();
        by_machine.retain(|_, slot| {
            // `by_machine`'s own reference is the one; any other is a dial or a pass using it.
            if Arc::strong_count(slot) > 1 {
                return true;
            }
            let Ok(mut kept) = slot.try_lock() else { return true };
            if kept.live.as_ref().is_some_and(|mux| mux.is_closed() && !mux.wants_reopen()) {
                kept.live = None;
            }
            let waiting = |until: Option<Instant>| until.is_some_and(|at| now < at);
            kept.live.is_some()
                || kept.held
                || kept.saved_waiting()
                || waiting(kept.no_mux_until)
                || waiting(kept.no_acpmux_until)
                || waiting(kept.reopen_at)
        });
        before - by_machine.len()
    }

    /// Every machine's slot whose live kept circuit rides a fallback relay and is due a try at
    /// moving back ([`Mux::rehome_due`]).
    pub(crate) fn to_rehome(&self) -> Vec<(String, Lane, Arc<tokio::sync::Mutex<Kept>>)> {
        let by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
        by_machine
            .iter()
            .filter(|(_, slot)| {
                slot.try_lock()
                    .is_ok_and(|kept| kept.live.as_ref().is_some_and(|mux| mux.rehome_due()))
            })
            .map(|((daemon, lane), slot)| (daemon.clone(), *lane, slot.clone()))
            .collect()
    }

    /// Every machine's slot whose kept circuit ended under it and wants opening again.
    pub(crate) fn to_reopen(&self) -> Vec<(String, Lane, Arc<tokio::sync::Mutex<Kept>>)> {
        let by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
        by_machine
            .iter()
            .filter(|(_, slot)| {
                slot.try_lock().is_ok_and(|kept| {
                    kept.live.as_ref().is_some_and(|mux| mux.wants_reopen()) || kept.saved_waiting()
                })
            })
            .map(|((daemon, lane), slot)| (daemon.clone(), *lane, slot.clone()))
            .collect()
    }

    /// The live kept circuits to `daemon` that heard no record at all for `silent`: no byte on
    /// any stream, no keepalive PONG.
    pub(crate) fn silent_for(&self, daemon: &str, silent: Duration) -> Vec<Arc<Mux>> {
        self.live(daemon).into_iter().filter(|mux| mux.heard().elapsed() >= silent).collect()
    }

    /// Take the kept circuit to `daemon` on `lane` out of its slot when it ended because the far
    /// machine closed it ([`Mux::far_closed`]): true then. A slot a dial holds now is left.
    pub(crate) fn take_far_closed(&self, daemon: &str, lane: Lane) -> bool {
        let Some(slot) = self
            .by_machine
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&(daemon.to_owned(), lane))
            .cloned()
        else {
            return false;
        };
        let Ok(mut kept) = slot.try_lock() else { return false };
        if kept.live.as_ref().is_some_and(|mux| mux.is_closed() && mux.far_closed()) {
            kept.live = None;
            return true;
        }
        false
    }

    /// The live kept circuit to `daemon` on `lane`, when one is open now.
    pub(crate) fn live_on(&self, daemon: &str, lane: Lane) -> Option<Arc<Mux>> {
        let slot = self
            .by_machine
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&(daemon.to_owned(), lane))
            .cloned()?;
        slot.try_lock().ok()?.live.clone().filter(|mux| !mux.is_closed())
    }

    /// Every live kept circuit with the path it runs on and how long it has carried no stream:
    /// what [`super::saved`] writes down so a restart of this daemon opens them again.
    pub(crate) fn kept_now(&self) -> Vec<(String, Lane, super::Path, Duration)> {
        let by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
        by_machine
            .iter()
            .filter_map(|((daemon, lane), slot)| {
                let kept = slot.try_lock().ok()?;
                // One from before still opening is written down again, so a second restart
                // meanwhile does not lose it either.
                if kept.saved_waiting() {
                    return Some((daemon.clone(), *lane, kept.path?, kept.saved_since?.elapsed()));
                }
                let mux = kept.live.as_ref().filter(|mux| !mux.is_closed())?;
                Some((daemon.clone(), *lane, kept.path?, mux.quiet_for()))
            })
            .collect()
    }

    /// The live kept circuits to `daemon` open now, cheap first.
    pub(crate) fn live(&self, daemon: &str) -> Vec<Arc<Mux>> {
        let by_machine = self.by_machine.lock().unwrap_or_else(|e| e.into_inner());
        [Lane::Cheap, Lane::Bulk]
            .into_iter()
            .filter_map(|lane| by_machine.get(&(daemon.to_owned(), lane)).cloned())
            .filter_map(|slot| slot.try_lock().ok()?.live.clone())
            .filter(|mux| !mux.is_closed())
            .collect()
    }
}

#[path = "hub_carrier_resume.rs"]
mod resume;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_mux_live_tests.rs"]
mod live;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_idle_keepalive_tests.rs"]
mod idle_keepalive_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_far_pausing_tests.rs"]
mod far_pausing_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_far_closed_tests.rs"]
mod far_closed_tests;
