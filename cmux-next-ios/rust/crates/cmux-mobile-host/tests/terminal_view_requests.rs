//! A phone terminal's size lease under heavy output on a slow link (T12, Aziz 2026-12-04:
//! "Why is the Mac terminal screen resizing to the Mac's size at random intervals? The terminal
//! turns laggy at some points in time", Antigravity in its inline mode on the phone over 5G).
//!
//! The phone claims its grid and renews the claim with a same-size `resize-surface` every 2 s;
//! the daemon ends a claim it has not heard renewed for 8 s (`size-lease-v2`) and the Mac pane
//! goes back to its own grid. hostd's side worker forwarded each `resize-surface` only after the
//! answer to the one before it had come back from the daemon, and that answer queues behind the
//! terminal's own output on its way to the phone. On a link slower than the output, the renewals
//! reached the daemon tens of seconds apart, the lease lapsed while the phone still showed the
//! terminal, the phone claimed again, and each grid change made the agent CLI clear its
//! scrollback and print the whole conversation again: more output, a slower link, the next lapse.
//! Each answer also restarted the shared workspace cache (a new daemon connection and three
//! snapshot queries every 2 s for every shown terminal).
//!
//! The rig is the real phone `Link`, the real hostd services and a fake daemon on a Unix socket
//! that streams output after an attach; between phone and Mac the Mac-to-phone direction is
//! limited to a fixed rate. The replay test streams a captured Antigravity (agy 1.5.24) inline
//! session's PTY bytes (`fixtures/agy-inline-stream.bin.gz`; account and folder names replaced).

use std::io::Read as _;
use std::path::Path;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use base64::Engine as _;
use bytes::Bytes;
use cmux_mobile_host::config::{AcpmuxTarget, ServiceConfig};
use cmux_mobile_host::pairing::LinkAuth;
use cmux_mobile_host::services::{Peer, serve};
use cmux_mobile_link::{ChannelEvent, Lane, Link, LinkConfig, Role};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader, DuplexStream};
use tokio::time::Instant;

const SURFACE: u64 = 13;

/// What the fake daemon streams after an attach.
#[derive(Clone)]
enum Output {
    None,
    /// Lines of `bytes` raw bytes as fast as the socket takes them (an agent's tool output).
    Flood {
        bytes: usize,
    },
    /// Recorded PTY chunks at their recorded times, `scale` times as fast.
    Replay {
        chunks: Arc<Vec<(Duration, Vec<u8>)>>,
        scale: f64,
    },
}

#[derive(Default)]
struct Seen {
    /// When each request reached the daemon: (id, cmd, at).
    requests: Mutex<Vec<(String, String, Instant)>>,
    /// Subscriptions of hostd's workspace cache (each restart of it opens one).
    cache_subscribes: AtomicUsize,
}

fn start_daemon(socket: &Path, output: Output, seen: Arc<Seen>) -> tokio::task::JoinHandle<()> {
    let listener = tokio::net::UnixListener::bind(socket).expect("bind fake daemon");
    tokio::spawn(async move {
        let mut clients = tokio::task::JoinSet::new();
        loop {
            tokio::select! {
                accepted = listener.accept() => {
                    let Ok((stream, _)) = accepted else { return };
                    clients.spawn(daemon_client(stream, output.clone(), Arc::clone(&seen)));
                }
                _ = clients.join_next(), if !clients.is_empty() => {}
            }
        }
    })
}

/// One daemon connection, shaped as cmux-tui's: the request reader never waits on a write (an
/// answer is queued), and the writer sends a queued answer before queued output (its outbound
/// queue pops control before a stream's lines). Output already in the socket, in hostd and on
/// the link still goes first. A stream holds at most two lines in the queue
/// (`OUTBOUND_BACKPRESSURED_STREAM_CAPACITY`); while it waits, output coalesces into one line.
async fn daemon_client(stream: tokio::net::UnixStream, output: Output, seen: Arc<Seen>) {
    let (read, mut write) = stream.into_split();
    let (answers_tx, mut answers) = tokio::sync::mpsc::unbounded_channel::<String>();
    let (output_tx, mut outputs) = tokio::sync::mpsc::channel::<String>(2);
    let mut output_tx = Some(output_tx);
    let writer = tokio::spawn(async move {
        loop {
            let line = tokio::select! {
                biased;
                answer = answers.recv() => match answer { Some(answer) => answer, None => return },
                Some(line) = outputs.recv() => line,
            };
            if write.write_all(line.as_bytes()).await.is_err() {
                return;
            }
        }
    });
    let mut producers = tokio::task::JoinSet::new();
    let mut lines = BufReader::new(read).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        let Ok(request) = serde_json::from_str::<Value>(&line) else { continue };
        let id = request.get("id").cloned().unwrap_or(Value::Null);
        let cmd = request["cmd"].as_str().unwrap_or_default().to_owned();
        seen.requests.lock().unwrap().push((
            id.as_str().unwrap_or_default().to_owned(),
            cmd.clone(),
            Instant::now(),
        ));
        let mut answer = json!({"id": id, "ok": true, "data": {}});
        match cmd.as_str() {
            "subscribe" => {
                seen.cache_subscribes.fetch_add(1, Ordering::Relaxed);
            }
            "list-workspaces" => answer["data"] = json!({"registry_id": "t12", "workspaces": []}),
            "list-personal" => answer["data"] = json!({"groups": [], "workspaces": []}),
            "resize-surface" => {
                answer["data"] = json!({"accepted": true, "reservation_id": null, "outcome": "applied"});
            }
            _ if request["operation"] == "sidebar_layout.get" => {
                answer["result"] = json!({"sections": []});
            }
            _ => {}
        }
        if answers_tx.send(format!("{answer}\n")).is_err() {
            break;
        }
        if cmd == "attach-surface"
            && let Some(tx) = output_tx.take()
        {
            producers.spawn(produce_output(output.clone(), tx));
        }
    }
    producers.abort_all();
    writer.abort();
}

