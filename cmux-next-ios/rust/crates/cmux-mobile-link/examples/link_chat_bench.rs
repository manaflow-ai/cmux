//! The open chat's words on a real WireGuard link, beside what else a phone has open: other
//! chats that are busy, an image and a video arriving, a Workspaces list load. One process
//! (fake signaling, a loopback TURN server, the tunnel as it ships), the path shaped as in
//! `link_list_bench`. It answers: when does the first word arrive after a prompt, how late is
//! each word, and how long do the image, the video and the list take.
//!
//! The Mac side is a model of what a phone opens today and of the same traffic split by lane:
//!
//! - `--policy before` (what ships): ONE `acpmux` channel on the main stream carries every
//!   chat, in order: the open chat's words, the other chats' rows, and an image as one message
//!   (base64 in a JSON reply, so `--image-mb` arrives as 4/3 of its size, nothing else of that
//!   channel can pass it). A video or file is its own bulk channel on the main stream (`file`).
//!   The list is on the input lane (cmux#79012).
//! - `--policy after`: the open chat on a channel of the `chat` lane (its own stream); the other
//!   chats' rows stay on the shared `acpmux` channel; the image and the video are raw bytes in
//!   16 KiB chunks on channels of the `body` lane (its own stream). The list as before.
//! - `--policy after-main`: the channels of `after`, with both lanes off (an older Mac): every
//!   one of them is a bulk channel on the main stream.
//!
//! A word is 96 bytes, written every `--word-ms` once the phone's prompt arrived; each carries
//! the time it was written, so its lateness is measured on arrival. A background chat writes a
//! `--row-kb` row whenever its last one was taken, up to `--bg-kbs` KB/s each (rows are resent
//! whole on each change; a slow link slows them down, it does not drop them).
//!
//! ```text
//! cargo run --release -p cmux-mobile-link --features testing --example link_chat_bench -- \
//!     --row turn-tls --relay-rtt 300 --mbit 1.5 --bg 8 --image-mb 5 --policy before
//! ```

use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::Duration;

use bytes::Bytes;
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling, TestTurn, is_test_relay};
use cmux_mobile_link::{ChannelEvent, DialOptions, Lane, LinkConfig, SignalingClient, TransportKind};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpSocket, UdpSocket};
use tokio::sync::mpsc;
use tokio::time::Instant;

const CHUNK: usize = 16 * 1024;
const WORD_BYTES: usize = 96;

static LAN_ONE_WAY_US: AtomicU64 = AtomicU64::new(3000);
static RELAY_ONE_WAY_US: AtomicU64 = AtomicU64::new(30_000);
static EPOCH: OnceLock<Instant> = OnceLock::new();
/// The Mac's end: how long the prompt and the stop took to arrive (µs + 1; 0: not yet), and
/// when the upload's last byte did.
static PROMPT_UP_US: AtomicU64 = AtomicU64::new(0);
static STOP_UP_US: AtomicU64 = AtomicU64::new(0);
static UPLOAD_DONE_US: AtomicU64 = AtomicU64::new(0);
static UPLOAD_BYTES: AtomicU64 = AtomicU64::new(0);
/// `--outage-every` and `--outage-ms`, for the forwarders (0: no outage).
static OUTAGE_EVERY_MS: AtomicU64 = AtomicU64::new(0);
static OUTAGE_MS: AtomicU64 = AtomicU64::new(0);

/// When the path's outage that holds at `now` ends: the path passes nothing for `--outage-ms`
/// each `--outage-every` seconds, from the first whole period on.
fn outage_until(now: Instant) -> Option<Instant> {
    let every = OUTAGE_EVERY_MS.load(Ordering::Relaxed);
    let length = OUTAGE_MS.load(Ordering::Relaxed);
    if every == 0 || length == 0 {
        return None;
    }
    let epoch = *EPOCH.get_or_init(Instant::now);
    let since = u64::try_from(now.saturating_duration_since(epoch).as_millis()).unwrap_or(0);
    let (period, into) = (since / every, since % every);
    (period >= 1 && into < length).then(|| epoch + Duration::from_millis(period * every + length))
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// As `link_flood_bench::udp_throttle`: a UDP forwarder between one client and `target` that
/// passes `bytes_per_second` each way, drops a datagram that would wait longer than `queue`
/// (a router's queue, tail drop), `loss` percent of the rest, and everything during an outage.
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
        (*state % 1_000_000) as f64 / 10_000.0 < loss || outage_until(Instant::now()).is_some()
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
                    let _ = up_tx.send((at, buffer.get(..len).unwrap_or_default().to_vec()));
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
                let _ = down_tx.send((at, buffer.get(..len).unwrap_or_default().to_vec()));
            }
        }
    });
    address
}

/// A message from the phone that carries when it was sent: `tag`, then 8 bytes of µs.
fn stamped(tag: u8) -> Bytes {
    let mut bytes = vec![tag];
    bytes.extend_from_slice(&now_us().to_be_bytes());
    Bytes::from(bytes)
}

/// The Mac's end notes how long a stamped message took.
fn arrived(request: &[u8], slot: &AtomicU64) {
    let sent = be_u64(request, 1);
    if sent > 0 {
        slot.store(now_us().saturating_sub(sent) + 1, Ordering::Relaxed);
    }
}

