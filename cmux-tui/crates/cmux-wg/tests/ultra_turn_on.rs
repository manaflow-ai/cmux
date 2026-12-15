//! What repair costs an upload through a bottleneck with a short queue.
//!
//! Repair for a transfer is two parities for a group of four: half as many datagrams again,
//! so on a link the upload fills it should take about one and a half times as long
//! (`ultra_saturated.rs`). Through a short queue it cost far more. The parity leaves beside
//! the upload's delay window, which counts the connection's own bytes only, and once the
//! queue overflowed every dropped segment was sent again and every resend cleared the
//! window's samples (Karn): the window never measured the queue it kept full.
//!
//! In this simulation (1.5 Mbit/s, 300 ms round trip, 2.9 MB; 18.6 s with repair off): with a
//! queue of 8 datagrams and repair always on, 54.5 s and 1,037 drops, 3.82 MB of data sent;
//! with repair turned on by a loss before the upload, 36.6 s and 966 drops; with a queue of
//! 16 and repair turned on by a loss mid-upload, 37.5 s and 438 drops. A queue of 50 showed
//! none of it.
//!
//! The link carries datagrams under [`SMALL`] bytes without queueing, as one limited in bits
//! a second nearly does: charged a full datagram's time each, the acknowledgements and their
//! parity overflow the way back, which is another matter.
//!
//! The clock is Tokio's paused clock, so durations are simulated.

use std::io;
use std::net::SocketAddr;
use std::task::{Context, Poll};
use std::time::Duration;

use cmux_transport::PathId;
use cmux_wg::testing::config_pair;
use cmux_wg::testing::sim::{LinkProfile, SimNet};
use cmux_wg::{Origin, Received, SocketPath, UltraChoice, UltraStats, Underlay, WgNet};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::time::Instant;

const CLIENT: &str = "192.0.2.96:51820";
const SERVER: &str = "192.0.2.97:51820";
const DATA: u8 = 4;
/// Encrypted data messages longer than this carry payload bytes.
const CARRIES_DATA: usize = 300;
/// One way: a 300 ms round trip, a relayed path's.
const ONE_WAY: Duration = Duration::from_millis(150);
/// About 1.5 Mbit/s of full datagrams each way.
const RATE_PPS: u32 = 150;
const WARM: usize = 24 * 1024;
const UPLOAD: usize = 2_899_914;

fn addr(text: &str) -> SocketAddr {
    text.parse().expect("literal address")
}

/// Drops the data-carrying datagram numbered `drop` (from 1), once.
struct DropOne<U> {
    inner: U,
    seen: usize,
    drop: Option<usize>,
}

impl<U: Underlay> DropOne<U> {
    fn outgoing(&mut self, datagram: &[u8], send: impl Fn(&mut U, &[u8])) {
        if datagram.first() == Some(&DATA) && datagram.len() > CARRIES_DATA {
            self.seen += 1;
            if self.drop == Some(self.seen) {
                return;
            }
        }
        send(&mut self.inner, datagram);
    }
}

