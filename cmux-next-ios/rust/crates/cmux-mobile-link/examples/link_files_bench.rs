//! Files, folders and uploads over a shaped link: what a phone waits for today and with ranged
//! reads, a kept copy and resumable uploads (PROTOCOL.md `file-preview` "Ranges", `upload-resume`).
//! One process, one real WireGuard link on a relayed path, shaped as in `link_list_bench` (the
//! profiles of `scripts/list-bench-real-daemon.sh`), beside a chat that streams on the main stream.
//!
//! The Mac's end is a model of hostd's services, byte for byte on the wire: `file-preview`
//! (header, then the file in 64 KiB writes; `offset`, `modified`, `length`), `upload` and
//! `upload-resume` (the offset first, the bytes kept across links), `folders` (`list` as one
//! JSON frame), `chat` (16 KiB chunks at `--chat-kbs`) and `echo`. A file's byte at position
//! `p` is a function of `p`, so each side checks every byte it gets wherever a read starts.
//!
//! `--case`:
//! - `download`: a file of `--bytes`. `before`: nothing shows until the last byte, and a link
//!   that drops starts over. `after`: the first `--first-kb` show, then the rest goes on from
//!   where it is after each drop.
//! - `reopen`: the same file opened a second time. `before`: read again. `after`: the header
//!   alone (`length` 0) says the kept copy is current.
//! - `seek`: a video's first frame and one seek (`--first-kb` at the start, then `--first-kb`
//!   at 60%). `before`: both wait for the whole file. `after`: two ranged reads.
//! - `upload`: `--bytes` to the Mac. `before`: `upload`, from zero after each drop. `after`:
//!   `upload-resume`.
//! - `dir`: a folder of `--entries` as `folders` `list` sends it (one JSON frame).
//!
//! While the case runs, a 32-byte echo every 250 ms on the main stream says what else waits
//! (`echo_p50_ms`, `echo_max_ms`). `--drop-s N` closes the link every N seconds. One JSON line.
//!
//! ```text
//! cargo run --release -p cmux-mobile-link --features testing --example link_files_bench -- \
//!     --row turn --relay-rtt 65 --mbit 1.25 --chat-kbs 140 --case download --bytes 5000000 --policy after
//! ```

use std::collections::HashMap;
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

#[derive(Clone)]
struct Args {
    row: String,
    policy: String,
    case: String,
    lan_rtt_ms: u64,
    relay_rtt_ms: u64,
    mbit: f64,
    queue_ms: u64,
    loss: f64,
    bytes: u64,
    first_kb: u64,
    entries: u64,
    chat_kbs: u64,
    drop_s: u64,
    redial_s: u64,
    limit_s: u64,
}

fn args() -> Args {
    let mut parsed = Args {
        row: "turn".into(),
        policy: "before".into(),
        case: "download".into(),
        lan_rtt_ms: 6,
        relay_rtt_ms: 60,
        mbit: 0.0,
        queue_ms: 100,
        loss: 0.0,
        bytes: 5_000_000,
        first_kb: 64,
        entries: 5000,
        chat_kbs: 0,
        drop_s: 0,
        redial_s: 1,
        limit_s: 600,
    };
    let raw: Vec<String> = std::env::args().skip(1).collect();
    for pair in raw.chunks(2) {
        let [flag, value] = pair else {
            eprintln!("a flag without a value");
            std::process::exit(2);
        };
        let number = || value.parse::<u64>().expect("a number");
        let real = || value.parse::<f64>().expect("a number");
        match flag.as_str() {
            "--row" => parsed.row = value.clone(),
            "--policy" => parsed.policy = value.clone(),
            "--case" => parsed.case = value.clone(),
            "--lan-rtt" => parsed.lan_rtt_ms = number(),
            "--relay-rtt" => parsed.relay_rtt_ms = number(),
            "--mbit" => parsed.mbit = real(),
            "--queue-ms" => parsed.queue_ms = number(),
            "--loss" => parsed.loss = real(),
            "--bytes" => parsed.bytes = number(),
            "--first-kb" => parsed.first_kb = number(),
            "--entries" => parsed.entries = number(),
            "--chat-kbs" => parsed.chat_kbs = number(),
            "--drop-s" => parsed.drop_s = number(),
            "--redial-s" => parsed.redial_s = number(),
            "--limit" => parsed.limit_s = number(),
            other => {
                eprintln!("unknown flag {other}");
                std::process::exit(2);
            }
        }
    }
    parsed
}

