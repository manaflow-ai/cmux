//! A path whose round trip grows under a connection that already measured it, on the same
//! route: a shaper turned on after the link came up (the verification pair's rig), a network
//! that got slower. Nothing reports it as a route change.
//!
//! The connection kept its 4 ms estimate on what was now a 300 ms round trip. The tail-loss
//! probe (twice the estimate plus 25 ms) and the 200 ms RTO floor fired before every ACK,
//! every resend voided the round-trip sample in progress (Karn), so the estimate never moved:
//! a 600 KB upload sent about ten segments a second twice with nothing lost and took 16 s
//! for 4 s. The pair's slow uploads read the same: 780 to 830 resends, lost 0, 75 s for 36 s.
//!
//! The clock is Tokio's paused clock, so durations are simulated.

use std::io;
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::task::{Context, Poll};
use std::time::Duration;

use cmux_transport::PathId;
use cmux_wg::testing::config_pair;
use cmux_wg::testing::sim::{LinkProfile, SimNet};
use cmux_wg::{Origin, Received, SocketPath, UltraChoice, Underlay, WgNet};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::time::Instant;

const CLIENT: &str = "192.0.2.98:51820";
const SERVER: &str = "192.0.2.99:51820";
const DATA: u8 = 4;
/// Encrypted data messages longer than this carry payload bytes.
const CARRIES_DATA: usize = 300;
const WARM: usize = 24 * 1024;
const UPLOAD: usize = 600_000;

fn addr(text: &str) -> SocketAddr {
    text.parse().expect("literal address")
}

/// Counts the datagrams that carry payload.
struct Counted<U> {
    inner: U,
    data: Arc<AtomicU64>,
}

impl<U: Underlay> Counted<U> {
    fn note(&self, datagram: &[u8]) {
        if datagram.first() == Some(&DATA) && datagram.len() > CARRIES_DATA {
            self.data.fetch_add(1, Ordering::Relaxed);
        }
    }
}

impl<U: Underlay> Underlay for Counted<U> {
    fn send(&mut self, datagram: &[u8]) {
        self.note(datagram);
        self.inner.send(datagram);
    }
    fn send_on(&mut self, path: PathId, datagram: &[u8]) {
        self.note(datagram);
        self.inner.send_on(path, datagram);
    }
    fn flush(&mut self) {
        self.inner.flush();
    }
    fn backlogged(&self) -> bool {
        self.inner.backlogged()
    }
    fn poll_flush(&mut self, cx: &mut Context<'_>) -> Poll<()> {
        self.inner.poll_flush(cx)
    }
    fn poll_recv(&mut self, cx: &mut Context<'_>, buffer: &mut [u8]) -> Poll<io::Result<Received>> {
        self.inner.poll_recv(cx, buffer)
    }
    fn authenticated(&mut self, origin: Origin) {
        self.inner.authenticated(origin);
    }
    fn has_peer(&self) -> bool {
        self.inner.has_peer()
    }
    fn peer_hint(&self) -> Option<SocketAddr> {
        self.inner.peer_hint()
    }
}

struct Cell {
    took: Duration,
    /// Payload datagrams the client sent for the upload.
    data: u64,
    drops: u64,
}

/// A local network's 4 ms round trip.
fn near() -> LinkProfile {
    LinkProfile { latency: Duration::from_millis(2), ..LinkProfile::default() }
}

/// 1.5 Mbit/s of full datagrams and a 300 ms round trip, with room to queue.
fn far() -> LinkProfile {
    LinkProfile {
        latency: Duration::from_millis(150),
        rate_pps: 150,
        queue: 100,
        ..LinkProfile::default()
    }
}