fn output_event(bytes: &[u8]) -> String {
    let data = base64::engine::general_purpose::STANDARD.encode(bytes);
    format!("{}\n", json!({"event": "output", "surface": SURFACE, "data": data}))
}

async fn produce_output(output: Output, tx: tokio::sync::mpsc::Sender<String>) {
    match output {
        Output::None => {}
        Output::Flood { bytes } => {
            let line = output_event(&vec![b'x'; bytes]);
            while tx.send(line.clone()).await.is_ok() {}
        }
        Output::Replay { chunks, scale } => {
            let started = Instant::now();
            let due = |n: usize| chunks[n].0.div_f64(scale);
            let mut next = 0;
            while next < chunks.len() {
                tokio::time::sleep_until(started + due(next)).await;
                let Ok(permit) = tx.reserve().await else { return };
                // Everything due by now, as one line (the daemon coalesces a lagging stream).
                let now = started.elapsed();
                let mut data = Vec::new();
                while next < chunks.len() && due(next) <= now && data.len() < 256 * 1024 {
                    data.extend_from_slice(&chunks[next].1);
                    next += 1;
                }
                permit.send(output_event(&data));
            }
        }
    }
}

/// The phone's end and the Mac's end of a link whose Mac-to-phone direction carries at most
/// `down_bytes_per_second` (None: as fast as it goes). Little is buffered on the way, as on a
/// real path: the sender's link queue fills and holds the Mac back. `stall` (every, length):
/// the Mac-to-phone direction carries nothing for the last `length` of every `every`, as a
/// phone on a cellular path that stops for a few seconds at a time.
fn link_pipe(
    down_bytes_per_second: Option<f64>,
    stall: Option<(Duration, Duration)>,
) -> (DuplexStream, DuplexStream) {
    let (phone, phone_inner) = tokio::io::duplex(16 * 1024);
    let (mac_inner, mac) = tokio::io::duplex(16 * 1024);
    let (phone_read, phone_write) = tokio::io::split(phone_inner);
    let (mac_read, mac_write) = tokio::io::split(mac_inner);
    tokio::spawn(pump(phone_read, mac_write, None, None));
    tokio::spawn(pump(mac_read, phone_write, down_bytes_per_second, stall));
    (phone, mac)
}

async fn pump<R, W>(mut read: R, mut write: W, rate: Option<f64>, stall: Option<(Duration, Duration)>)
where
    R: tokio::io::AsyncRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    let mut buffer = vec![0u8; 2048];
    let mut next = Instant::now();
    let began = Instant::now();
    loop {
        let n = match read.read(&mut buffer).await {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        if let Some((every, length)) = stall {
            let phase = began.elapsed().as_secs_f64() % every.as_secs_f64();
            let quiet_from = (every - length).as_secs_f64();
            if phase >= quiet_from {
                tokio::time::sleep(Duration::from_secs_f64(every.as_secs_f64() - phase)).await;
            }
        }
        if write.write_all(&buffer[..n]).await.is_err() {
            return;
        }
        if let Some(rate) = rate {
            next = next.max(Instant::now()) + Duration::from_secs_f64(n as f64 / rate);
            tokio::time::sleep_until(next).await;
        }
    }
}

struct Rig {
    _dir: tempfile::TempDir,
    phone: Link,
    seen: Arc<Seen>,
    daemon: tokio::task::JoinHandle<()>,
    host: tokio::task::JoinHandle<()>,
}

impl Rig {
    async fn start(output: Output, down_bytes_per_second: Option<f64>) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let seen = Arc::new(Seen::default());
        let daemon = start_daemon(&dir.path().join("main.sock"), output, Arc::clone(&seen));
        Self::on(dir, daemon, seen, down_bytes_per_second, None)
    }

    /// hostd serving the daemon socket `dir/main.sock` to the phone over a link limited to
    /// `down_bytes_per_second` toward the phone, stalling as `stall` says (`link_pipe`).
    fn on(
        dir: tempfile::TempDir,
        daemon: tokio::task::JoinHandle<()>,
        seen: Arc<Seen>,
        down_bytes_per_second: Option<f64>,
        stall: Option<(Duration, Duration)>,
    ) -> Self {
        let config = Arc::new(ServiceConfig {
            tui_socket_dir: dir.path().to_owned(),
            default_session: "main".into(),
            default_socket: None,
            file_roots: vec![],
            acpmux: AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1/".into(), token: None },
            pairing: None,
            agent_tab_host: None,
            uploads_dir: dir.path().join("uploads"),
            chief_socket: None,
            browser: cmux_mobile_host::browser::BrowserConfig::new(None, 1),
            surface: cmux_mobile_host::surface::SurfaceConfig::new(None, 1),
        });
        let (phone_stream, mac_stream) = link_pipe(down_bytes_per_second, stall);
        // No keepalive: the test's own clock is the only one.
        let quiet = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(phone_stream, Role::Phone, quiet.clone(), None);
        let mac = Link::new(mac_stream, Role::Mac, quiet, None);
        let host = tokio::spawn(async move {
            let mut services = tokio::task::JoinSet::new();
            while let Some(incoming) = mac.accept().await {
                services.spawn(serve(
                    Arc::clone(&config),
                    Peer {
                        device_id: "t12-phone".into(),
                        session_id: "t12-session".into(),
                        video: None,
                        session_exposure: None,
                    },
                    Arc::new(LinkAuth::default()),
                    incoming,
                ));
            }
            services.shutdown().await;
        });
        Self { _dir: dir, phone, seen, daemon, host }
    }

    /// When the daemon read each request named `cmd`, by id.
    fn arrivals(&self, cmd: &str) -> Vec<(String, Instant)> {
        self.seen
            .requests
            .lock()
            .unwrap()
            .iter()
            .filter(|(_, seen, _)| seen == cmd)
            .map(|(id, _, at)| (id.clone(), *at))
            .collect()
    }

    async fn finish(self) {
        self.phone.close("t12 done");
        self.host.abort();
        self.daemon.abort();
        let _ = self.host.await;
    }
}