/// The file's byte at `position`.
fn byte_at(position: u64) -> u8 {
    (position.wrapping_mul(0x9E37_79B9_7F4A_7C15) >> 56) as u8
}

fn fill(start: u64, count: usize) -> Bytes {
    Bytes::from((0..count as u64).map(|index| byte_at(start + index)).collect::<Vec<u8>>())
}

fn matches(start: u64, bytes: &[u8]) -> bool {
    bytes.iter().enumerate().all(|(index, byte)| *byte == byte_at(start + index as u64))
}

fn arg_u64(args: &serde_json::Value, key: &str) -> Option<u64> {
    let value = args.get(key)?;
    value.as_u64().or_else(|| value.as_str()?.parse().ok())
}

const MODIFIED: u64 = 1_765_000_000_000;

/// A `folders` `list` answer of `entries` items, about as hostd encodes a source folder.
fn listing(entries: u64) -> String {
    let items: Vec<serde_json::Value> = (0..entries)
        .map(|index| {
            serde_json::json!({
                "name": format!("component-{index:05}-{}.tsx", ["view", "model", "store", "test"][(index % 4) as usize]),
                "kind": "file",
                "size": 1000 + index * 37 % 90_000,
                "modified_ms": MODIFIED - index * 86_400_000 % 9_000_000_000,
            })
        })
        .collect();
    serde_json::json!({"v": 1, "path": "/Users/me/project/src", "parent": "/Users/me/project", "home": "/Users/me",
                       "full_disk": false, "entries": items, "truncated": false})
    .to_string()
}

#[derive(Default)]
struct Mac {
    /// Bytes held per resumable upload, across links.
    held: Mutex<HashMap<String, u64>>,
    /// Bytes that were not the file's (must stay 0).
    wrong: AtomicU64,
    /// File bytes sent by `file-preview`, across links.
    sent: AtomicU64,
}

/// The Mac's end of one link.
async fn serve(link: cmux_mobile_link::Link, mac: Arc<Mac>, args: Arc<Args>) {
    while let Some(incoming) = link.accept().await {
        let (sender, mut receiver) = incoming.channel.split();
        let (mac, args, open) = (Arc::clone(&mac), Arc::clone(&args), incoming.args.clone());
        match incoming.service.as_str() {
            "echo" => {
                tokio::spawn(async move {
                    while let Some(ChannelEvent::Data(bytes)) = receiver.recv().await {
                        if sender.send(bytes).await.is_err() {
                            return;
                        }
                    }
                });
            }
            "chat" => {
                tokio::spawn(async move {
                    let pause =
                        Duration::from_secs_f64(CHUNK as f64 / (args.chat_kbs.max(1) as f64 * 1000.0));
                    let chunk = Bytes::from(vec![0x55u8; CHUNK]);
                    let mut due = Instant::now();
                    while sender.send(chunk.clone()).await.is_ok() {
                        due = (due + pause).max(Instant::now());
                        tokio::time::sleep_until(due).await;
                    }
                });
            }
            "folders" => {
                tokio::spawn(async move {
                    let _ = sender.send(Bytes::from(listing(args.entries))).await;
                    sender.close("eof", "").await;
                });
            }
            "file-preview" => {
                tokio::spawn(async move {
                    let size = args.bytes;
                    let ranged = args.policy == "after";
                    let start = match (arg_u64(&open, "offset"), arg_u64(&open, "modified")) {
                        (Some(offset), Some(MODIFIED)) if ranged && offset <= size => offset,
                        _ => 0,
                    };
                    let count = arg_u64(&open, "length")
                        .filter(|_| ranged)
                        .map_or(size - start, |n| n.min(size - start));
                    let header = if ranged {
                        serde_json::json!({"size": size, "offset": start, "modified": MODIFIED, "tag": "t"})
                    } else {
                        serde_json::json!({"size": size})
                    };
                    if sender.send(Bytes::from(header.to_string())).await.is_err() {
                        return;
                    }
                    let mut at = start;
                    while at < start + count {
                        let take = (start + count - at).min(64 * 1024);
                        if sender.send(fill(at, take as usize)).await.is_err() {
                            return;
                        }
                        mac.sent.fetch_add(take, Ordering::Relaxed);
                        at += take;
                    }
                    sender.close("eof", "").await;
                });
            }
            "upload" | "upload-resume" => {
                let resumable = incoming.service == "upload-resume";
                tokio::spawn(async move {
                    let size = arg_u64(&open, "size").unwrap_or(0);
                    let id = open.get("id").and_then(|id| id.as_str()).unwrap_or("plain").to_owned();
                    let mut have = if resumable { lock(&mac.held).get(&id).copied().unwrap_or(0) } else { 0 };
                    if resumable && sender.send(Bytes::from(format!("{{\"offset\":{have}}}"))).await.is_err()
                    {
                        return;
                    }
                    while have < size {
                        match receiver.recv().await {
                            Some(ChannelEvent::Data(bytes)) => {
                                if !matches(have, &bytes) {
                                    mac.wrong.fetch_add(1, Ordering::Relaxed);
                                }
                                have += bytes.len() as u64;
                                if resumable {
                                    lock(&mac.held).insert(id.clone(), have);
                                }
                            }
                            // `upload` drops what arrived; `upload-resume` keeps it.
                            _ => return,
                        }
                    }
                    let _ =
                        sender.send(Bytes::from(format!("{{\"path\":\"/tmp/x\",\"size\":{size}}}"))).await;
                    sender.close("eof", "").await;
                });
            }
            _ => sender.close("unknown_service", "").await,
        }
    }
}