/// A [`WARM`] write over `first`, the link becomes [`far`], `keys` single bytes a second
/// apart, three quiet seconds, then an [`UPLOAD`].
async fn upload(choice: UltraChoice, first: LinkProfile, keys: usize) -> Cell {
    let sim = SimNet::new();
    sim.set_link(addr(CLIENT), addr(SERVER), first);
    let configs = config_pair(addr(SERVER));
    let server_path = SocketPath::new(sim.bind(addr(SERVER)).unwrap(), None);
    let server = WgNet::start_with_choice(configs.server, server_path, choice).unwrap();
    let mut listener = server.listen(7000).await.unwrap();
    let data = Arc::new(AtomicU64::new(0));
    let client_path = Counted {
        inner: SocketPath::new(sim.bind(addr(CLIENT)).unwrap(), Some(addr(SERVER))),
        data: data.clone(),
    };
    let client = WgNet::start_with_choice(configs.client, client_path, choice).unwrap();
    let mut dialed = client.connect(SocketAddr::new(configs.server_v4, 7000)).await.unwrap();
    let mut accepted = listener.accept().await.unwrap();

    let mut sink = vec![0u8; UPLOAD];
    dialed.write_all(&vec![3u8; WARM]).await.expect("warm write");
    tokio::time::timeout(Duration::from_secs(60), accepted.read_exact(&mut sink[..WARM]))
        .await
        .expect("warm within 60 s")
        .expect("warm read");
    tokio::time::sleep(Duration::from_secs(1)).await;
    sim.set_link(addr(CLIENT), addr(SERVER), far());
    for _ in 0..keys {
        dialed.write_all(b"k").await.expect("key write");
        tokio::time::timeout(Duration::from_secs(60), accepted.read_exact(&mut sink[..1]))
            .await
            .expect("key within 60 s")
            .expect("key read");
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    tokio::time::sleep(Duration::from_secs(3)).await;

    let (drops, sent) = (sim.dropped(), data.load(Ordering::Relaxed));
    let started = Instant::now();
    let write = async {
        dialed.write_all(&vec![7u8; UPLOAD]).await.expect("upload write");
    };
    let read = async {
        tokio::time::timeout(Duration::from_secs(900), accepted.read_exact(&mut sink))
            .await
            .expect("upload within 900 s")
            .expect("upload read");
    };
    tokio::join!(write, read);
    let cell = Cell {
        took: started.elapsed(),
        data: data.load(Ordering::Relaxed) - sent,
        drops: sim.dropped() - drops,
    };
    client.shutdown().await;
    server.shutdown().await;
    cell
}

/// The slack over an upload that knew the round trip from its start, once anything was sent
/// after the change (a key): the path's delay is learned from that.
const SLACK: f64 = 1.3;
/// The slack for the upload that is itself the first data after the change. Its first flight
/// is sent twice (the 200 ms RTO floor fires before any ACK can say the round trip grew), and
/// its delay window then takes the new delay for a queue of its own and shrinks for six
/// rounds before it learns otherwise: 2.1 times here, where it was 4. Taking a delay "too
/// large to be ours" for the path's at once made this row 1.28, and cost every key typed
/// during any upload (`keys_during_upload.rs`): with repair beside it the window moved its
/// base up to the queue it had built.
const SLACK_FIRST: f64 = 2.2;

/// Uploads after the round trip grew, with 0, 1 and 3 keys typed first, against `known`.
async fn costs_no_more_than(name: &str, choice: UltraChoice, known: &Cell) {
    let mut slow = Vec::new();
    for keys in [0, 1, 3] {
        let risen = upload(choice, near(), keys).await;
        let ratio = risen.took.as_secs_f64() / known.took.as_secs_f64();
        eprintln!(
            "RISE {name} keys {keys}: known {:?} ({} data), risen {:?} ({ratio:.2}x, {} data, {} drops)",
            known.took, known.data, risen.took, risen.data, risen.drops
        );
        assert_eq!(risen.drops, 0, "{name}, {keys} keys: nothing is dropped");
        if ratio > if keys == 0 { SLACK_FIRST } else { SLACK } {
            slow.push(format!("{keys} keys: {:?} ({ratio:.2}x, {} data)", risen.took, risen.data));
        }
    }
    assert!(
        slow.is_empty(),
        "{name}: uploads took longer once the round trip had grown than the {:?} ({} data) of \
         one that knew it: {slow:?}",
        known.took,
        known.data
    );
}

/// With repair off: the stack's timers and the delay window alone.
#[tokio::test(start_paused = true)]
async fn an_upload_after_the_round_trip_grew_costs_what_a_known_one_does() {
    let known = upload(UltraChoice::Off, far(), 0).await;
    costs_no_more_than("off", UltraChoice::Off, &known).await;
}

/// With Auto, as the phone runs it. The one early resend turns repair on (the pair's rows
/// read `on, why=resent` seconds before Send), so the upload it is held to is one with repair
/// on.
#[tokio::test(start_paused = true)]
async fn an_upload_after_the_round_trip_grew_costs_what_a_known_one_does_with_auto_repair() {
    let known = upload(UltraChoice::ALWAYS, far(), 0).await;
    costs_no_more_than("auto", UltraChoice::AUTO, &known).await;
}

/// With repair always on.
#[tokio::test(start_paused = true)]
async fn an_upload_after_the_round_trip_grew_costs_what_a_known_one_does_with_repair_on() {
    let known = upload(UltraChoice::ALWAYS, far(), 0).await;
    costs_no_more_than("always", UltraChoice::ALWAYS, &known).await;
}