fn now_us() -> u64 {
    u64::try_from(EPOCH.get_or_init(Instant::now).elapsed().as_micros()).unwrap_or(u64::MAX)
}

fn impair(via_server: bool, from: &SocketAddr) -> Option<Duration> {
    let relayed = via_server || is_test_relay(from);
    let micros = if relayed { &RELAY_ONE_WAY_US } else { &LAN_ONE_WAY_US };
    Some(Duration::from_micros(micros.load(Ordering::Relaxed)))
}

/// As `link_list_bench::tcp_throttle`: a TCP forwarder that passes `bytes_per_second` each way.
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
                        // An outage holds the bytes (a TCP path stalls; it does not lose them).
                        if let Some(until) = outage_until(Instant::now()) {
                            tokio::time::sleep_until(until).await;
                        }
                        if to.write_all(buffer.get(..read).unwrap_or_default()).await.is_err() {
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
    lan_rtt_ms: u64,
    relay_rtt_ms: u64,
    mbit: f64,
    /// Words of the open chat (0: no open chat).
    words: u64,
    word_ms: u64,
    /// When the prompt is sent, after the link is up.
    prompt_at_ms: u64,
    bg: u64,
    bg_kbs: u64,
    row_kb: u64,
    image_mb: f64,
    video_mb: f64,
    /// `same`: the image belongs to the open chat; `other`: to another chat. On the wire both
    /// are the same channel today, so this only names the cell.
    media_in: String,
    /// When the image and the video start, after the link is up.
    media_at_ms: u64,
    list_kb: u64,
    /// The list load starts this long after the media (so a body is in full flow first).
    list_delay_ms: u64,
    /// `--list-read app|app-first|stream`: how the list is read. `app`: as the app reads it,
    /// the first page on the bound channel (the main stream, beside the chats) and the pages
    /// after it on the list's lane, six asked at a time. `app-first`: the first page on the
    /// list's lane too. `stream` (the default, what the bench did before): every byte as one
    /// reply on the list's lane.
    list_read: String,
    /// `--loss P`: the share (percent) of datagrams the relayed UDP path drops (`--row turn`).
    loss: f64,
    /// `--outage-every S --outage-ms M`: the path passes nothing for M ms each S seconds.
    outage_every_s: u64,
    outage_ms: u64,
    /// `--keys MS`: a key each MS ms on a terminal channel of the input lane, echoed by the
    /// Mac; the echo's round trip is timed (0: none).
    keys_ms: u64,
    /// `--reopen-at-ms MS`: MS after the prompt the phone closes the open chat's channel and
    /// opens it again from the word it has not seen (0: never; not with `--policy before`).
    reopen_at_ms: u64,
    /// `--without-lanes chat,body,list`: with `--policy after`, the lanes not offered (what
    /// would ride them rides the main stream, or the input lane for the list).
    without_lanes: String,
    /// An upload from the phone (a file attached to a prompt), started with the media.
    upload_mb: f64,
    /// When the stop (interrupt) is sent, after the prompt (0: never).
    stop_after_ms: u64,
    limit_s: u64,
}

fn args() -> Args {
    let mut parsed = Args {
        row: "turn-tls".into(),
        policy: "before".into(),
        lan_rtt_ms: 6,
        relay_rtt_ms: 300,
        mbit: 1.5,
        words: 600,
        word_ms: 50,
        prompt_at_ms: 4000,
        bg: 0,
        bg_kbs: 19,
        row_kb: 4,
        image_mb: 0.0,
        video_mb: 0.0,
        media_in: "other".into(),
        media_at_ms: 2000,
        list_kb: 0,
        list_delay_ms: 0,
        list_read: "stream".to_owned(),
        loss: 0.0,
        outage_every_s: 0,
        outage_ms: 0,
        keys_ms: 0,
        reopen_at_ms: 0,
        without_lanes: String::new(),
        upload_mb: 0.0,
        stop_after_ms: 0,
        limit_s: 120,
    };
    let raw: Vec<String> = std::env::args().skip(1).collect();
    for pair in raw.chunks(2) {
        let [flag, value] = pair else { continue };
        let number = || value.parse::<u64>().unwrap_or(0);
        let real = || value.parse::<f64>().unwrap_or(0.0);
        match flag.as_str() {
            "--row" => parsed.row = value.clone(),
            "--policy" => parsed.policy = value.clone(),
            "--lan-rtt" => parsed.lan_rtt_ms = number(),
            "--relay-rtt" => parsed.relay_rtt_ms = number(),
            "--mbit" => parsed.mbit = real(),
            "--words" => parsed.words = number(),
            "--word-ms" => parsed.word_ms = number().max(1),
            "--prompt-at-ms" => parsed.prompt_at_ms = number(),
            "--bg" => parsed.bg = number(),
            "--bg-kbs" => parsed.bg_kbs = number(),
            "--row-kb" => parsed.row_kb = number().max(1),
            "--image-mb" => parsed.image_mb = real(),
            "--video-mb" => parsed.video_mb = real(),
            "--media-in" => parsed.media_in = value.clone(),
            "--media-at-ms" => parsed.media_at_ms = number(),
            "--list-kb" => parsed.list_kb = number(),
            "--list-delay-ms" => parsed.list_delay_ms = number(),
            "--list-read" => parsed.list_read = value.clone(),
            "--loss" => parsed.loss = real(),
            "--outage-every" => parsed.outage_every_s = number(),
            "--outage-ms" => parsed.outage_ms = number(),
            "--keys" => parsed.keys_ms = number(),
            "--reopen-at-ms" => parsed.reopen_at_ms = number(),
            "--without-lanes" => parsed.without_lanes = value.clone(),
            "--upload-mb" => parsed.upload_mb = real(),
            "--stop-after-ms" => parsed.stop_after_ms = number(),
            "--limit" => parsed.limit_s = number(),
            other => eprintln!("ignoring unknown flag {other}"),
        }
    }
    parsed
}