/// What the phone sent on its attach channel: (id, when).
struct Sent(Vec<(String, Instant)>);

/// Attaches with the phone's grid, then renews the claim every `refresh` (and pings every
/// `ping`, as the phone's liveness check does under a stalled send) for `run`, reading
/// everything that comes back, as `DaemonTerminalSession` does. Nothing waits for an answer.
async fn phone_session(rig: &Rig, refresh: Duration, ping: Option<Duration>, run: Duration) -> (Sent, Sent) {
    let channel = rig.phone.open_on("daemon", json!({}), Lane::Bulk).await.expect("open daemon channel");
    let (sender, mut receiver) = channel.split();
    let reader = tokio::spawn(async move {
        let mut bytes = 0usize;
        while let Some(event) = receiver.recv().await {
            match event {
                ChannelEvent::Data(data) => bytes += data.len(),
                ChannelEvent::Closed(_) => break,
            }
        }
        bytes
    });
    let line = |value: Value| Bytes::from(format!("{value}\n"));
    sender
        .send(line(
            json!({"id": "attach", "cmd": "attach-surface", "surface": SURFACE, "cols": 53, "rows": 40}),
        ))
        .await
        .expect("attach");
    let started = Instant::now();
    let (mut refreshes, mut pings) = (Vec::new(), Vec::new());
    let mut next_refresh = started + refresh;
    let mut next_ping = ping.map(|every| started + every);
    while started.elapsed() < run {
        let due = next_ping.map_or(next_refresh, |ping| ping.min(next_refresh));
        tokio::time::sleep_until(due).await;
        if Instant::now() >= next_refresh {
            let id = format!("refresh-{}", refreshes.len());
            sender
                .send(line(
                    json!({"id": id, "cmd": "resize-surface", "surface": SURFACE, "cols": 53, "rows": 40}),
                ))
                .await
                .expect("refresh");
            refreshes.push((id, Instant::now()));
            next_refresh += refresh;
        }
        if let (Some(at), Some(every)) = (next_ping, ping)
            && Instant::now() >= at
        {
            let id = format!("ping-{}", pings.len());
            sender.send(line(json!({"id": id, "cmd": "ping"}))).await.expect("ping");
            pings.push((id, Instant::now()));
            next_ping = Some(at + every);
        }
    }
    // The channel stays open while the last requests travel: a close behind them ends the
    // splice, which drops what its side worker still holds.
    tokio::time::sleep(Duration::from_millis(500)).await;
    reader.abort();
    (Sent(refreshes), Sent(pings))
}

/// How long each sent request took to reach the daemon (None: it never did).
fn delays(sent: &Sent, arrived: &[(String, Instant)]) -> Vec<Option<Duration>> {
    sent.0
        .iter()
        .map(|(id, at)| {
            arrived.iter().find(|(seen, _)| seen == id).map(|(_, reached)| reached.duration_since(*at))
        })
        .collect()
}

/// The daemon's lease model: it ends a claim not renewed within `lease`. How many times it
/// would have ended between `from` (the attach) and `until`.
fn lease_lapses(from: Instant, arrived: &[(String, Instant)], until: Instant, lease: Duration) -> usize {
    let mut last = from;
    let mut lapses = 0;
    for (_, at) in arrived {
        if at.duration_since(last) > lease {
            lapses += 1;
        }
        last = last.max(*at);
    }
    if until.duration_since(last) > lease {
        lapses += 1;
    }
    lapses
}

fn report(test: &str, fields: Value) {
    println!("T12 {}", json!({"test": test, "fields": fields}));
}

/// Tool output faster than the link: each lease renewal and liveness ping still reaches the
/// daemon at once, never behind the answer to the one before it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn lease_renewals_and_pings_reach_the_daemon_while_output_backs_up_the_link() {
    let rig = Rig::start(Output::Flood { bytes: 1024 }, Some(32.0 * 1024.0)).await;
    let run = Duration::from_secs(8);
    let (refreshes, pings) =
        phone_session(&rig, Duration::from_millis(500), Some(Duration::from_millis(700)), run).await;
    let refresh_delays = delays(&refreshes, &rig.arrivals("resize-surface"));
    let ping_delays = delays(&pings, &rig.arrivals("ping"));
    let worst = |all: &[Option<Duration>]| {
        all.iter().map(|d| d.map_or(f64::INFINITY, |d| d.as_secs_f64() * 1000.0)).fold(0.0, f64::max)
    };
    report(
        "renewals_under_flood",
        json!({
            "refreshes_sent": refresh_delays.len(),
            "refreshes_arrived": refresh_delays.iter().flatten().count(),
            "worst_refresh_ms": worst(&refresh_delays),
            "pings_sent": ping_delays.len(),
            "pings_arrived": ping_delays.iter().flatten().count(),
            "worst_ping_ms": worst(&ping_delays),
        }),
    );
    for (what, all) in [("resize-surface", &refresh_delays), ("ping", &ping_delays)] {
        for (n, delay) in all.iter().enumerate() {
            let delay = delay
                .unwrap_or_else(|| panic!("{what} #{n} never reached the daemon (it waited behind output)"));
            assert!(
                delay < Duration::from_millis(1500),
                "{what} #{n} took {delay:?} to reach the daemon: it waited for the previous answer, which queues behind the terminal's output"
            );
        }
    }
    rig.finish().await;
}

