//! Keys typed while a file uploads through a 1.5 Mbit/s bottleneck with a 100-packet queue
//! both directions share (the verification pair's rig): an upload may not cost the keys.
//!
//! A transfer that keeps the bottleneck's queue full finishes sooner and every key waits the
//! queue, then a resend when it overflows. The pair measured exactly that on a build whose
//! delay window took any delay larger than its own bytes could have queued for the path's own
//! (the parity beside it queues too, so with repair on the window moved its base up to the
//! standing queue it had built): keys p95 1.2 s for 0.4 s, 11 of 139 over a second, up to 425
//! drops, where the build before it dropped nothing. Here, same rule: p95 748 ms and 652 ms.
//!
//! The clock is Tokio's paused clock, so durations are simulated.

use std::net::SocketAddr;
use std::time::Duration;

use cmux_wg::testing::config_pair;
use cmux_wg::testing::sim::{LinkProfile, SimNet};
use cmux_wg::{SocketPath, UltraChoice, WgNet};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::time::Instant;

const CLIENT: &str = "192.0.2.140:51820";
const SERVER: &str = "192.0.2.141:51820";
const UPLOAD: usize = 2_899_938;
const KEYS: usize = 20;

fn addr(text: &str) -> SocketAddr {
    text.parse().expect("literal address")
}

fn near() -> LinkProfile {
    LinkProfile { latency: Duration::from_millis(2), ..LinkProfile::default() }
}

/// 1.5 Mbit/s, 150 ms each way, 100 datagrams of queue, one queue for both directions.
fn shaped() -> LinkProfile {
    LinkProfile {
        latency: Duration::from_millis(150),
        rate_bytes: 187_500,
        queue: 100,
        one_queue: true,
        ..LinkProfile::default()
    }
}

struct Run {
    upload: Duration,
    drops: u64,
    /// Round trip of each key's echo, in the order typed.
    keys: Vec<Duration>,
    wire: u64,
}

/// A connection for keys (echoed) and one for the upload; `risen`: both open on a near link
/// that is then shaped (the pair connects first, then turns the shaper on). One key and
/// three quiet seconds, then the upload with a key a second from its second second on.
async fn run(choice: UltraChoice, risen: bool) -> Run {
    let sim = SimNet::new();
    sim.set_link(addr(CLIENT), addr(SERVER), if risen { near() } else { shaped() });
    let configs = config_pair(addr(SERVER));
    let server_path = SocketPath::new(sim.bind(addr(SERVER)).unwrap(), None);
    let server = WgNet::start_with_choice(configs.server, server_path, choice).unwrap();
    let mut file_listener = server.listen(7000).await.unwrap();
    let mut key_listener = server.listen(7001).await.unwrap();
    let client_path = SocketPath::new(sim.bind(addr(CLIENT)).unwrap(), Some(addr(SERVER)));
    let client = WgNet::start_with_choice(configs.client, client_path, choice).unwrap();
    let mut file = client.connect(SocketAddr::new(configs.server_v4, 7000)).await.unwrap();
    let mut file_end = file_listener.accept().await.unwrap();
    let keys = client.connect(SocketAddr::new(configs.server_v4, 7001)).await.unwrap();
    let mut key_end = key_listener.accept().await.unwrap();
    tokio::spawn(async move {
        let mut one = [0u8; 64];
        while let Ok(n) = key_end.read(&mut one).await {
            if n == 0 || key_end.write_all(&one[..n]).await.is_err() {
                break;
            }
        }
    });
    let (mut key_read, mut key_write) = tokio::io::split(keys);

    // The app is connected and has talked (the list, a first key) before the file is chosen.
    let mut warm = vec![0u8; 24 * 1024];
    file.write_all(&warm).await.unwrap();
    file_end.read_exact(&mut warm).await.unwrap();
    tokio::time::sleep(Duration::from_secs(1)).await;
    sim.set_link(addr(CLIENT), addr(SERVER), shaped());
    let mut one = [0u8; 1];
    key_write.write_all(b"k").await.unwrap();
    tokio::time::timeout(Duration::from_secs(30), key_read.read_exact(&mut one))
        .await
        .unwrap()
        .unwrap();
    tokio::time::sleep(Duration::from_secs(3)).await;

    let (drops, sent) = (sim.dropped(), sim.sent_bytes_from(addr(CLIENT)));
    let started = Instant::now();
    let typed: Vec<Instant> =
        (0..KEYS).map(|i| started + Duration::from_secs(2 + i as u64)).collect();
    let typing = typed.clone();
    tokio::spawn(async move {
        for at in typing {
            tokio::time::sleep_until(at).await;
            if key_write.write_all(b"k").await.is_err() {
                break;
            }
        }
    });
    let echoes = tokio::spawn(async move {
        let mut took = Vec::new();
        let mut one = [0u8; 1];
        for at in typed {
            let read = tokio::time::timeout_at(
                at + Duration::from_secs(30),
                key_read.read_exact(&mut one),
            );
            if !matches!(read.await, Ok(Ok(_))) {
                break;
            }
            took.push(Instant::now() - at);
        }
        took
    });
    let write = async { file.write_all(&vec![7u8; UPLOAD]).await.expect("upload write") };
    let read = async {
        let mut sink = vec![0u8; UPLOAD];
        tokio::time::timeout(Duration::from_secs(900), file_end.read_exact(&mut sink))
            .await
            .expect("upload within 900 s")
            .expect("upload read");
    };
    tokio::join!(write, read);
    let upload = started.elapsed();
    let (drops, wire) = (sim.dropped() - drops, sim.sent_bytes_from(addr(CLIENT)) - sent);
    let keys = echoes.await.unwrap();
    client.shutdown().await;
    server.shutdown().await;
    Run { upload, drops, keys, wire }
}

