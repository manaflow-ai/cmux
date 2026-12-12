//! A terminal that floods output, on each path of a real WireGuard link, in
//! one process (fake signaling with its relay, a loopback TURN server, both
//! tunnels' underlays as they ship): how fast the flood arrives, how long it
//! stalls, and what a key typed meanwhile waits for.
//!
//! The Mac side serves three channels, as hostd does for two terminals:
//!
//! - `flood` (bulk): asked for N bytes, it writes them as fast as the link
//!   takes them, in 16 KiB chunks. Each chunk carries the stamp of the last
//!   `A` key, so that key's echo sits in the flood's own stream, behind
//!   whatever output is already queued (the flooding terminal's echo);
//! - `echo` (bulk): the other terminal's output. A `B` key is echoed here;
//! - `keys` (input lane): the phone's keystrokes, each with its send time.
//!
//! The phone types an `A` and a `B` key every 100 ms and pings the link every
//! 250 ms while it reads the flood.
//!
//! The paths are shaped as in `link_echo_bench` (`DialOptions::impair_inbound`:
//! half the round trip on each received datagram), and a path through a
//! server can also be given a bandwidth, `--mbit`: the phone reaches the
//! TURN server or the relay through a forwarder that passes that many
//! megabits a second each way. Over UDP it drops what waits longer than
//! `--queue-ms` (a router's queue); over TCP it stops reading, so the sender
//! backs up, as on a slow network.
//!
//! ```text
//! cargo run --release -p cmux-mobile-link --features testing --example link_flood_bench -- \
//!     --row relay --relay-rtt 60 --mbit 20 --mb 16
//! ```
//!
//! Rows: `lan` (the direct path), `turn` (relay only, TURN over UDP),
//! `turn-tls` (UDP blocked: TURN over TLS), `relay` (cmux's WebSocket
//! relay). `--consume-mbit` reads the flood no faster than that, as a phone
//! that parses and draws it. `--upload 1` sends the bytes the other way
//! instead (the phone uploads a file and the Mac reads it), with the ping
//! beside it. Prints one JSON line.

use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use bytes::Bytes;
use cmux_mobile_link::dial::relay::RelayEndpoint;
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::link::ChannelSender;
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling, TestTurn, is_test_relay};
use cmux_mobile_link::{
    ChannelEvent, DialOptions, Lane, LinkConfig, LinkPath, SignalingClient, TransportKind,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpSocket, UdpSocket};
use tokio::sync::mpsc;
use tokio::time::Instant;

const CHUNK: usize = 16 * 1024;
const HEADER: usize = 1 + 4 + 8;

static LAN_ONE_WAY_US: AtomicU64 = AtomicU64::new(3000);
static RELAY_ONE_WAY_US: AtomicU64 = AtomicU64::new(30_000);

fn impair(via_server: bool, from: &SocketAddr) -> Option<Duration> {
    let relayed = via_server || is_test_relay(from);
    let micros = if relayed { &RELAY_ONE_WAY_US } else { &LAN_ONE_WAY_US };
    Some(Duration::from_micros(micros.load(Ordering::Relaxed)))
}

struct Args {
    row: String,
    lan_rtt_ms: u64,
    relay_rtt_ms: u64,
    megabytes: u64,
    mbit: f64,
    queue_ms: u64,
    consume_mbit: f64,
    idle_keys: u32,
    limit_s: u64,
    /// `--upload 1`: the phone sends the bytes and the Mac reads them (a
    /// file upload), instead of the Mac's flood.
    upload: bool,
    /// `--loss P`: the share (percent) of datagrams the TURN/UDP bottleneck
    /// drops at random each way, besides its tail drop. Needs `--mbit`.
    loss: f64,
}

