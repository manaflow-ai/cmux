//! A `daemon` lane over a link that stops taking bytes for a few seconds, with a daemon that
//! ends a connection it cannot write to for 2 s (cmux-tui-core `STREAM_WRITE_TIMEOUT`).
//!
//! Runs unchanged against base and head. Set CMUX_LANE_BUFFER_BASELINE=1 to record what a
//! revision does without asserting it. The link, the daemon service and the Unix socket are
//! real; the daemon is fake and the link's transport is a pipe the test can stop.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use bytes::Bytes;
use cmux_mobile_host::config::{AcpmuxTarget, ServiceConfig};
use cmux_mobile_host::pairing::LinkAuth;
use cmux_mobile_host::services::{Peer, serve};
use cmux_mobile_link::{Channel, ChannelEvent, Link, LinkConfig, Role};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::sync::watch;
use tokio::time::Instant;

/// The daemon's rule: a client that takes nothing for this long is dropped.
const DAEMON_WRITE_TIMEOUT: Duration = Duration::from_secs(2);
/// How long the link takes nothing: longer than the daemon's patience.
const STALL: Duration = Duration::from_millis(3500);
const LINE_BYTES: usize = 1000;

struct Daemon {
    /// The daemon ended a connection because a write waited past its timeout.
    dropped: AtomicBool,
    /// Burst bytes the daemon wrote before it finished or gave up.
    written: AtomicUsize,
}

fn burst_line(seq: usize) -> Vec<u8> {
    let head = format!("{{\"event\":\"burst\",\"seq\":{seq},\"pad\":\"");
    let mut line = head.into_bytes();
    while line.len() < LINE_BYTES - 3 {
        line.push(b'x');
    }
    line.extend_from_slice(b"\"}\n");
    line
}

struct Rig {
    channel: Channel,
    buffered: Vec<u8>,
    open: watch::Sender<bool>,
    daemon: Arc<Daemon>,
    phone: Link,
    host: tokio::task::JoinHandle<()>,
    fake_daemon: tokio::task::JoinHandle<()>,
    pumps: Vec<tokio::task::JoinHandle<()>>,
    _sockets: tempfile::TempDir,
}