/// A lease renewal changes no workspace: its answer must not restart hostd's shared workspace
/// cache (a new daemon connection and three snapshot queries for every renewal, every 2 s for
/// each terminal a phone shows).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn lease_renewals_leave_the_workspace_cache_alone() {
    let rig = Rig::start(Output::None, None).await;
    let (refreshes, _) =
        phone_session(&rig, Duration::from_millis(100), None, Duration::from_millis(1500)).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    let arrived = rig.arrivals("resize-surface").len();
    let subscribes = rig.seen.cache_subscribes.load(Ordering::Relaxed);
    report(
        "cache_restarts",
        json!({"refreshes": refreshes.0.len(), "arrived": arrived, "cache_subscribes": subscribes}),
    );
    assert!(arrived >= 10, "only {arrived} of {} renewals arrived", refreshes.0.len());
    assert!(
        subscribes <= 2,
        "{subscribes} workspace cache subscriptions for {arrived} lease renewals: each renewal restarted the cache"
    );
    rig.finish().await;
}

/// The captured chunks of an agy (Antigravity CLI 1.5.24) inline session: a plan-mode prompt
/// streaming about 1 MB over 39 s in small chunks (median 160 bytes).
fn agy_chunks() -> Vec<(Duration, Vec<u8>)> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/agy-inline-stream.bin.gz");
    let mut raw = Vec::new();
    flate2::read::GzDecoder::new(std::fs::File::open(&path).expect("agy fixture"))
        .read_to_end(&mut raw)
        .expect("inflate agy fixture");
    let mut chunks = Vec::new();
    let mut at = 0;
    while at + 8 <= raw.len() {
        let ms = u32::from_le_bytes(raw[at..at + 4].try_into().unwrap());
        let len = u32::from_le_bytes(raw[at + 4..at + 8].try_into().unwrap()) as usize;
        chunks.push((Duration::from_millis(ms.into()), raw[at + 8..at + 8 + len].to_vec()));
        at += 8 + len;
    }
    assert_eq!(at, raw.len(), "agy fixture ends mid-chunk");
    chunks
}

/// The recorded agy stream from its first answer on (13 s into the capture, where it prints
/// 30 to 60 KB a second), played twice as fast over a link that carries 12 KB a second down
/// (a congested 5G or relayed path), with the phone renewing its claim on the real cadence
/// scaled the same way (every 2 s against an 8 s lease). The daemon must never see the lease
/// lapse while the phone shows the terminal: each lapse resized the Mac pane, and agy answered
/// each resize by clearing its scrollback and printing the whole conversation again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_agy_inline_stream_over_a_slow_link_never_lets_the_lease_lapse() {
    const SCALE: f64 = 2.0;
    const DOWN: f64 = 12.0 * 1024.0;
    let chunks: Vec<(Duration, Vec<u8>)> = agy_chunks()
        .into_iter()
        .filter(|(at, _)| *at >= Duration::from_secs(13))
        .map(|(at, bytes)| (at - Duration::from_secs(13), bytes))
        .collect();
    let bytes: usize = chunks.iter().map(|(_, b)| b.len()).sum();
    let span = chunks.last().map(|(at, _)| at.div_f64(SCALE)).unwrap_or_default();
    let rig = Rig::start(Output::Replay { chunks: Arc::new(chunks), scale: SCALE }, Some(DOWN)).await;
    let refresh = Duration::from_secs(2).div_f64(SCALE);
    let lease = Duration::from_secs(8).div_f64(SCALE);
    let attach_at = Instant::now();
    let (refreshes, _) = phone_session(&rig, refresh, None, span).await;
    let end = Instant::now();
    let arrived = rig.arrivals("resize-surface");
    let lapses = lease_lapses(attach_at, &arrived, end, lease);
    let mut last = attach_at;
    let mut longest = Duration::ZERO;
    for (_, at) in arrived.iter().chain(std::iter::once(&(String::new(), end))) {
        longest = longest.max(at.duration_since(last));
        last = last.max(*at);
    }
    report(
        "agy_replay",
        json!({
            "agy_bytes": bytes,
            "played_s": span.as_secs_f64(),
            "scale": SCALE,
            "down_bytes_per_s": DOWN,
            "refreshes_sent": refreshes.0.len(),
            "refreshes_arrived": arrived.len(),
            "lease_ms": lease.as_millis(),
            "longest_unrenewed_ms": longest.as_millis(),
            "lease_lapses": lapses,
        }),
    );
    assert_eq!(
        lapses, 0,
        "the daemon's lease lapsed {lapses} time(s) (longest gap {longest:?}, lease {lease:?}) while the phone renewed it every {refresh:?}: the Mac pane would have flipped to its own grid"
    );
    rig.finish().await;
}