fn args() -> Args {
    let mut parsed = Args {
        row: "lan".into(),
        lan_rtt_ms: 6,
        relay_rtt_ms: 60,
        megabytes: 16,
        mbit: 0.0,
        queue_ms: 60,
        consume_mbit: 0.0,
        idle_keys: 60,
        limit_s: 90,
        upload: false,
        loss: 0.0,
    };
    let mut iter = std::env::args().skip(1);
    while let Some(flag) = iter.next() {
        let value = iter.next().unwrap_or_default();
        let number = || value.parse::<u64>().unwrap_or(0);
        let real = || value.parse::<f64>().unwrap_or(0.0);
        match flag.as_str() {
            "--row" => parsed.row = value.clone(),
            "--lan-rtt" => parsed.lan_rtt_ms = number(),
            "--relay-rtt" => parsed.relay_rtt_ms = number(),
            "--mb" => parsed.megabytes = number(),
            "--mbit" => parsed.mbit = real(),
            "--queue-ms" => parsed.queue_ms = number(),
            "--consume-mbit" => parsed.consume_mbit = real(),
            "--idle-keys" => parsed.idle_keys = u32::try_from(number()).unwrap_or(u32::MAX),
            "--limit" => parsed.limit_s = number(),
            "--upload" => parsed.upload = number() != 0,
            "--loss" => parsed.loss = real(),
            other => eprintln!("ignoring unknown flag {other}"),
        }
    }
    parsed
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn percentiles(values: &mut [u64]) -> String {
    if values.is_empty() {
        return "null".into();
    }
    values.sort_unstable();
    let at = |p: f64| values[((values.len() as f64 - 1.0) * p).round() as usize] as f64 / 1000.0;
    format!(
        "{{\"n\":{},\"p50\":{:.1},\"p95\":{:.1},\"max\":{:.1}}}",
        values.len(),
        at(0.5),
        at(0.95),
        at(1.0)
    )
}

/// A TCP forwarder to `target` that passes `bytes_per_second` each way and
/// stops reading past it, with small socket buffers, so the sender's own
/// stream backs up as on a slow network.
async fn tcp_throttle(target: SocketAddr, bytes_per_second: f64) -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind the forwarder");
    let address = listener.local_addr().expect("forwarder address");
    tokio::spawn(async move {
        while let Ok((client, _)) = listener.accept().await {
            let _ = client.set_nodelay(true);
            let Ok(socket) = TcpSocket::new_v4() else { continue };
            let _ = socket.set_recv_buffer_size(64 * 1024);
            let _ = socket.set_send_buffer_size(64 * 1024);
            let Ok(server) = socket.connect(target).await else { continue };
            let _ = server.set_nodelay(true);
            let (client_read, client_write) = client.into_split();
            let (server_read, server_write) = server.into_split();
            for (mut from, mut to) in [(client_read, server_write), (server_read, client_write)] {
                tokio::spawn(async move {
                    let mut buffer = vec![0u8; 4096];
                    let mut free_at = Instant::now();
                    loop {
                        let read = match from.read(&mut buffer).await {
                            Ok(0) | Err(_) => break,
                            Ok(read) => read,
                        };
                        let now = Instant::now();
                        free_at = free_at.max(now) + Duration::from_secs_f64(read as f64 / bytes_per_second);
                        if free_at > now + Duration::from_millis(2) {
                            tokio::time::sleep_until(free_at - Duration::from_millis(2)).await;
                        }
                        if to.write_all(&buffer[..read]).await.is_err() {
                            break;
                        }
                    }
                    let _ = to.shutdown().await;
                });
            }
        }
    });
    address
}