impl<U: Underlay> Underlay for DropOne<U> {
    fn send(&mut self, datagram: &[u8]) {
        self.outgoing(datagram, |inner, datagram| inner.send(datagram));
    }
    fn send_on(&mut self, path: PathId, datagram: &[u8]) {
        self.outgoing(datagram, |inner, datagram| inner.send_on(path, datagram));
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
    /// Datagrams the bottleneck's queue dropped during the upload.
    drops: u64,
    stats: UltraStats,
}

/// Acknowledgements and their parity are shorter than this; a full segment is 1,200.
const SMALL: usize = 300;

/// A [`WARM`] write, three quiet seconds, then how long an [`UPLOAD`] takes with both ends on
/// `choice` through a bottleneck that queues `queue` datagrams. The client's `drop`-th
/// data datagram is lost on the way out: up to about 25 that is before the upload, past it
/// inside.
async fn upload(choice: UltraChoice, drop: Option<usize>, queue: u32) -> Cell {
    let sim = SimNet::new();
    let link = LinkProfile {
        latency: ONE_WAY,
        rate_pps: RATE_PPS,
        queue,
        free_under: SMALL,
        ..LinkProfile::default()
    };
    sim.set_link(addr(CLIENT), addr(SERVER), link);
    let configs = config_pair(addr(SERVER));
    let server_path = SocketPath::new(sim.bind(addr(SERVER)).unwrap(), None);
    let server = WgNet::start_with_choice(configs.server, server_path, choice).unwrap();
    let mut listener = server.listen(7000).await.unwrap();
    let client_path = DropOne {
        inner: SocketPath::new(sim.bind(addr(CLIENT)).unwrap(), Some(addr(SERVER))),
        seen: 0,
        drop,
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
    tokio::time::sleep(Duration::from_secs(3)).await;

    let drops = sim.dropped();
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
    let cell =
        Cell { took: started.elapsed(), drops: sim.dropped() - drops, stats: client.ultra_stats() };
    client.shutdown().await;
    server.shutdown().await;
    cell
}

/// Repair's share of the link (half as much again) and a fifth for a short queue.
const SHARE: f64 = 1.7;
/// Drops an upload with repair may add to the same upload without: the measured cases added
/// 400 to 1,000.
const DROPS: u64 = 200;

/// `with` against `off`: within repair's share of the time, and the queue not kept full.
fn assert_costs_its_share(name: &str, off: &Cell, with: &Cell) {
    let ratio = with.took.as_secs_f64() / off.took.as_secs_f64();
    eprintln!(
        "SHORT-QUEUE {name}: off {:?} ({} drops), repair {:?} ({ratio:.2}x, {} drops), {:?}",
        off.took, off.drops, with.took, with.drops, with.stats
    );
    assert!(
        ratio <= SHARE,
        "{name}: repair made the upload {ratio:.2} times as long: {:?} to {:?}",
        off.took,
        with.took
    );
    assert!(
        with.drops <= off.drops + DROPS,
        "{name}: the queue dropped {} datagrams with repair on, {} with it off",
        with.drops,
        off.drops
    );
}

/// Repair on from the start, a queue of 8: the window must learn the link with the parity
/// beside it, not hold the queue full.
#[tokio::test(start_paused = true)]
async fn repair_always_on_through_a_queue_of_eight_costs_its_parity_share() {
    let off = upload(UltraChoice::Off, None, 8).await;
    let always = upload(UltraChoice::ALWAYS, None, 8).await;
    assert_costs_its_share("queue 8, always on", &off, &always);
}

/// A loss before the upload turns Auto on (the pair's slow runs: one resent packet a few
/// seconds before Send), a queue of 8.
#[tokio::test(start_paused = true)]
async fn repair_turned_on_before_an_upload_through_a_queue_of_eight_costs_its_parity_share() {
    let off = upload(UltraChoice::Off, None, 8).await;
    let auto = upload(UltraChoice::AUTO, Some(5), 8).await;
    assert_eq!(auto.stats.auto_on, 1, "Auto turned on once: {:?}", auto.stats);
    assert_costs_its_share("queue 8, on before the upload", &off, &auto);
}

/// A loss two seconds into the upload turns Auto on, a queue of 16: the window was sized for
/// the data alone.
#[tokio::test(start_paused = true)]
async fn repair_turning_on_mid_upload_through_a_queue_of_sixteen_costs_its_parity_share() {
    let off = upload(UltraChoice::Off, Some(200), 16).await;
    let auto = upload(UltraChoice::AUTO, Some(200), 16).await;
    assert_eq!(auto.stats.auto_on, 1, "Auto turned on once: {:?}", auto.stats);
    assert_costs_its_share("queue 16, on mid-upload", &off, &auto);
}