/// A key's echo may take this much: the 300 ms round trip and the pair's bar of 0.15 s over
/// what the build before measured (0.4 s), rounded.
const KEY_P95: Duration = Duration::from_millis(500);
/// The upload may take this long: the build before took 79 to 93 s here once the round trip
/// had grown, and 27 to 37 s when it had not.
const UPLOAD_MOST: Duration = Duration::from_secs(45);
/// Datagrams the bottleneck may drop in one upload (the old slow mode dropped two).
const DROPS_MOST: u64 = 5;

async fn keys_cost_nothing(name: &str, choice: UltraChoice, risen: bool) {
    let run = run(choice, risen).await;
    let mut took = run.keys.clone();
    took.sort_unstable();
    let p95 = took.get((took.len() * 95 / 100).min(took.len().saturating_sub(1))).copied();
    eprintln!(
        "KEYS {name}: upload {:.1} s, wire {:.2}x, drops {}, keys {}/{KEYS} p50 {:?} p95 {p95:?} max {:?}",
        run.upload.as_secs_f64(),
        run.wire as f64 / UPLOAD as f64,
        run.drops,
        took.len(),
        took.get(took.len() / 2),
        took.last()
    );
    assert_eq!(took.len(), KEYS, "{name}: every key is echoed");
    assert!(
        p95.is_some_and(|p95| p95 <= KEY_P95),
        "{name}: keys waited behind the upload: p95 {p95:?}, max {:?}, {} drops",
        took.last(),
        run.drops
    );
    assert!(
        run.drops <= DROPS_MOST,
        "{name}: the upload overflowed the queue: {} drops",
        run.drops
    );
    assert!(run.upload <= UPLOAD_MOST, "{name}: the upload took {:?}", run.upload);
}

#[tokio::test(start_paused = true)]
async fn keys_do_not_wait_behind_an_upload() {
    keys_cost_nothing("off, known round trip", UltraChoice::Off, false).await;
    keys_cost_nothing("off, round trip grew", UltraChoice::Off, true).await;
}

/// As the phone runs it: the early resend after the round trip grew turns repair on.
#[tokio::test(start_paused = true)]
async fn keys_do_not_wait_behind_an_upload_with_auto_repair() {
    keys_cost_nothing("auto, known round trip", UltraChoice::AUTO, false).await;
    keys_cost_nothing("auto, round trip grew", UltraChoice::AUTO, true).await;
}

#[tokio::test(start_paused = true)]
async fn keys_do_not_wait_behind_an_upload_with_repair_on() {
    keys_cost_nothing("always, known round trip", UltraChoice::ALWAYS, false).await;
    keys_cost_nothing("always, round trip grew", UltraChoice::ALWAYS, true).await;
}