/// A UDP forwarder between one client and `target` that passes
/// `bytes_per_second` each way and drops a datagram that would wait longer
/// than `queue` (a router's queue, tail drop).
async fn udp_throttle(target: SocketAddr, bytes_per_second: f64, queue: Duration, loss: f64) -> SocketAddr {
    let front = Arc::new(UdpSocket::bind("127.0.0.1:0").await.expect("bind the forwarder"));
    let back = Arc::new(UdpSocket::bind("127.0.0.1:0").await.expect("bind the forwarder"));
    back.connect(target).await.expect("connect the forwarder");
    let address = front.local_addr().expect("forwarder address");
    let client: Arc<Mutex<Option<SocketAddr>>> = Arc::default();
    let shape = move |mut due: mpsc::UnboundedReceiver<(Instant, Vec<u8>)>,
                      out: Arc<UdpSocket>,
                      to: Option<Arc<Mutex<Option<SocketAddr>>>>| async move {
        while let Some((at, datagram)) = due.recv().await {
            tokio::time::sleep_until(at).await;
            match &to {
                Some(client) => {
                    let to = *lock(client);
                    if let Some(to) = to {
                        let _ = out.send_to(&datagram, to).await;
                    }
                }
                None => {
                    let _ = out.send(&datagram).await;
                }
            }
        }
    };
    let (up_tx, up_rx) = mpsc::unbounded_channel();
    let (down_tx, down_rx) = mpsc::unbounded_channel();
    tokio::spawn(shape(up_rx, Arc::clone(&back), None));
    tokio::spawn(shape(down_rx, Arc::clone(&front), Some(Arc::clone(&client))));
    // The same drops in every run: a fixed seed per direction.
    let dropped = move |state: &mut u64| -> bool {
        *state ^= *state << 13;
        *state ^= *state >> 7;
        *state ^= *state << 17;
        (*state % 1_000_000) as f64 / 10_000.0 < loss
    };
    let admit = move |free_at: &mut Instant, len: usize| -> Option<Instant> {
        let now = Instant::now();
        let depart = (*free_at).max(now);
        if depart - now > queue {
            return None;
        }
        *free_at = depart + Duration::from_secs_f64(len as f64 / bytes_per_second);
        Some(depart)
    };
    {
        let (front, client) = (Arc::clone(&front), Arc::clone(&client));
        tokio::spawn(async move {
            let mut buffer = vec![0u8; 65_535];
            let mut free_at = Instant::now();
            let mut random = 0x9E37_79B9_7F4A_7C15_u64;
            while let Ok((len, from)) = front.recv_from(&mut buffer).await {
                *lock(&client) = Some(from);
                if dropped(&mut random) {
                    continue;
                }
                if let Some(at) = admit(&mut free_at, len) {
                    let _ = up_tx.send((at, buffer[..len].to_vec()));
                }
            }
        });
    }
    tokio::spawn(async move {
        let mut buffer = vec![0u8; 65_535];
        let mut free_at = Instant::now();
        let mut random = 0xD1B5_4A32_D192_ED03_u64;
        while let Ok(len) = back.recv(&mut buffer).await {
            if dropped(&mut random) {
                continue;
            }
            if let Some(at) = admit(&mut free_at, len) {
                let _ = down_tx.send((at, buffer[..len].to_vec()));
            }
        }
    });
    address
}

/// `scheme:host:port?query` with the port replaced.
fn with_port(url: &str, port: u16) -> String {
    let (head, query) = url.split_once('?').map_or((url, None), |(head, query)| (head, Some(query)));
    let (scheme_host, _) = head.rsplit_once(':').expect("a port in the URL");
    match query {
        Some(query) => format!("{scheme_host}:{port}?{query}"),
        None => format!("{scheme_host}:{port}"),
    }
}

fn port_of(url: &str) -> SocketAddr {
    let head = url.split_once('?').map_or(url, |(head, _)| head);
    let host_port = head.split_once(':').expect("a scheme").1.trim_start_matches('/');
    host_port.parse().expect("host:port")
}

#[derive(Default)]
struct Record {
    flood_bytes: u64,
    first_chunk_us: Option<u64>,
    last_chunk_us: Option<u64>,
    longest_gap_us: u64,
    stalls_over_1s: u32,
    same_us: Vec<u64>,
    other_us: Vec<u64>,
    idle_us: Vec<u64>,
    ping_us: Vec<u64>,
    ping_idle_us: Vec<u64>,
    keys_sent: u32,
}