fn be_u64(bytes: &[u8], at: usize) -> u64 {
    bytes.get(at..at + 8).and_then(|slice| <[u8; 8]>::try_from(slice).ok()).map_or(0, u64::from_be_bytes)
}

/// A message of the shared channel: `tag`, 8 bytes of length, 8 bytes of a number (a word's
/// index, then its time in the body), then the body. Messages of one channel never interleave.
fn message(tag: u8, number: u64, body_len: usize) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(17 + body_len);
    bytes.push(tag);
    bytes.extend_from_slice(&(body_len as u64).to_be_bytes());
    bytes.extend_from_slice(&number.to_be_bytes());
    bytes.resize(17 + body_len, 0x5a);
    bytes
}

fn word(index: u64) -> Vec<u8> {
    let mut bytes = message(b'W', index, WORD_BYTES);
    if let Some(slot) = bytes.get_mut(17..25) {
        slot.copy_from_slice(&now_us().to_be_bytes());
    }
    bytes
}

/// The Mac's end: everything written to one channel goes through one ordered queue, as the
/// messages of one acpmux connection do.
async fn pump(sender: cmux_mobile_link::link::ChannelSender, mut queue: mpsc::Receiver<Vec<u8>>) {
    while let Some(bytes) = queue.recv().await {
        for chunk in bytes.chunks(CHUNK) {
            if sender.send(Bytes::copy_from_slice(chunk)).await.is_err() {
                return;
            }
        }
    }
}

/// Writes `words` words to `queue`, one each `word_ms`, each stamped when written.
async fn speak(queue: mpsc::Sender<Vec<u8>>, from: u64, words: u64, word_ms: u64) {
    let mut at = Instant::now();
    for index in from..words {
        if queue.send(word(index)).await.is_err() {
            return;
        }
        at += Duration::from_millis(word_ms);
        tokio::time::sleep_until(at).await;
    }
}

async fn serve(link: cmux_mobile_link::Link, args: Arc<Args>) {
    while let Some(incoming) = link.accept().await {
        let (sender, mut receiver) = incoming.channel.split();
        let args = Arc::clone(&args);
        match incoming.service.as_str() {
            // Every chat on one connection (and, `before`, the open one and the image too).
            "acpmux" => {
                let (tx, rx) = mpsc::channel::<Vec<u8>>(1);
                tokio::spawn(pump(sender, rx));
                for _ in 0..args.bg {
                    let (tx, args) = (tx.clone(), Arc::clone(&args));
                    tokio::spawn(async move {
                        let row = usize::try_from(args.row_kb * 1024).unwrap_or(4096);
                        let gap = Duration::from_secs_f64(args.row_kb as f64 / args.bg_kbs.max(1) as f64);
                        let mut at = Instant::now();
                        loop {
                            if tx.send(message(b'R', 0, row)).await.is_err() {
                                return;
                            }
                            at = (at + gap).max(Instant::now());
                            tokio::time::sleep_until(at).await;
                        }
                    });
                }
                tokio::spawn(async move {
                    while let Some(ChannelEvent::Data(request)) = receiver.recv().await {
                        match request.first().copied() {
                            Some(b'P') => {
                                arrived(&request, &PROMPT_UP_US);
                                tokio::spawn(speak(tx.clone(), 0, args.words, args.word_ms));
                            }
                            Some(b'S') => arrived(&request, &STOP_UP_US),
                            // The image as one message of the connection, base64 in JSON.
                            Some(b'I') => {
                                let bytes = (args.image_mb * 1024.0 * 1024.0 * 4.0 / 3.0) as usize;
                                let tx = tx.clone();
                                tokio::spawn(async move {
                                    let _ = tx.send(message(b'I', 0, bytes)).await;
                                });
                            }
                            _ => {}
                        }
                    }
                });
            }
            // The open chat on a connection of its own.
            "openchat" => {
                let (tx, rx) = mpsc::channel::<Vec<u8>>(1);
                tokio::spawn(pump(sender, rx));
                tokio::spawn(async move {
                    while let Some(ChannelEvent::Data(request)) = receiver.recv().await {
                        match request.first().copied() {
                            Some(b'P') => {
                                arrived(&request, &PROMPT_UP_US);
                                tokio::spawn(speak(tx.clone(), 0, args.words, args.word_ms));
                            }
                            Some(b'S') => arrived(&request, &STOP_UP_US),
                            // A reopened chat: the words from the one the phone has not seen.
                            Some(b'C') => {
                                tokio::spawn(speak(
                                    tx.clone(),
                                    be_u64(&request, 1),
                                    args.words,
                                    args.word_ms,
                                ));
                            }
                            _ => {}
                        }
                    }
                });
            }
            // A body by size: raw bytes in chunks, from the offset asked for.
            "body" | "file" => {
                tokio::spawn(async move {
                    while let Some(ChannelEvent::Data(request)) = receiver.recv().await {
                        let mut left = be_u64(&request, 0);
                        let chunk = Bytes::from(vec![0xa5u8; CHUNK]);
                        while left > 0 {
                            let take = usize::try_from(left).unwrap_or(CHUNK).min(CHUNK);
                            if sender.send(chunk.slice(..take)).await.is_err() {
                                return;
                            }
                            left -= take as u64;
                        }
                    }
                });
            }
            // An upload: the first frame says how many bytes follow.
            "upload" => {
                tokio::spawn(async move {
                    let _keep = sender;
                    let mut want = None;
                    let mut have = 0u64;
                    while let Some(ChannelEvent::Data(bytes)) = receiver.recv().await {
                        match want {
                            None => want = Some(be_u64(&bytes, 0)),
                            Some(want) => {
                                have += bytes.len() as u64;
                                UPLOAD_BYTES.store(have, Ordering::Relaxed);
                                if have >= want {
                                    UPLOAD_DONE_US.store(now_us(), Ordering::Relaxed);
                                }
                            }
                        }
                    }
                });
            }
            // A terminal: every key comes back.
            "term" => {
                tokio::spawn(async move {
                    while let Some(ChannelEvent::Data(key)) = receiver.recv().await {
                        if sender.send(key).await.is_err() {
                            return;
                        }
                    }
                });
            }
            "list" => {
                tokio::spawn(async move {
                    while let Some(ChannelEvent::Data(request)) = receiver.recv().await {
                        let mut left = be_u64(&request, 0);
                        let chunk = Bytes::from(vec![0x3cu8; CHUNK]);
                        while left > 0 {
                            let take = usize::try_from(left).unwrap_or(CHUNK).min(CHUNK);
                            if sender.send(chunk.slice(..take)).await.is_err() {
                                return;
                            }
                            left -= take as u64;
                        }
                    }
                });
            }
            _ => {}
        }
    }
}