/// A phone's `daemon` channel to a fake daemon. Every request is answered with itself; a
/// `send` whose text is `burst:N` is answered, then followed by N event lines of 1,000 bytes
/// and a `burst-end` line, each write given the daemon's 2 s.
async fn rig() -> Rig {
    let sockets = tempfile::tempdir().unwrap();
    let listener = tokio::net::UnixListener::bind(sockets.path().join("main.sock")).unwrap();
    let daemon = Arc::new(Daemon { dropped: AtomicBool::new(false), written: AtomicUsize::new(0) });
    let state = Arc::clone(&daemon);
    let fake_daemon = tokio::spawn(async move {
        let mut clients = tokio::task::JoinSet::new();
        loop {
            tokio::select! {
                accepted = listener.accept() => {
                    let (stream, _) = accepted.unwrap();
                    let state = Arc::clone(&state);
                    clients.spawn(async move {
                        let (read, mut write) = stream.into_split();
                        let mut lines = BufReader::new(read).lines();
                        while let Ok(Some(line)) = lines.next_line().await {
                            let request: Value = serde_json::from_str(&line).unwrap();
                            let answer = json!({"id":request["id"],"ok":true,"data":request});
                            if write.write_all(format!("{answer}\n").as_bytes()).await.is_err() {
                                return;
                            }
                            let count = request["text"]
                                .as_str()
                                .and_then(|text| text.strip_prefix("burst:"))
                                .and_then(|count| count.parse::<usize>().ok());
                            let Some(count) = count else { continue };
                            for seq in 0..count {
                                let line = burst_line(seq);
                                match tokio::time::timeout(DAEMON_WRITE_TIMEOUT, write.write_all(&line)).await {
                                    Ok(Ok(())) => { state.written.fetch_add(line.len(), Ordering::SeqCst); }
                                    Ok(Err(_)) => return,
                                    Err(_) => {
                                        state.dropped.store(true, Ordering::SeqCst);
                                        return;
                                    }
                                }
                            }
                            if write.write_all(b"{\"event\":\"burst-end\"}\n").await.is_err() {
                                return;
                            }
                        }
                    });
                }
                _ = clients.join_next(), if !clients.is_empty() => {}
            }
        }
    });
    let config = Arc::new(ServiceConfig {
        tui_socket_dir: sockets.path().to_owned(),
        default_session: "main".into(),
        default_socket: None,
        file_roots: vec![],
        acpmux: AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1/".into(), token: None },
        pairing: None,
        agent_tab_host: None,
        uploads_dir: sockets.path().join("uploads"),
        chief_socket: None,
        browser: cmux_mobile_host::browser::BrowserConfig::new(None, 1),
        surface: cmux_mobile_host::surface::SurfaceConfig::new(None, 1),
    });
    // phone <-> (pipe the test can stop, Mac to phone only) <-> mac
    let (phone_stream, phone_far) = tokio::io::duplex(64 * 1024);
    let (mac_far, mac_stream) = tokio::io::duplex(64 * 1024);
    let (open, gate) = watch::channel(true);
    let (mut phone_far_read, mut phone_far_write) = tokio::io::split(phone_far);
    let (mut mac_far_read, mut mac_far_write) = tokio::io::split(mac_far);
    let to_mac = tokio::spawn(async move {
        let _ = tokio::io::copy(&mut phone_far_read, &mut mac_far_write).await;
    });
    let to_phone = tokio::spawn(async move {
        let mut gate = gate;
        let mut chunk = vec![0u8; 16 * 1024];
        loop {
            let Ok(read) = mac_far_read.read(&mut chunk).await else { return };
            if read == 0 {
                return;
            }
            if gate.wait_for(|open| *open).await.is_err() {
                return;
            }
            let Some(bytes) = chunk.get(..read) else { return };
            if phone_far_write.write_all(bytes).await.is_err() {
                return;
            }
        }
    });
    let phone = Link::new(phone_stream, Role::Phone, LinkConfig::default(), None);
    let mac = Link::new(mac_stream, Role::Mac, LinkConfig::default(), None);
    let host = tokio::spawn(async move {
        let incoming = mac.accept().await.unwrap();
        serve(
            config,
            Peer {
                device_id: "test-phone".into(),
                session_id: "test-session".into(),
                video: None,
                session_exposure: None,
            },
            Arc::new(LinkAuth::default()),
            incoming,
        )
        .await;
        mac.close("test complete");
    });
    let channel = phone.open("daemon", json!({})).await.unwrap();
    Rig {
        channel,
        buffered: Vec::new(),
        open,
        daemon,
        phone,
        host,
        fake_daemon,
        pumps: vec![to_mac, to_phone],
        _sockets: sockets,
    }
}

impl Rig {
    /// The next whole line, or `None` when the channel closed.
    async fn line(&mut self, within: Duration) -> Option<Value> {
        tokio::time::timeout(within, async {
            loop {
                if let Some(end) = self.buffered.iter().position(|b| *b == b'\n') {
                    let line = self.buffered.drain(..=end).collect::<Vec<_>>();
                    return Some(serde_json::from_slice(&line).unwrap());
                }
                match self.channel.recv().await {
                    Some(ChannelEvent::Data(data)) => self.buffered.extend_from_slice(&data),
                    _ => return None,
                }
            }
        })
        .await
        .expect("the daemon lane neither sent a line nor closed")
    }

    async fn send(&mut self, id: &str, text: &str) {
        let request = json!({"id":id,"cmd":"send","surface":4,"text":text});
        self.channel.send(Bytes::from(format!("{request}\n"))).await.unwrap();
    }

    async fn end(self) {
        self.channel.close("eof", "test complete").await;
        self.phone.close("test complete");
        let _ = tokio::time::timeout(Duration::from_secs(5), self.host).await;
        self.fake_daemon.abort();
        for pump in self.pumps {
            pump.abort();
        }
    }
}

struct Outcome {
    /// Burst lines the phone got, in the order it got them.
    seqs: Vec<usize>,
    ended: bool,
    closed: bool,
}

/// Stops the link, asks for `count` lines, lets the link go on after [`STALL`], and reads
/// until the burst ends or the channel closes.
async fn burst_through_a_stall(rig: &mut Rig, count: usize) -> Outcome {
    rig.open.send(false).unwrap();
    rig.send("burst", &format!("burst:{count}")).await;
    tokio::time::sleep(STALL).await;
    rig.open.send(true).unwrap();
    let mut outcome = Outcome { seqs: Vec::new(), ended: false, closed: false };
    loop {
        match rig.line(Duration::from_secs(30)).await {
            None => {
                outcome.closed = true;
                return outcome;
            }
            Some(line) if line["event"] == "burst-end" => {
                outcome.ended = true;
                return outcome;
            }
            Some(line) if line["event"] == "burst" => {
                outcome.seqs.push(usize::try_from(line["seq"].as_u64().unwrap()).unwrap());
            }
            Some(_) => {}
        }
    }
}

