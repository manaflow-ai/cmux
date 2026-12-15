//! Chief over a shaped link: what the phone waits for when it opens Chief on a Mac, sends a
//! message, and sends one again right after a reconnect, as a model of the phone's requests on
//! the `chief` channel (ChiefDaemonBackend.swift) over the real link and its lanes.
//!
//! `--policy`:
//! - `before`: the requests as the phone made them: `conversation-list` twice (the probe, then
//!   the backend's own), `subscribe`, `conversation-snapshot tail:1`, then the newest page twice
//!   (the store's 50 messages and the history sync's 100), each held until every image in it is read, whole,
//!   in 2 MiB chunks; everything on one channel of the bulk stream.
//! - `trips`: one `conversation-list`, then `subscribe` and the newest page sent together; the
//!   page shows as it lands and its images are read after it, once, in 256 KiB chunks.
//! - `deflate`: `trips`, and the Mac sends the list and the page compressed (`--ratio`).
//! - `lanes`: `deflate`, with the conversation on the input lane and image bytes on a channel of
//!   the bulk stream.
//!
//! A terminal is typed in on the input lane throughout (a key every 100 ms): `keys_idle_*` is its
//! echo before Chief opens, `keys_open_*` while Chief opens and reads its photos.
//!
//! Sizes are flags; the defaults are a test Mac's Chief conversation as its owner sent it
//! (2026-12-11: a 1 KB list, 56 KB for the newest 50 messages with 5 photos of 347 KB in them, the
//! page deflating to 0.47 and a photo piece to 0.77): `--list-kb`, `--page-kb`, `--images`,
//! `--image-kb`, `--ratio`, `--image-ratio`.
//! The link is shaped as in `link_list_bench` (`--row`, `--relay-rtt`, `--mbit`, `--loss`,
//! `--chat-kbs`). Prints one JSON line.
//!
//! ```text
//! cargo run --release -p cmux-mobile-link --features testing --example link_chief_bench -- \
//!     --row turn --relay-rtt 65 --mbit 1.25 --chat-kbs 140 --policy before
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
use tokio::sync::{mpsc, oneshot};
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
    chat_kbs: u64,
    list_kb: u64,
    page_kb: u64,
    images: u64,
    image_kb: u64,
    ratio: f64,
    /// What a photo piece (base64 text) deflates to: about 0.77 for a JPEG or PNG.
    image_ratio: f64,
    sends: u64,
}

fn args() -> Args {
    let mut parsed = Args {
        row: "turn".into(),
        policy: "before".into(),
        lan_rtt_ms: 6,
        relay_rtt_ms: 65,
        mbit: 1.25,
        queue_ms: 60,
        loss: 0.0,
        chat_kbs: 0,
        list_kb: 1,
        page_kb: 56,
        images: 5,
        image_kb: 347,
        ratio: 0.47,
        image_ratio: 0.77,
        sends: 5,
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
            "--chat-kbs" => parsed.chat_kbs = number(),
            "--list-kb" => parsed.list_kb = number(),
            "--page-kb" => parsed.page_kb = number(),
            "--images" => parsed.images = number(),
            "--image-kb" => parsed.image_kb = number(),
            "--ratio" => parsed.ratio = real(),
            "--image-ratio" => parsed.image_ratio = real(),
            "--sends" => parsed.sends = number().max(1),
            other => eprintln!("ignoring unknown flag {other}"),
        }
    }
    parsed
}

/// A request's head: `Q`, its id, the bytes of the reply it asks for, the bytes of its own body.
fn head(id: u32, down: u32, up: u32) -> Bytes {
    let mut bytes = vec![b'Q'];
    bytes.extend_from_slice(&id.to_be_bytes());
    bytes.extend_from_slice(&down.to_be_bytes());
    bytes.extend_from_slice(&up.to_be_bytes());
    Bytes::from(bytes)
}

fn u32_at(bytes: &[u8], at: usize) -> u32 {
    bytes.get(at..at + 4).and_then(|four| four.try_into().ok()).map_or(0, u32::from_be_bytes)
}