#[derive(Default)]
struct Seen {
    /// When the prompt left, µs.
    prompt_us: AtomicU64,
    first_word_us: AtomicU64,
    words: AtomicU64,
    image_ms: AtomicU64,
    image_bytes: AtomicU64,
    video_ms: AtomicU64,
    video_bytes: AtomicU64,
    list_ms: AtomicU64,
    /// When the list's first page was whole (the first rows show), ms from the request.
    list_first_ms: AtomicU64,
    list_bytes: AtomicU64,
    bg_bytes: AtomicU64,
    out_of_order: AtomicU64,
    /// A body rode the body lane's own stream (1) or the main stream (2).
    body_stream: AtomicU64,
}

#[derive(Default)]
struct Words {
    late_ms: Vec<u64>,
    gap_ms: Vec<u64>,
    last_us: Option<u64>,
    next: u64,
}

/// Reads the framed messages of one channel: words are timed, rows and the image counted.
async fn read_messages(
    mut receiver: cmux_mobile_link::link::ChannelReceiver,
    seen: Arc<Seen>,
    words: Arc<std::sync::Mutex<Words>>,
    media_began: Arc<AtomicU64>,
) {
    let mut buffer: Vec<u8> = Vec::new();
    while let Some(ChannelEvent::Data(bytes)) = receiver.recv().await {
        buffer.extend_from_slice(&bytes);
        while let Some(&tag) = buffer.first() {
            if buffer.len() < 17 {
                break;
            }
            let len = usize::try_from(be_u64(&buffer, 1)).unwrap_or(0);
            if tag == b'I' {
                // The image is counted as it arrives; its end is its last byte.
                seen.image_bytes.store((buffer.len().min(17 + len) - 17) as u64, Ordering::Relaxed);
            }
            if buffer.len() < 17 + len {
                break;
            }
            let now = now_us();
            match tag {
                b'W' => {
                    let index = be_u64(&buffer, 9);
                    let written = be_u64(&buffer, 17);
                    let mut words = words.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                    if index != words.next {
                        seen.out_of_order.fetch_add(1, Ordering::Relaxed);
                    }
                    words.next = index + 1;
                    words.late_ms.push(now.saturating_sub(written) / 1000);
                    if let Some(last) = words.last_us {
                        words.gap_ms.push(now.saturating_sub(last) / 1000);
                    }
                    words.last_us = Some(now);
                    if seen.words.fetch_add(1, Ordering::Relaxed) == 0 {
                        seen.first_word_us.store(now, Ordering::Relaxed);
                    }
                }
                b'R' => {
                    seen.bg_bytes.fetch_add(len as u64, Ordering::Relaxed);
                }
                b'I' => {
                    let began = media_began.load(Ordering::Relaxed);
                    seen.image_ms.store(now.saturating_sub(began) / 1000, Ordering::Relaxed);
                }
                _ => {}
            }
            buffer.drain(..17 + len);
        }
    }
}

