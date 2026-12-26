//! A machine that may no longer reach this one (`src/hub_carrier_live.rs`): its live circuits end
//! and it gets no new one, once the person turns its consent off here or removes it from the
//! account, also around a time the platform does not answer. Two carriers over cmux's native
//! relay (`cmux-relay`) in process: A dials, B serves and is the machine under test.
#![cfg(unix)]

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use acpmux::hub_carrier::{
    CarrierAnswer, CircuitService, HubCarrier, HubServe, HubStream, ServiceRefusal, SessionGate,
    Tickets, Timings,
};
use base64::Engine;
use serde_json::json;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt};

fn random_key() -> [u8; 32] {
    let mut key = [0u8; 32];
    getrandom::fill(&mut key).unwrap();
    key
}

fn public(key: &[u8; 32]) -> String {
    let secret = x25519_dalek::StaticSecret::from(*key);
    base64::engine::general_purpose::STANDARD
        .encode(x25519_dalek::PublicKey::from(&secret).as_bytes())
}

/// The platform: which machines the account has, and whether it answers a Register at all.
/// Connect tickets always come: a removed machine may hold one it was given before.
struct Platform {
    relay: String,
    /// The slot the machine that registers here serves; every dial goes to B's.
    slot: &'static str,
    machines: Mutex<Vec<String>>,
    down: AtomicBool,
}

#[async_trait::async_trait]
impl Tickets for Platform {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        if self.down.load(Ordering::SeqCst) {
            return Err("503 mesh.authority_unavailable".into());
        }
        Ok(serde_json::from_value(json!({
            "relay": self.relay, "slot": self.slot, "ticket": "open-register",
            "expires_at": 0, "peers": self.machines.lock().unwrap().clone(),
        }))
        .unwrap())
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        Ok(serde_json::from_value(json!({
            "relay": self.relay, "slot": "revocation-slot-b", "ticket": "open-connect",
            "expires_at": 0, "peer_key": peer,
        }))
        .unwrap())
    }
}

/// B's consent, and whether the person turns it off just as an admission has read it.
struct Consent {
    on: AtomicBool,
    off_after_admit: AtomicBool,
    socket: PathBuf,
}

#[async_trait::async_trait]
impl SessionGate for Consent {
    async fn admit(&self, _from: &str) -> Result<PathBuf, ServiceRefusal> {
        if !self.on.load(Ordering::SeqCst) {
            return Err(ServiceRefusal::new("consent_declined", "off"));
        }
        if self.off_after_admit.load(Ordering::SeqCst) {
            self.on.store(false, Ordering::SeqCst);
        }
        Ok(self.socket.clone())
    }

    async fn still_admits(&self) -> bool {
        self.on.load(Ordering::SeqCst)
    }
}

struct World {
    platform: Arc<Platform>,
    consent: Arc<Consent>,
    b: Arc<HubCarrier>,
    b_id: String,
    key_a: [u8; 32],
    timings: Timings,
    _serving: HubServe,
    _dir: tempfile::TempDir,
}

fn fast(lapse: Duration) -> Timings {
    Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        lapse,
        ..Timings::default()
    }
}

/// Echoes each connection's bytes: B's session daemon and its acpmux listener.
async fn echo<R, W>(mut read: R, mut write: W)
where
    R: tokio::io::AsyncRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    let _ = tokio::io::copy(&mut read, &mut write).await;
}

async fn world(lapse: Duration) -> World {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (listener, router) = relay.server_parts(listener);
    tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    });

    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("tui.sock");
    let session = tokio::net::UnixListener::bind(&socket).unwrap();
    tokio::spawn(async move {
        while let Ok((stream, _)) = session.accept().await {
            let (read, write) = stream.into_split();
            tokio::spawn(echo(read, write));
        }
    });
    let acpmux = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let websocket: SocketAddr = acpmux.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((stream, _)) = acpmux.accept().await {
            let (read, write) = stream.into_split();
            tokio::spawn(echo(read, write));
        }
    });

    let (key_a, key_b) = (random_key(), random_key());
    let platform = Arc::new(Platform {
        relay: format!("relay+ws://{address}"),
        slot: "revocation-slot-b",
        machines: Mutex::new(vec![public(&key_a), public(&key_b)]),
        down: AtomicBool::new(false),
    });
    let consent = Arc::new(Consent {
        on: AtomicBool::new(true),
        off_after_admit: AtomicBool::new(false),
        socket,
    });
    let timings = fast(lapse);
    let b = HubCarrier::new(platform.clone(), key_b, timings);
    b.set_session_gate(consent.clone());
    let serving = b.serve(websocket);
    World {
        platform,
        consent,
        b,
        b_id: public(&key_b),
        key_a,
        timings,
        _serving: serving,
        _dir: dir,
    }
}