/// What the phone has of the case so far, across links.
#[derive(Default)]
struct Progress {
    /// When something could first be shown (ms from the start).
    first_ms: Option<u64>,
    /// When the case was whole.
    whole_ms: Option<u64>,
    /// File bytes the phone holds (download) or the Mac acknowledged (upload).
    have: u64,
    /// The first open is done (`reopen`).
    opened_once_ms: Option<u64>,
    /// `seek`: the second range is in.
    seek_ms: Option<u64>,
    restarts: u64,
    wrong: u64,
    /// Bytes read or sent over all tries.
    moved: u64,
}

fn ms(began: Instant) -> u64 {
    u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX)
}

/// Reads one `file-preview` answer: `(header, bytes read)`, or None when the link cut it.
/// Bytes are checked against the file from `expect_start` on and counted into `progress`.
async fn read_range(
    link: &cmux_mobile_link::Link,
    open: serde_json::Value,
    progress: &mut Progress,
    mut on_bytes: impl FnMut(&mut Progress, u64),
) -> Option<(serde_json::Value, u64)> {
    let mut channel = link.open("file-preview", open).await.ok()?;
    let Some(ChannelEvent::Data(header)) = channel.recv().await else { return None };
    let header: serde_json::Value = serde_json::from_slice(&header).ok()?;
    let mut at = header.get("offset").and_then(serde_json::Value::as_u64).unwrap_or(0);
    let start = at;
    loop {
        match channel.recv().await {
            Some(ChannelEvent::Data(bytes)) => {
                if !matches(at, &bytes) {
                    progress.wrong += 1;
                }
                at += bytes.len() as u64;
                progress.moved += bytes.len() as u64;
                on_bytes(progress, at);
            }
            Some(ChannelEvent::Closed(info)) if info.code == "eof" => return Some((header, at - start)),
            _ => return None,
        }
    }
}

