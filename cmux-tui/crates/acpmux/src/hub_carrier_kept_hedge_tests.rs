#![cfg(acpmux_tests_rest)]
//! A dial on a kept circuit that hears nothing opens a fresh one beside it after `KEPT_HEDGE`,
//! not after `ANSWER_SUSPECT`; one that hears anything (it is only slow) opens none.

use super::hedge::{KEPT_HEDGE, RIDE_THROUGH, Ride, ride_through};
use super::kept::UNANSWERED_FRESH;
use super::*;

/// Counts Connect asks and refuses them: a fresh circuit's dial ends at its ticket.
struct NoConnect {
    asked: AtomicU64,
}

#[async_trait]
impl Tickets for NoConnect {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Err("no register here".into())
    }

    async fn connect(&self, _peer: &str) -> Result<CarrierAnswer, String> {
        self.asked.fetch_add(1, Ordering::SeqCst);
        Err("no connect here".into())
    }

    fn shown(&self) -> String {
        "https://hub.example".into()
    }
}

/// A circuit whose far end is gone: sends go nowhere, nothing ever comes back.
struct Gone;

#[async_trait]
impl FrameLink for Gone {
    fn description(&self) -> &str {
        "gone"
    }
    fn maximum_frame_bytes(&self) -> usize {
        65_535
    }
    async fn send(&self, _: Bytes) -> Result<(), cmux_remote::link::LinkError> {
        Ok(())
    }
    async fn receive(&self) -> Result<Option<Bytes>, cmux_remote::link::LinkError> {
        std::future::pending().await
    }
    async fn close(&self) -> Result<(), cmux_remote::link::LinkError> {
        Ok(())
    }
}

/// A kept dialer circuit to `daemon` that heard its last keepalive 1 s ago: open, by every
/// measure the carrier had before the dial.
async fn kept(carrier: &HubCarrier, daemon: &str) -> Arc<mux::Mux> {
    let (circuit, _said) = mux::start_dialer(
        Box::new(Gone),
        carrier.stats.clone(),
        Arc::downgrade(&carrier.alive),
        Duration::from_secs(30),
        Duration::from_secs(300),
        Arc::default(),
    );
    circuit.heard_at(Instant::now() - Duration::from_secs(1));
    carrier.kept.slot(daemon, CircuitLane::Cheap).lock().await.live = Some(circuit.clone());
    circuit
}

fn timings() -> Timings {
    Timings { handshake: Duration::from_secs(4), ..Timings::default() }
}

/// The dead circuit's dial asks for a fresh circuit at `KEPT_HEDGE`, well before the old wait
/// (`ANSWER_SUSPECT`) gave up on it, and only once: no second fresh dial when both fail.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_dial_on_a_silent_kept_circuit_opens_a_fresh_one_at_the_hedge() {
    let tickets = Arc::new(NoConnect { asked: AtomicU64::new(0) });
    let carrier = Arc::new(HubCarrier::new(tickets.clone(), [7u8; 32], timings()));
    let daemon = "machine-b";
    let dead = kept(&carrier, daemon).await;

    let dial = {
        let carrier = carrier.clone();
        tokio::spawn(async move {
            let mut report = DialReport::default();
            carrier
                .kept_open(
                    daemon,
                    CircuitLane::Cheap,
                    hello_record(CircuitService::Acpmux),
                    &[],
                    &mut report,
                    Path::Relay,
                )
                .await
        })
    };
    tokio::time::sleep(KEPT_HEDGE + Duration::from_millis(300)).await;
    assert_eq!(
        tickets.asked.load(Ordering::SeqCst),
        1,
        "a fresh circuit was asked for {:?} into the dial, before ANSWER_SUSPECT ({:?})",
        KEPT_HEDGE + Duration::from_millis(300),
        mux::ANSWER_SUSPECT
    );
    let answer = dial.await.expect("the dial ran");
    assert!(matches!(answer, KeptOpen::Failed(_)), "neither circuit opened: the dial failed");
    assert_eq!(tickets.asked.load(Ordering::SeqCst), 1, "one fresh circuit, not one per try");
    assert!(dead.is_closed());
}