/// Asks for `bytes` on a new channel and counts them in.
async fn fetch(
    link: cmux_mobile_link::Link,
    service: &'static str,
    lane: Lane,
    bytes: u64,
    got: impl Fn(u64),
) -> Option<(u64, bool)> {
    let channel = link.open_on(service, serde_json::json!({}), lane).await.ok()?;
    let own = channel.sender.on_own_stream();
    let (sender, mut receiver) = channel.split();
    let began = Instant::now();
    sender.send(Bytes::copy_from_slice(&bytes.to_be_bytes())).await.ok()?;
    let mut have = 0u64;
    while have < bytes {
        match receiver.recv().await {
            Some(ChannelEvent::Data(chunk)) => {
                have += chunk.len() as u64;
                got(have);
            }
            _ => return None,
        }
    }
    Some((u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX), own))
}

/// The list's first page: the daemon ends a page at 64 KiB of rows.
const LIST_FIRST_PAGE: u64 = 64 * 1024;
/// A page after the first (the app asks three quarters of the first page's rows), and how
/// many the app asks at a time (`WorkspaceSync.listWindow`).
const LIST_PAGE: u64 = 48 * 1024;
const LIST_WINDOW: usize = 6;

/// `bytes` of the list as pages on one channel of `lane`, [`LIST_WINDOW`] asked at a time,
/// each a request of its own; `got` hears the bytes so far. True when all arrived.
async fn pages(link: cmux_mobile_link::Link, lane: Lane, bytes: u64, got: impl Fn(u64)) -> bool {
    if bytes == 0 {
        return true;
    }
    let Ok(channel) = link.open_on("list", serde_json::json!({}), lane).await else { return false };
    let (sender, mut receiver) = channel.split();
    let mut sizes = Vec::new();
    let mut left = bytes;
    while left > 0 {
        let page = left.min(LIST_PAGE);
        sizes.push(page);
        left -= page;
    }
    let mut asked = 0usize;
    let mut whole = 0usize;
    let mut have = 0u64;
    let mut page_end = 0u64;
    while whole < sizes.len() {
        while asked < sizes.len() && asked < whole + LIST_WINDOW {
            let Some(size) = sizes.get(asked) else { break };
            if sender.send(Bytes::copy_from_slice(&size.to_be_bytes())).await.is_err() {
                return false;
            }
            asked += 1;
        }
        if page_end == 0 {
            page_end = have + sizes.get(whole).copied().unwrap_or(0);
        }
        match receiver.recv().await {
            Some(ChannelEvent::Data(chunk)) => {
                have += chunk.len() as u64;
                got(have);
            }
            _ => return false,
        }
        while whole < sizes.len() && have >= page_end {
            whole += 1;
            page_end += sizes.get(whole).copied().unwrap_or(0);
        }
    }
    true
}

fn percentile(sorted: &[u64], p: f64) -> Option<u64> {
    if sorted.is_empty() {
        return None;
    }
    let at = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted.get(at).copied()
}

fn optional(value: Option<u64>) -> String {
    value.map_or_else(|| "null".to_owned(), |value| value.to_string())
}

