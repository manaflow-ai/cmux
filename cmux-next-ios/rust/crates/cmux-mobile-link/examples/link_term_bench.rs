//! A terminal on each path of a real WireGuard link, in one process (fake signaling with its
//! relay, a loopback TURN server, both tunnels' underlays as they ship, shaped as in
//! `link_flood_bench`): what typing, a full-screen redraw, a flood and a ^C cost the phone, and
//! how many bytes each put on the link (cmux-next-ios/verify/terminal-latency.md).
//!
//! The Mac side serves three channels, as hostd does:
//!
//! - `term`: the terminal's attach stream. It sends what the daemon sends, `output` lines with
//!   the PTY bytes in base64, one line per PTY read of at most 4 KiB, as text or, when the
//!   phone asked (`--compress 1`), as one deflate stream (`stream_deflate`);
//! - `keys` (input lane): the phone's keystrokes. A key makes the terminal write: `E` one
//!   echoed character, `R` a full-screen redraw (45 rows of source text with colours and cursor
//!   moves, as an editor paging through a file), `F` a flood of log lines, `C` ends the flood
//!   (the prompt after ^C);
//! - `chat` (bulk, main stream): `--chat-kbs` KB/s of bytes that do not compress, a chat that
//!   streams beside the terminal.
//!
//! `--out-lane input` opens `term` on the input lane instead of the main stream: what the
//! terminal's output would see on a stream of its own, away from the chat.
//!
//! ```text
//! cargo run --release -p cmux-mobile-link --features testing --example link_term_bench -- \
//!     --row turn --relay-rtt 65 --mbit 1.25 --chat-kbs 140 --compress 1
//! ```
//!
//! Prints one JSON line. Times are from the key leaving the phone until the last byte of what
//! it caused is read (and inflated) there: the link's share of key to paint.

use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use base64::Engine;
use bytes::Bytes;
use cmux_mobile_link::dial::relay::RelayEndpoint;
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::stream_deflate::{self, StreamDecoder, StreamEncoder};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling, TestTurn, is_test_relay};
use cmux_mobile_link::{ChannelEvent, DialOptions, Lane, LinkConfig, SignalingClient, TransportKind};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpSocket, UdpSocket};
use tokio::sync::mpsc;
use tokio::time::Instant;

/// The text the terminal shows: this crate's own flood bench, as source in an editor or a log.
const CORPUS: &str = include_str!("link_flood_bench.rs");
/// One PTY read.
const READ: usize = 4096;
const ROWS: usize = 45;
const COLUMNS: usize = 60;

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
    mbit: f64,
    queue_ms: u64,
    loss: f64,
    chat_kbs: u64,
    compress: bool,
    out_lane: String,
    echoes: u32,
    redraws: u32,
    flood_kb: u64,
    /// `--batch N`: the flood's lines go N to a link message (1: a message per PTY read).
    batch: usize,
    limit_s: u64,
}