/// A phone that gives up its attach channel to attach again (close code `reattach`) keeps its
/// claim: hostd sends no release, so the Mac pane keeps the phone's grid for the next attach
/// (the daemon's departed-view hold). Before, every such reconnect released the size, the Mac
/// pane went back to its own grid, and the next attach claimed the phone's again: two grid
/// changes, two full reprints of an inline agent CLI. A close that is a leave still releases.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_channel_closed_to_reattach_keeps_its_claim_and_a_leave_releases_it() {
    let rig = Rig::start(Output::None, None).await;
    for (code, releases) in [("reattach", false), ("timeout", false), ("eof", true)] {
        let before = rig.arrivals("release-surface-size").len();
        let mut channel =
            rig.phone.open_on("daemon", json!({}), Lane::Bulk).await.expect("open daemon channel");
        let attach =
            json!({"id": "attach", "cmd": "attach-surface", "surface": SURFACE, "cols": 53, "rows": 40});
        channel.send(Bytes::from(format!("{attach}\n"))).await.expect("attach");
        let answered = tokio::time::timeout(Duration::from_secs(5), async {
            let mut buffered = Vec::new();
            loop {
                match channel.recv().await {
                    Some(ChannelEvent::Data(data)) => {
                        buffered.extend_from_slice(&data);
                        if buffered.windows(8).any(|w| w == b"\"attach\"") {
                            return;
                        }
                    }
                    other => panic!("channel ended before the attach answer: {other:?}"),
                }
            }
        })
        .await;
        assert!(answered.is_ok(), "no attach answer");
        channel.close(code, "t12").await;
        // hostd's release (if any) goes out within its 500 ms wait.
        tokio::time::sleep(Duration::from_millis(800)).await;
        let released = rig.arrivals("release-surface-size").len() - before;
        report("close_releases", json!({"code": code, "released": released}));
        if releases {
            assert_eq!(released, 1, "a phone that left (close `{code}`) did not release its size");
        } else {
            assert_eq!(released, 0, "a channel closed to attach again (`{code}`) released the size");
        }
    }
    rig.finish().await;
}

// ---------------------------------------------------------------------------
// End to end with the real cmux-tui daemon (measurement, run by hand)
// ---------------------------------------------------------------------------

/// What happened during an end-to-end run, for the report.
#[derive(Default)]
struct Timeline {
    events: Vec<Value>,
    frames: Vec<Value>,
}

fn note(timeline: &Mutex<Timeline>, started: Instant, mut event: Value) {
    event["t"] = json!((started.elapsed().as_secs_f64() * 1000.0).round() / 1000.0);
    timeline.lock().unwrap().events.push(event);
}

/// One request on a fresh daemon connection, its answer.
async fn daemon_request(socket: &Path, request: Value) -> Value {
    let stream = tokio::net::UnixStream::connect(socket).await.expect("daemon socket");
    let (read, mut write) = stream.into_split();
    write.write_all(format!("{request}\n").as_bytes()).await.unwrap();
    let mut lines = BufReader::new(read).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        let value: Value = serde_json::from_str(&line).unwrap_or(Value::Null);
        if value.get("id") == request.get("id") {
            return value;
        }
    }
    panic!("no answer to {request}");
}

/// The Mac's own pane: attached at its window's grid, it hears every grid change (`resized`).
async fn mac_view(
    socket: std::path::PathBuf,
    surface: u64,
    timeline: Arc<Mutex<Timeline>>,
    started: Instant,
) {
    let stream = tokio::net::UnixStream::connect(&socket).await.expect("daemon socket");
    let (read, mut write) = stream.into_split();
    let attach =
        json!({"id": "mac-attach", "cmd": "attach-surface", "surface": surface, "cols": 120, "rows": 40});
    write.write_all(format!("{attach}\n").as_bytes()).await.unwrap();
    let mut lines = BufReader::new(read).lines();
    let mut grid = (0, 0);
    while let Ok(Some(line)) = lines.next_line().await {
        let Ok(value) = serde_json::from_str::<Value>(&line) else { continue };
        if matches!(value["event"].as_str(), Some("resized" | "vt-state"))
            && let (Some(cols), Some(rows)) = (value["cols"].as_u64(), value["rows"].as_u64())
            && (cols, rows) != grid
        {
            grid = (cols, rows);
            note(&timeline, started, json!({"kind": "grid", "cols": cols, "rows": rows}));
        }
    }
}

/// What the Mac pane shows, four times a second (`read-screen`).
async fn screen_sampler(
    socket: std::path::PathBuf,
    surface: u64,
    timeline: Arc<Mutex<Timeline>>,
    started: Instant,
) {
    let mut n = 0u64;
    loop {
        tokio::time::sleep(Duration::from_millis(250)).await;
        n += 1;
        let answer = daemon_request(
            &socket,
            json!({"id": format!("screen-{n}"), "cmd": "read-screen", "surface": surface}),
        )
        .await;
        let text = answer["data"]["text"].as_str().or(answer["text"].as_str()).unwrap_or_default().to_owned();
        let t = (started.elapsed().as_secs_f64() * 1000.0).round() / 1000.0;
        timeline.lock().unwrap().frames.push(json!({"t": t, "text": text}));
    }
}