impl World {
    /// The machine with `key`, as its daemon starts: no circuit to B yet.
    fn machine(&self, key: [u8; 32]) -> Arc<HubCarrier> {
        HubCarrier::new(self.platform.clone(), key, self.timings)
    }

    /// A circuit from `from`, again until B's registration is up.
    async fn first(&self, from: &HubCarrier, service: CircuitService) -> HubStream {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            match from.dial_service(&self.b_id, service).await {
                Ok(circuit) => return circuit,
                Err(e) => assert!(Instant::now() < deadline, "B never admitted A: {e}"),
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    fn remove_a(&self) {
        // B stays one of A's: what ends here is B's doing, or A's in the tests of that.
        self.platform.machines.lock().unwrap().retain(|machine| *machine == self.b_id);
    }
}

async fn carries(circuit: &mut HubStream) -> bool {
    let said = async {
        circuit.write_all(b"ping\n").await.ok()?;
        let mut line = String::new();
        tokio::io::BufReader::new(circuit).read_line(&mut line).await.ok()?;
        (line == "ping\n").then_some(())
    };
    tokio::time::timeout(Duration::from_secs(5), said).await.is_ok_and(|said| said.is_some())
}

/// How long until the circuit ends, or None when it is still open after `within`.
async fn ends(circuit: &mut HubStream, within: Duration) -> Option<Duration> {
    let started = Instant::now();
    let mut byte = [0u8; 1];
    match tokio::time::timeout(within, circuit.read(&mut byte)).await {
        Ok(Ok(0) | Err(_)) => Some(started.elapsed()),
        Ok(Ok(_)) => panic!("the circuit carried a byte nobody sent"),
        Err(_) => None,
    }
}

const LONG: Duration = Duration::from_secs(300);

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn consent_off_ends_the_open_session_circuits_and_admits_no_new_one() {
    for kept in [true, false] {
        let world = world(LONG).await;
        world.b.serve_kept_circuits(kept);
        let a = world.machine(world.key_a);
        let mut session = world.first(&a, CircuitService::CmuxTuiSession).await;
        let mut echo = world.first(&a, CircuitService::Echo).await;
        assert!(carries(&mut session).await);

        world.consent.on.store(false, Ordering::SeqCst);
        let took = ends(&mut session, Duration::from_secs(4)).await;
        assert!(took.is_some(), "kept={kept}: the session circuit outlived its consent");
        let again = a.dial_service(&world.b_id, CircuitService::CmuxTuiSession).await;
        assert!(again.unwrap_err().contains("consent_declined"));
        // What this consent does not govern stays as it was.
        assert!(carries(&mut echo).await, "kept={kept}: another service's circuit ended");

        world.consent.on.store(true, Ordering::SeqCst);
        let mut session = world.first(&a, CircuitService::CmuxTuiSession).await;
        assert!(carries(&mut session).await);
        assert_eq!(ends(&mut session, Duration::from_secs(3)).await, None);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn consent_off_during_an_admission_refuses_the_circuit() {
    let world = world(LONG).await;
    let a = world.machine(world.key_a);
    drop(world.first(&a, CircuitService::Echo).await);
    world.consent.off_after_admit.store(true, Ordering::SeqCst);
    let refused = a.dial_service(&world.b_id, CircuitService::CmuxTuiSession).await;
    assert!(refused.is_err(), "admitted on a consent already off");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_machine_removed_while_connected_loses_every_circuit_and_gets_no_new_one() {
    for kept in [true, false] {
        let world = world(Duration::from_secs(5)).await;
        world.b.serve_kept_circuits(kept);
        let a = world.machine(world.key_a);
        let mut circuits = Vec::new();
        for service in
            [CircuitService::CmuxTuiSession, CircuitService::Echo, CircuitService::Acpmux]
        {
            let mut circuit = world.first(&a, service).await;
            assert!(carries(&mut circuit).await);
            circuits.push(circuit);
        }
        // Still the account's: nothing ends, past the lapse too, while the platform answers.
        assert_eq!(ends(&mut circuits[0], Duration::from_secs(7)).await, None);

        world.remove_a();
        for circuit in &mut circuits {
            let took = ends(circuit, Duration::from_secs(8)).await;
            assert!(took.is_some(), "kept={kept}: a removed machine's circuit stayed open");
        }
        let again = world.machine(world.key_a);
        assert!(again.dial_service(&world.b_id, CircuitService::Echo).await.is_err());
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_machine_removed_while_disconnected_gets_no_circuit() {
    let world = world(LONG).await;
    let a = world.machine(world.key_a);
    drop(world.first(&a, CircuitService::Echo).await);
    drop(a);
    // A key the account never had makes B ask the platform now, while A is still listed: the
    // answer to that ask is not a new one for A's circuit a moment later.
    let stranger = world.machine(random_key());
    assert!(stranger.dial_service(&world.b_id, CircuitService::Echo).await.is_err());

    world.remove_a();
    let again = world.machine(world.key_a);
    let dialed = again.dial_service(&world.b_id, CircuitService::Echo).await;
    assert!(dialed.is_err(), "a removed machine was admitted on an answer from before");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_short_outage_of_the_platform_cuts_nothing_and_a_long_one_does() {
    let world = world(Duration::from_secs(6)).await;
    let a = world.machine(world.key_a);
    let mut circuit = world.first(&a, CircuitService::Echo).await;
    // Admitted on an answer asked for just now, so the lapse runs from here.
    world.platform.down.store(true, Ordering::SeqCst);

    let inside = world.machine(world.key_a);
    let mut second = inside
        .dial_service(&world.b_id, CircuitService::Echo)
        .await
        .expect("a short outage refused a machine of the account");
    assert!(carries(&mut circuit).await && carries(&mut second).await);

    assert!(
        ends(&mut circuit, Duration::from_secs(10)).await.is_some(),
        "a circuit outlived the lapse with no word from the platform"
    );
    let outside = world.machine(world.key_a);
    assert!(
        outside.dial_service(&world.b_id, CircuitService::Echo).await.is_err(),
        "an answer past the lapse admitted a machine"
    );

    world.platform.down.store(false, Ordering::SeqCst);
    let back = world.machine(world.key_a);
    let mut circuit = world.first(&back, CircuitService::Echo).await;
    assert!(carries(&mut circuit).await);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn one_machine_key_holds_a_bounded_number_of_circuits() {
    let world = world(LONG).await;
    // Plain circuits: each dial is a circuit of its own. B's registration takes 64 in all, so
    // without a limit of its own one machine leaves no room for another.
    world.b.serve_kept_circuits(false);
    let a = world.machine(world.key_a);
    let key_c = random_key();
    world.platform.machines.lock().unwrap().push(public(&key_c));

    let mut held = vec![world.first(&a, CircuitService::Echo).await];
    let refused = loop {
        assert!(held.len() < 100, "a machine opened {} circuits", held.len());
        match a.dial_service(&world.b_id, CircuitService::Echo).await {
            Ok(circuit) => held.push(circuit),
            Err(e) => break e,
        }
    };
    assert!(refused.contains("service.busy"), "after {}: {refused}", held.len());
    assert!(held.len() >= 24, "only {} circuits: too few for windows and chats", held.len());
    assert!(carries(&mut held[0]).await, "the limit ended a circuit already open");

    // Another machine has its own room, and a circuit that ends makes room again.
    let c = world.machine(key_c);
    assert!(carries(&mut world.first(&c, CircuitService::Echo).await).await);
    held.pop();
    assert!(carries(&mut world.first(&a, CircuitService::Echo).await).await);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn one_machine_key_holds_a_bounded_number_of_streams() {
    let world = world(LONG).await;
    let a = world.machine(world.key_a);
    let mut held = vec![world.first(&a, CircuitService::Echo).await];
    let refused = loop {
        assert!(held.len() < 700, "a machine opened {} streams", held.len());
        match a.dial_service(&world.b_id, CircuitService::Echo).await {
            Ok(stream) => held.push(stream),
            Err(e) => break e,
        }
    };
    assert!(refused.contains("service.busy"), "after {}: {refused}", held.len());
    assert!(held.len() >= 256, "only {} streams: too few for windows and chats", held.len());
    assert!(carries(&mut held[0]).await, "the limit ended a stream already open");
    held.pop();
    assert!(carries(&mut world.first(&a, CircuitService::Echo).await).await);
}

/// The hub's address book, read after each heartbeat, stops listing a machine the moment it is
/// removed; the platform's own answer may still list it for a while.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_machine_the_hub_stops_listing_loses_its_circuits_at_once() {
    let world = world(LONG).await;
    let a = world.machine(world.key_a);
    let (a_id, other) = (public(&world.key_a), public(&random_key()));
    let mut session = world.first(&a, CircuitService::CmuxTuiSession).await;
    let mut echo = world.first(&a, CircuitService::Echo).await;

    // A machine no read listed yet says nothing, and one it lists stays.
    world.b.book_lists(std::slice::from_ref(&other));
    world.b.book_lists(&[a_id.clone(), other.clone()]);
    assert_eq!(ends(&mut echo, Duration::from_secs(2)).await, None);

    world.b.book_lists(std::slice::from_ref(&other));
    for circuit in [&mut session, &mut echo] {
        let took = ends(circuit, Duration::from_secs(3)).await;
        assert!(took.is_some(), "a circuit of a machine the hub no longer lists stayed open");
    }
    let again = world.machine(world.key_a);
    assert!(
        again.dial_service(&world.b_id, CircuitService::Echo).await.is_err(),
        "a removed machine was admitted on the platform's reused answer"
    );

    // Listed again (it joined again, or a read was wrong): admitted again.
    world.b.book_lists(&[a_id, other]);
    let mut echo = world.first(&again, CircuitService::Echo).await;
    assert!(carries(&mut echo).await);
}

/// The circuits this machine opened to a removed one end by the same two signs, and no dial
/// opens another.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_circuits_opened_to_a_removed_machine_end_too() {
    for (kept, by_book) in [(true, true), (false, true), (true, false), (false, false)] {
        let world = world(LONG).await;
        world.b.serve_kept_circuits(kept);
        // A has a platform view of its own, so what ends a circuit here is A, never B.
        let view = Arc::new(Platform {
            relay: world.platform.relay.clone(),
            slot: "revocation-slot-a",
            machines: Mutex::new(vec![world.b_id.clone()]),
            down: AtomicBool::new(false),
        });
        let a = HubCarrier::new(view.clone(), world.key_a, fast(Duration::from_secs(5)));
        let _serving = a.serve("127.0.0.1:9".parse().unwrap());
        a.book_lists(std::slice::from_ref(&world.b_id));
        let mut echo = world.first(&a, CircuitService::Echo).await;
        let mut link = world.first(&a, CircuitService::Acpmux).await;
        assert!(carries(&mut echo).await && carries(&mut link).await);
        // An outage of the platform alone never ends a circuit this machine opened.
        view.down.store(true, Ordering::SeqCst);
        assert_eq!(ends(&mut echo, Duration::from_secs(7)).await, None);
        view.down.store(false, Ordering::SeqCst);

        if by_book {
            a.book_lists(&[]);
        } else {
            view.machines.lock().unwrap().clear();
        }
        for circuit in [&mut echo, &mut link] {
            let took = ends(circuit, Duration::from_secs(8)).await;
            assert!(took.is_some(), "kept={kept} book={by_book}: a dialed circuit stayed open");
        }
        if by_book {
            let again = a.dial_service(&world.b_id, CircuitService::Echo).await;
            assert!(again.is_err(), "kept={kept}: dialed a removed machine");
        }
    }
}