/// One link's worth of the case. True when the case is whole.
async fn run(link: &cmux_mobile_link::Link, args: &Args, progress: &mut Progress, began: Instant) -> bool {
    let after = args.policy == "after";
    let first = args.first_kb * 1024;
    let size = args.bytes;
    match args.case.as_str() {
        "dir" => {
            let Ok(mut channel) = link.open("folders", serde_json::json!({"op": "list"})).await else {
                return false;
            };
            let mut bytes = Vec::new();
            loop {
                match channel.recv().await {
                    Some(ChannelEvent::Data(data)) => bytes.extend_from_slice(&data),
                    Some(ChannelEvent::Closed(info)) if info.code == "eof" => break,
                    _ => return false,
                }
            }
            progress.moved += bytes.len() as u64;
            progress.have = bytes.len() as u64;
            // The phone decodes one JSON value: nothing lists before the last byte.
            progress.first_ms = Some(ms(began));
            true
        }
        "download" | "reopen" => {
            if progress.opened_once_ms.is_none() {
                if !after {
                    // The whole file, from its start, each try.
                    if progress.have > 0 {
                        progress.restarts += 1;
                    }
                    progress.have = 0;
                    let read = read_range(link, serde_json::json!({"path": "/f"}), progress, |_, _| {}).await;
                    let Some((_, count)) = read else { return false };
                    progress.have = count;
                    progress.first_ms = Some(ms(began));
                } else {
                    if progress.have == 0 {
                        // The first screen.
                        let open = serde_json::json!({"path": "/f", "length": first.to_string()});
                        let Some((_, count)) = read_range(link, open, progress, |_, _| {}).await else {
                            return false;
                        };
                        progress.have = count;
                        progress.first_ms = Some(ms(began));
                    }
                    if progress.have < size {
                        // The rest, from where the phone is: each byte is kept as it comes.
                        let open = serde_json::json!({"path": "/f", "offset": progress.have.to_string(),
                                                      "modified": MODIFIED.to_string()});
                        let read = read_range(link, open, progress, |progress, at| progress.have = at).await;
                        if read.is_none() {
                            return false;
                        }
                    }
                }
                if progress.have != size {
                    return false;
                }
                progress.opened_once_ms = Some(ms(began));
                if args.case == "download" {
                    return true;
                }
                // `reopen` measures the second open alone.
                progress.first_ms = None;
            }
            let again = Instant::now();
            let open = if after {
                serde_json::json!({"path": "/f", "length": "0"})
            } else {
                serde_json::json!({"path": "/f"})
            };
            let Some((header, count)) = read_range(link, open, progress, |_, _| {}).await else {
                return false;
            };
            if after && header.get("tag").and_then(|tag| tag.as_str()) != Some("t") {
                progress.wrong += 1;
            }
            if !after && count != size {
                return false;
            }
            progress.first_ms = Some(ms(again));
            true
        }
        "seek" => {
            if !after {
                let Some((_, count)) =
                    read_range(link, serde_json::json!({"path": "/f"}), progress, |_, _| {}).await
                else {
                    return false;
                };
                if count != size {
                    return false;
                }
                progress.first_ms = Some(ms(began));
                progress.seek_ms = Some(0);
                return true;
            }
            if progress.first_ms.is_none() {
                let open = serde_json::json!({"path": "/f", "length": first.to_string()});
                if read_range(link, open, progress, |_, _| {}).await.is_none() {
                    return false;
                }
                progress.first_ms = Some(ms(began));
            }
            let seeking = Instant::now();
            let open = serde_json::json!({"path": "/f", "offset": (size * 6 / 10).to_string(),
                                          "modified": MODIFIED.to_string(), "length": first.to_string()});
            let Some((header, _)) = read_range(link, open, progress, |_, _| {}).await else { return false };
            if header.get("offset").and_then(serde_json::Value::as_u64) != Some(size * 6 / 10) {
                progress.wrong += 1;
            }
            progress.seek_ms = Some(ms(seeking));
            true
        }
        "upload" => {
            let service = if after { "upload-resume" } else { "upload" };
            let open = serde_json::json!({"name": "clip.mov", "size": size.to_string(), "id": "bench-upload-1",
                                          "sha256": "0".repeat(64)});
            let Ok(mut channel) = link.open(service, open).await else { return false };
            let mut at = 0;
            if after {
                let Some(ChannelEvent::Data(first)) = channel.recv().await else { return false };
                let held = serde_json::from_slice::<serde_json::Value>(&first).ok();
                at =
                    held.and_then(|held| held.get("offset").and_then(serde_json::Value::as_u64)).unwrap_or(0);
            } else if progress.have > 0 {
                progress.restarts += 1;
            }
            progress.have = at;
            if progress.first_ms.is_none() {
                progress.first_ms = Some(ms(began));
            }
            while at < size {
                let take = (size - at).min(192 * 1024);
                if channel.send(fill(at, take as usize)).await.is_err() {
                    return false;
                }
                at += take;
                progress.moved += take;
                progress.have = at;
            }
            matches!(channel.recv().await, Some(ChannelEvent::Data(reply)) if reply.starts_with(b"{\"path\""))
        }
        other => {
            eprintln!("unknown case {other}");
            std::process::exit(2);
        }
    }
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
    let args = Arc::new(args());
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
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.expect("mac");
    let state = Arc::new(Mac::default());
    {
        let (state, args) = (Arc::clone(&state), Arc::clone(&args));
        tokio::spawn(async move {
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
                tokio::spawn(serve(connected.link, Arc::clone(&state), Arc::clone(&args)));
            }
        });
    }
    let phone =
        SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.expect("phone");
    let echoes: Arc<Mutex<Vec<u64>>> = Arc::default();
    let chat = Arc::new(AtomicU64::new(0));
    let mut progress = Progress::default();
    let (mut dials, mut drops, mut path) = (0u64, 0u64, String::new());
    let mut began = Instant::now();
    let mut limit = began + Duration::from_secs(args.limit_s);
    let mut whole = false;
    while !whole && Instant::now() < limit {
        dials += 1;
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
            path = format!("{:?}", *connected.path.borrow());
            // The clock starts with the first link up: the case, not the dial.
            began = Instant::now();
            limit = began + Duration::from_secs(args.limit_s);
        }
        let link = connected.link.clone();
        if args.chat_kbs > 0 {
            if let Ok(channel) = link.open("chat", serde_json::json!({})).await {
                let chat = Arc::clone(&chat);
                tokio::spawn(async move {
                    let (_sender, mut receiver) = channel.split();
                    while let Some(ChannelEvent::Data(bytes)) = receiver.recv().await {
                        chat.fetch_add(bytes.len() as u64, Ordering::Relaxed);
                    }
                });
            }
        }
        // What else waits: a small round trip on the main stream, four times a second.
        if let Ok(channel) = link.open("echo", serde_json::json!({})).await {
            let echoes = Arc::clone(&echoes);
            tokio::spawn(async move {
                let (sender, mut receiver) = channel.split();
                loop {
                    let asked = Instant::now();
                    if sender.send(Bytes::from_static(&[7u8; 32])).await.is_err() {
                        return;
                    }
                    let Some(ChannelEvent::Data(_)) = receiver.recv().await else { return };
                    lock(&echoes).push(ms(asked));
                    tokio::time::sleep_until(asked + Duration::from_millis(250)).await;
                }
            });
        }
        let lost = if args.drop_s > 0 { Instant::now() + Duration::from_secs(args.drop_s) } else { limit };
        let ran = tokio::time::timeout_at(lost.min(limit), run(&link, &args, &mut progress, began)).await;
        link.close("bench");
        match ran {
            Ok(true) => whole = true,
            _ => {
                if Instant::now() < limit {
                    drops += 1;
                    tokio::time::sleep(Duration::from_secs(args.redial_s)).await;
                }
            }
        }
    }
    if whole {
        progress.whole_ms = Some(ms(began));
    }
    let seconds = began.elapsed().as_secs_f64();
    let mut echoes = lock(&echoes).clone();
    echoes.sort_unstable();
    let p50 = echoes.get(echoes.len() / 2).copied();
    println!(
        "{{\"case\":\"{}\",\"policy\":\"{}\",\"row\":\"{}\",\"path\":\"{}\",\"relay_rtt_ms\":{},\"mbit\":{},\"loss\":{},\
         \"chat_kbs\":{},\"drop_s\":{},\"bytes\":{},\"entries\":{},\"complete\":{},\"first_ms\":{},\"seek_ms\":{},\
         \"first_open_ms\":{},\"whole_ms\":{},\"have\":{},\"moved\":{},\"mac_sent\":{},\"restarts\":{},\"wrong\":{},\
         \"dials\":{},\"drops\":{},\"echo_n\":{},\"echo_p50_ms\":{},\"echo_max_ms\":{},\"chat_kb_s\":{:.0},\
         \"seconds\":{:.1}}}",
        args.case,
        args.policy,
        args.row,
        path,
        args.relay_rtt_ms,
        args.mbit,
        args.loss,
        args.chat_kbs,
        args.drop_s,
        args.bytes,
        args.entries,
        whole,
        optional(progress.first_ms),
        optional(progress.seek_ms),
        optional(progress.opened_once_ms),
        optional(progress.whole_ms),
        progress.have,
        progress.moved,
        state.sent.load(Ordering::Relaxed),
        progress.restarts,
        progress.wrong + state.wrong.load(Ordering::Relaxed),
        dials,
        drops,
        echoes.len(),
        optional(p50),
        optional(echoes.last().copied()),
        chat.load(Ordering::Relaxed) as f64 / 1000.0 / seconds,
        seconds,
    );
}