/// The iPhone app's terminal session, as `DaemonTerminalSession` behaves: claims its grid with
/// the attach, renews it every 2 s, claims again when the Mac answers another grid (at most every
/// 1.5 s), pings after 3 s without a frame and gives the channel up after 2 s more, attaches
/// again at once when a channel ends. `fixed`: the phone of this change (a given-up channel
/// closes `reattach`, an `overflow` or a `superseded` refresh attaches again, and a renewal
/// unanswered for 2 s starts the ping as an unanswered key does); otherwise the phone before it
/// (closes `eof`, ignores both, and any frame proves the channel alive).
async fn phone_model(
    rig: &Rig,
    surface: u64,
    fixed: bool,
    run: Duration,
    timeline: Arc<Mutex<Timeline>>,
    started: Instant,
) {
    let (cols, rows) = (53u64, 40u64);
    let line = |value: Value| Bytes::from(format!("{value}\n"));
    let mut attaches = 0u64;
    while started.elapsed() < run {
        attaches += 1;
        let Ok(channel) = rig.phone.open_on("daemon", json!({}), Lane::Bulk).await else { break };
        let (sender, mut receiver) = channel.split();
        let info = json!({"id": format!("info-{attaches}"), "cmd": "set-client-info", "name": "iPhone", "kind": "ios",
            "device_kind": "iphone", "device_id": "t12-phone",
            "capabilities": ["size-lease-v2", "size-lease-v1", "shared-sizing-v1", "host-grid-view-v1"]});
        let attach = json!({"id": format!("attach-{attaches}"), "cmd": "attach-surface", "surface": surface,
            "cols": cols, "rows": rows, "replay_history_rows": 0});
        let _ = sender.send(line(info)).await;
        let _ = sender.send(line(attach)).await;
        note(&timeline, started, json!({"kind": "phone-attach", "n": attaches}));
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Value>();
        let reader = tokio::spawn(async move {
            let mut buffered = Vec::new();
            while let Some(event) = receiver.recv().await {
                match event {
                    ChannelEvent::Data(data) => {
                        let _ = tx.send(json!({"bytes": data.len()}));
                        buffered.extend_from_slice(&data);
                        while let Some(end) = buffered.iter().position(|b| *b == b'\n') {
                            let raw: Vec<u8> = buffered.drain(..=end).collect();
                            if let Ok(value) = serde_json::from_slice::<Value>(&raw)
                                && (value.get("id").is_some() || value["event"] != "output")
                            {
                                let _ = tx.send(value);
                            }
                        }
                    }
                    ChannelEvent::Closed(info) => {
                        let _ = tx.send(json!({"closed": info.reason}));
                        return;
                    }
                }
            }
            let _ = tx.send(json!({"closed": "ended"}));
        });
        let mut next_refresh = Instant::now() + Duration::from_secs(2);
        let mut last_frame = Instant::now();
        let mut last_claim = Instant::now();
        let mut ping: Option<(String, Instant)> = None;
        let mut renewals: Vec<(String, Instant)> = Vec::new();
        let mut n = 0u64;
        let why = loop {
            if started.elapsed() >= run {
                break "done";
            }
            let tick = tokio::time::sleep(Duration::from_millis(100));
            tokio::select! {
                got = rx.recv() => {
                    let Some(got) = got else { break "ended" };
                    if got.get("closed").is_some() { break "closed by the Mac" }
                    if let Some(bytes) = got["bytes"].as_u64() {
                        last_frame = Instant::now();
                        note(&timeline, started, json!({"kind": "phone-bytes", "bytes": bytes}));
                        continue;
                    }
                    if ping.as_ref().is_some_and(|(id, _)| got["id"] == id.as_str()) { ping = None; }
                    if let Some(at) = renewals.iter().position(|(id, _)| got["id"] == id.as_str()) {
                        let (_, sent) = renewals.swap_remove(at);
                        let ms = sent.elapsed().as_millis() as u64;
                        note(&timeline, started, json!({"kind": "lease-answer", "ms": ms}));
                    }
                    if got["event"] == "overflow" {
                        note(&timeline, started, json!({"kind": "overflow"}));
                        if fixed { break "overflow" }
                    }
                    if fixed && got["data"]["outcome"] == "superseded" { break "superseded" }
                    if got["event"] == "resized"
                        && got["cols"].as_u64() != Some(cols)
                        && last_claim.elapsed() >= Duration::from_millis(1500)
                    {
                        n += 1;
                        last_claim = Instant::now();
                        note(&timeline, started, json!({"kind": "claim-again", "cols": got["cols"]}));
                        let _ = sender.send(line(json!({"id": format!("claim-{attaches}-{n}"), "cmd": "resize-surface", "surface": surface, "cols": cols, "rows": rows}))).await;
                    }
                }
                () = tick => {}
            }
            if Instant::now() >= next_refresh {
                n += 1;
                next_refresh += Duration::from_secs(2);
                let id = format!("lease-{attaches}-{n}");
                renewals.push((id.clone(), Instant::now()));
                let _ = sender.send(line(json!({"id": id, "cmd": "resize-surface", "surface": surface, "cols": cols, "rows": rows}))).await;
            }
            // The app's liveness check: a renewal unanswered for 2 s (`fixed`) or 3 s without a
            // frame sends a ping; no answer 2 s later gives the channel up.
            let behind = fixed
                && renewals
                    .iter()
                    .map(|(_, sent)| *sent)
                    .min()
                    .is_some_and(|oldest| oldest.elapsed() >= Duration::from_secs(2));
            match &ping {
                Some((_, sent)) if sent.elapsed() >= Duration::from_secs(2) => break "liveness",
                None if behind || last_frame.elapsed() >= Duration::from_secs(3) => {
                    n += 1;
                    let id = format!("ping-{attaches}-{n}");
                    let _ = sender.send(line(json!({"id": id, "cmd": "ping"}))).await;
                    ping = Some((id, Instant::now()));
                }
                _ => {}
            }
        };
        note(&timeline, started, json!({"kind": "phone-drop", "why": why}));
        let code = if why == "done" {
            "eof"
        } else if fixed {
            "reattach"
        } else {
            "eof"
        };
        sender.close(code, why).await;
        reader.abort();
        if why == "done" {
            break;
        }
    }
}

