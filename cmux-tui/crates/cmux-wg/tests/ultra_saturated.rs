//! What ultra mode's repair costs a bulk download on a link the download fills.
//!
//! Repair for bulk is two parities for a group of four (`BULK_PARITY`): half as many
//! datagrams again. On a link with room that is its whole cost. On a link the download
//! already fills, it should cost that share of the link and no more: the download should take
//! about one and a half times as long.
//!
//! Measured in the link bench (relayed path, 1.5 Mbit/s, 300 ms round trip, 8 background
//! chats and a video, no loss): with repair always on the bulk delivered a third of what it
//! delivered with repair off (video 2.4 against 7.9 MB, background 2.8 against 8.3 MB in
//! the same time), and key echo and a chat's words were about 40 ms later. Auto turns the
//! same repair on after the first loss, so on a slow link one lost datagram costs two
//! thirds of the bulk for Auto's whole hold.
//!
//! The link here drops nothing but what overflows its queue; the clock is Tokio's paused
//! clock, so durations are simulated.

use std::net::SocketAddr;
use std::time::Duration;

use cmux_wg::testing::config_pair;
use cmux_wg::testing::sim::{LinkProfile, SimNet};
use cmux_wg::{SocketPath, UltraChoice, UltraMode, UltraStats, WgNet};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::time::Instant;

const CLIENT: &str = "192.0.2.96:51820";
const SERVER: &str = "192.0.2.97:51820";
/// One way: a 300 ms round trip, a relayed path's.
const ONE_WAY: Duration = Duration::from_millis(150);
/// The bottleneck: about 1.5 Mbit/s of full datagrams each way, with a queue of 100 ms.
const RATE_PPS: u32 = 150;
const QUEUE: u32 = 16;
const DOWNLOAD: usize = 2 * 1024 * 1024;

fn addr(text: &str) -> SocketAddr {
    text.parse().expect("literal address")
}

/// How long a [`DOWNLOAD`] takes with both ends on `choice`, and the server's counters.
async fn download(choice: UltraChoice) -> (Duration, UltraStats) {
    let sim = SimNet::new();
    let link = LinkProfile {
        latency: ONE_WAY,
        rate_pps: RATE_PPS,
        queue: QUEUE,
        ..LinkProfile::default()
    };
    sim.set_link(addr(CLIENT), addr(SERVER), link);
    let configs = config_pair(addr(SERVER));
    let server_path = SocketPath::new(sim.bind(addr(SERVER)).unwrap(), None);
    let server = WgNet::start_with_choice(configs.server, server_path, choice).unwrap();
    let mut listener = server.listen(7000).await.unwrap();
    tokio::spawn(async move {
        while let Some(mut stream) = listener.accept().await {
            tokio::spawn(async move {
                let mut request = [0u8; 1];
                if stream.read_exact(&mut request).await.is_ok() {
                    let _ = stream.write_all(&vec![7u8; DOWNLOAD]).await;
                }
            });
        }
    });
    let client_path = SocketPath::new(sim.bind(addr(CLIENT)).unwrap(), Some(addr(SERVER)));
    let client = WgNet::start_with_choice(configs.client, client_path, choice).unwrap();
    let mut stream = client.connect(SocketAddr::new(configs.server_v4, 7000)).await.unwrap();
    let started = Instant::now();
    stream.write_all(&[1]).await.expect("request");
    let mut body = vec![0u8; DOWNLOAD];
    tokio::time::timeout(Duration::from_secs(600), stream.read_exact(&mut body))
        .await
        .expect("download within 600 s")
        .expect("read");
    let took = started.elapsed();
    let stats = server.ultra_stats();
    client.shutdown().await;
    server.shutdown().await;
    (took, stats)
}

#[tokio::test(start_paused = true)]
async fn repair_on_a_full_link_costs_the_bulk_its_parity_share_and_no_more() {
    let (off, _) = download(UltraChoice::Off).await;
    let (on, stats) = download(UltraChoice::Always(UltraMode::SETTING)).await;
    let ratio = on.as_secs_f64() / off.as_secs_f64();
    let overhead = stats.overhead_bytes as f64 / stats.data_bytes.max(1) as f64;
    eprintln!(
        "2 MiB at {RATE_PPS} datagrams/s, 300 ms: off {off:?}, repair on {on:?} ({ratio:.2}x), \
         repair bytes {overhead:.2} of the data, {stats:?}"
    );
    // Its parity share of the link (half as much again) and a tenth for the groups that close
    // short.
    assert!(ratio <= 1.65, "repair made the download {ratio:.2} times as long: {off:?} to {on:?}");
}
