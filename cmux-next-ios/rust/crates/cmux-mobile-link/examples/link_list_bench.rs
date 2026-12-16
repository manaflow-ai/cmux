//! The Workspaces list read as pages, on each relayed path of a real WireGuard link, in one
//! process (fake signaling with its relay, a loopback TURN server, both tunnels' underlays as
//! they ship), beside the traffic a phone really has: a chat stream and a browser stream on the
//! link's main stream. It answers one question: does the list arrive, and when.
//!
//! The Mac side serves three channels, as hostd does:
//!
//! - `list`: a page request (its index) is answered after `--serve-ms` (the first one after
//!   `--first-serve-ms`: the snapshot copy) with a page of `--page-kb` incompressible bytes, the
//!   size of a deflated 64 KiB page of slim rows;
//! - `chat`, `browser` (bulk): each writes 16 KiB chunks at its offered rate (`--chat-kbs`,
//!   `--browser-kbs`, KB/s), as fast as the link takes them up to that.
//!
//! The phone side is the app's reader as a model (`WholeListPages.swift`, `DaemonClient.swift`):
//! it opens the `list` channel, reads page 0 (the setup's first page), then each page in turn.
//! A page whose reply brings no bytes for `--stall-s` fails the bind (`reply_timeout`); the
//! channel is closed and opened again after `--rebind-s`. `--policy` says the rest:
//!
//! - `before`: the list's channel on the main stream (bulk), 15 s of no bytes fails the bind, a
//!   new bind goes on from the page it stopped at (what shipped in INTERNAL 1.2.0);
//! - `snapshot`: as `before`, but a new channel starts over at page 0 (snapshot pages before
//!   this change: a snapshot belonged to its connection);
//! - `after`: the setup (and its first page) on the main stream as before, then the pages on a
//!   channel of their own on the input lane (its own stream); a stall is a failure only when
//!   the link itself answers no probe, and a new channel goes on from the same snapshot while
//!   it is under `--snapshot-idle-s` old (else it starts over, counted in `expired`). Past the
//!   snapshot's first page (which says how many rows a page holds and how many there are), up
//!   to `--window` page requests are on their way at once, each for its own rows: the pages
//!   come back one after another with no round trip between them.
//!
//! `--drop-s N` closes the whole link every N seconds and dials again (a network change).
//! `--spike-every-s N` raises the relayed path's round trip to `--spike-ms` (3000) for
//! `--spike-hold-ms` (1500) every N seconds: a cell handover, a relay that stalls.
//! `--row dpi` is a network that drops WireGuard over UDP: the link starts on TURN over UDP,
//! hears nothing and moves to TURN over TLS in its first seconds (a path change under the bind).
//! The paths are shaped as in `link_flood_bench`. Prints one JSON line.
//!
//! `--daemon-sock PATH` reads the list from a real cmux daemon instead of the model: the Mac's
//! end asks the daemon on that Unix socket for each page (`list-workspaces` with `limit`, `after`
//! and `snapshot`, one daemon connection per list channel, as the Mac's host does) and sends the
//! daemon's own reply bytes over the link. The page counts are read from the daemon first, so
//! `--pages`, `--page-kb` and the serve times are the daemon's, not flags. Windowed pages ask the
//! snapshot by rows, three quarters of the first page's each, as the phone does.
//!
//! `--bandwidth-s N` measures the link's bandwidth windows instead of reading the list
//! (`cmux_mobile_link::bandwidth`, the same code the phone and the Mac's host run): for N
//! seconds the Mac sends what `--chat-kbs` offers and the phone uploads what `--up-kbs` offers,
//! both ends close a window every ten seconds, and each window is printed as its own JSON line
//! (`"window"`), then one summary line (`"bandwidth"`) with each end's estimate of its sending
//! rate beside the shaper's `--mbit`.
//!
//! ```text
//! cargo run --release -p cmux-mobile-link --features testing --example link_list_bench -- \
//!     --row turn-tls --relay-rtt 300 --mbit 1.5 --chat-kbs 1000 --policy before
//! ```

use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use bytes::Bytes;
use cmux_mobile_link::dial::relay::RelayEndpoint;
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling, TestTurn, is_test_relay};
use cmux_mobile_link::{ChannelEvent, DialOptions, Lane, LinkConfig, SignalingClient, TransportKind};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpSocket, UdpSocket};
use tokio::sync::mpsc;
use tokio::time::Instant;

const CHUNK: usize = 16 * 1024;

static LAN_ONE_WAY_US: AtomicU64 = AtomicU64::new(3000);
static RELAY_ONE_WAY_US: AtomicU64 = AtomicU64::new(30_000);