/// The ids of the phone's requests (`attach-`, `lease-`, `claim-`, `ping-`) in a daemon line.
fn phone_request_id(line: &[u8]) -> Option<String> {
    let at = line.windows(6).position(|w| w == b"\"id\":\"")? + 6;
    let end = line[at..].iter().position(|b| *b == b'"')? + at;
    let id = std::str::from_utf8(&line[at..end]).ok()?;
    ["attach-", "lease-", "claim-", "ping-"].iter().any(|p| id.starts_with(p)).then(|| id.to_owned())
}

/// Copies one direction of the hostd-daemon socket line by line, noting when each phone request
/// (or its answer) passes: `to-daemon` is when hostd wrote it to the daemon, `from-daemon` when
/// hostd could take the answer.
async fn tap<R, W>(
    read: R,
    mut write: W,
    kind: &'static str,
    timeline: Arc<Mutex<Timeline>>,
    started: Instant,
) where
    R: tokio::io::AsyncRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    let mut reader = BufReader::with_capacity(64 * 1024, read);
    loop {
        let mut line = Vec::new();
        match reader.read_until(b'\n', &mut line).await {
            Ok(0) | Err(_) => return,
            Ok(_) => {}
        }
        if let Some(id) = phone_request_id(&line) {
            note(&timeline, started, json!({"kind": kind, "id": id}));
        }
        if write.write_all(&line).await.is_err() {
            return;
        }
    }
}

/// hostd's daemon socket (`main.sock`) as a pass-through to the real daemon at `real`, timing
/// the phone's requests on the way (`tap`).
fn socket_tap(listen: &Path, real: std::path::PathBuf, timeline: Arc<Mutex<Timeline>>, started: Instant) {
    let listener = tokio::net::UnixListener::bind(listen).expect("tap socket");
    tokio::spawn(async move {
        while let Ok((hostd, _)) = listener.accept().await {
            let Ok(daemon) = tokio::net::UnixStream::connect(&real).await else { return };
            let (hostd_read, hostd_write) = hostd.into_split();
            let (daemon_read, daemon_write) = daemon.into_split();
            tokio::spawn(tap(hostd_read, daemon_write, "to-daemon", Arc::clone(&timeline), started));
            tokio::spawn(tap(daemon_read, hostd_write, "from-daemon", Arc::clone(&timeline), started));
        }
    });
}