fn baseline() -> bool {
    std::env::var_os("CMUX_LANE_BUFFER_BASELINE").is_some()
}

/// 1.8 MB of daemon lines while the link takes nothing for 3.5 s: under the lane's budget, so
/// the daemon is never made to wait 2 s, the channel stays open, and every line arrives once,
/// in order. Then a keystroke still goes through on the same channel.
#[tokio::test]
async fn a_burst_under_the_budget_survives_a_stalled_link() {
    let count = 1800;
    let mut rig = rig().await;
    let outcome = burst_through_a_stall(&mut rig, count).await;
    let dropped = rig.daemon.dropped.load(Ordering::SeqCst);
    let in_order = outcome.seqs.iter().copied().eq(0..outcome.seqs.len());
    println!(
        "SLOW_LINK_LANE under_budget lines_asked={count} lines_got={} in_order={in_order} burst_ended={} \
         channel_closed={} daemon_dropped_client={dropped}",
        outcome.seqs.len(),
        outcome.ended,
        outcome.closed,
    );
    let mut echo_ms = None;
    if !outcome.closed {
        let asked = Instant::now();
        rig.send("key", "x").await;
        while let Some(line) = rig.line(Duration::from_secs(10)).await {
            if line["id"] == "key" {
                echo_ms = Some(asked.elapsed().as_secs_f64() * 1000.0);
                break;
            }
        }
        println!("SLOW_LINK_LANE under_budget keystroke_after_ms={echo_ms:?}");
    }
    rig.end().await;
    if baseline() {
        return;
    }
    assert!(!dropped, "the daemon waited 2 s on a write and dropped the phone's connection");
    assert!(!outcome.closed, "the daemon channel closed under a link that was only slow");
    assert!(outcome.ended, "the burst never ended");
    assert!(
        in_order,
        "lines out of order or repeated: {:?}",
        outcome.seqs.iter().take(20).collect::<Vec<_>>()
    );
    assert_eq!(outcome.seqs.len(), count, "lines lost");
    assert!(echo_ms.is_some_and(|ms| ms < 2000.0), "a keystroke after the burst waited: {echo_ms:?}");
}

/// 8 MB of daemon lines while the link takes nothing for 3.5 s: past the budget the lane
/// stops reading as it always did, so the daemon drops the connection (today's behaviour) and
/// the host has taken a bounded amount, not the whole burst. What the phone did get is the
/// burst's first lines, in order, with none repeated; then the channel closes.
#[tokio::test]
async fn a_burst_past_the_budget_is_bounded_and_ends_as_before() {
    let count = 8000;
    let mut rig = rig().await;
    let outcome = burst_through_a_stall(&mut rig, count).await;
    let dropped = rig.daemon.dropped.load(Ordering::SeqCst);
    let written = rig.daemon.written.load(Ordering::SeqCst);
    let in_order = outcome.seqs.iter().copied().eq(0..outcome.seqs.len());
    println!(
        "SLOW_LINK_LANE past_budget lines_asked={count} lines_got={} in_order={in_order} burst_ended={} \
         channel_closed={} daemon_dropped_client={dropped} daemon_wrote_bytes={written}",
        outcome.seqs.len(),
        outcome.ended,
        outcome.closed,
    );
    rig.end().await;
    if baseline() {
        return;
    }
    assert!(dropped, "a link that took nothing for 3.5 s did not make the daemon drop an 8 MB burst");
    assert!(outcome.closed && !outcome.ended, "the channel stayed open after the daemon closed");
    assert!(in_order, "lines out of order or repeated before the close");
    // The lane's 2 MiB, the 256-line queue behind it, the socket's and the link's own buffers.
    assert!(written < 5 * 1024 * 1024, "the host took {written} bytes of a burst it could not pass on");
    // Every line the daemon wrote before it gave up reaches the phone: none is left behind.
    assert_eq!(outcome.seqs.len() * LINE_BYTES, written, "lines the daemon wrote were lost at the close");
}