/// A circuit that hears a record inside the hedge (the PONG behind the OPEN) is alive, only slow
/// to answer: no fresh circuit opens, and the dial takes the old circuit's answer.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_kept_circuit_that_hears_anything_opens_no_fresh_one() {
    let tickets = Arc::new(NoConnect { asked: AtomicU64::new(0) });
    let carrier = HubCarrier::new(tickets.clone(), [7u8; 32], timings());
    let daemon = "machine-b";
    let slow = kept(&carrier, daemon).await;
    let pong = {
        let slow = slow.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(100)).await;
            slow.heard_at(Instant::now());
        })
    };

    let mut report = DialReport::default();
    let answer = carrier
        .kept_open(
            daemon,
            CircuitLane::Cheap,
            hello_record(CircuitService::Acpmux),
            &[],
            &mut report,
            Path::Relay,
        )
        .await;
    pong.await.expect("the pong ran");
    assert_eq!(tickets.asked.load(Ordering::SeqCst), 0, "no fresh circuit beside a live one");
    assert!(
        matches!(&answer, KeptOpen::Plain(why) if why == UNANSWERED_FRESH),
        "the live circuit never answered: the dial goes to one fresh circuit, its caller's"
    );
    assert!(!slow.is_closed(), "a live circuit stays kept");
}

/// A silent direct circuit gives the dial back to the relay at the hedge (the dial's caller then
/// takes the relay's kept circuit), not after a fresh direct handshake's whole 2 s.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_silent_direct_circuit_falls_back_to_the_relay_at_the_hedge() {
    let tickets = Arc::new(NoConnect { asked: AtomicU64::new(0) });
    let carrier = HubCarrier::new(tickets.clone(), [7u8; 32], timings());
    let daemon = "machine-b";
    let (dead, _said) = mux::start_dialer(
        Box::new(Gone),
        carrier.stats.clone(),
        Arc::downgrade(&carrier.alive),
        Duration::from_secs(30),
        Duration::from_secs(300),
        Arc::default(),
    );
    dead.heard_at(Instant::now() - Duration::from_secs(1));
    carrier.direct.kept.slot(daemon, CircuitLane::Cheap).lock().await.live = Some(dead.clone());

    let started = Instant::now();
    let mut report = DialReport::default();
    let answer = carrier
        .kept_open(
            daemon,
            CircuitLane::Cheap,
            hello_record(CircuitService::Acpmux),
            &[],
            &mut report,
            Path::Direct("10.0.0.2:47791".parse().unwrap()),
        )
        .await;
    let took = started.elapsed();
    assert!(took < KEPT_HEDGE + Duration::from_millis(400), "gave the dial back in {took:?}");
    assert!(matches!(answer, KeptOpen::Failed(_)), "the caller goes to the relay");
    assert_eq!(tickets.asked.load(Ordering::SeqCst), 0, "no fresh direct or relay dial here");
    assert!(dead.is_closed());
}

/// A live far machine on a kept circuit: answers the `mux` hello and every PING, counts the
/// OPENs it hears, and answers each with `refusal` (None: it never answers an OPEN at all).
struct Far {
    opens: Arc<AtomicU64>,
    refusal: Option<ServiceRefusal>,
    out: tokio::sync::mpsc::UnboundedSender<Bytes>,
    queue: tokio::sync::Mutex<tokio::sync::mpsc::UnboundedReceiver<Bytes>>,
}

impl Far {
    fn new(refusal: Option<ServiceRefusal>) -> (Self, Arc<AtomicU64>) {
        let opens = Arc::new(AtomicU64::new(0));
        let (out, queue) = tokio::sync::mpsc::unbounded_channel();
        let _ = out.send(service_answer(&Ok(())));
        let far = Far { opens: opens.clone(), refusal, out, queue: tokio::sync::Mutex::new(queue) };
        (far, opens)
    }
}

fn far_record(kind: u8, id: u32, payload: &[u8]) -> Bytes {
    let mut out = Vec::with_capacity(5 + payload.len());
    out.push(kind);
    out.extend_from_slice(&id.to_be_bytes());
    out.extend_from_slice(payload);
    Bytes::from(out)
}