fn args() -> Args {
    let mut parsed = Args {
        row: "lan".into(),
        lan_rtt_ms: 6,
        relay_rtt_ms: 60,
        mbit: 0.0,
        queue_ms: 60,
        loss: 0.0,
        chat_kbs: 0,
        compress: false,
        out_lane: "main".into(),
        echoes: 80,
        redraws: 24,
        flood_kb: 1024,
        batch: 1,
        limit_s: 120,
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
            "--mbit" => parsed.mbit = real(),
            "--queue-ms" => parsed.queue_ms = number(),
            "--loss" => parsed.loss = real(),
            "--chat-kbs" => parsed.chat_kbs = number(),
            "--compress" => parsed.compress = number() != 0,
            "--out-lane" => parsed.out_lane = value.clone(),
            "--echoes" => parsed.echoes = u32::try_from(number()).unwrap_or(u32::MAX),
            "--redraws" => parsed.redraws = u32::try_from(number()).unwrap_or(u32::MAX),
            "--flood-kb" => parsed.flood_kb = number(),
            "--batch" => parsed.batch = usize::try_from(number()).unwrap_or(1).max(1),
            "--limit" => parsed.limit_s = number(),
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
        "{{\"n\":{},\"p50\":{:.1},\"p95\":{:.1},\"p99\":{:.1},\"max\":{:.1}}}",
        values.len(),
        at(0.5),
        at(0.95),
        at(0.99),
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

struct Clock(Instant);

impl Clock {
    fn us(&self) -> u64 {
        u64::try_from(self.0.elapsed().as_micros()).unwrap_or(u64::MAX).max(1)
    }
}

fn key(kind: u8, stamp: u64, amount: u64) -> Bytes {
    let mut out = Vec::with_capacity(17);
    out.push(kind);
    out.extend_from_slice(&stamp.to_be_bytes());
    out.extend_from_slice(&amount.to_be_bytes());
    Bytes::from(out)
}

fn number_at(bytes: &[u8], at: usize) -> Option<u64> {
    Some(u64::from_be_bytes(bytes.get(at..at + 8)?.try_into().ok()?))
}

/// The daemon's `output` line for one PTY read. `mark`: the kind and stamp of the key this
/// read completes, which the phone times (two fields the daemon's line does not have).
fn output_line(read: &[u8], mark: Option<(char, u64)>) -> Vec<u8> {
    let data = base64::engine::general_purpose::STANDARD.encode(read);
    let mut line = match mark {
        Some((kind, stamp)) => {
            format!(r#"{{"event":"output","surface":12,"data":"{data}","k":"{kind}","t":{stamp}}}"#)
        }
        None => format!(r#"{{"event":"output","surface":12,"data":"{data}"}}"#),
    };
    line.push('\n');
    line.into_bytes()
}

/// A full-screen redraw: each row addressed, coloured, cleared to its end, from `first` on.
fn redraw(lines: &[&str], first: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(ROWS * 96);
    out.extend_from_slice(b"\x1b[?25l");
    for row in 0..ROWS {
        let number = first + row;
        let text = lines.get(number % lines.len().max(1)).copied().unwrap_or_default();
        let shown: String = text.chars().take(COLUMNS - 6).collect();
        let colour = 240 + number % 12;
        out.extend_from_slice(
            format!(
                "\x1b[{};1H\x1b[38;5;244m{:>4} \x1b[38;5;{colour}m{shown}\x1b[0m\x1b[K",
                row + 1,
                number + 1
            )
            .as_bytes(),
        );
    }
    out.extend_from_slice(format!("\x1b[{ROWS};1H\x1b[?25h").as_bytes());
    out
}

/// `bytes` of log lines: a coloured level, a counter, a line of text.
fn log(lines: &[&str], from: &mut usize, bytes: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(bytes + 128);
    while out.len() < bytes {
        let text = lines.get(*from % lines.len().max(1)).copied().unwrap_or_default();
        let level = if from.is_multiple_of(7) { "\x1b[33mwarn\x1b[0m" } else { "\x1b[32minfo\x1b[0m" };
        out.extend_from_slice(format!("{level} [{:>6}] {text}\r\n", *from).as_bytes());
        *from += 1;
    }
    out.truncate(bytes);
    out
}

enum Wrote {
    Echo(u64),
    Redraw(u64),
    Flood(u64, u64),
}

/// What the phone read on `term`.
#[derive(Default)]
struct Record {
    echo_us: Vec<u64>,
    redraw_us: Vec<u64>,
    flood_us: Vec<u64>,
    interrupt_us: Vec<u64>,
    /// Bytes on the link and the text they carried, in all and at each mark.
    wire: u64,
    text: u64,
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
    let clock = Arc::new(Clock(Instant::now()));
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.expect("mac");
    {
        let args = Arc::clone(&args);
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
            let (wrote_tx, wrote_rx) = mpsc::unbounded_channel::<Wrote>();
            let mut wrote_rx = Some(wrote_rx);
            // The stamp of a `C` key the flood has not seen yet.
            let interrupt = Arc::new(AtomicU64::new(0));
            while let Some(incoming) = connected.link.accept().await {
                let compress = stream_deflate::asked(&incoming.args);
                let (sender, mut receiver) = incoming.channel.split();
                match incoming.service.as_str() {
                    "term" => {
                        let Some(mut wrote) = wrote_rx.take() else { continue };
                        let interrupt = Arc::clone(&interrupt);
                        let batch = args.batch;
                        tokio::spawn(async move {
                            let lines: Vec<&str> =
                                CORPUS.lines().filter(|line| !line.trim().is_empty()).collect();
                            let mut encoder = compress.then(StreamEncoder::new);
                            let mut frame = move |line: Vec<u8>| match encoder.as_mut() {
                                Some(encoder) => encoder.frames(&line).expect("deflate"),
                                None => Bytes::from(line),
                            };
                            let (mut page, mut logged) = (0usize, 0usize);
                            while let Some(wrote) = wrote.recv().await {
                                match wrote {
                                    Wrote::Echo(stamp) => {
                                        if sender
                                            .send(frame(output_line(b"x", Some(('e', stamp)))))
                                            .await
                                            .is_err()
                                        {
                                            return;
                                        }
                                    }
                                    Wrote::Redraw(stamp) => {
                                        page += ROWS - 2;
                                        let screen = redraw(&lines, page);
                                        let reads: Vec<&[u8]> = screen.chunks(READ).collect();
                                        for (index, read) in reads.iter().enumerate() {
                                            let mark = (index + 1 == reads.len()).then_some(('r', stamp));
                                            if sender.send(frame(output_line(read, mark))).await.is_err() {
                                                return;
                                            }
                                        }
                                    }
                                    Wrote::Flood(stamp, bytes) => {
                                        let mut left = usize::try_from(bytes).unwrap_or(usize::MAX);
                                        let mut ended = ('f', stamp);
                                        while left > 0 {
                                            let stopped = interrupt.swap(0, Ordering::Relaxed);
                                            if stopped != 0 {
                                                ended = ('i', stopped);
                                                break;
                                            }
                                            let mut message = Vec::new();
                                            for _ in 0..batch {
                                                let read = log(&lines, &mut logged, READ.min(left));
                                                left -= read.len();
                                                message.extend_from_slice(&frame(output_line(&read, None)));
                                                if left == 0 {
                                                    break;
                                                }
                                            }
                                            if sender.send(Bytes::from(message)).await.is_err() {
                                                return;
                                            }
                                        }
                                        // The prompt, after the last line or the ^C.
                                        if sender
                                            .send(frame(output_line(b"\r\n$ ", Some(ended))))
                                            .await
                                            .is_err()
                                        {
                                            return;
                                        }
                                    }
                                }
                            }
                            while receiver.recv().await.is_some() {}
                        });
                    }
                    "keys" => {
                        let (wrote, interrupt) = (wrote_tx.clone(), Arc::clone(&interrupt));
                        tokio::spawn(async move {
                            let _sender = sender;
                            while let Some(ChannelEvent::Data(bytes)) = receiver.recv().await {
                                let (Some(stamp), Some(amount)) =
                                    (number_at(&bytes, 1), number_at(&bytes, 9))
                                else {
                                    continue;
                                };
                                let _ = match bytes.first() {
                                    Some(b'E') => wrote.send(Wrote::Echo(stamp)),
                                    Some(b'R') => wrote.send(Wrote::Redraw(stamp)),
                                    Some(b'F') => wrote.send(Wrote::Flood(stamp, amount)),
                                    Some(b'C') => {
                                        interrupt.store(stamp, Ordering::Relaxed);
                                        Ok(())
                                    }
                                    _ => Ok(()),
                                };
                            }
                        });
                    }
                    "chat" => {
                        let per_tick = usize::try_from(args.chat_kbs * 1024 / 20).unwrap_or(0);
                        tokio::spawn(async move {
                            let mut state = 0x9E37_79B9_7F4A_7C15_u64;
                            let mut tick = tokio::time::interval(Duration::from_millis(50));
                            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
                            loop {
                                tick.tick().await;
                                let chunk: Vec<u8> = (0..per_tick)
                                    .map(|_| {
                                        state ^= state << 13;
                                        state ^= state >> 7;
                                        state ^= state << 17;
                                        (state >> 24) as u8
                                    })
                                    .collect();
                                if sender.send(Bytes::from(chunk)).await.is_err() {
                                    return;
                                }
                            }
                        });
                        tokio::spawn(async move { while receiver.recv().await.is_some() {} });
                    }
                    _ => {}
                }
            }
        });
    }
    let phone =
        SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.expect("phone");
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
    let term_args = if args.compress {
        serde_json::json!({"compression": stream_deflate::STREAM})
    } else {
        serde_json::json!({})
    };
    let out_lane = if args.out_lane == "input" { Lane::Input } else { Lane::Bulk };
    let term = connected.link.open_on("term", term_args, out_lane).await.expect("open term");
    let keys = connected.link.open_on("keys", serde_json::json!({}), Lane::Input).await.expect("open keys");
    let (keys, _keys_receiver) = keys.split();
    let input_lane = keys.on_input_stream();
    let record = Arc::new(Mutex::new(Record::default()));
    let answered = Arc::new(tokio::sync::Notify::new());
    {
        let (clock, record, answered) = (Arc::clone(&clock), Arc::clone(&record), Arc::clone(&answered));
        let (term_sender, mut term_receiver) = term.split();
        let mut decoder = args.compress.then(StreamDecoder::new);
        tokio::spawn(async move {
            let _keep = term_sender;
            let mut text: Vec<u8> = Vec::new();
            while let Some(ChannelEvent::Data(bytes)) = term_receiver.recv().await {
                let before = text.len();
                match decoder.as_mut() {
                    Some(decoder) => decoder.feed(&bytes, &mut text).expect("inflate"),
                    None => text.extend_from_slice(&bytes),
                }
                let now = clock.us();
                let mut record = lock(&record);
                record.wire += bytes.len() as u64;
                record.text += (text.len() - before) as u64;
                while let Some(newline) = text.iter().position(|&byte| byte == b'\n') {
                    let line: Vec<u8> = text.drain(..=newline).collect();
                    // Only a marked line is parsed: the phone's own parse is not the link's time.
                    if !line.ends_with(b"}\n") || !line.windows(4).any(|window| window == b"\"t\":") {
                        continue;
                    }
                    let Ok(value) = serde_json::from_slice::<serde_json::Value>(&line) else { continue };
                    let (Some(kind), Some(stamp)) = (value["k"].as_str(), value["t"].as_u64()) else {
                        continue;
                    };
                    let took = now.saturating_sub(stamp);
                    match kind {
                        "e" => record.echo_us.push(took),
                        "r" => record.redraw_us.push(took),
                        "f" => record.flood_us.push(took),
                        _ => record.interrupt_us.push(took),
                    }
                    answered.notify_waiters();
                }
            }
        });
    }
    let chat_read = Arc::new(AtomicU64::new(0));
    if args.chat_kbs > 0 {
        let chat = connected.link.open("chat", serde_json::json!({})).await.expect("open chat");
        let (chat_sender, mut chat_receiver) = chat.split();
        let read = Arc::clone(&chat_read);
        tokio::spawn(async move {
            let _keep = chat_sender;
            while let Some(ChannelEvent::Data(bytes)) = chat_receiver.recv().await {
                read.fetch_add(bytes.len() as u64, Ordering::Relaxed);
            }
        });
    }
    // The chat reaches its rate, and the path settles.
    tokio::time::sleep(Duration::from_secs(2)).await;
    let mut ping_us = Vec::new();
    for _ in 0..8 {
        if let Ok(Ok(rtt)) = tokio::time::timeout(Duration::from_secs(5), connected.link.ping()).await {
            ping_us.push(u64::try_from(rtt.as_micros()).unwrap_or(u64::MAX));
        }
    }
    let path = *connected.path.borrow();
    let limit = Duration::from_secs(args.limit_s);
    let began = Instant::now();
    let chat_before = chat_read.load(Ordering::Relaxed);
    // Until `count` of a kind were answered, or the phase's share of the limit passed.
    let settle = |count: usize, read: fn(&Record) -> usize, wait: Duration| {
        let (record, answered) = (Arc::clone(&record), Arc::clone(&answered));
        async move {
            let _ = tokio::time::timeout(wait, async {
                loop {
                    let notified = answered.notified();
                    if read(&lock(&record)) >= count {
                        return;
                    }
                    let _ = tokio::time::timeout(Duration::from_millis(200), notified).await;
                }
            })
            .await;
        }
    };
    let usage = |record: &Mutex<Record>| {
        let record = lock(record);
        (record.wire, record.text)
    };

    // Typing: ten keys a second.
    let at_start = usage(&record);
    for _ in 0..args.echoes {
        let _ = keys.send(key(b'E', clock.us(), 0)).await;
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    settle(args.echoes as usize, |record| record.echo_us.len(), limit / 4).await;
    let after_echo = usage(&record);

    // Paging through a file: two full-screen redraws a second.
    for _ in 0..args.redraws {
        let _ = keys.send(key(b'R', clock.us(), 0)).await;
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    settle(args.redraws as usize, |record| record.redraw_us.len(), limit / 4).await;
    let after_redraw = usage(&record);

    // A flood to its end: the prompt after the last line.
    let flood_bytes = args.flood_kb * 1024;
    let _ = keys.send(key(b'F', clock.us(), flood_bytes)).await;
    settle(1, |record| record.flood_us.len(), limit).await;
    let after_flood = usage(&record);

    // A flood with no end, stopped by ^C two seconds in: the prompt after the ^C.
    let mut interrupted = false;
    if !lock(&record).flood_us.is_empty() {
        let _ = keys.send(key(b'F', clock.us(), u64::MAX)).await;
        tokio::time::sleep(Duration::from_secs(2)).await;
        let _ = keys.send(key(b'C', clock.us(), 0)).await;
        settle(1, |record| record.interrupt_us.len(), limit).await;
        interrupted = true;
    }
    let after_interrupt = usage(&record);
    let seconds = began.elapsed().as_secs_f64();
    let chat_kbs_delivered = (chat_read.load(Ordering::Relaxed) - chat_before) as f64 / 1024.0 / seconds;
    let closed = connected.link.is_closed().then(|| connected.link.closed_state().borrow().clone()).flatten();
    let mut record = std::mem::take(&mut *lock(&record));
    let per = |after: (u64, u64), before: (u64, u64), count: usize| {
        if count == 0 { 0 } else { (after.0 - before.0) / count as u64 }
    };
    println!(
        "{{\"row\":\"{}\",\"lan_rtt_ms\":{},\"relay_rtt_ms\":{},\"mbit\":{},\"loss\":{},\"chat_kbs\":{},\
         \"compress\":{},\"out_lane\":\"{}\",\"input_lane\":{},\"path\":\"{:?}\",\"idle_ping_ms\":{},\
         \"echo_ms\":{},\"echo_sent\":{},\"echo_wire_bytes\":{},\
         \"redraw_ms\":{},\"redraw_sent\":{},\"redraw_wire_bytes\":{},\"redraw_text_bytes\":{},\
         \"flood_kb\":{},\"batch\":{},\"flood_ms\":{},\"flood_wire_kb\":{:.1},\"flood_text_kb\":{:.1},\
         \"interrupt_ms\":{},\"interrupt_ran\":{},\"interrupt_wire_kb\":{:.1},\
         \"chat_kbs_delivered\":{:.1},\"seconds\":{:.1},\"link_closed\":{}}}",
        args.row,
        args.lan_rtt_ms,
        args.relay_rtt_ms,
        args.mbit,
        args.loss,
        args.chat_kbs,
        args.compress,
        args.out_lane,
        input_lane,
        path,
        percentiles(&mut ping_us),
        percentiles(&mut record.echo_us),
        args.echoes,
        per(after_echo, at_start, record.echo_us.len()),
        percentiles(&mut record.redraw_us),
        args.redraws,
        per(after_redraw, after_echo, record.redraw_us.len()),
        if record.redraw_us.is_empty() {
            0
        } else {
            (after_redraw.1 - after_echo.1) / record.redraw_us.len() as u64
        },
        args.flood_kb,
        args.batch,
        percentiles(&mut record.flood_us),
        (after_flood.0 - after_redraw.0) as f64 / 1024.0,
        (after_flood.1 - after_redraw.1) as f64 / 1024.0,
        percentiles(&mut record.interrupt_us),
        interrupted,
        (after_interrupt.0 - after_flood.0) as f64 / 1024.0,
        chat_kbs_delivered,
        seconds,
        closed.map_or_else(|| "null".to_owned(), |why| format!("{why:?}")),
    );
}