struct Clock(Instant);

impl Clock {
    fn us(&self) -> u64 {
        u64::try_from(self.0.elapsed().as_micros()).unwrap_or(u64::MAX).max(1)
    }
}

fn key(kind: u8, stamp: u64) -> Bytes {
    let mut out = Vec::with_capacity(9);
    out.push(kind);
    out.extend_from_slice(&stamp.to_be_bytes());
    Bytes::from(out)
}

fn stamp_of(bytes: &[u8], at: usize) -> Option<u64> {
    Some(u64::from_be_bytes(bytes.get(at..at + 8)?.try_into().ok()?))
}

/// Upload timeline (`BENCH_TIMELINE=1`): bytes the Mac's sink has read and
/// the last ping's round trip.
static SINK_GOT: AtomicU64 = AtomicU64::new(0);
static LAST_PING_US: AtomicU64 = AtomicU64::new(0);

#[tokio::main(flavor = "multi_thread", worker_threads = 4)]
async fn main() {
    // RUST_LOG=cmux_mobile_link=debug shows the route changes, on stderr.
    let _ = tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_writer(std::io::stderr)
        .try_init();
    let args = args();
    LAN_ONE_WAY_US.store(args.lan_rtt_ms * 500, Ordering::Relaxed);
    RELAY_ONE_WAY_US.store(args.relay_rtt_ms * 500, Ordering::Relaxed);
    let rate = args.mbit * 1_000_000.0 / 8.0;
    let queue = Duration::from_millis(args.queue_ms);
    let turn = TestTurn::start().await;
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let mac_id = uuid::Uuid::new_v4().to_string();
    let phone_id = uuid::Uuid::new_v4().to_string();
    let base = DialOptions {
        include_loopback: true,
        timeout: Duration::from_secs(20),
        turn_tls_roots: Some(turn.roots.clone()),
        impair_inbound: Some(impair),
        ..DialOptions::default()
    };
    let mut phone_options = base.clone();
    let mut mac_options = base.clone();
    match args.row.as_str() {
        "lan" => {}
        "turn" => {
            let mut ice = turn.udp_only();
            if rate > 0.0 {
                let forwarder = udp_throttle(port_of(&ice.urls[0]), rate, queue, args.loss).await;
                ice.urls[0] = with_port(&ice.urls[0], forwarder.port());
            }
            phone_options.ice_servers = vec![ice];
            phone_options.relay_only = true;
            mac_options.ice_servers = vec![turn.ice.clone()];
        }
        "turn-tls" => {
            let mut ice = turn.ice.clone();
            ice.urls.truncate(2);
            if rate > 0.0 {
                let forwarder = tcp_throttle(port_of(&ice.urls[1]), rate).await;
                ice.urls[1] = with_port(&ice.urls[1], forwarder.port());
            }
            phone_options.ice_servers = vec![ice];
            phone_options.block_udp = true;
            mac_options.ice_servers = vec![turn.ice.clone()];
        }
        "relay" => {
            let mut phone_base = server.base_url.clone();
            if rate > 0.0 {
                let target = port_of(&server.base_url);
                let forwarder = tcp_throttle(target, rate).await;
                phone_base = with_port(&server.base_url, forwarder.port());
            }
            phone_options.relay = Some(RelayEndpoint::with_token(phone_base, None, &phone_id, "user:alice"));
            phone_options.force_relay = true;
            mac_options.relay =
                Some(RelayEndpoint::with_token(server.base_url.clone(), None, &mac_id, "user:alice"));
        }
        other => {
            eprintln!("unknown row {other}");
            std::process::exit(2);
        }
    }
    let clock = Arc::new(Clock(Instant::now()));
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.expect("mac");
    let mac_closed = Arc::new(AtomicBool::new(false));
    {
        let mac_closed = Arc::clone(&mac_closed);
        tokio::spawn(async move {
            let Some(session) = mac.next_session().await else { return };
            let events = SessionEvents {
                backend: mac.events(),
                session_id: session.first.session_id.clone(),
                session: session.events,
            };
            let connected = dial::answer(&mac, session.first, events, &mac_options, LinkConfig::default())
                .await
                .expect("answer");
            // The stamp of the last `A` key the flood has not carried yet.
            let pending = Arc::new(AtomicU64::new(0));
            let other: Arc<Mutex<Option<Arc<ChannelSender>>>> = Arc::default();
            while let Some(incoming) = connected.link.accept().await {
                let (sender, mut receiver) = incoming.channel.split();
                match incoming.service.as_str() {
                    "flood" => {
                        let pending = Arc::clone(&pending);
                        tokio::spawn(async move {
                            let Some(ChannelEvent::Data(ask)) = receiver.recv().await else { return };
                            let total = stamp_of(&ask, 0).unwrap_or(0);
                            let (mut sent, mut seq) = (0u64, 0u32);
                            while sent < total {
                                let mut chunk = vec![0x5a; CHUNK];
                                chunk[0] = 1;
                                chunk[1..5].copy_from_slice(&seq.to_be_bytes());
                                chunk[5..13]
                                    .copy_from_slice(&pending.swap(0, Ordering::Relaxed).to_be_bytes());
                                if sender.send(Bytes::from(chunk)).await.is_err() {
                                    return;
                                }
                                sent += CHUNK as u64;
                                seq += 1;
                            }
                            // Keep the channel until the phone has read it all.
                            while receiver.recv().await.is_some() {}
                        });
                    }
                    "sink" => {
                        // An upload: read what the phone was asked to send,
                        // then say it all arrived.
                        tokio::spawn(async move {
                            let Some(ChannelEvent::Data(ask)) = receiver.recv().await else { return };
                            let total = stamp_of(&ask, 0).unwrap_or(0);
                            let mut got = 0u64;
                            while got < total {
                                let Some(ChannelEvent::Data(bytes)) = receiver.recv().await else { return };
                                got += bytes.len() as u64;
                                SINK_GOT.store(got, Ordering::Relaxed);
                            }
                            let _ = sender.send(Bytes::copy_from_slice(&got.to_be_bytes())).await;
                            while receiver.recv().await.is_some() {}
                        });
                    }
                    "echo" => {
                        *lock(&other) = Some(Arc::new(sender));
                        tokio::spawn(async move { while receiver.recv().await.is_some() {} });
                    }
                    "keys" => {
                        let (pending, other) = (Arc::clone(&pending), Arc::clone(&other));
                        tokio::spawn(async move {
                            let _sender = sender;
                            while let Some(ChannelEvent::Data(bytes)) = receiver.recv().await {
                                match bytes.first() {
                                    Some(b'A') => {
                                        if let Some(stamp) = stamp_of(&bytes, 1) {
                                            pending.store(stamp, Ordering::Relaxed);
                                        }
                                    }
                                    _ => {
                                        let echo = lock(&other).clone();
                                        if let Some(echo) = echo {
                                            let _ = echo.send(bytes).await;
                                        }
                                    }
                                }
                            }
                        });
                    }
                    _ => {}
                }
            }
            mac_closed.store(true, Ordering::Relaxed);
        });
    }
    let phone =
        SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.expect("phone");
    let dialed = Instant::now();
    let connected =
        match dial::connect(&phone, &mac_id, TransportKind::WireGuard, &phone_options, LinkConfig::default())
            .await
        {
            Ok(connected) => connected,
            Err(error) => {
                println!("{{\"row\":\"{}\",\"error\":\"dial: {error}\"}}", args.row);
                return;
            }
        };
    let dial_ms = dialed.elapsed().as_secs_f64() * 1000.0;
    let record = Arc::new(Mutex::new(Record::default()));
    let path_changes = Arc::new(AtomicU64::new(0));
    {
        let (mut watch, path_changes) = (connected.path.clone(), Arc::clone(&path_changes));
        tokio::spawn(async move {
            while watch.changed().await.is_ok() {
                path_changes.fetch_add(1, Ordering::Relaxed);
            }
        });
    }
    let other = connected.link.open("echo", serde_json::json!({})).await.expect("open echo");
    let keys = connected.link.open_on("keys", serde_json::json!({}), Lane::Input).await.expect("open keys");
    let flood = connected.link.open("flood", serde_json::json!({})).await.expect("open flood");
    let (keys_sender, _keys_receiver) = keys.split();
    let on_input_stream = keys_sender.on_input_stream();
    let keys = Arc::new(keys_sender);
    let flooding = Arc::new(AtomicBool::new(false));
    // The other terminal's echoes.
    {
        let (clock, record, flooding) = (Arc::clone(&clock), Arc::clone(&record), Arc::clone(&flooding));
        let (_other_sender, mut other_receiver) = other.split();
        tokio::spawn(async move {
            let _keep = _other_sender;
            while let Some(ChannelEvent::Data(bytes)) = other_receiver.recv().await {
                let Some(stamp) = stamp_of(&bytes, 1) else { continue };
                let took = clock.us().saturating_sub(stamp);
                let mut record = lock(&record);
                if flooding.load(Ordering::Relaxed) {
                    record.other_us.push(took);
                } else {
                    record.idle_us.push(took);
                }
            }
        });
    }
    // Idle: keys and pings with nothing else on the link.
    for _ in 0..args.idle_keys {
        let _ = keys.send(key(b'B', clock.us())).await;
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    for _ in 0..10 {
        if let Ok(Ok(rtt)) = tokio::time::timeout(Duration::from_secs(5), connected.link.ping()).await {
            lock(&record).ping_idle_us.push(u64::try_from(rtt.as_micros()).unwrap_or(u64::MAX));
        }
    }
    tokio::time::sleep(Duration::from_millis(300)).await;
    let path_at_start = *connected.path.borrow();
    let changes_before = path_changes.load(Ordering::Relaxed);

    let total = args.megabytes * 1024 * 1024 / CHUNK as u64 * CHUNK as u64;
    if args.upload {
        // The phone's upload, with a ping beside it (the keepalive's view).
        let sink = connected.link.open("sink", serde_json::json!({})).await.expect("open sink");
        let (sink_sender, mut sink_receiver) = sink.split();
        let done = Arc::new(AtomicBool::new(false));
        let pinging = {
            let (record, link, done) = (Arc::clone(&record), connected.link.clone(), Arc::clone(&done));
            tokio::spawn(async move {
                while !done.load(Ordering::Relaxed) {
                    let took = match tokio::time::timeout(Duration::from_secs(20), link.ping()).await {
                        Ok(Ok(rtt)) => rtt,
                        Ok(Err(_)) => break,
                        Err(_) => Duration::from_secs(20),
                    };
                    let took_us = u64::try_from(took.as_micros()).unwrap_or(u64::MAX);
                    lock(&record).ping_us.push(took_us);
                    LAST_PING_US.store(took_us, Ordering::Relaxed);
                    tokio::time::sleep(Duration::from_millis(250)).await;
                }
            })
        };
        let began = Instant::now();
        if std::env::var("BENCH_TIMELINE").is_ok() {
            // Each half second: megabytes the Mac has read, the rate over
            // that half second and the last ping's round trip.
            tokio::spawn(async move {
                let mut before = 0u64;
                loop {
                    tokio::time::sleep(Duration::from_millis(500)).await;
                    let got = SINK_GOT.load(Ordering::Relaxed);
                    eprintln!(
                        "UPTL t={:.1} mb={:.2} mbit={:.1} ping_ms={:.0}",
                        began.elapsed().as_secs_f64(),
                        got as f64 / 1048576.0,
                        (got - before) as f64 * 16.0 / 1e6,
                        LAST_PING_US.load(Ordering::Relaxed) as f64 / 1000.0,
                    );
                    before = got;
                }
            });
        }
        let sending = async {
            sink_sender.send(Bytes::copy_from_slice(&total.to_be_bytes())).await.ok()?;
            let mut sent = 0u64;
            while sent < total {
                sink_sender.send(Bytes::from(vec![0x5a; CHUNK])).await.ok()?;
                sent += CHUNK as u64;
            }
            match sink_receiver.recv().await {
                Some(ChannelEvent::Data(_)) => Some(()),
                _ => None,
            }
        };
        let complete =
            matches!(tokio::time::timeout(Duration::from_secs(args.limit_s), sending).await, Ok(Some(())));
        let seconds = began.elapsed().as_secs_f64();
        done.store(true, Ordering::Relaxed);
        pinging.abort();
        let closed =
            connected.link.is_closed().then(|| connected.link.closed_state().borrow().clone()).flatten();
        let mut record = std::mem::take(&mut *lock(&record));
        println!(
            "{{\"row\":\"{}\",\"upload\":true,\"relay_rtt_ms\":{},\"mbit\":{},\"mb\":{},\"path\":\"{:?}\",\
             \"path_end\":\"{:?}\",\"path_changes\":{},\"complete\":{},\"seconds\":{:.2},\
             \"mbit_delivered\":{:.2},\"ping_ms\":{},\"link_closed\":{},\"mac_closed\":{}}}",
            args.row,
            args.relay_rtt_ms,
            args.mbit,
            args.megabytes,
            path_at_start,
            *connected.path.borrow(),
            path_changes.load(Ordering::Relaxed) - changes_before,
            complete,
            seconds,
            if complete { total as f64 * 8.0 / 1e6 / seconds } else { 0.0 },
            percentiles(&mut record.ping_us),
            closed.map_or_else(|| "null".to_owned(), |why| format!("{why:?}")),
            mac_closed.load(Ordering::Relaxed),
        );
        return;
    }
    // The flood.
    let (flood_sender, mut flood_receiver) = flood.split();
    flooding.store(true, Ordering::Relaxed);
    let began_us = clock.us();
    flood_sender.send(Bytes::copy_from_slice(&total.to_be_bytes())).await.expect("ask for the flood");
    let done = Arc::new(AtomicBool::new(false));
    let typing = {
        let (clock, record, keys, done) =
            (Arc::clone(&clock), Arc::clone(&record), Arc::clone(&keys), Arc::clone(&done));
        tokio::spawn(async move {
            let mut kind = b'A';
            while !done.load(Ordering::Relaxed) {
                if keys.send(key(kind, clock.us())).await.is_err() {
                    break;
                }
                lock(&record).keys_sent += 1;
                kind = if kind == b'A' { b'B' } else { b'A' };
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        })
    };
    let pinging = {
        let (record, link, done) = (Arc::clone(&record), connected.link.clone(), Arc::clone(&done));
        tokio::spawn(async move {
            while !done.load(Ordering::Relaxed) {
                // An unanswered ping counts as its wait: the keepalive's view.
                let took = match tokio::time::timeout(Duration::from_secs(20), link.ping()).await {
                    Ok(Ok(rtt)) => rtt,
                    Ok(Err(_)) => break,
                    Err(_) => Duration::from_secs(20),
                };
                lock(&record).ping_us.push(u64::try_from(took.as_micros()).unwrap_or(u64::MAX));
                tokio::time::sleep(Duration::from_millis(250)).await;
            }
        })
    };
    let consume = args.consume_mbit * 1_000_000.0 / 8.0;
    let reading = {
        let (clock, record) = (Arc::clone(&clock), Arc::clone(&record));
        async move {
            let mut free_at = Instant::now();
            while let Some(ChannelEvent::Data(bytes)) = flood_receiver.recv().await {
                if consume > 0.0 {
                    // The phone's own work on the bytes, before it shows them.
                    free_at =
                        free_at.max(Instant::now()) + Duration::from_secs_f64(bytes.len() as f64 / consume);
                    tokio::time::sleep_until(free_at).await;
                }
                let now = clock.us();
                let mut record = lock(&record);
                if let Some(last) = record.last_chunk_us {
                    let gap = now.saturating_sub(last);
                    record.longest_gap_us = record.longest_gap_us.max(gap);
                    if gap >= 1_000_000 {
                        record.stalls_over_1s += 1;
                    }
                }
                record.first_chunk_us.get_or_insert(now);
                record.last_chunk_us = Some(now);
                record.flood_bytes += bytes.len() as u64;
                if bytes.len() >= HEADER
                    && bytes[0] == 1
                    && let Some(stamp) = stamp_of(&bytes, 5)
                    && stamp != 0
                {
                    record.same_us.push(now.saturating_sub(stamp));
                }
                if record.flood_bytes >= total {
                    break;
                }
            }
        }
    };
    let complete = tokio::time::timeout(Duration::from_secs(args.limit_s), reading).await.is_ok();
    done.store(true, Ordering::Relaxed);
    let ended_us = clock.us();
    flooding.store(false, Ordering::Relaxed);
    typing.abort();
    pinging.abort();
    let closed = connected.link.is_closed().then(|| connected.link.closed_state().borrow().clone()).flatten();
    let path_at_end: LinkPath = *connected.path.borrow();
    // Owned, so the report can sort each list while it reads the counters.
    let mut record = std::mem::take(&mut *lock(&record));
    if !complete && let Some(last) = record.last_chunk_us {
        // Bytes still missing at the limit: the stall lasts at least until now.
        record.longest_gap_us = record.longest_gap_us.max(ended_us.saturating_sub(last));
    }
    let seconds = record.last_chunk_us.unwrap_or(ended_us).saturating_sub(began_us) as f64 / 1e6;
    let megabits = if seconds > 0.0 { record.flood_bytes as f64 * 8.0 / 1e6 / seconds } else { 0.0 };
    let answered = record.same_us.len() + record.other_us.len();
    println!(
        "{{\"row\":\"{}\",\"lan_rtt_ms\":{},\"relay_rtt_ms\":{},\"mbit\":{},\"consume_mbit\":{},\"mb\":{},\
         \"dial_ms\":{:.0},\"input_lane\":{},\"path\":\"{:?}\",\"path_end\":\"{:?}\",\"path_changes\":{},\
         \"idle_echo_ms\":{},\"idle_ping_ms\":{},\
         \"complete\":{},\"delivered_mb\":{:.2},\"seconds\":{:.2},\"mbit_delivered\":{:.2},\
         \"longest_gap_ms\":{:.0},\"stalls_over_1s\":{},\
         \"echo_same_terminal_ms\":{},\"echo_other_terminal_ms\":{},\"ping_ms\":{},\
         \"keys_sent\":{},\"keys_answered\":{},\"link_closed\":{},\"mac_closed\":{}}}",
        args.row,
        args.lan_rtt_ms,
        args.relay_rtt_ms,
        args.mbit,
        args.consume_mbit,
        args.megabytes,
        dial_ms,
        on_input_stream,
        path_at_start,
        path_at_end,
        path_changes.load(Ordering::Relaxed) - changes_before,
        percentiles(&mut record.idle_us),
        percentiles(&mut record.ping_idle_us),
        complete,
        record.flood_bytes as f64 / 1024.0 / 1024.0,
        seconds,
        megabits,
        record.longest_gap_us as f64 / 1000.0,
        record.stalls_over_1s,
        percentiles(&mut record.same_us),
        percentiles(&mut record.other_us),
        percentiles(&mut record.ping_us),
        record.keys_sent,
        answered,
        closed.map_or_else(|| "null".to_owned(), |why| format!("{why:?}")),
        mac_closed.load(Ordering::Relaxed),
    );
}