#[async_trait]
impl FrameLink for Far {
    fn description(&self) -> &str {
        "far"
    }
    fn maximum_frame_bytes(&self) -> usize {
        65_535
    }
    async fn send(&self, record: Bytes) -> Result<(), cmux_remote::link::LinkError> {
        // OPEN is 1, ANSWER 2, PING 7, PONG 8 (`hub_carrier_mux.rs`).
        let (kind, id) = (record[0], u32::from_be_bytes(record[1..5].try_into().unwrap()));
        match kind {
            1 => {
                self.opens.fetch_add(1, Ordering::SeqCst);
                if let Some(refusal) = &self.refusal {
                    let _ =
                        self.out.send(far_record(2, id, &service_answer(&Err(refusal.clone()))));
                }
            }
            7 => {
                let _ = self.out.send(far_record(8, 0, &[]));
            }
            _ => {}
        }
        Ok(())
    }
    async fn receive(&self) -> Result<Option<Bytes>, cmux_remote::link::LinkError> {
        Ok(self.queue.lock().await.recv().await)
    }
    async fn close(&self) -> Result<(), cmux_remote::link::LinkError> {
        Ok(())
    }
}

/// `daemon`'s kept relay circuit on `far`, its `mux` hello answered.
async fn kept_on(carrier: &HubCarrier, daemon: &str, far: Far) -> Arc<mux::Mux> {
    let (circuit, said) = mux::start_dialer(
        Box::new(far),
        carrier.stats.clone(),
        Arc::downgrade(&carrier.alive),
        Duration::from_secs(30),
        Duration::from_secs(300),
        Arc::default(),
    );
    assert!(matches!(said.await, Ok(Ok(()))), "the far machine answers the mux hello");
    carrier.kept.slot(daemon, CircuitLane::Cheap).lock().await.live = Some(circuit.clone());
    circuit
}

/// A live circuit whose far service never answers an echo open: the dial opens once more, on a
/// fresh circuit (one Connect ask), and the kept circuit stays. 2 opens, 1 of them fresh.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_unanswered_open_is_dialed_once_more_on_a_fresh_circuit() {
    let tickets = Arc::new(NoConnect { asked: AtomicU64::new(0) });
    let carrier = HubCarrier::new(tickets.clone(), [7u8; 32], timings());
    let daemon = "machine-b";
    let (far, opens) = Far::new(None);
    let live = kept_on(&carrier, daemon, far).await;

    let mut report = DialReport::default();
    let dialed = carrier
        .dial_service_once(daemon, CircuitService::Echo, CircuitLane::Cheap, &[], &mut report)
        .await;
    assert!(dialed.is_err(), "the fresh circuit's ticket is refused here");
    assert_eq!(opens.load(Ordering::SeqCst), 1, "one open on the kept circuit");
    assert_eq!(tickets.asked.load(Ordering::SeqCst), 1, "and one fresh circuit, not two");
    assert!(!live.is_closed(), "the live kept circuit stays for its other streams");
}

/// A far service that refuses the open answered: no fresh circuit, the refusal is the dial's.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_refused_open_is_never_dialed_again() {
    let tickets = Arc::new(NoConnect { asked: AtomicU64::new(0) });
    let carrier = HubCarrier::new(tickets.clone(), [7u8; 32], timings());
    let daemon = "machine-b";
    let refusal = ServiceRefusal::new("service.refused", "not this machine's to serve");
    let (far, opens) = Far::new(Some(refusal));
    kept_on(&carrier, daemon, far).await;

    let mut report = DialReport::default();
    let dialed = carrier
        .dial_service_once(daemon, CircuitService::Echo, CircuitLane::Cheap, &[], &mut report)
        .await;
    assert!(dialed.is_err_and(|e| e.contains("service.refused")), "the refusal is the answer");
    assert_eq!(opens.load(Ordering::SeqCst), 1, "one open");
    assert_eq!(tickets.asked.load(Ordering::SeqCst), 0, "no fresh circuit after a refusal");
}

/// An open of a service whose admission can ask a person (machine-call) that went unanswered
/// is not dialed again: a second open could ask the far machine's owner a second time.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_unanswered_open_that_could_ask_a_person_is_not_dialed_again() {
    let tickets = Arc::new(NoConnect { asked: AtomicU64::new(0) });
    let carrier = HubCarrier::new(tickets.clone(), [7u8; 32], timings());
    let daemon = "machine-b";
    let (far, opens) = Far::new(None);
    kept_on(&carrier, daemon, far).await;

    let mut report = DialReport::default();
    let dialed = carrier
        .dial_service_once(
            daemon,
            CircuitService::MachineCall,
            CircuitLane::Cheap,
            &[],
            &mut report,
        )
        .await;
    assert!(dialed.is_err_and(|e| e.contains("service.bad_answer")), "its own answer");
    assert_eq!(opens.load(Ordering::SeqCst), 1, "one open");
    assert_eq!(tickets.asked.load(Ordering::SeqCst), 0, "no fresh circuit");
}