fn nonzero(value: u64) -> Option<u64> {
    (value > 0).then_some(value)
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
    let turn = TestTurn::start().await;
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let mac_id = uuid::Uuid::new_v4().to_string();
    let phone_id = uuid::Uuid::new_v4().to_string();
    // `before-lanes`: what ships, with the three lanes open and idle (the lanes alone).
    let lanes = args.policy == "after" || args.policy == "before-lanes";
    EPOCH.get_or_init(Instant::now);
    OUTAGE_EVERY_MS.store(args.outage_every_s * 1000, Ordering::Relaxed);
    OUTAGE_MS.store(args.outage_ms, Ordering::Relaxed);
    let base = DialOptions {
        include_loopback: true,
        timeout: Duration::from_secs(20),
        turn_tls_roots: Some(turn.roots.clone()),
        impair_inbound: Some(impair),
        chat_lane: lanes && !args.without_lanes.contains("chat"),
        body_lane: lanes && !args.without_lanes.contains("body"),
        list_lane: lanes && !args.without_lanes.contains("list"),
        ..DialOptions::default()
    };
    let mut phone_options = base.clone();
    let mut mac_options = base.clone();
    match args.row.as_str() {
        "lan" => {}
        // A relayed UDP path: the one that loses datagrams (`--loss`).
        "turn" => {
            let mut ice = turn.udp_only();
            if rate > 0.0 {
                let first = ice.urls.first().expect("a UDP URL").clone();
                let forwarder =
                    udp_throttle(port_of(&first), rate, Duration::from_millis(300), args.loss).await;
                if let Some(slot) = ice.urls.get_mut(0) {
                    *slot = with_port(&first, forwarder.port());
                }
            }
            phone_options.ice_servers = vec![ice];
            phone_options.relay_only = true;
            mac_options.ice_servers = vec![turn.ice.clone()];
        }
        "turn-tls" => {
            let mut ice = turn.ice.clone();
            ice.urls.truncate(2);
            if rate > 0.0 {
                let forwarder = tcp_throttle(port_of(ice.urls.get(1).expect("a TLS URL")), rate).await;
                let url = with_port(ice.urls.get(1).expect("a TLS URL"), forwarder.port());
                if let Some(slot) = ice.urls.get_mut(1) {
                    *slot = url;
                }
            }
            phone_options.ice_servers = vec![ice];
            phone_options.block_udp = true;
            mac_options.ice_servers = vec![turn.ice.clone()];
        }
        other => {
            eprintln!("unknown row {other}");
            std::process::exit(2);
        }
    }
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.expect("mac");
    {
        let args = Arc::clone(&args);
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
                tokio::spawn(serve(connected.link, Arc::clone(&args)));
            }
        });
    }
    let phone =
        SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.expect("phone");
    let connected =
        dial::connect(&phone, &mac_id, TransportKind::WireGuard, &phone_options, LinkConfig::default())
            .await
            .expect("dial");
    let link = connected.link.clone();
    let path = format!("{:?}", *connected.path.borrow());
    let split = args.policy != "before" && args.policy != "before-lanes";
    let seen = Arc::new(Seen::default());
    let words = Arc::new(std::sync::Mutex::new(Words::default()));
    let media_began = Arc::new(AtomicU64::new(0));
    let began = Instant::now();
    let limit = began + Duration::from_secs(args.limit_s);

    // The shared connection: every chat's rows (and, before, the open chat and the image).
    let shared = link.open("acpmux", serde_json::json!({})).await.expect("open acpmux");
    let (shared_tx, shared_rx) = shared.split();
    tokio::spawn(read_messages(shared_rx, Arc::clone(&seen), Arc::clone(&words), Arc::clone(&media_began)));
    // The open chat's own connection.
    let mut chat_own_stream = false;
    let mut open_reader = None;
    let mut open_tx = if split && args.words > 0 {
        let channel = link.open_on("openchat", serde_json::json!({}), Lane::Chat).await.expect("open chat");
        chat_own_stream = channel.sender.on_own_stream();
        let (tx, rx) = channel.split();
        open_reader = Some(tokio::spawn(read_messages(
            rx,
            Arc::clone(&seen),
            Arc::clone(&words),
            Arc::clone(&media_began),
        )));
        Some(tx)
    } else {
        None
    };

    let mut tasks = Vec::new();
    let body_own_stream;
    // The image and the video.
    {
        let (link, args, seen, media_began) =
            (link.clone(), Arc::clone(&args), Arc::clone(&seen), Arc::clone(&media_began));
        let shared_tx = &shared_tx;
        tokio::time::sleep_until(began + Duration::from_millis(args.media_at_ms)).await;
        media_began.store(now_us(), Ordering::Relaxed);
        if args.image_mb > 0.0 {
            let bytes = (args.image_mb * 1024.0 * 1024.0) as u64;
            if split {
                let (link, seen) = (link.clone(), Arc::clone(&seen));
                tasks.push(tokio::spawn(async move {
                    let counted = Arc::clone(&seen);
                    let done = fetch(link, "body", Lane::Body, bytes, move |have| {
                        counted.image_bytes.store(have, Ordering::Relaxed);
                    })
                    .await;
                    if let Some((ms, own)) = done {
                        seen.image_ms.store(ms.max(1), Ordering::Relaxed);
                        seen.body_stream.store(if own { 1 } else { 2 }, Ordering::Relaxed);
                    }
                }));
            } else {
                let _ = shared_tx.send(Bytes::from_static(b"I")).await;
            }
        }
        if args.video_mb > 0.0 {
            let bytes = (args.video_mb * 1024.0 * 1024.0) as u64;
            let (service, lane) = if split { ("body", Lane::Body) } else { ("file", Lane::Bulk) };
            let (link, seen) = (link.clone(), Arc::clone(&seen));
            tasks.push(tokio::spawn(async move {
                let counted = Arc::clone(&seen);
                let done = fetch(link, service, lane, bytes, move |have| {
                    counted.video_bytes.store(have, Ordering::Relaxed);
                })
                .await;
                if let Some((ms, own)) = done {
                    seen.video_ms.store(ms.max(1), Ordering::Relaxed);
                    seen.body_stream.store(if own { 1 } else { 2 }, Ordering::Relaxed);
                }
            }));
        }
        if args.list_kb > 0 {
            let (link, seen) = (link.clone(), Arc::clone(&seen));
            let bytes = args.list_kb * 1024;
            let delay = Duration::from_millis(args.list_delay_ms);
            let list_read = args.list_read.clone();
            tasks.push(tokio::spawn(async move {
                tokio::time::sleep(delay).await;
                let counted = Arc::clone(&seen);
                // Its own lane after; the input lane before, where #79012 put it.
                let lane = if split { Lane::List } else { Lane::Input };
                let began = Instant::now();
                let first = bytes.min(LIST_FIRST_PAGE);
                let first_seen = Arc::clone(&seen);
                let done = if list_read == "stream" {
                    fetch(link, "list", lane, bytes, move |have| {
                        counted.list_bytes.store(have, Ordering::Relaxed);
                        if have >= first && first_seen.list_first_ms.load(Ordering::Relaxed) == 0 {
                            let ms = u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX);
                            first_seen.list_first_ms.store(ms.max(1), Ordering::Relaxed);
                        }
                    })
                    .await
                    .is_some()
                } else {
                    // The first page: on the bound channel as the app's setup asks it, or on
                    // the list's lane.
                    let first_lane = if list_read == "app-first" { lane } else { Lane::Bulk };
                    let page_one = fetch(link.clone(), "list", first_lane, first, |_| {}).await.is_some();
                    let ms = u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX);
                    seen.list_first_ms.store(ms.max(1), Ordering::Relaxed);
                    counted.list_bytes.store(first, Ordering::Relaxed);
                    page_one
                        && pages(link, lane, bytes - first, move |have| {
                            counted.list_bytes.store(first + have, Ordering::Relaxed);
                        })
                        .await
                };
                if done {
                    let ms = u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX);
                    seen.list_ms.store(ms.max(1), Ordering::Relaxed);
                }
            }));
        }
        if args.upload_mb > 0.0 {
            let bytes = (args.upload_mb * 1024.0 * 1024.0) as u64;
            let lane = if split { Lane::Body } else { Lane::Bulk };
            let link = link.clone();
            tokio::spawn(async move {
                let Ok(channel) = link.open_on("upload", serde_json::json!({}), lane).await else { return };
                let (sender, _receiver) = channel.split();
                let _ = sender.send(Bytes::copy_from_slice(&bytes.to_be_bytes())).await;
                let chunk = Bytes::from(vec![0x77u8; CHUNK]);
                let mut left = bytes;
                while left > 0 {
                    let take = usize::try_from(left).unwrap_or(CHUNK).min(CHUNK);
                    if sender.send(chunk.slice(..take)).await.is_err() {
                        return;
                    }
                    left -= take as u64;
                }
                // Held open until the bench ends.
                std::future::pending::<()>().await;
            });
        }
        body_own_stream = link.lane_state(Lane::Body) == cmux_mobile_link::LaneState::Ready;
    }

    // Keys on a terminal channel, each timed to its echo.
    let echoes: Arc<Mutex<Vec<u64>>> = Arc::default();
    // Each echo's round trip by when its key was sent (seconds into the run), for `echo_by_5s`.
    let echo_at: Arc<Mutex<Vec<(u64, u64)>>> = Arc::default();
    let keys_sent = Arc::new(AtomicU64::new(0));
    if args.keys_ms > 0 {
        let channel = link.open_on("term", serde_json::json!({}), Lane::Input).await.expect("open term");
        let (sender, mut receiver) = channel.split();
        let (every, sent) = (Duration::from_millis(args.keys_ms), Arc::clone(&keys_sent));
        tokio::spawn(async move {
            let mut at = Instant::now() + Duration::from_secs(3);
            loop {
                tokio::time::sleep_until(at).await;
                if sender.send(stamped(b'K')).await.is_err() {
                    return;
                }
                sent.fetch_add(1, Ordering::Relaxed);
                at += every;
            }
        });
        let (echoes, echo_at) = (Arc::clone(&echoes), Arc::clone(&echo_at));
        let began_us = now_us();
        tokio::spawn(async move {
            while let Some(ChannelEvent::Data(key)) = receiver.recv().await {
                let sent_us = be_u64(&key, 1);
                let took = now_us().saturating_sub(sent_us) / 1000;
                lock(&echoes).push(took);
                lock(&echo_at).push((sent_us.saturating_sub(began_us) / 1_000_000, took));
            }
        });
    }

    // The prompt.
    if args.words > 0 {
        tokio::time::sleep_until(began + Duration::from_millis(args.prompt_at_ms)).await;
        seen.prompt_us.store(now_us(), Ordering::Relaxed);
        let sender = open_tx.as_ref().unwrap_or(&shared_tx);
        let _ = sender.send(stamped(b'P')).await;
        if args.stop_after_ms > 0 {
            tokio::time::sleep(Duration::from_millis(args.stop_after_ms)).await;
            let _ = sender.send(stamped(b'S')).await;
        }
    }

    // The open chat's channel closed and opened again mid-answer.
    let mut reopen_ms = None;
    if args.reopen_at_ms > 0 && open_tx.is_some() {
        tokio::time::sleep(Duration::from_millis(args.reopen_at_ms)).await;
        if let Some(reader) = open_reader.take() {
            reader.abort();
            let _ = reader.await;
        }
        open_tx = None;
        let closed = Instant::now();
        let (from, had) = (lock(&words).next, seen.words.load(Ordering::Relaxed));
        if let Ok(channel) = link.open_on("openchat", serde_json::json!({}), Lane::Chat).await {
            let (tx, rx) = channel.split();
            let mut request = vec![b'C'];
            request.extend_from_slice(&from.to_be_bytes());
            let _ = tx.send(Bytes::from(request)).await;
            tokio::spawn(read_messages(rx, Arc::clone(&seen), Arc::clone(&words), Arc::clone(&media_began)));
            open_tx = Some(tx);
            while seen.words.load(Ordering::Relaxed) == had && closed.elapsed() < Duration::from_secs(60) {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
            if seen.words.load(Ordering::Relaxed) > had {
                reopen_ms = Some(u64::try_from(closed.elapsed().as_millis()).unwrap_or(u64::MAX));
            }
        }
    }
    let _open_tx = open_tx;

    // Until every word and every body arrived, or the limit.
    loop {
        let words_done = seen.words.load(Ordering::Relaxed) >= args.words;
        let bodies_done = tasks.iter().all(tokio::task::JoinHandle::is_finished)
            && (split || args.image_mb == 0.0 || seen.image_ms.load(Ordering::Relaxed) > 0);
        if (words_done && bodies_done) || Instant::now() >= limit {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let ran_ms = u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX);
    let mut echo = lock(&echoes).clone();
    echo.sort_unstable();
    // The median echo of the keys sent in each 5 s of the run: where in time the late ones are.
    let echo_by_5s = {
        let at = lock(&echo_at).clone();
        let bins = at.iter().map(|(second, _)| second / 5).max().map_or(0, |last| last + 1);
        (0..bins)
            .map(|bin| {
                let mut took: Vec<u64> =
                    at.iter().filter(|(second, _)| second / 5 == bin).map(|(_, took)| *took).collect();
                took.sort_unstable();
                optional(percentile(&took, 0.5))
            })
            .collect::<Vec<_>>()
            .join(",")
    };
    let (late, gap) = {
        let mut words = words.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        words.late_ms.sort_unstable();
        words.gap_ms.sort_unstable();
        (words.late_ms.clone(), words.gap_ms.clone())
    };
    let first = seen.first_word_us.load(Ordering::Relaxed);
    let prompt = seen.prompt_us.load(Ordering::Relaxed);
    let first_word_ms = (first > 0).then(|| first.saturating_sub(prompt) / 1000);
    println!(
        "{{\"row\":\"{}\",\"policy\":\"{}\",\"path\":\"{}\",\"mbit\":{},\"relay_rtt_ms\":{},\"bg\":{},\"bg_kbs\":{},\
         \"image_mb\":{},\"video_mb\":{},\"media_in\":\"{}\",\"list_kb\":{},\"chat_own_stream\":{},\
         \"body_own_stream\":{},\"words_sent\":{},\"words\":{},\"out_of_order\":{},\"first_word_ms\":{},\
         \"late_p50_ms\":{},\"late_p95_ms\":{},\"late_max_ms\":{},\"gap_p50_ms\":{},\"gap_p95_ms\":{},\
         \"gap_max_ms\":{},\"image_ms\":{},\"image_bytes\":{},\"video_ms\":{},\"video_bytes\":{},\
         \"list_ms\":{},\"list_first_ms\":{},\"list_read\":\"{}\",\"list_bytes\":{},\"bg_kb\":{},\"upload_mb\":{},\"prompt_up_ms\":{},\"stop_up_ms\":{},\
         \"upload_ms\":{},\"upload_kb\":{},\"loss\":{},\"outage_every_s\":{},\"outage_ms\":{},\
         \"keys\":{},\"echoes\":{},\"echo_p50_ms\":{},\"echo_p95_ms\":{},\"echo_max_ms\":{},\"echo_by_5s\":[{}],\"reopen_ms\":{},\"ran_ms\":{}}}",
        args.row,
        args.policy,
        path,
        args.mbit,
        args.relay_rtt_ms,
        args.bg,
        args.bg_kbs,
        args.image_mb,
        args.video_mb,
        args.media_in,
        args.list_kb,
        chat_own_stream,
        body_own_stream || seen.body_stream.load(Ordering::Relaxed) == 1,
        args.words,
        late.len(),
        seen.out_of_order.load(Ordering::Relaxed),
        optional(first_word_ms),
        optional(percentile(&late, 0.5)),
        optional(percentile(&late, 0.95)),
        optional(late.last().copied()),
        optional(percentile(&gap, 0.5)),
        optional(percentile(&gap, 0.95)),
        optional(gap.last().copied()),
        optional(nonzero(seen.image_ms.load(Ordering::Relaxed))),
        seen.image_bytes.load(Ordering::Relaxed),
        optional(nonzero(seen.video_ms.load(Ordering::Relaxed))),
        seen.video_bytes.load(Ordering::Relaxed),
        optional(nonzero(seen.list_ms.load(Ordering::Relaxed))),
        optional(nonzero(seen.list_first_ms.load(Ordering::Relaxed))),
        args.list_read,
        seen.list_bytes.load(Ordering::Relaxed),
        seen.bg_bytes.load(Ordering::Relaxed) / 1024,
        args.upload_mb,
        optional(nonzero(PROMPT_UP_US.load(Ordering::Relaxed)).map(|us| us / 1000)),
        optional(nonzero(STOP_UP_US.load(Ordering::Relaxed)).map(|us| us / 1000)),
        optional(
            nonzero(UPLOAD_DONE_US.load(Ordering::Relaxed))
                .map(|us| us.saturating_sub(media_began.load(Ordering::Relaxed)) / 1000)
        ),
        UPLOAD_BYTES.load(Ordering::Relaxed) / 1024,
        args.loss,
        args.outage_every_s,
        args.outage_ms,
        keys_sent.load(Ordering::Relaxed),
        echo.len(),
        optional(percentile(&echo, 0.5)),
        optional(percentile(&echo, 0.95)),
        optional(echo.last().copied()),
        echo_by_5s,
        optional(reopen_ms),
        ran_ms,
    );
    link.close("bench");
    std::process::exit(0);
}
