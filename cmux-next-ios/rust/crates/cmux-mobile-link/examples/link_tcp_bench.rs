//! The link over plain TCP, the shape of a Tailscale-only link (`dial/tailnet.rs`): the main
//! stream and the input lane are two TCP connections with Nagle off, and nothing of cmux's own
//! tunnel is under them. Both connections cross one bottleneck (a proxy on loopback that
//! forwards at `--mbit` in each direction, after half of `--rtt` each way), as two flows through
//! one Tailscale route do.
//!
//! It answers what the app's liveness probe sees while the phone uploads. `--beside` picks the one
//! thing that runs beside the upload, since any frame from the Mac answers a probe:
//! `probe` (the default: the app's probe every `--probe-every` ms with its 2 s timeout, and the Mac
//! otherwise silent, as during a real upload), `ping` (a ping on the main stream alone, what the
//! probe waited for before it also asked on the input lane) or `keys` (a key echo on the input
//! lane every 200 ms).
//!
//! ```text
//! cargo run --release -p cmux-mobile-link --example link_tcp_bench -- --mbit 5 --rtt 40 --mb 16
//! ```
//!
//! One JSON line: delivered rate, the probes (answered, by the pong or by other traffic; failed;
//! time to an answer), the main stream's ping and the key echo. A probe that fails here is a redial
//! in the app. The queue in front of the bottleneck is the kernel's own socket buffers, so the
//! absolute numbers belong to this machine; the comparison between two builds on it is the result.

use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use bytes::Bytes;
use cmux_mobile_link::{ChannelEvent, Lane, LaneState, Link, LinkConfig, LinkError, Role};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;
use tokio::time::Instant;

struct Args {
    mbit: f64,
    rtt_ms: u64,
    megabytes: u64,
    probe_every_ms: u64,
    limit_s: u64,
    lane: bool,
    beside: String,
}

fn args() -> Args {
    let mut parsed = Args {
        mbit: 5.0,
        rtt_ms: 40,
        megabytes: 16,
        probe_every_ms: 500,
        limit_s: 120,
        lane: true,
        beside: "probe".into(),
    };
    let raw: Vec<String> = std::env::args().skip(1).collect();
    for pair in raw.chunks(2) {
        let [flag, value] = pair else { panic!("{} needs a value", pair[0]) };
        let number = || value.parse::<u64>().unwrap_or_else(|_| panic!("{flag} takes a number"));
        match flag.as_str() {
            "--mbit" => parsed.mbit = value.parse().unwrap_or_else(|_| panic!("--mbit takes a number")),
            "--rtt" => parsed.rtt_ms = number(),
            "--mb" => parsed.megabytes = number(),
            "--probe-every" => parsed.probe_every_ms = number(),
            "--limit" => parsed.limit_s = number(),
            "--lane" => parsed.lane = number() != 0,
            "--beside" => parsed.beside = value.clone(),
            other => panic!("unknown flag {other}"),
        }
    }
    assert!(
        matches!(parsed.beside.as_str(), "probe" | "ping" | "keys"),
        "--beside takes probe, ping or keys"
    );
    parsed
}

/// One direction of the bottleneck: when the next byte may leave. Both connections share it.
struct Bottleneck {
    next: Mutex<Instant>,
    seconds_per_byte: f64,
}

impl Bottleneck {
    fn new(mbit: f64) -> Arc<Self> {
        Arc::new(Self { next: Mutex::new(Instant::now()), seconds_per_byte: 8.0 / (mbit * 1_000_000.0) })
    }

    /// When `len` bytes that arrive now have crossed.
    fn cross(&self, len: usize) -> Instant {
        let mut next = self.next.lock().unwrap_or_else(PoisonError::into_inner);
        let start = (*next).max(Instant::now());
        *next = start + Duration::from_secs_f64(len as f64 * self.seconds_per_byte);
        *next
    }
}

