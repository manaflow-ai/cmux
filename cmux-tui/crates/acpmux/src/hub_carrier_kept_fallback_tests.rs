#![cfg(acpmux_tests_rest)]
//! A kept circuit that opened on a fallback relay is tried again on the dial order, and kept
//! while the first relay still does not carry (`hub_carrier_kept_fallback.rs`).

use super::*;

struct NoConnect;

#[async_trait]
impl Tickets for NoConnect {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Err("no register here".into())
    }

    async fn connect(&self, _peer: &str) -> Result<CarrierAnswer, String> {
        Err("no connect here".into())
    }

    fn shown(&self) -> String {
        "https://hub.example".into()
    }
}

#[derive(Default)]
struct Quiet {
    closed: tokio::sync::Notify,
    done: std::sync::atomic::AtomicBool,
}

#[async_trait]
impl FrameLink for Quiet {
    fn description(&self) -> &str {
        "quiet"
    }
    fn maximum_frame_bytes(&self) -> usize {
        65_535
    }
    async fn send(&self, _: Bytes) -> Result<(), cmux_remote::link::LinkError> {
        Ok(())
    }
    async fn receive(&self) -> Result<Option<Bytes>, cmux_remote::link::LinkError> {
        let closed = self.closed.notified();
        if !self.done.load(std::sync::atomic::Ordering::SeqCst) {
            closed.await;
        }
        Ok(None)
    }
    async fn close(&self) -> Result<(), cmux_remote::link::LinkError> {
        self.done.store(true, std::sync::atomic::Ordering::SeqCst);
        self.closed.notify_waiters();
        Ok(())
    }
}

async fn keep(carrier: &Arc<HubCarrier>, daemon: &str) -> Arc<mux::Mux> {
    let (circuit, _said) = mux::start_dialer(
        Box::new(Quiet::default()),
        carrier.stats.clone(),
        Arc::downgrade(&carrier.alive),
        Duration::from_secs(3600),
        Duration::from_secs(3600),
        Arc::default(),
    );
    let slot = carrier.kept.slot(daemon, CircuitLane::Cheap);
    let mut kept = slot.lock().await;
    kept.live = Some(circuit.clone());
    kept.path = Some(Path::Relay);
    circuit
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_circuit_on_a_fallback_relay_is_tried_again_and_kept_while_the_first_does_not_carry() {
    let carrier = HubCarrier::new(Arc::new(NoConnect), [7u8; 32], Timings::default());
    let first = keep(&carrier, "on-first").await;
    let fallback = keep(&carrier, "on-fallback").await;
    fallback.fell_back(Duration::ZERO);

    // Only the circuit that fell back is due a move; one on the first relay never is.
    let due: Vec<String> = carrier.kept.to_rehome().into_iter().map(|(d, _, _)| d).collect();
    assert_eq!(due, vec!["on-fallback".to_owned()]);
    assert!(!first.rehome_due());

    // The first relay does not carry (no ticket here): the old circuit stays, uncut, and the
    // next try waits.
    let slot = carrier.kept.slot("on-fallback", CircuitLane::Cheap);
    assert!(!carrier.rehome("on-fallback", CircuitLane::Cheap, &slot).await);
    assert!(!fallback.is_closed());
    assert!(slot.lock().await.live.as_ref().is_some_and(|live| Arc::ptr_eq(live, &fallback)));
    assert!(!fallback.rehome_due());
    assert!(carrier.kept.to_rehome().is_empty());
}

#[tokio::test]
async fn the_wait_between_tries_doubles_up_to_its_bound() {
    let (circuit, _said) = mux::start_dialer(
        Box::new(Quiet::default()),
        Arc::new(Stats::default()),
        std::sync::Weak::new(),
        Duration::from_secs(3600),
        Duration::from_secs(3600),
        Arc::default(),
    );
    circuit.fell_back(Duration::ZERO);
    assert!(circuit.rehome_due());
    for _ in 0..40 {
        circuit.rehome_later(kept_fallback::REHOME_MOST);
    }
    assert!(!circuit.rehome_due());
}

#[derive(Default)]
struct CountsConnects {
    connects: std::sync::atomic::AtomicUsize,
}

#[async_trait]
impl Tickets for CountsConnects {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Err("no register here".into())
    }

    async fn connect(&self, _peer: &str) -> Result<CarrierAnswer, String> {
        self.connects.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Err("no connect here".into())
    }

    fn shown(&self) -> String {
        "https://hub.example".into()
    }
}

// 2026-12-14: the nearest placed relay took no socket within the 2 s bound, and every kept
// circuit that fell back was moved back onto it 30 s later, died there and fell back again.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn no_circuit_is_moved_back_while_a_relay_that_took_no_socket_is_held_down() {
    let tickets = Arc::new(CountsConnects::default());
    let carrier = HubCarrier::new(tickets.clone(), [7u8; 32], Timings::default());
    let fallback = keep(&carrier, "on-fallback").await;
    fallback.fell_back(Duration::ZERO);
    carrier.relay_hold.failed("relay+wss://placed.example.test");

    let slot = carrier.kept.slot("on-fallback", CircuitLane::Cheap);
    assert!(!carrier.rehome("on-fallback", CircuitLane::Cheap, &slot).await);
    assert_eq!(
        tickets.connects.load(std::sync::atomic::Ordering::SeqCst),
        0,
        "a kept circuit was dialed back while the relay that took no socket was held down"
    );
    // The circuit on the fallback relay stays, uncut, and its next try waits.
    assert!(!fallback.is_closed());
    assert!(slot.lock().await.live.as_ref().is_some_and(|live| Arc::ptr_eq(live, &fallback)));
    assert!(!fallback.rehome_due());
}