/// Antigravity's recorded inline session in a real cmux-tui terminal (the PTY replay of
/// `fixtures/agy_replay.py`, which reprints on every SIGWINCH as agy does), shown by the Mac's
/// pane at 120x40 and by the phone model through real hostd over a link limited to
/// `CMUX_T12_DOWN_BPS` (12 KB/s) toward the phone, for `CMUX_T12_SECONDS` (60). Writes the
/// timeline (grid changes, phone attaches and drops, overflows, bytes, the pane's screen) to
/// `CMUX_T12_OUT`. `CMUX_T12_DAEMON` is the cmux-tui binary; `CMUX_T12_PHONE=fixed` runs the
/// phone of this change; `CMUX_T12_STALL=EVERY,LENGTH` stops the downlink for LENGTH seconds of
/// every EVERY (a cellular path that stalls, so the phone's liveness check reconnects).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "end-to-end measurement with a real cmux-tui daemon: needs CMUX_T12_DAEMON"]
async fn e2e_real_daemon_agy_replay_timeline() {
    let daemon_bin = std::env::var("CMUX_T12_DAEMON").expect("CMUX_T12_DAEMON: the cmux-tui binary");
    let out = std::path::PathBuf::from(std::env::var("CMUX_T12_OUT").expect("CMUX_T12_OUT"));
    let fixed = std::env::var("CMUX_T12_PHONE").is_ok_and(|v| v == "fixed");
    let down: f64 =
        std::env::var("CMUX_T12_DOWN_BPS").ok().and_then(|v| v.parse().ok()).unwrap_or(12.0 * 1024.0);
    let run = Duration::from_secs(
        std::env::var("CMUX_T12_SECONDS").ok().and_then(|v| v.parse().ok()).unwrap_or(60),
    );
    // `CMUX_T12_STALL=EVERY,LENGTH` (seconds): the downlink stops for LENGTH of every EVERY.
    let stall = std::env::var("CMUX_T12_STALL").ok().and_then(|v| {
        let (every, length) = v.split_once(',')?;
        Some((Duration::from_secs_f64(every.parse().ok()?), Duration::from_secs_f64(length.parse().ok()?)))
    });
    let dir = tempfile::Builder::new().prefix("t12-").tempdir_in("/tmp").unwrap();
    let root = dir.path().to_owned();
    // The daemon listens on `real.sock`; hostd reaches it through a timing tap on `main.sock`.
    let socket = dir.path().join("real.sock");
    let state_root = dir.path().join("cmux-tui");
    {
        use std::os::unix::fs::DirBuilderExt;
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&state_root).unwrap();
    }
    std::fs::create_dir_all(&out).unwrap();
    let daemon_log = std::fs::File::create(out.join("daemon.log")).unwrap();
    let mut child = std::process::Command::new(&daemon_bin)
        .env_remove("CMUX_BUNDLE_ID")
        .env_remove("CMUX_TAG")
        .env("CMUX_TUI_STATE_DIR", state_root.join("sessions"))
        .env("CMUX_TUI_HOST_EXE_DIR", dir.path().join("host-exe"))
        .env("CMUX_TUI_SHELL_INTEGRATION", "none")
        .env("SHELL", "/bin/sh")
        .args(["--headless", "--session", "main", "--socket"])
        .arg(&socket)
        .arg("--state")
        .arg(dir.path().join("state"))
        .stdout(std::process::Stdio::null())
        .stderr(daemon_log)
        .spawn()
        .expect("start cmux-tui");
    let deadline = Instant::now() + Duration::from_secs(30);
    while tokio::net::UnixStream::connect(&socket).await.is_err() {
        assert!(Instant::now() < deadline, "cmux-tui never listened");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
    let script = manifest.join("tests/fixtures/agy_replay.py");
    let fixture = manifest.join("tests/fixtures/agy-inline-stream.bin.gz");
    let created = daemon_request(
        &socket,
        json!({"id": "run", "cmd": "run", "new_workspace": true, "name": "agy", "cols": 120, "rows": 40,
            "argv": ["python3", script, fixture, "1.0", "13", "4"]}),
    )
    .await;
    let surface = created["data"]["surface"]
        .as_u64()
        .or(created["surface"].as_u64())
        .unwrap_or_else(|| panic!("run: {created}"));
    // Fit everyone (the default host policy, `smallest`): the phone's grid narrows the pane.
    daemon_request(
        &socket,
        json!({"id": "policy", "cmd": "set-size-policy", "surface": surface, "policy": {"mode": "smallest"}}),
    )
    .await;

    let timeline = Arc::new(Mutex::new(Timeline::default()));
    let started = Instant::now();
    socket_tap(&dir.path().join("main.sock"), socket.clone(), Arc::clone(&timeline), started);
    let mac = tokio::spawn(mac_view(socket.clone(), surface, Arc::clone(&timeline), started));
    tokio::time::sleep(Duration::from_millis(300)).await;
    let sampler = tokio::spawn(screen_sampler(socket.clone(), surface, Arc::clone(&timeline), started));
    // hostd on the real daemon's socket (`main.sock` in its socket folder).
    let rig = Rig::on(dir, tokio::spawn(async {}), Arc::new(Seen::default()), Some(down), stall);
    phone_model(&rig, surface, fixed, run, Arc::clone(&timeline), started).await;
    tokio::time::sleep(Duration::from_millis(1500)).await;
    sampler.abort();
    mac.abort();
    let _ = child.kill();
    let _ = child.wait();
    // The daemon's slow request log (arrival, dispatch, reply queued and written, per request).
    let mut folders = vec![root.clone()];
    while let Some(folder) = folders.pop() {
        for entry in std::fs::read_dir(&folder).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.is_dir() {
                folders.push(path);
            } else if path.file_name().is_some_and(|name| name.to_string_lossy().starts_with("slow-requests"))
            {
                let _ = std::fs::copy(&path, out.join(path.file_name().unwrap()));
            }
        }
    }

    let timeline = std::mem::take(&mut *timeline.lock().unwrap());
    let grids = timeline.events.iter().filter(|e| e["kind"] == "grid").count();
    let drops = timeline.events.iter().filter(|e| e["kind"] == "phone-drop" && e["why"] != "done").count();
    let overflows = timeline.events.iter().filter(|e| e["kind"] == "overflow").count();
    let bytes: u64 = timeline.events.iter().filter_map(|e| e["bytes"].as_u64()).sum();
    let answers: Vec<u64> = timeline
        .events
        .iter()
        .filter(|e| e["kind"] == "lease-answer")
        .filter_map(|e| e["ms"].as_u64())
        .collect();
    // The longest time the daemon went without a lease renewal or claim from the phone (written
    // by hostd), while the phone kept sending one every 2 s.
    let mut renewed: Vec<f64> = timeline
        .events
        .iter()
        .filter(|e| e["kind"] == "to-daemon" && e["id"].as_str().is_some_and(|id| !id.starts_with("ping-")))
        .filter_map(|e| e["t"].as_f64())
        .collect();
    renewed.push(run.as_secs_f64());
    let longest_unrenewed = renewed.windows(2).map(|w| w[1] - w[0]).fold(0.0f64, f64::max);
    // Mac pane resizes while the phone showed the terminal: after its first claim narrowed the
    // pane and before it left at the end. Each is a SIGWINCH, and agy reprints on each.
    let grid_at = |e: &&Value| e["kind"] == "grid";
    let first_claim = timeline
        .events
        .iter()
        .filter(grid_at)
        .find(|e| e["cols"].as_u64().is_some_and(|cols| cols < 120))
        .and_then(|e| e["t"].as_f64());
    let left = timeline
        .events
        .iter()
        .find(|e| e["kind"] == "phone-drop" && e["why"] == "done")
        .and_then(|e| e["t"].as_f64())
        .unwrap_or(f64::MAX);
    let flips = first_claim.map_or(0, |claim| {
        timeline
            .events
            .iter()
            .filter(grid_at)
            .filter(|e| e["t"].as_f64().is_some_and(|t| t > claim && t < left))
            .count()
    });
    let summary = json!({"phone": if fixed { "fixed" } else { "before" }, "down_bytes_per_s": down,
        "flips": flips,
        "longest_daemon_unrenewed_s": (longest_unrenewed * 10.0).round() / 10.0,
        "stall": stall.map(|(every, length)| json!([every.as_secs_f64(), length.as_secs_f64()])),
        "seconds": run.as_secs(), "mac_grid_changes": grids, "phone_drops": drops, "overflows": overflows,
        "phone_bytes": bytes, "lease_answers": answers.len(), "worst_lease_answer_ms": answers.iter().max()});
    report("e2e_real_daemon", summary.clone());
    std::fs::create_dir_all(&out).unwrap();
    std::fs::write(
        out.join("timeline.json"),
        serde_json::to_vec(
            &json!({"summary": summary, "events": timeline.events, "frames": timeline.frames}),
        )
        .unwrap(),
    )
    .unwrap();
    rig.finish().await;
    if fixed {
        assert_eq!(flips, 0, "the Mac pane resized {flips} time(s) while the phone showed the terminal");
    }
}