/// Forward `from` to `to` through `bottleneck`, each chunk `delay` after it crossed. The reader
/// takes the next chunk only once this one has crossed, so what waits for the bottleneck waits in
/// the kernel's socket buffers, as it does in front of a slow route.
async fn pump(
    mut from: tokio::net::tcp::OwnedReadHalf,
    mut to: tokio::net::tcp::OwnedWriteHalf,
    bottleneck: Arc<Bottleneck>,
    delay: Duration,
) {
    let (tx, mut rx) = mpsc::unbounded_channel::<(Instant, Vec<u8>)>();
    let writer = tokio::spawn(async move {
        while let Some((at, bytes)) = rx.recv().await {
            tokio::time::sleep_until(at).await;
            if to.write_all(&bytes).await.is_err() {
                return;
            }
        }
    });
    let mut buffer = vec![0u8; 2 * 1024];
    loop {
        let Ok(read) = from.read(&mut buffer).await else { break };
        if read == 0 {
            break;
        }
        let crossed = bottleneck.cross(read);
        // A timer shorter than its own resolution would hold the route under its rate: this
        // chunk's time is in the bottleneck's clock already, so the next one waits for it.
        if crossed.saturating_duration_since(Instant::now()) >= Duration::from_millis(2) {
            tokio::time::sleep_until(crossed).await;
        }
        if tx.send((crossed + delay, buffer[..read].to_vec())).is_err() {
            break;
        }
    }
    drop(tx);
    let _ = writer.await;
}

/// The route: accepts the phone's connections and forwards each to `mac`.
async fn route(listener: TcpListener, mac: SocketAddr, mbit: f64, rtt: Duration) {
    let up = Bottleneck::new(mbit);
    let down = Bottleneck::new(mbit);
    loop {
        let Ok((phone, _)) = listener.accept().await else { return };
        let Ok(host) = TcpStream::connect(mac).await else { return };
        let _ = phone.set_nodelay(true);
        let _ = host.set_nodelay(true);
        let (phone_read, phone_write) = phone.into_split();
        let (host_read, host_write) = host.into_split();
        tokio::spawn(pump(phone_read, host_write, Arc::clone(&up), rtt / 2));
        tokio::spawn(pump(host_read, phone_write, Arc::clone(&down), rtt / 2));
    }
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let index = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[index.min(sorted.len() - 1)]
}

fn summary(mut values: Vec<f64>) -> String {
    values.sort_by(|a, b| a.total_cmp(b));
    format!(
        r#"{{"n":{},"p50":{:.1},"p95":{:.1},"max":{:.1}}}"#,
        values.len(),
        percentile(&values, 0.5),
        percentile(&values, 0.95),
        values.last().copied().unwrap_or(0.0)
    )
}