/// A hedge retires the circuit it replaced instead of cutting it: a stream still on it (here an
/// open with early bytes, waiting on its answer) keeps it open, and it closes once that stream is
/// gone. A dial that stops waiting gives its stream back.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_retired_circuit_closes_only_once_its_last_stream_is_gone() {
    let tickets = Arc::new(NoConnect { asked: AtomicU64::new(0) });
    let carrier = HubCarrier::new(tickets, [7u8; 32], timings());
    let (far, opens) = Far::new(None);
    let old = kept_on(&carrier, "machine-b", far).await;
    let open = {
        let old = old.clone();
        tokio::spawn(async move {
            let opened = old
                .open(hello_record(CircuitService::Echo), &b"early"[..], Duration::from_secs(60))
                .await;
            opened.is_ok()
        })
    };
    while opens.load(Ordering::SeqCst) == 0 {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(old.streams(), 1, "the open rides the kept circuit");

    old.retire();
    tokio::time::sleep(Duration::from_millis(600)).await;
    assert!(!old.is_closed(), "a stream still rides the retired circuit: it stays open");

    open.abort();
    let _ = open.await;
    assert_eq!(old.streams(), 0, "the dial that stopped waiting gave its stream back");
    assert!(old.closed_within(Duration::from_secs(2)).await, "closed once its last stream ended");
}

/// A retired circuit with no stream on it closes at once, as the hedge closed it before.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_retired_circuit_with_no_stream_closes_at_once() {
    let tickets = Arc::new(NoConnect { asked: AtomicU64::new(0) });
    let carrier = HubCarrier::new(tickets, [7u8; 32], timings());
    let (far, _opens) = Far::new(None);
    let old = kept_on(&carrier, "machine-b", far).await;
    old.retire();
    assert!(old.closed_within(Duration::from_secs(1)).await, "nothing rode it: closed");
}

/// A kept circuit quiet past the hedge that speaks again within `RIDE_THROUGH` rides through:
/// the wait ends `Spoke` (it keeps its slot), not `Silent` (replaced).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_quiet_kept_circuit_that_speaks_again_rides_through() {
    let tickets = Arc::new(NoConnect { asked: AtomicU64::new(0) });
    let carrier = HubCarrier::new(tickets, [7u8; 32], timings());
    let old = kept(&carrier, "quiet").await;
    let asked = Instant::now();
    let speaker = old.clone();
    tokio::spawn(async move {
        tokio::time::sleep(KEPT_HEDGE + Duration::from_millis(700)).await;
        speaker.heard_at(Instant::now());
    });
    let open = std::future::pending::<()>();
    tokio::pin!(open);
    let ride = ride_through(&old, asked, open.as_mut()).await;
    assert!(matches!(ride, Ride::Spoke), "a circuit that spoke again rode through");
    assert!(asked.elapsed() < RIDE_THROUGH, "it rode through as soon as it spoke");
}

/// A kept circuit silent the whole way is replaced, at `RIDE_THROUGH`, not before.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_kept_circuit_silent_past_the_ride_through_is_replaced() {
    let tickets = Arc::new(NoConnect { asked: AtomicU64::new(0) });
    let carrier = HubCarrier::new(tickets, [7u8; 32], timings());
    let old = kept(&carrier, "silent").await;
    let asked = Instant::now();
    let open = std::future::pending::<()>();
    tokio::pin!(open);
    let ride = ride_through(&old, asked, open.as_mut()).await;
    assert!(matches!(ride, Ride::Silent), "a circuit that never spoke is replaced");
    assert!(asked.elapsed() >= RIDE_THROUGH, "not before RIDE_THROUGH: {:?}", asked.elapsed());
}

/// An old circuit whose open ends while the fresh one waits settles at once.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_kept_circuit_whose_open_ends_settles_the_ride_at_once() {
    let tickets = Arc::new(NoConnect { asked: AtomicU64::new(0) });
    let carrier = HubCarrier::new(tickets, [7u8; 32], timings());
    let old = kept(&carrier, "ended").await;
    let asked = Instant::now();
    let open = std::future::ready(7u8);
    tokio::pin!(open);
    let ride = ride_through(&old, asked, open.as_mut()).await;
    assert!(matches!(ride, Ride::Settled(7)), "the open's end settles the ride");
    assert!(asked.elapsed() < Duration::from_millis(500));
}