/// The Mac's end: each `chief` channel answers its requests one after another, as the Chief's
/// owner answers one connection's lines; `chat` is another chat streaming beside it.
async fn serve(link: cmux_mobile_link::Link, chat_kbs: u64) {
    while let Some(incoming) = link.accept().await {
        let (sender, mut receiver) = incoming.channel.split();
        match incoming.service.as_str() {
            "chief" => {
                tokio::spawn(async move {
                    while let Some(ChannelEvent::Data(request)) = receiver.recv().await {
                        if request.first() != Some(&b'Q') {
                            continue;
                        }
                        let (id, down, mut up) =
                            (u32_at(&request, 1), u32_at(&request, 5), u32_at(&request, 9));
                        while up > 0 {
                            let Some(ChannelEvent::Data(body)) = receiver.recv().await else { return };
                            up = up.saturating_sub(body.len() as u32);
                        }
                        let mut reply = vec![b'D'];
                        reply.extend_from_slice(&id.to_be_bytes());
                        reply.extend_from_slice(&down.to_be_bytes());
                        if sender.send(Bytes::from(reply)).await.is_err() {
                            return;
                        }
                        let mut left = down as usize;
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
            // A terminal's keystrokes: each frame comes straight back.
            "keys" => {
                tokio::spawn(async move {
                    while let Some(ChannelEvent::Data(key)) = receiver.recv().await {
                        if sender.send(key).await.is_err() {
                            return;
                        }
                    }
                });
            }
            "chat" => {
                let rate = chat_kbs * 1000;
                tokio::spawn(async move {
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
                        sent = sent.max(due.saturating_sub(rate));
                    }
                });
                tokio::spawn(async move { while receiver.recv().await.is_some() {} });
            }
            _ => {}
        }
    }
}

type Waiting = Arc<Mutex<HashMap<u32, oneshot::Sender<()>>>>;

/// The phone's end of one `chief` channel: requests go out in the order asked, replies are
/// matched by id, so several can be on their way at once (as `DaemonClient` does).
#[derive(Clone)]
struct Chief {
    out: mpsc::UnboundedSender<(u32, u32, u32)>,
    waiting: Waiting,
    next: Arc<AtomicU64>,
}

impl Chief {
    async fn open(link: &cmux_mobile_link::Link, lane: Lane) -> Option<Self> {
        let channel = link.open_on("chief", serde_json::json!({}), lane).await.ok()?;
        let (sender, mut receiver) = channel.split();
        let waiting: Waiting = Arc::default();
        let (out, mut asked) = mpsc::unbounded_channel::<(u32, u32, u32)>();
        tokio::spawn(async move {
            while let Some((id, down, up)) = asked.recv().await {
                if sender.send(head(id, down, up)).await.is_err() {
                    return;
                }
                let mut left = up as usize;
                while left > 0 {
                    let size = left.min(CHUNK);
                    if sender.send(Bytes::from(vec![0x5a; size])).await.is_err() {
                        return;
                    }
                    left -= size;
                }
            }
        });
        let replies = Arc::clone(&waiting);
        tokio::spawn(async move {
            while let Some(ChannelEvent::Data(reply)) = receiver.recv().await {
                if reply.first() != Some(&b'D') {
                    continue;
                }
                let (id, mut left) = (u32_at(&reply, 1), u32_at(&reply, 5));
                while left > 0 {
                    let Some(ChannelEvent::Data(body)) = receiver.recv().await else { return };
                    left = left.saturating_sub(body.len() as u32);
                }
                if let Some(done) = lock(&replies).remove(&id) {
                    let _ = done.send(());
                }
            }
        });
        Some(Self { out, waiting, next: Arc::default() })
    }

    /// Sends a request now (`up` bytes of body) and returns what ends when its `down` bytes are in.
    fn start(&self, up: u64, down: u64) -> oneshot::Receiver<()> {
        let id = self.next.fetch_add(1, Ordering::Relaxed) as u32;
        let (done, wait) = oneshot::channel();
        lock(&self.waiting).insert(id, done);
        let _ = self.out.send((id, down.max(1) as u32, up as u32));
        wait
    }

    async fn ask(&self, up: u64, down: u64) {
        let _ = self.start(up, down).await;
    }

    /// One attachment read whole, in chunks of `chunk` bytes as base64 text that goes at `squeeze` of its size.
    async fn read(&self, bytes: u64, chunk: u64, squeeze: f64) {
        let mut left = bytes;
        while left > 0 {
            let size = left.min(chunk);
            self.ask(200, ((size * 4 / 3) as f64 * squeeze) as u64).await;
            left -= size;
        }
    }
}

const MIB: u64 = 1024 * 1024;
/// A small request (a command line) and a small reply (`subscribe`'s, an op's message).
const LINE: u64 = 300;
const REPLY: u64 = 1500;

fn ms(since: Instant) -> u64 {
    u64::try_from(since.elapsed().as_millis()).unwrap_or(u64::MAX)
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
    {
        let chat_kbs = args.chat_kbs;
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
                tokio::spawn(serve(connected.link, chat_kbs));
            }
        });
    }
    let phone =
        SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.expect("phone");
    let connected =
        dial::connect(&phone, &mac_id, TransportKind::WireGuard, &phone_options, LinkConfig::default())
            .await
            .expect("dial");
    let path = format!("{:?}", *connected.path.borrow());
    let link = connected.link.clone();
    if args.chat_kbs > 0 {
        let chat = link.open("chat", serde_json::json!({})).await.expect("chat");
        tokio::spawn(async move {
            let (_sender, mut receiver) = chat.split();
            while receiver.recv().await.is_some() {}
        });
        // The chat is streaming before Chief opens.
        tokio::time::sleep(Duration::from_secs(2)).await;
    }

    let policy = args.policy.as_str();
    let before = policy == "before";
    let squeeze = |kb: u64| -> u64 {
        let bytes = kb * 1024;
        if matches!(policy, "deflate" | "lanes") { (bytes as f64 * args.ratio) as u64 } else { bytes }
    };
    let (list, page, image) = (squeeze(args.list_kb), squeeze(args.page_kb), args.image_kb * 1024);
    let lanes = policy == "lanes";
    let image_squeeze = if matches!(policy, "deflate" | "lanes") { args.image_ratio } else { 1.0 };

    // A terminal being typed in on the input lane the whole time: a key every 100 ms, its echo timed.
    // `keys_idle`: before Chief opens; `keys_open`: from Chief's open until its photos are in.
    let opening = Arc::new(AtomicU64::new(0));
    let key_times: Arc<Mutex<Vec<(u64, u64)>>> = Arc::default();
    {
        let keys = link.open_on("keys", serde_json::json!({}), Lane::Input).await.expect("keys");
        let (sender, mut receiver) = keys.split();
        let sent: Arc<Mutex<HashMap<u64, Instant>>> = Arc::default();
        let (sent_out, opening_out) = (Arc::clone(&sent), Arc::clone(&opening));
        tokio::spawn(async move {
            let mut number = 0u64;
            loop {
                number += 1;
                // The phase rides in the key, so its echo is counted where the key was typed.
                let mut frame = number.to_be_bytes().to_vec();
                frame.extend_from_slice(&opening_out.load(Ordering::Relaxed).to_be_bytes());
                lock(&sent_out).insert(number, Instant::now());
                if sender.send(Bytes::from(frame)).await.is_err() {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        });
        let times = Arc::clone(&key_times);
        tokio::spawn(async move {
            while let Some(ChannelEvent::Data(echo)) = receiver.recv().await {
                let (Some(number), Some(phase)) = (
                    echo.get(0..8).and_then(|b| b.try_into().ok()).map(u64::from_be_bytes),
                    echo.get(8..16).and_then(|b| b.try_into().ok()).map(u64::from_be_bytes),
                ) else {
                    continue;
                };
                if let Some(at) = lock(&sent).remove(&number) {
                    lock(&times).push((phase, ms(at)));
                }
            }
        });
    }
    tokio::time::sleep(Duration::from_secs(3)).await;
    opening.store(1, Ordering::Relaxed);

    // Opening Chief on a link that is up.
    let began = Instant::now();
    let chief = Chief::open(&link, if lanes { Lane::Input } else { Lane::Bulk }).await.expect("chief");
    let bulk = if lanes { Chief::open(&link, Lane::Bulk).await.expect("bulk") } else { chief.clone() };
    chief.ask(LINE, list).await;
    let (connected_ms, fresh_ms, resend, images_done);
    if before {
        chief.ask(LINE, list).await;
        chief.ask(LINE, LINE).await;
        chief.ask(LINE, REPLY).await;
        connected_ms = ms(began);
        // A message that waited for the link goes out again now, behind the pages.
        let asked = Instant::now();
        let store = chief.start(LINE, page);
        // The history sync asks for a page twice the store's.
        let sync = chief.start(LINE, page * 2);
        let op = chief.start(REPLY, REPLY);
        resend = tokio::spawn(async move {
            let _ = op.await;
            ms(asked)
        });
        // The history sync decodes its own copy of the page: it reads the same images again.
        let (again, args_again) = (chief.clone(), Arc::clone(&args));
        tokio::spawn(async move {
            let _ = sync.await;
            for _ in 0..args_again.images {
                again.read(args_again.image_kb * 1024, 2 * MIB, 1.0).await;
            }
        });
        let _ = store.await;
        for _ in 0..args.images {
            chief.read(image, 2 * MIB, 1.0).await;
        }
        fresh_ms = ms(began);
        images_done = fresh_ms;
    } else {
        let subscribed = chief.start(LINE, LINE);
        let newest = chief.start(LINE, page);
        let asked = Instant::now();
        let op = chief.start(REPLY, REPLY);
        resend = tokio::spawn(async move {
            let _ = op.await;
            ms(asked)
        });
        let _ = subscribed.await;
        let _ = newest.await;
        connected_ms = ms(began);
        fresh_ms = connected_ms;
        for _ in 0..args.images {
            bulk.read(image, 256 * 1024, image_squeeze).await;
        }
        images_done = ms(began);
    }
    let resend_ms = resend.await.unwrap_or(u64::MAX);
    opening.store(2, Ordering::Relaxed);
    let keys_of = |phase: u64| -> (usize, u64, u64) {
        let mut took: Vec<u64> =
            lock(&key_times).iter().filter(|(at, _)| *at == phase).map(|(_, ms)| *ms).collect();
        took.sort_unstable();
        match took.len() {
            0 => (0, 0, 0),
            n => (n, took[n / 2], took[n - 1]),
        }
    };
    let ((keys_idle_n, keys_idle_p50, keys_idle_max), (keys_open_n, keys_open_p50, keys_open_max)) =
        (keys_of(0), keys_of(1));

    // Sending with Chief open and nothing else of its own on the way.
    let mut sends = Vec::new();
    for _ in 0..args.sends {
        let asked = Instant::now();
        chief.ask(REPLY, REPLY).await;
        sends.push(ms(asked));
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    sends.sort_unstable();
    let send_ms = sends[sends.len() / 2];

    // Sending while an image of an older page is being read (scrolling back, or a new image).
    let reading = {
        let (bulk, chunk) = (bulk.clone(), if before { 2 * MIB } else { 256 * 1024 });
        tokio::spawn(async move { bulk.read(image, chunk, image_squeeze).await })
    };
    tokio::time::sleep(Duration::from_millis(args.relay_rtt_ms.max(args.lan_rtt_ms) * 2)).await;
    let asked = Instant::now();
    chief.ask(REPLY, REPLY).await;
    let send_during_image_ms = ms(asked);
    let _ = reading.await;

    // Sending a photo: begin, its bytes as base64 in 2 MiB chunks, commit, then the message.
    let asked = Instant::now();
    bulk.ask(LINE, LINE).await;
    let mut left = image;
    while left > 0 {
        let size = left.min(2 * MIB);
        bulk.ask(size * 4 / 3, LINE).await;
        left -= size;
    }
    bulk.ask(LINE, LINE).await;
    chief.ask(REPLY, REPLY).await;
    let send_photo_ms = ms(asked);

    println!(
        "{{\"policy\":\"{}\",\"row\":\"{}\",\"path\":\"{}\",\"relay_rtt_ms\":{},\"mbit\":{},\"loss\":{},\
         \"chat_kbs\":{},\"list_kb\":{},\"page_kb\":{},\"images\":{},\"image_kb\":{},\"ratio\":{},\
         \"input_lane\":\"{:?}\",\"connected_ms\":{connected_ms},\"fresh_ms\":{fresh_ms},\
         \"images_ms\":{images_done},\"resend_ms\":{resend_ms},\"send_ms\":{send_ms},\
         \"send_during_image_ms\":{send_during_image_ms},\"send_photo_ms\":{send_photo_ms},\
         \"keys_idle_n\":{keys_idle_n},\"keys_idle_p50_ms\":{keys_idle_p50},\"keys_idle_max_ms\":{keys_idle_max},\
         \"keys_open_n\":{keys_open_n},\"keys_open_p50_ms\":{keys_open_p50},\"keys_open_max_ms\":{keys_open_max}}}",
        args.policy,
        args.row,
        path,
        args.relay_rtt_ms,
        args.mbit,
        args.loss,
        args.chat_kbs,
        args.list_kb,
        args.page_kb,
        args.images,
        args.image_kb,
        args.ratio,
        link.input_lane(),
    );
    link.close("bench");
}