#[tokio::main]
async fn main() {
    let args = args();
    let rtt = Duration::from_millis(args.rtt_ms);
    let mac_listener = TcpListener::bind("127.0.0.1:0").await.expect("mac listener");
    let mac_addr = mac_listener.local_addr().expect("mac address");
    let route_listener = TcpListener::bind("127.0.0.1:0").await.expect("route listener");
    let route_addr = route_listener.local_addr().expect("route address");
    tokio::spawn(route(route_listener, mac_addr, args.mbit, rtt));

    let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
    let connect = || async {
        let stream = TcpStream::connect(route_addr).await.expect("connect");
        stream.set_nodelay(true).expect("nodelay");
        stream
    };
    let phone = Link::new(connect().await, Role::Phone, config.clone(), None);
    let (main, _) = mac_listener.accept().await.expect("main stream");
    main.set_nodelay(true).expect("nodelay");
    let mac = Link::new(main, Role::Mac, config, None);
    if args.lane {
        phone.attach_input_lane(connect().await);
        let (lane, _) = mac_listener.accept().await.expect("lane stream");
        lane.set_nodelay(true).expect("nodelay");
        mac.attach_input_lane(lane);
        let started = Instant::now();
        while phone.input_lane() != LaneState::Ready {
            assert!(started.elapsed() < Duration::from_secs(10), "the input lane never came up");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    // The Mac: a sink that counts, and an echo.
    let received = Arc::new(AtomicU64::new(0));
    {
        let received = Arc::clone(&received);
        tokio::spawn(async move {
            while let Some(mut incoming) = mac.accept().await {
                let received = Arc::clone(&received);
                tokio::spawn(async move {
                    let echo = incoming.service == "echo";
                    while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
                        if echo {
                            let _ = incoming.channel.send(bytes).await;
                        } else {
                            received.fetch_add(bytes.len() as u64, Ordering::Relaxed);
                        }
                    }
                });
            }
        });
    }

    let total = args.megabytes * 1024 * 1024;
    let done = Arc::new(AtomicBool::new(false));
    let started = Instant::now();
    let limit = Duration::from_secs(args.limit_s);

    // The upload.
    let upload = {
        let phone = phone.clone();
        tokio::spawn(async move {
            let channel = phone.open("sink", serde_json::json!({})).await.expect("open sink");
            let block = Bytes::from(vec![7u8; 64 * 1024]);
            let mut sent = 0u64;
            while sent < total {
                if channel.send(block.clone()).await.is_err() {
                    break;
                }
                sent += block.len() as u64;
            }
            channel
        })
    };

    // The app's probe, and beside it a ping on the main stream alone.
    let probes = {
        let (phone, done) = (phone.clone(), Arc::clone(&done));
        let every = Duration::from_millis(args.probe_every_ms);
        let on = args.beside == "probe";
        tokio::spawn(async move {
            let (mut by_pong, mut by_traffic, mut failed, mut closed) = (0u32, 0u32, 0u32, 0u32);
            let mut took = Vec::new();
            while on && !done.load(Ordering::Relaxed) {
                let asked = Instant::now();
                match phone.probe(Duration::from_secs(2)).await {
                    Ok(Some(_)) => by_pong += 1,
                    Ok(None) => by_traffic += 1,
                    Err(LinkError::Timeout) => failed += 1,
                    Err(_) => {
                        closed += 1;
                        break;
                    }
                }
                took.push(asked.elapsed().as_secs_f64() * 1000.0);
                tokio::time::sleep(every).await;
            }
            (by_pong, by_traffic, failed, closed, took)
        })
    };
    let main_pings = {
        let (phone, done) = (phone.clone(), Arc::clone(&done));
        let on = args.beside == "ping";
        tokio::spawn(async move {
            let mut took = Vec::new();
            let mut unanswered = 0u32;
            while on && !done.load(Ordering::Relaxed) {
                match tokio::time::timeout(Duration::from_secs(10), phone.ping()).await {
                    Ok(Ok(rtt)) => took.push(rtt.as_secs_f64() * 1000.0),
                    Ok(Err(_)) => break,
                    Err(_) => unanswered += 1,
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
            (took, unanswered)
        })
    };
    // A key every 200 ms on the input lane.
    let keys = {
        let (phone, done) = (phone.clone(), Arc::clone(&done));
        let on = args.beside == "keys";
        tokio::spawn(async move {
            let mut took = Vec::new();
            if !on {
                return took;
            }
            let mut channel =
                phone.open_on("echo", serde_json::json!({}), Lane::Input).await.expect("open echo");
            while !done.load(Ordering::Relaxed) {
                let typed = Instant::now();
                if channel.send(Bytes::from_static(b"k")).await.is_err() {
                    break;
                }
                match tokio::time::timeout(Duration::from_secs(10), channel.recv()).await {
                    Ok(Some(ChannelEvent::Data(_))) => took.push(typed.elapsed().as_secs_f64() * 1000.0),
                    _ => break,
                }
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
            took
        })
    };

    while received.load(Ordering::Relaxed) < total && started.elapsed() < limit && !phone.is_closed() {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let seconds = started.elapsed().as_secs_f64();
    let delivered = received.load(Ordering::Relaxed);
    done.store(true, Ordering::Relaxed);
    let (by_pong, by_traffic, failed, closed, probe_ms) = probes.await.expect("probes");
    let (main_ms, main_unanswered) = main_pings.await.expect("main pings");
    let key_ms = keys.await.expect("keys");
    upload.abort();
    println!(
        r#"{{"row":"tcp","upload":true,"beside":"{}","lane":{},"mbit":{},"rtt_ms":{},"mb":{},"complete":{},"seconds":{:.2},"mbit_delivered":{:.2},"probes":{{"n":{},"pong":{},"traffic":{},"failed":{},"closed":{}}},"probe_ms":{},"main_ping_ms":{},"main_ping_unanswered_10s":{},"key_echo_ms":{}}}"#,
        args.beside,
        args.lane,
        args.mbit,
        args.rtt_ms,
        args.megabytes,
        delivered >= total,
        seconds,
        delivered as f64 * 8.0 / 1_000_000.0 / seconds,
        by_pong + by_traffic + failed,
        by_pong,
        by_traffic,
        failed,
        closed,
        summary(probe_ms),
        summary(main_ms),
        main_unanswered,
        summary(key_ms),
    );
    phone.close("done");
}