fn impair(via_server: bool, from: &SocketAddr) -> Option<Duration> {
    let relayed = via_server || is_test_relay(from);
    let micros = if relayed { &RELAY_ONE_WAY_US } else { &LAN_ONE_WAY_US };
    Some(Duration::from_micros(micros.load(Ordering::Relaxed)))
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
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

struct Args {
    row: String,
    policy: String,
    lan_rtt_ms: u64,
    relay_rtt_ms: u64,
    mbit: f64,
    queue_ms: u64,
    loss: f64,
    pages: u64,
    page_kb: u64,
    serve_ms: u64,
    first_serve_ms: u64,
    chat_kbs: u64,
    browser_kbs: u64,
    /// A file transfer beside them (counted with the browser's bytes).
    file_kbs: u64,
    /// The phone probes the link every this many seconds (a Mac whose signaling refreshes), 0: never.
    probe_s: u64,
    stall_s: u64,
    ceiling_s: u64,
    rebind_s: u64,
    snapshot_idle_s: u64,
    drop_s: u64,
    redial_s: u64,
    limit_s: u64,
    /// `after` only: how many page requests are on their way at once (1: each waits for the last).
    window: u64,
    /// A real daemon's socket: the list's pages are its replies.
    daemon_sock: String,
    /// Measure bandwidth windows for this many seconds instead of reading the list.
    bandwidth_s: u64,
    /// What the phone uploads beside it (KB/s offered), `--bandwidth-s` only.
    up_kbs: u64,
    /// Every this many seconds the relayed path's round trip rises to `spike_ms` for
    /// `spike_hold_ms` (a cell handover, a relay that stalls), 0: never.
    spike_every_s: u64,
    spike_ms: u64,
    spike_hold_ms: u64,
}

fn args() -> Args {
    let mut parsed = Args {
        row: "turn-tls".into(),
        policy: "before".into(),
        lan_rtt_ms: 6,
        relay_rtt_ms: 300,
        mbit: 1.5,
        queue_ms: 60,
        loss: 0.0,
        pages: 45,
        page_kb: 19,
        serve_ms: 0,
        first_serve_ms: 0,
        chat_kbs: 0,
        browser_kbs: 0,
        file_kbs: 0,
        probe_s: 0,
        stall_s: 15,
        ceiling_s: 180,
        rebind_s: 2,
        snapshot_idle_s: 180,
        drop_s: 0,
        redial_s: 1,
        limit_s: 300,
        window: 6,
        daemon_sock: String::new(),
        bandwidth_s: 0,
        up_kbs: 0,
        spike_every_s: 0,
        spike_ms: 3000,
        spike_hold_ms: 1500,
    };
    let mut iter = std::env::args().skip(1);
    while let Some(flag) = iter.next() {
        let value = iter.next().unwrap_or_default();
        let number = || value.parse::<u64>().unwrap_or(0);
        let real = || value.parse::<f64>().unwrap_or(0.0);
        match flag.as_str() {
            "--row" => parsed.row = value.clone(),
            "--policy" => parsed.policy = value.clone(),
            "--lan-rtt" => parsed.lan_rtt_ms = number(),
            "--relay-rtt" => parsed.relay_rtt_ms = number(),
            "--mbit" => parsed.mbit = real(),
            "--queue-ms" => parsed.queue_ms = number(),
            "--loss" => parsed.loss = real(),
            "--pages" => parsed.pages = number(),
            "--page-kb" => parsed.page_kb = number(),
            "--serve-ms" => parsed.serve_ms = number(),
            "--first-serve-ms" => parsed.first_serve_ms = number(),
            "--chat-kbs" => parsed.chat_kbs = number(),
            "--browser-kbs" => parsed.browser_kbs = number(),
            "--file-kbs" => parsed.file_kbs = number(),
            "--probe-s" => parsed.probe_s = number(),
            "--daemon-sock" => parsed.daemon_sock = value.clone(),
            "--stall-s" => parsed.stall_s = number(),
            "--ceiling-s" => parsed.ceiling_s = number(),
            "--rebind-s" => parsed.rebind_s = number(),
            "--snapshot-idle-s" => parsed.snapshot_idle_s = number(),
            "--drop-s" => parsed.drop_s = number(),
            "--redial-s" => parsed.redial_s = number(),
            "--limit" => parsed.limit_s = number(),
            "--window" => parsed.window = number().max(1),
            "--bandwidth-s" => parsed.bandwidth_s = number(),
            "--up-kbs" => parsed.up_kbs = number(),
            "--spike-every-s" => parsed.spike_every_s = number(),
            "--spike-ms" => parsed.spike_ms = number(),
            "--spike-hold-ms" => parsed.spike_hold_ms = number(),
            other => eprintln!("ignoring unknown flag {other}"),
        }
    }
    parsed
}

/// A list request: its kind and the page asked for.
fn ask(kind: u8, page: u64) -> Bytes {
    let mut out = Vec::with_capacity(9);
    out.push(kind);
    out.extend_from_slice(&page.to_be_bytes());
    Bytes::from(out)
}

fn number_at(bytes: &[u8], at: usize) -> Option<u64> {
    Some(u64::from_be_bytes(bytes.get(at..at + 8)?.try_into().ok()?))
}

/// The Mac's daemon as the list sees it: when it last served a page of the
/// snapshot it holds (`None`: it holds none).
#[derive(Default)]
struct Daemon {
    snapshot_served: Mutex<Option<Instant>>,
    /// Real daemon: what its list is, and where the serial reads are.
    real: Mutex<Real>,
}

/// A real daemon's list as the bench reads it.
#[derive(Default)]
struct Real {
    /// The snapshot the pages are read from.
    snapshot: String,
    /// Rows a windowed request asks for, the row its first one starts at, and how many rows there are.
    chunk: u64,
    first_next: u64,
    total: u64,
    /// `after` of each page of a serial read (live pages, and snapshot pages): page n's is the
    /// `next` page n-1 answered.
    live: Vec<u64>,
    serial: Vec<u64>,
    /// Bytes of the list's replies the daemon wrote.
    bytes: u64,
}

/// One connection to the real daemon.
struct DaemonLine {
    read: tokio::io::BufReader<tokio::net::unix::OwnedReadHalf>,
    write: tokio::net::unix::OwnedWriteHalf,
    id: u64,
}

impl DaemonLine {
    async fn open(path: &str) -> Option<Self> {
        let stream = tokio::net::UnixStream::connect(path).await.ok()?;
        let (read, write) = stream.into_split();
        let mut line = Self { read: tokio::io::BufReader::new(read), write, id: 0 };
        // As the phone declares itself: the rows come in the shape it reads.
        line.call(serde_json::json!({"cmd": "set-client-info", "name": "bench", "kind": "ios",
            "device_kind": "iphone", "device_name": "bench", "device_id": "bench",
            "capabilities": ["conversation-tabs-v1", "agent-session-tabs-v1", "page-tabs-v1",
                "list-workspaces-omit-empty-v1", "list-workspaces-slim-v1", "list-workspaces-snapshot-v1"]}))
            .await?;
        Some(line)
    }

    /// One command: its reply line (the bytes the Mac's host would send on) and its `data`.
    async fn call(&mut self, mut request: serde_json::Value) -> Option<(Vec<u8>, serde_json::Value)> {
        use tokio::io::AsyncBufReadExt;
        self.id += 1;
        request["id"] = serde_json::json!(self.id);
        let mut out = serde_json::to_vec(&request).ok()?;
        out.push(b'\n');
        self.write.write_all(&out).await.ok()?;
        loop {
            let mut line = Vec::new();
            if self.read.read_until(b'\n', &mut line).await.ok()? == 0 {
                return None;
            }
            let Ok(value) = serde_json::from_slice::<serde_json::Value>(&line) else { continue };
            if value.get("id").and_then(serde_json::Value::as_u64) != Some(self.id) {
                continue;
            }
            let data = value.get("data").cloned().unwrap_or(serde_json::Value::Null);
            return Some((line, data));
        }
    }

    async fn list(&mut self, mut params: serde_json::Value) -> Option<(Vec<u8>, serde_json::Value)> {
        params["cmd"] = serde_json::json!("list-workspaces");
        self.call(params).await
    }
}

const PAGE_LIMIT: u64 = 100_000;

fn rows(data: &serde_json::Value) -> u64 {
    data.get("workspaces").and_then(serde_json::Value::as_array).map_or(0, |rows| rows.len() as u64)
}

fn next_of(data: &serde_json::Value) -> Option<u64> {
    data.get("next").and_then(serde_json::Value::as_u64)
}

/// Reads the real daemon's list once, to learn how many pages each way of reading it takes.
/// Returns (serial pages, windowed pages, bytes of a serial read).
async fn measure(path: &str, daemon: &Daemon) -> Option<(u64, u64, u64)> {
    let mut line = DaemonLine::open(path).await?;
    let (first, data) = line.list(serde_json::json!({"limit": PAGE_LIMIT, "snapshot": true})).await?;
    let id = data.get("snapshot").and_then(serde_json::Value::as_str)?.to_owned();
    let total = data.get("total").and_then(serde_json::Value::as_u64)?;
    let per = rows(&data);
    let (mut pages, mut bytes, mut next) = (1u64, first.len() as u64, next_of(&data));
    let first_next = next.unwrap_or(total);
    while let Some(after) = next {
        let (reply, data) =
            line.list(serde_json::json!({"limit": PAGE_LIMIT, "after": after, "snapshot": id})).await?;
        pages += 1;
        bytes += reply.len() as u64;
        next = next_of(&data);
    }
    let chunk = (per * 3 / 4).max(1);
    let windowed = 1 + (total - first_next).div_ceil(chunk);
    let mut real = lock(&daemon.real);
    real.chunk = chunk;
    real.first_next = first_next;
    real.total = total;
    Some((pages, windowed, bytes))
}

/// One list request answered by the real daemon: the reply's bytes, or `None` for "the snapshot
/// is gone".
async fn real_page(
    line: &mut DaemonLine,
    daemon: &Daemon,
    kind: u8,
    page: u64,
    windowed: bool,
) -> Option<Option<Vec<u8>>> {
    let at = usize::try_from(page).unwrap_or(0);
    match kind {
        b'F' => {
            let (reply, _) = line.list(serde_json::json!({"limit": PAGE_LIMIT})).await?;
            Some(Some(reply))
        }
        b'P' => {
            let after = if page == 0 { None } else { lock(&daemon.real).live.get(at).copied() };
            let params = match after {
                Some(after) => serde_json::json!({"limit": PAGE_LIMIT, "after": after}),
                None => serde_json::json!({"limit": PAGE_LIMIT}),
            };
            let (reply, data) = line.list(params).await?;
            let mut real = lock(&daemon.real);
            let size = real.live.len().max(at + 2);
            real.live.resize(size, 0);
            real.live[at + 1] = next_of(&data).unwrap_or(0);
            Some(Some(reply))
        }
        b'S' => {
            let (reply, data) = line.list(serde_json::json!({"limit": PAGE_LIMIT, "snapshot": true})).await?;
            let mut real = lock(&daemon.real);
            real.snapshot =
                data.get("snapshot").and_then(serde_json::Value::as_str).unwrap_or_default().to_owned();
            real.serial = vec![0, next_of(&data).unwrap_or(0)];
            Some(Some(reply))
        }
        _ => {
            let (snapshot, chunk, first_next, total, serial) = {
                let real = lock(&daemon.real);
                (real.snapshot.clone(), real.chunk, real.first_next, real.total, real.serial.get(at).copied())
            };
            if windowed {
                // A request by rows; one the daemon's byte bound cut short is followed by its rest.
                let mut after = first_next + (page - 1) * chunk;
                let end = (after + chunk).min(total);
                let mut out = Vec::new();
                while after < end {
                    let (reply, data) = line
                        .list(serde_json::json!({"limit": end - after, "after": after, "snapshot": snapshot}))
                        .await?;
                    if data.get("snapshot_expired").is_some() || rows(&data) == 0 {
                        return Some(None);
                    }
                    after += rows(&data);
                    out.extend_from_slice(&reply);
                }
                return Some(Some(out));
            }
            let after = serial.unwrap_or(0);
            let (reply, data) = line
                .list(serde_json::json!({"limit": PAGE_LIMIT, "after": after, "snapshot": snapshot}))
                .await?;
            if data.get("snapshot_expired").is_some() {
                return Some(None);
            }
            let mut real = lock(&daemon.real);
            let size = real.serial.len().max(at + 2);
            real.serial.resize(size, 0);
            real.serial[at + 1] = next_of(&data).unwrap_or(0);
            Some(Some(reply))
        }
    }
}

/// Bytes each side stream delivered to the phone.
#[derive(Default)]
struct Counters {
    chat: AtomicU64,
    browser: AtomicU64,
}

/// Every bandwidth window either end closed, with the end that closed it.
type Windows = Arc<Mutex<Vec<(&'static str, cmux_mobile_link::bandwidth::Window)>>>;

/// One end's bandwidth windows for the life of `link`: a reading a second, as the phone and the
/// Mac's host take them.
fn meter(side: &'static str, link: cmux_mobile_link::Link, windows: Windows) {
    tokio::spawn(async move {
        let mut meter = cmux_mobile_link::bandwidth::Windows::new();
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tick.tick().await;
            let closed = if link.is_closed() {
                meter.flush(Instant::now())
            } else {
                meter.tick(link.bandwidth_reading())
            };
            if let Some(window) = closed {
                windows.lock().unwrap_or_else(PoisonError::into_inner).push((side, window));
            }
            if link.is_closed() {
                return;
            }
        }
    });
}

fn window_json(side: &str, window: &cmux_mobile_link::bandwidth::Window) -> String {
    let lanes: Vec<String> = window
        .lanes
        .iter()
        .map(|lane| {
            format!(
                "{{\"lane\":\"{}\",\"bytes_out\":{},\"bytes_in\":{},\"queued_bytes\":{},\"queue_age_ms\":{},\"blocked_ms\":{}}}",
                lane.lane, lane.bytes_out, lane.bytes_in, lane.queued_bytes_max, lane.queue_age_max_ms, lane.blocked_ms
            )
        })
        .collect();
    format!(
        "{{\"window\":\"{side}\",\"ms\":{},\"verdict\":\"{}\",\"waited\":\"{}\",\"behind\":\"{}\",\"bytes_out\":{},\"bytes_in\":{},\
         \"tx_kbps\":{},\"tx_kbps_p50\":{},\"tx_kbps_peak\":{},\"tx_samples\":{},\"tx_busy_ms\":{},\"tx_kbps_seen\":{},\"rx_kbps_p50\":{},\
         \"rx_kbps_peak\":{},\"rtt_ms\":{},\"rtt_var_ms\":{},\"rtt_max_ms\":{},\"pings\":{},\"lost\":{},\"lanes\":[{}]}}",
        window.ms,
        window.verdict.name(),
        window.waited.unwrap_or(""),
        window.behind.unwrap_or(""),
        window.bytes_out,
        window.bytes_in,
        optional(window.tx_kbps),
        optional(window.tx_kbps_p50),
        optional(window.tx_kbps_peak),
        window.tx_samples,
        window.tx_busy_ms,
        window.tx_kbps_seen,
        optional(window.rx_kbps_p50),
        window.rx_kbps_peak,
        optional(window.rtt_ms.map(u64::from)),
        optional(window.rtt_var_ms.map(u64::from)),
        optional(window.rtt_max_ms.map(u64::from)),
        window.pings,
        window.lost,
        lanes.join(","),
    )
}

/// One end's summary: the median and the spread of its windows' estimates, and its verdicts.
fn side_json(side: &str, windows: &[(&'static str, cmux_mobile_link::bandwidth::Window)]) -> String {
    let own: Vec<_> = windows.iter().filter(|(name, _)| *name == side).map(|(_, window)| window).collect();
    let mut rates: Vec<u64> = own.iter().filter_map(|window| window.tx_kbps).collect();
    rates.sort_unstable();
    let rank = |p: usize| {
        rates
            .get((rates.len() * p).div_ceil(100).saturating_sub(1).min(rates.len().saturating_sub(1)))
            .copied()
    };
    let count = |name: &str| own.iter().filter(|window| window.verdict.name() == name).count();
    // What the other end received of this end's sending, over the same windows: the truth the estimate is held to.
    let other: Vec<_> = windows.iter().filter(|(name, _)| *name != side).map(|(_, window)| window).collect();
    let (received, over) =
        other.iter().fold((0u64, 0u64), |(bytes, ms), window| (bytes + window.bytes_in, ms + window.ms));
    let delivered = (received * 8).checked_div(over).unwrap_or(0);
    format!(
        "{{\"delivered_kbps\":{delivered},\"windows\":{},\"with_estimate\":{},\"tx_kbps\":{},\"tx_kbps_min\":{},\"tx_kbps_max\":{},\
         \"rx_kbps_peak\":{},\"link_limited\":{},\"queue_limited\":{},\"app_limited\":{},\"peer_limited\":{},\"idle\":{},\
         \"pings\":{},\"lost\":{}}}",
        own.len(),
        rates.len(),
        optional(rank(50)),
        optional(rates.first().copied()),
        optional(rates.last().copied()),
        own.iter().map(|window| window.rx_kbps_peak).max().unwrap_or(0),
        count("link_limited"),
        count("queue_limited"),
        count("app_limited"),
        count("peer_limited"),
        count("idle"),
        own.iter().map(|window| window.pings).sum::<u64>(),
        own.iter().map(|window| window.lost).sum::<u64>(),
    )
}

/// The Mac's end of one link: the three services.
async fn serve(link: cmux_mobile_link::Link, daemon: Arc<Daemon>, args: Arc<Args>, windows: Windows) {
    if args.bandwidth_s > 0 {
        meter("mac", link.clone(), windows);
    }
    while let Some(incoming) = link.accept().await {
        let (sender, mut receiver) = incoming.channel.split();
        match incoming.service.as_str() {
            "list" => {
                let (daemon, args) = (Arc::clone(&daemon), Arc::clone(&args));
                tokio::spawn(async move {
                    let mut line = if args.daemon_sock.is_empty() {
                        None
                    } else {
                        let Some(line) = DaemonLine::open(&args.daemon_sock).await else { return };
                        Some(line)
                    };
                    while let Some(ChannelEvent::Data(request)) = receiver.recv().await {
                        let kind = request.first().copied().unwrap_or(b'P');
                        if let Some(line) = line.as_mut() {
                            let page = number_at(&request, 1).unwrap_or(0);
                            let windowed = args.policy == "after" && args.window > 1;
                            let Some(answer) = real_page(line, &daemon, kind, page, windowed).await else {
                                return;
                            };
                            let (tag, body) = match answer {
                                Some(body) => (b'D', body),
                                None => (b'X', Vec::new()),
                            };
                            lock(&daemon.real).bytes += body.len() as u64;
                            let mut head = vec![tag];
                            head.extend_from_slice(&(body.len() as u64).to_be_bytes());
                            if sender.send(Bytes::from(head)).await.is_err() {
                                return;
                            }
                            for chunk in body.chunks(CHUNK) {
                                if sender.send(Bytes::copy_from_slice(chunk)).await.is_err() {
                                    return;
                                }
                            }
                            continue;
                        }
                        let idle = Duration::from_secs(args.snapshot_idle_s);
                        let expired = kind == b'R'
                            && lock(&daemon.snapshot_served).is_none_or(|served| served.elapsed() > idle);
                        if expired {
                            *lock(&daemon.snapshot_served) = None;
                            let mut head = vec![b'X'];
                            head.extend_from_slice(&0u64.to_be_bytes());
                            if sender.send(Bytes::from(head)).await.is_err() {
                                return;
                            }
                            continue;
                        }
                        // `S` copies the list (the snapshot); `P` reads the live list, whole,
                        // for each page; `R` reads a page of the copy.
                        // `F` is the setup's first page: the first rows of the live list.
                        let wait = match kind {
                            b'S' => args.first_serve_ms,
                            b'P' | b'F' => args.serve_ms,
                            _ => 0,
                        };
                        tokio::time::sleep(Duration::from_millis(wait)).await;
                        if kind == b'S' || kind == b'R' {
                            *lock(&daemon.snapshot_served) = Some(Instant::now());
                        }
                        let total = usize::try_from(args.page_kb).unwrap_or(19) * 1024;
                        let mut head = vec![b'D'];
                        head.extend_from_slice(&(total as u64).to_be_bytes());
                        if sender.send(Bytes::from(head)).await.is_err() {
                            return;
                        }
                        let mut left = total;
                        while left > 0 {
                            let size = left.min(CHUNK);
                            if sender.send(Bytes::from(vec![0x5a; size])).await.is_err() {
                                return;
                            }
                            left -= size;
                        }
                    }
                });
            }
            name @ ("chat" | "browser" | "file") => {
                let rate = match name {
                    "chat" => args.chat_kbs,
                    "browser" => args.browser_kbs,
                    _ => args.file_kbs,
                } * 1000;
                tokio::spawn(async move {
                    // Chunks at the offered rate, slower when the link takes less.
                    let began = Instant::now();
                    let mut sent = 0u64;
                    loop {
                        let due = (began.elapsed().as_secs_f64() * rate as f64) as u64;
                        if sent >= due {
                            tokio::time::sleep(Duration::from_millis(10)).await;
                            continue;
                        }
                        if sender.send(Bytes::from(vec![0x5a; CHUNK])).await.is_err() {
                            return;
                        }
                        sent += CHUNK as u64;
                        // Never owe more than a second: a slow link is not repaid in a burst.
                        sent = sent.max(due.saturating_sub(rate));
                    }
                });
                tokio::spawn(async move { while receiver.recv().await.is_some() {} });
            }
            // The phone's upload: read and dropped.
            "up" => {
                tokio::spawn(async move {
                    let _sender = sender;
                    while receiver.recv().await.is_some() {}
                });
            }
            _ => {}
        }
    }
}

/// What the phone has of the list, across binds and links.
#[derive(Default)]
struct Progress {
    /// The next page to read; `pages` when the list is whole.
    next: u64,
    /// The phone has pages of a snapshot it may ask the daemon to go on from.
    snapshot: bool,
    first_rows_ms: Option<u64>,
    whole_ms: Option<u64>,
    binds: u64,
    timeouts: u64,
    expired: u64,
    restarts: u64,
    pages_read: u64,
    kept_alive: u64,
}

enum Bind {
    Whole,
    /// A reply brought nothing for the stall window: the bind failed.
    TimedOut,
    /// The channel or the link closed under it.
    Closed,
    /// The snapshot expired: the read starts over on a new channel, at once.
    Restart,
}

/// One reply: `Some(true)` a page, `Some(false)` "the snapshot is gone".
async fn reply(
    link: &cmux_mobile_link::Link,
    receiver: &mut cmux_mobile_link::link::ChannelReceiver,
    args: &Args,
    progress: &mut Progress,
) -> Result<bool, Bind> {
    let armed = Instant::now();
    let stall = Duration::from_secs(args.stall_s);
    let ceiling = Duration::from_secs(args.ceiling_s);
    let (mut tag, mut want, mut got) = (0u8, None::<u64>, 0u64);
    let mut last = armed;
    loop {
        if want.is_some_and(|want| got >= want) {
            return Ok(tag == b'D');
        }
        let due = (last + stall).min(armed + ceiling);
        match tokio::time::timeout_at(due, receiver.recv()).await {
            Ok(Some(ChannelEvent::Data(bytes))) => {
                last = Instant::now();
                if want.is_none() {
                    tag = bytes.first().copied().unwrap_or(0);
                    want = number_at(&bytes, 1);
                    got += (bytes.len() as u64).saturating_sub(9);
                } else {
                    got += bytes.len() as u64;
                }
            }
            Ok(_) => return Err(Bind::Closed),
            Err(_) => {
                // The fix: no bytes for the window is a failure only when the link itself
                // is silent; a link that answers is delivering something else first.
                let alive = args.policy == "after"
                    && armed.elapsed() < ceiling
                    && link.probe(Duration::from_secs(5)).await.is_ok();
                if !alive {
                    return Err(Bind::TimedOut);
                }
                progress.kept_alive += 1;
                last = Instant::now();
            }
        }
    }
}

/// One bind: a channel, then pages until the list is whole or the bind fails.
async fn bind(link: &cmux_mobile_link::Link, args: &Args, progress: &mut Progress, began: Instant) -> Bind {
    progress.binds += 1;
    let after = args.policy == "after";
    if after {
        // The setup, as before: its channel on the main stream, with the list's first page
        // (read from the live list), which draws the first rows.
        let setup = tokio::time::timeout(
            Duration::from_secs(args.stall_s),
            link.open_on("list", serde_json::json!({}), Lane::Bulk),
        )
        .await;
        let Ok(Ok(setup)) = setup else { return Bind::Closed };
        let (sender, mut receiver) = setup.split();
        if sender.send(ask(b'F', 0)).await.is_err() {
            return Bind::Closed;
        }
        match reply(link, &mut receiver, args, progress).await {
            Ok(_) => {
                let now = u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX);
                progress.first_rows_ms.get_or_insert(now);
                if args.pages <= 1 {
                    // A list that fits the setup's page is whole with it.
                    progress.next = args.pages;
                    progress.pages_read += 1;
                    progress.whole_ms = Some(now);
                    return Bind::Whole;
                }
            }
            Err(why) => {
                if matches!(why, Bind::TimedOut) {
                    progress.timeouts += 1;
                }
                return why;
            }
        }
    }
    let lane = if after { Lane::Input } else { Lane::Bulk };
    let opened = tokio::time::timeout(
        Duration::from_secs(args.stall_s),
        link.open_on("list", serde_json::json!({}), lane),
    )
    .await;
    let channel = match opened {
        Ok(Ok(channel)) => channel,
        Ok(Err(_)) => return Bind::Closed,
        Err(_) => return Bind::TimedOut,
    };
    let (sender, mut receiver) = channel.split();
    // A snapshot belonged to its channel before the fix: a new channel starts over.
    if args.policy == "snapshot" && progress.next > 0 {
        progress.next = 0;
        progress.restarts += 1;
    }
    // Pages asked for and not answered yet (the daemon answers a connection's requests in order).
    let mut asked: std::collections::VecDeque<(u8, u64)> = std::collections::VecDeque::new();
    let mut ask_next = progress.next;
    while progress.next < args.pages {
        // One request at a time until the snapshot's first page is in; then a window of them.
        let window = if after && progress.snapshot && progress.next > 0 { args.window } else { 1 };
        while (asked.len() as u64) < window && ask_next < args.pages {
            let kind = match args.policy.as_str() {
                "before" => b'P',
                _ if ask_next == 0 || !progress.snapshot => b'S',
                _ => b'R',
            };
            if kind == b'S' {
                progress.next = 0;
                ask_next = 0;
            }
            if sender.send(ask(kind, ask_next)).await.is_err() {
                return Bind::Closed;
            }
            asked.push_back((kind, ask_next));
            ask_next += 1;
        }
        let Some((kind, _)) = asked.pop_front() else { return Bind::Closed };
        match reply(link, &mut receiver, args, progress).await {
            Ok(true) => {
                progress.snapshot = kind != b'P';
                progress.next += 1;
                progress.pages_read += 1;
                let now = u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX);
                progress.first_rows_ms.get_or_insert(now);
                if progress.next >= args.pages {
                    progress.whole_ms = Some(now);
                }
            }
            Ok(false) => {
                // The snapshot is gone: what was asked from it is too. A new channel, a new read.
                progress.expired += 1;
                progress.restarts += 1;
                progress.snapshot = false;
                progress.next = 0;
                return Bind::Restart;
            }
            Err(why) => {
                if matches!(why, Bind::TimedOut) {
                    progress.timeouts += 1;
                }
                return why;
            }
        }
    }
    Bind::Whole
}

fn optional(value: Option<u64>) -> String {
    value.map_or_else(|| "null".to_owned(), |value| value.to_string())
}

#[tokio::main(flavor = "multi_thread", worker_threads = 4)]
async fn main() {
    let _ = tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_writer(std::io::stderr)
        .try_init();
    let mut args = args();
    let daemon = Arc::new(Daemon::default());
    if !args.daemon_sock.is_empty() {
        let Some((serial, windowed, bytes)) = measure(&args.daemon_sock, &daemon).await else {
            eprintln!("link_list_bench: the daemon at {} did not answer a snapshot read", args.daemon_sock);
            std::process::exit(2);
        };
        args.pages = if args.policy == "after" && args.window > 1 { windowed } else { serial };
        args.page_kb = bytes / serial.max(1) / 1024;
        eprintln!(
            "link_list_bench: real daemon: {} rows, {serial} pages serial, {windowed} windowed, {bytes} bytes",
            lock(&daemon.real).total
        );
    }
    let args = Arc::new(args);
    LAN_ONE_WAY_US.store(args.lan_rtt_ms * 500, Ordering::Relaxed);
    RELAY_ONE_WAY_US.store(args.relay_rtt_ms * 500, Ordering::Relaxed);
    if args.spike_every_s > 0 {
        let args = Arc::clone(&args);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(args.spike_every_s)).await;
                RELAY_ONE_WAY_US.store(args.spike_ms * 500, Ordering::Relaxed);
                tokio::time::sleep(Duration::from_millis(args.spike_hold_ms)).await;
                RELAY_ONE_WAY_US.store(args.relay_rtt_ms * 500, Ordering::Relaxed);
            }
        });
    }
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
        // A network whose packet inspection drops WireGuard over UDP (as some carriers do):
        // the dial takes TURN over UDP first, hears nothing, and moves to TURN over TLS.
        "dpi" => {
            let mut ice = turn.ice.clone();
            ice.urls.truncate(2);
            if rate > 0.0 {
                let forwarder = tcp_throttle(port_of(&ice.urls[1]), rate).await;
                ice.urls[1] = with_port(&ice.urls[1], forwarder.port());
            }
            phone_options.ice_servers = vec![ice];
            phone_options.drop_wireguard_udp = true;
            mac_options.ice_servers = vec![turn.ice.clone()];
        }
        "relay" => {
            let mut phone_base = server.base_url.clone();
            if rate > 0.0 {
                let forwarder = tcp_throttle(port_of(&server.base_url), rate).await;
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
    let windows: Windows = Arc::default();
    let mac_windows = Arc::clone(&windows);
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.expect("mac");
    {
        let (daemon, args) = (Arc::clone(&daemon), Arc::clone(&args));
        tokio::spawn(async move {
            // Each dial of the phone's is a new link; the daemon behind them is one.
            while let Some(session) = mac.next_session().await {
                let events = SessionEvents {
                    backend: mac.events(),
                    session_id: session.first.session_id.clone(),
                    session: session.events,
                };
                let Ok(connected) =
                    dial::answer(&mac, session.first, events, &mac_options, LinkConfig::default()).await
                else {
                    continue;
                };
                tokio::spawn(serve(
                    connected.link,
                    Arc::clone(&daemon),
                    Arc::clone(&args),
                    Arc::clone(&mac_windows),
                ));
            }
        });
    }
    let phone =
        SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.expect("phone");
    let counters = Arc::new(Counters::default());
    let mut progress = Progress::default();
    let began = Instant::now();
    let limit = began + Duration::from_secs(args.limit_s);
    let (mut dials, mut drops, mut dial_ms, mut lane) = (0u64, 0u64, 0u64, String::new());
    let mut path = String::new();
    'links: while progress.whole_ms.is_none() && Instant::now() < limit {
        dials += 1;
        let dialing = Instant::now();
        let connected = match dial::connect(
            &phone,
            &mac_id,
            TransportKind::WireGuard,
            &phone_options,
            LinkConfig::default(),
        )
        .await
        {
            Ok(connected) => connected,
            Err(error) => {
                eprintln!("dial: {error}");
                tokio::time::sleep(Duration::from_secs(args.redial_s.max(1))).await;
                continue;
            }
        };
        if dials == 1 {
            dial_ms = u64::try_from(dialing.elapsed().as_millis()).unwrap_or(u64::MAX);
            path = format!("{:?}", *connected.path.borrow());
        }
        let link = connected.link.clone();
        // What else the phone has open: a chat that is streaming and a browser stream.
        for (name, offered) in
            [("chat", args.chat_kbs), ("browser", args.browser_kbs), ("file", args.file_kbs)]
        {
            if offered == 0 {
                continue;
            }
            let Ok(channel) = link.open(name, serde_json::json!({})).await else { continue 'links };
            let counters = Arc::clone(&counters);
            tokio::spawn(async move {
                let (_sender, mut receiver) = channel.split();
                while let Some(ChannelEvent::Data(bytes)) = receiver.recv().await {
                    let counter = if name == "chat" { &counters.chat } else { &counters.browser };
                    counter.fetch_add(bytes.len() as u64, Ordering::Relaxed);
                }
            });
        }
        if args.bandwidth_s > 0 {
            meter("phone", link.clone(), Arc::clone(&windows));
            if args.up_kbs > 0 {
                let Ok(channel) = link.open("up", serde_json::json!({})).await else { continue 'links };
                let rate = args.up_kbs * 1000;
                tokio::spawn(async move {
                    let began = Instant::now();
                    let mut sent = 0u64;
                    loop {
                        let due = (began.elapsed().as_secs_f64() * rate as f64) as u64;
                        if sent >= due {
                            tokio::time::sleep(Duration::from_millis(10)).await;
                            continue;
                        }
                        if channel.send(Bytes::from(vec![0x5a; CHUNK])).await.is_err() {
                            return;
                        }
                        sent = (sent + CHUNK as u64).max(due.saturating_sub(rate));
                    }
                });
            }
        }
        if args.probe_s > 0 {
            // A Mac whose signaling socket reconnects: the phone probes its link each time.
            let (link, every) = (link.clone(), Duration::from_secs(args.probe_s));
            tokio::spawn(async move {
                loop {
                    tokio::time::sleep(every).await;
                    let _ = link.probe(Duration::from_secs(5)).await;
                    if link.closed_state().borrow().is_some() {
                        return;
                    }
                }
            });
        }
        let lost = if args.drop_s > 0 { Instant::now() + Duration::from_secs(args.drop_s) } else { limit };
        let measured = began + Duration::from_secs(args.bandwidth_s);
        let reading = async {
            if args.bandwidth_s > 0 {
                tokio::time::sleep_until(measured).await;
                return true;
            }
            loop {
                match bind(&link, &args, &mut progress, began).await {
                    Bind::Whole => return true,
                    Bind::Closed => return false,
                    Bind::TimedOut => tokio::time::sleep(Duration::from_secs(args.rebind_s)).await,
                    Bind::Restart => {}
                }
            }
        };
        let whole = tokio::time::timeout_at(lost.min(limit), reading).await;
        if lane.is_empty() {
            lane = format!("{:?}", link.input_lane());
        }
        link.close("bench");
        if whole == Ok(true) {
            break;
        }
        if whole.is_err() && Instant::now() < limit {
            // The network changed under the link: the phone dials again.
            drops += 1;
        }
        tokio::time::sleep(Duration::from_secs(args.redial_s)).await;
    }
    let seconds = began.elapsed().as_secs_f64();
    if args.bandwidth_s > 0 {
        // The meters close their last window on the tick after the link closed.
        tokio::time::sleep(Duration::from_millis(2_500)).await;
        let windows = windows.lock().unwrap_or_else(PoisonError::into_inner).clone();
        for (side, window) in &windows {
            println!("{}", window_json(side, window));
        }
        println!(
            "{{\"bandwidth\":true,\"row\":\"{}\",\"path\":\"{}\",\"relay_rtt_ms\":{},\"mbit\":{},\"shaper_kbps\":{:.0},\"loss\":{},\
             \"drop_s\":{},\"chat_kbs\":{},\"up_kbs\":{},\"seconds\":{:.1},\"dials\":{},\"mac\":{},\"phone\":{}}}",
            args.row,
            path,
            args.relay_rtt_ms,
            args.mbit,
            args.mbit * 1000.0,
            args.loss,
            args.drop_s,
            args.chat_kbs,
            args.up_kbs,
            seconds,
            dials,
            side_json("mac", &windows),
            side_json("phone", &windows),
        );
        return;
    }
    println!(
        "{{\"policy\":\"{}\",\"row\":\"{}\",\"path\":\"{}\",\"relay_rtt_ms\":{},\"mbit\":{},\"loss\":{},\
         \"chat_kbs\":{},\"browser_kbs\":{},\"drop_s\":{},\"pages\":{},\"page_kb\":{},\"serve_ms\":{},\
         \"first_serve_ms\":{},\"window\":{},\"complete\":{},\"first_rows_ms\":{},\"whole_ms\":{},\"binds\":{},\
         \"timeouts\":{},\"kept_alive\":{},\"restarts\":{},\"expired\":{},\"pages_read\":{},\
         \"pages_have\":{},\"dials\":{},\"drops\":{},\"dial_ms\":{},\"input_lane\":\"{}\",\
         \"chat_kb_s\":{:.0},\"browser_kb_s\":{:.0},\"seconds\":{:.1}}}",
        args.policy,
        args.row,
        path,
        args.relay_rtt_ms,
        args.mbit,
        args.loss,
        args.chat_kbs,
        args.browser_kbs,
        args.drop_s,
        args.pages,
        args.page_kb,
        args.serve_ms,
        args.first_serve_ms,
        if args.policy == "after" { args.window } else { 1 },
        progress.whole_ms.is_some(),
        optional(progress.first_rows_ms),
        optional(progress.whole_ms),
        progress.binds,
        progress.timeouts,
        progress.kept_alive,
        progress.restarts,
        progress.expired,
        progress.pages_read,
        progress.next,
        dials,
        drops,
        dial_ms,
        lane,
        counters.chat.load(Ordering::Relaxed) as f64 / 1000.0 / seconds,
        counters.browser.load(Ordering::Relaxed) as f64 / 1000.0 / seconds,
        seconds,
    );
}
