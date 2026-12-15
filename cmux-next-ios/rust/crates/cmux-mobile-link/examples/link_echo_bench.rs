//! Keystroke-to-echo latency on each path of a real WireGuard link, and how
//! long a link on a TURN relay takes to come back to the LAN, in one process
//! (fake signaling, a loopback TURN server, both tunnels' underlays as they
//! ship).
//!
//! The paths are shaped on receive (`DialOptions::impair_inbound`), as in
//! `link_stream_bench`: each direct datagram is delayed half the LAN round
//! trip, each relayed one (through a TURN server) half the relay round trip.
//! The Mac side echoes every byte the phone types on one channel, as a shell
//! echoes a keystroke; the phone types one byte at a time, at `--gap-ms`
//! intervals, and times each echo.
//!
//! ```text
//! cargo run --release -p cmux-mobile-link --example link_echo_bench -- \
//!     --row lan --lan-rtt 6 --relay-rtt 60 --keys 300
//! cargo run --release -p cmux-mobile-link --example link_echo_bench -- \
//!     --row recover --lan-rtt 6 --relay-rtt 60 --cut-for 5 --seconds 60
//! ```
//!
//! Rows: `lan` (no TURN server: the direct path), `turn` (relay only, TURN
//! over UDP), `turn-tls` (UDP blocked: TURN over TLS), `recover` (direct
//! and TURN; the direct path is cut both ways once the link is up, so the
//! link falls back to the relay, and stays cut `--cut-for` seconds more;
//! the row reports how long after the LAN came back the link was on it
//! again), and `blips` (direct and TURN, typing every 100 ms; the LAN drops
//! out for 0.3 to 2 s twelve times, 5 s apart, as Wi-Fi power save and
//! roaming do; the row counts the link's moves off the LAN and the time it
//! spent off it, then cuts the LAN for 8 s to check a real cut still moves
//! to the relay), and `holds` (the same, but each blip holds the LAN's
//! datagrams that long and then delivers them, as iPhone Wi-Fi power save
//! does, instead of losing them), and `wifi` (the I29 Wi-Fi trace on the
//! real link for `--seconds`, seeded by `--seed`: power-save holds of 0.15
//! to 1.5 s about every 15 s and of 1.5 to 4 s about every 2 min, lossy
//! bursts of 5 to 20 s losing 60% of the LAN's datagrams about every
//! minute, and outages of 2 to 8 s about every 10 min; the row counts the
//! moves off the LAN and the time off it, as `blips` does). The three rows
//! also time every key typed through the trace (`echo_ms`,
//! `echoes_over_300ms`, `keys_unanswered`), and `--relay 0` runs them on a
//! pairing with no relayed route, where a blip can only be waited out.
//! Prints one JSON
//! line.

use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use bytes::Bytes;
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling, TestTurn, is_test_relay};
use cmux_mobile_link::{ChannelEvent, DialOptions, LinkConfig, LinkPath, SignalingClient, TransportKind};
use tokio::time::Instant;

static LAN_ONE_WAY_US: AtomicU64 = AtomicU64::new(3000);
static RELAY_ONE_WAY_US: AtomicU64 = AtomicU64::new(30_000);
static LAN_CUT: AtomicBool = AtomicBool::new(false);
/// Extra delay on every direct datagram while set: a Wi-Fi power-save hold,
/// whose packets arrive late (in order), not lost.
static LAN_HOLD_US: AtomicU64 = AtomicU64::new(0);
/// Each direct datagram is lost with this chance, in thousandths (a lossy burst).
static LAN_LOSS_PERMILLE: AtomicU64 = AtomicU64::new(0);
static RNG: AtomicU64 = AtomicU64::new(0x9e37_79b9_7f4a_7c15);

/// xorshift64, shared by the impairment and the `wifi` row's schedule.
fn next_random() -> u64 {
    let mut x = RNG.load(Ordering::Relaxed);
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    RNG.store(x, Ordering::Relaxed);
    x
}

/// Relayed: through this side's TURN allocation, or plain UDP from a TURN
/// relayed port (the peer's allocation).
fn impair(via_turn: bool, from: &SocketAddr) -> Option<Duration> {
    if via_turn || is_test_relay(from) {
        return Some(Duration::from_micros(RELAY_ONE_WAY_US.load(Ordering::Relaxed)));
    }
    if LAN_CUT.load(Ordering::Relaxed) {
        return None;
    }
    let loss = LAN_LOSS_PERMILLE.load(Ordering::Relaxed);
    if loss > 0 && next_random() % 1000 < loss {
        return None;
    }
    Some(Duration::from_micros(LAN_ONE_WAY_US.load(Ordering::Relaxed) + LAN_HOLD_US.load(Ordering::Relaxed)))
}

struct Args {
    row: String,
    lan_rtt_ms: u64,
    relay_rtt_ms: u64,
    keys: u32,
    gap_ms: u64,
    cut_for: u64,
    seconds: u64,
    seed: u64,
    /// `--relay 0`: the `blips`, `holds` and `wifi` rows with no relayed
    /// route, a pairing that has the LAN only.
    relay: bool,
}

fn args() -> Args {
    let mut parsed = Args {
        row: "lan".into(),
        lan_rtt_ms: 6,
        relay_rtt_ms: 60,
        keys: 300,
        gap_ms: 120,
        cut_for: 5,
        seconds: 60,
        seed: 1,
        relay: true,
    };
    let mut iter = std::env::args().skip(1);
    while let Some(flag) = iter.next() {
        let value = iter.next().unwrap_or_default();
        let number = || value.parse::<u64>().unwrap_or(0);
        match flag.as_str() {
            "--row" => parsed.row = value.clone(),
            "--lan-rtt" => parsed.lan_rtt_ms = number(),
            "--relay-rtt" => parsed.relay_rtt_ms = number(),
            "--keys" => parsed.keys = u32::try_from(number()).unwrap_or(u32::MAX),
            "--gap-ms" => parsed.gap_ms = number(),
            "--cut-for" => parsed.cut_for = number(),
            "--seconds" => parsed.seconds = number(),
            "--seed" => parsed.seed = number(),
            "--relay" => parsed.relay = number() != 0,
            other => eprintln!("ignoring unknown flag {other}"),
        }
    }
    parsed
}

fn percentiles(values: &mut [u64]) -> String {
    if values.is_empty() {
        return "null".into();
    }
    values.sort_unstable();
    let at = |p: f64| values[((values.len() as f64 - 1.0) * p).round() as usize] as f64 / 1000.0;
    format!(
        "{{\"n\":{},\"p50\":{:.2},\"p95\":{:.2},\"p99\":{:.2},\"max\":{:.2}}}",
        values.len(),
        at(0.5),
        at(0.95),
        at(0.99),
        at(1.0)
    )
}

fn is_direct(path: LinkPath) -> bool {
    matches!(path, LinkPath::Direct)
}

/// What a typing loop measured.
#[derive(Default)]
struct Typed {
    /// When each key not yet echoed was typed, oldest first.
    sent: std::collections::VecDeque<Instant>,
    /// Each echoed key's wait, in microseconds.
    echo_us: Vec<u64>,
}

type TypedLog = std::sync::Arc<std::sync::Mutex<Typed>>;

/// Type one byte every `gap` and time each echo (the Mac echoes every byte
/// in order). Returns the typing task, the reading task and the log.
fn type_and_time(
    sender: cmux_mobile_link::link::ChannelSender,
    mut receiver: cmux_mobile_link::link::ChannelReceiver,
    gap: Duration,
) -> (tokio::task::JoinHandle<()>, tokio::task::JoinHandle<()>, TypedLog) {
    let log = TypedLog::default();
    let typing = {
        let log = log.clone();
        tokio::spawn(async move {
            loop {
                log.lock().unwrap_or_else(std::sync::PoisonError::into_inner).sent.push_back(Instant::now());
                if sender.send(Bytes::from_static(b"k")).await.is_err() {
                    break;
                }
                tokio::time::sleep(gap).await;
            }
        })
    };
    let drain = {
        let log = log.clone();
        tokio::spawn(async move {
            while let Some(event) = receiver.recv().await {
                let ChannelEvent::Data(bytes) = event else { continue };
                let mut log = log.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                for _ in 0..bytes.len() {
                    if let Some(sent) = log.sent.pop_front() {
                        let waited = u64::try_from(sent.elapsed().as_micros()).unwrap_or(u64::MAX);
                        log.echo_us.push(waited);
                    }
                }
            }
        })
    };
    (typing, drain, log)
}

/// `"echo_ms":{..},"echoes_over_300ms":N,"keys_unanswered":N` of a typing log.
fn typed_report(log: &TypedLog) -> String {
    let mut log = log.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let slow = log.echo_us.iter().filter(|waited| **waited > 300_000).count();
    let unanswered = log.sent.len();
    format!(
        "\"echo_ms\":{},\"echoes_over_300ms\":{},\"keys_unanswered\":{}",
        percentiles(&mut log.echo_us),
        slow,
        unanswered
    )
}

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
    let turn = TestTurn::start().await;
    let mut phone_options = DialOptions {
        include_loopback: true,
        timeout: Duration::from_secs(20),
        turn_tls_roots: Some(turn.roots.clone()),
        impair_inbound: Some(impair),
        ..DialOptions::default()
    };
    match args.row.as_str() {
        "lan" => {}
        "turn" => {
            phone_options.ice_servers = vec![turn.udp_only()];
            phone_options.relay_only = true;
        }
        "turn-tls" => {
            phone_options.ice_servers = vec![turn.ice.clone()];
            phone_options.block_udp = true;
        }
        "blips" | "holds" | "wifi" if !args.relay => {}
        "recover" | "blips" | "holds" | "wifi" => phone_options.ice_servers = vec![turn.udp_only()],
        other => {
            eprintln!("unknown row {other}");
            std::process::exit(2);
        }
    }
    // The Mac offers the same servers, never relay-only: the phone's network decides.
    let mac_options = DialOptions {
        relay_only: false,
        block_udp: false,
        ice_servers: if args.row == "lan" || !args.relay { Vec::new() } else { vec![turn.ice.clone()] },
        ..phone_options.clone()
    };
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let mac_id = uuid::Uuid::new_v4().to_string();
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.expect("mac");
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
        while let Some(mut incoming) = connected.link.accept().await {
            tokio::spawn(async move {
                while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
                    let _ = incoming.channel.send(bytes).await;
                }
            });
        }
    });
    let phone_id = uuid::Uuid::new_v4().to_string();
    let phone =
        SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.expect("phone");
    let dialed = Instant::now();
    let connected =
        dial::connect(&phone, &mac_id, TransportKind::WireGuard, &phone_options, LinkConfig::default())
            .await
            .expect("dial");
    let dial_ms = dialed.elapsed().as_secs_f64() * 1000.0;
    let channel = connected.link.open("echo", serde_json::json!({})).await.expect("open");
    let (sender, mut receiver) = channel.split();

    if args.row == "wifi" {
        RNG.store(0x9e37_79b9_7f4a_7c15 ^ args.seed.wrapping_mul(0x2545_f491_4f6c_dd1d), Ordering::Relaxed);
        let mut path = connected.path.clone();
        let _ = tokio::time::timeout(Duration::from_secs(10), path.wait_for(|p| is_direct(*p))).await;
        let start_path = *path.borrow();
        let (typing, drain, typed) = type_and_time(sender, receiver, Duration::from_millis(100));
        // The schedule: (start ms, end ms, kind) with kind 0 hold, 1 lossy, 2 outage.
        let total_ms = args.seconds * 1000;
        let mut events: Vec<(u64, u64, u8)> = Vec::new();
        for (kind, mean_gap_ms, lo, hi) in [
            (0u8, 15_000u64, 150u64, 1_500u64),
            (0, 120_000, 1_500, 4_000),
            (1, 60_000, 5_000, 20_000),
            (2, 600_000, 2_000, 8_000),
        ] {
            let mut t = 0u64;
            loop {
                // Exponential gap: -mean * ln(u).
                let u = (next_random() % 1_000_000 + 1) as f64 / 1_000_001.0;
                t += (-(mean_gap_ms as f64) * u.ln()) as u64;
                if t >= total_ms {
                    break;
                }
                let length = lo + next_random() % (hi - lo + 1);
                events.push((t, (t + length).min(total_ms), kind));
            }
        }
        events.sort_unstable();
        let changes = std::sync::Arc::new(std::sync::Mutex::new(Vec::<(Duration, LinkPath)>::new()));
        let began = Instant::now();
        let watcher = {
            let (changes, mut watch) = (changes.clone(), connected.path.clone());
            tokio::spawn(async move {
                while watch.changed().await.is_ok() {
                    let now = *watch.borrow();
                    changes
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .push((began.elapsed(), now));
                }
            })
        };
        // Apply the impairment in effect each 50 ms (overlapping events: the worst wins).
        let mut tick = tokio::time::interval(Duration::from_millis(50));
        loop {
            tick.tick().await;
            let now_ms = u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX);
            if now_ms >= total_ms {
                break;
            }
            let active = events.iter().filter(|(from, to, _)| *from <= now_ms && now_ms < *to);
            let (mut hold_ms, mut lossy, mut outage) = (0u64, false, false);
            for (from, to, kind) in active {
                match kind {
                    0 => hold_ms = hold_ms.max(to - from),
                    1 => lossy = true,
                    _ => outage = true,
                }
            }
            LAN_CUT.store(outage, Ordering::Relaxed);
            LAN_LOSS_PERMILLE.store(if lossy { 600 } else { 0 }, Ordering::Relaxed);
            // A hold delays each datagram until the hold ends: model it as the hold's length.
            LAN_HOLD_US.store(hold_ms * 1000, Ordering::Relaxed);
        }
        LAN_CUT.store(false, Ordering::Relaxed);
        LAN_LOSS_PERMILLE.store(0, Ordering::Relaxed);
        LAN_HOLD_US.store(0, Ordering::Relaxed);
        let window = began.elapsed();
        typing.abort();
        drain.abort();
        watcher.abort();
        let changes = changes.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone();
        let (mut flips, mut off, mut longest) = (0u32, Duration::ZERO, Duration::ZERO);
        let mut relay = Duration::ZERO;
        let mut off_since: Option<(Duration, LinkPath)> = None;
        let mut last: Option<(Duration, LinkPath)> = None;
        for (at, now) in &changes {
            if let Some((since, was)) = last
                && matches!(was, LinkPath::Turn | LinkPath::TurnTls | LinkPath::HttpsRelay)
            {
                relay += *at - since;
            }
            last = Some((*at, *now));
            match (off_since, is_direct(*now)) {
                (None, false) => {
                    flips += 1;
                    off_since = Some((*at, *now));
                }
                (Some((since, _)), true) => {
                    off += *at - since;
                    longest = longest.max(*at - since);
                    off_since = None;
                }
                _ => {}
            }
        }
        if let Some((since, was)) = last
            && matches!(was, LinkPath::Turn | LinkPath::TurnTls | LinkPath::HttpsRelay)
        {
            relay += window.saturating_sub(since);
        }
        if let Some((since, _)) = off_since {
            off += window.saturating_sub(since);
            longest = longest.max(window.saturating_sub(since));
        }
        let kinds = |k: u8| events.iter().filter(|e| e.2 == k).count();
        println!(
            "{{\"row\":\"wifi\",\"seed\":{},\"lan_rtt_ms\":{},\"relay_rtt_ms\":{},\"start_path\":\"{:?}\",\
             \"window_s\":{:.1},\"holds\":{},\"lossy\":{},\"outages\":{},\"flips\":{},\"flips_per_hour\":{:.1},\
             \"off_lan_pct\":{:.2},\"on_relay_pct\":{:.2},\"longest_off_ms\":{},{}}}",
            args.seed,
            args.lan_rtt_ms,
            args.relay_rtt_ms,
            start_path,
            window.as_secs_f64(),
            kinds(0),
            kinds(1),
            kinds(2),
            flips,
            f64::from(flips) * 3600.0 / window.as_secs_f64(),
            off.as_secs_f64() * 100.0 / window.as_secs_f64(),
            relay.as_secs_f64() * 100.0 / window.as_secs_f64(),
            longest.as_millis(),
            typed_report(&typed),
        );
        std::process::exit(0);
    }

    if args.row == "blips" || args.row == "holds" {
        let holds = args.row == "holds";
        let mut path = connected.path.clone();
        let _ = tokio::time::timeout(Duration::from_secs(10), path.wait_for(|p| is_direct(*p))).await;
        let start_path = *path.borrow();
        let (typing, drain, typed) = type_and_time(sender, receiver, Duration::from_millis(100));
        // Every path change, timed from the start.
        let changes = std::sync::Arc::new(std::sync::Mutex::new(Vec::<(Duration, LinkPath)>::new()));
        let began = Instant::now();
        let watcher = {
            let (changes, mut watch) = (changes.clone(), connected.path.clone());
            tokio::spawn(async move {
                while watch.changed().await.is_ok() {
                    let now = *watch.borrow();
                    changes
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .push((began.elapsed(), now));
                }
            })
        };
        for blip_ms in [300u64, 600, 900, 1200, 1500, 2000, 300, 600, 900, 1200, 1500, 2000] {
            tokio::time::sleep(Duration::from_secs(5)).await;
            if holds {
                LAN_HOLD_US.store(blip_ms * 1000, Ordering::Relaxed);
            } else {
                LAN_CUT.store(true, Ordering::Relaxed);
            }
            tokio::time::sleep(Duration::from_millis(blip_ms)).await;
            LAN_CUT.store(false, Ordering::Relaxed);
            LAN_HOLD_US.store(0, Ordering::Relaxed);
        }
        tokio::time::sleep(Duration::from_secs(5)).await;
        let blips_end = began.elapsed();
        // Typing through the blips only: the real cut below is not in it.
        let blips_report = typed_report(&typed);
        // A real cut: the link must still leave the LAN, and come back.
        LAN_CUT.store(true, Ordering::Relaxed);
        let cut_at = Instant::now();
        let left =
            tokio::time::timeout(Duration::from_secs(8), path.wait_for(|p| !is_direct(*p))).await.is_ok();
        let left_ms = left.then(|| cut_at.elapsed().as_secs_f64() * 1000.0);
        let remaining = Duration::from_secs(8).saturating_sub(cut_at.elapsed());
        tokio::time::sleep(remaining).await;
        LAN_CUT.store(false, Ordering::Relaxed);
        let restored = Instant::now();
        let back =
            tokio::time::timeout(Duration::from_secs(90), path.wait_for(|p| is_direct(*p))).await.is_ok();
        let back_ms = back.then(|| restored.elapsed().as_secs_f64() * 1000.0);
        typing.abort();
        drain.abort();
        watcher.abort();
        // Flips and time off the LAN during the blips only.
        let changes = changes.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone();
        let (mut flips, mut off, mut longest) = (0u32, Duration::ZERO, Duration::ZERO);
        let mut off_since: Option<Duration> = None;
        for (at, now) in changes.iter().filter(|(at, _)| *at <= blips_end) {
            match (off_since, is_direct(*now)) {
                (None, false) => {
                    flips += 1;
                    off_since = Some(*at);
                }
                (Some(since), true) => {
                    off += *at - since;
                    longest = longest.max(*at - since);
                    off_since = None;
                }
                _ => {}
            }
        }
        if let Some(since) = off_since {
            off += blips_end - since;
            longest = longest.max(blips_end - since);
        }
        let fmt = |ms: Option<f64>| ms.map_or_else(|| "null".to_owned(), |ms| format!("{ms:.0}"));
        println!(
            "{{\"row\":\"{}\",\"lan_rtt_ms\":{},\"relay_rtt_ms\":{},\"start_path\":\"{:?}\",\"blips\":12,\
             \"window_s\":{:.1},\"flips\":{},\"off_lan_ms\":{},\"off_lan_pct\":{:.2},\"longest_off_ms\":{},\
             \"real_cut_left_ms\":{},\"real_cut_back_ms\":{},{}}}",
            args.row,
            args.lan_rtt_ms,
            args.relay_rtt_ms,
            start_path,
            blips_end.as_secs_f64(),
            flips,
            off.as_millis(),
            off.as_secs_f64() * 100.0 / blips_end.as_secs_f64(),
            longest.as_millis(),
            fmt(left_ms),
            fmt(back_ms),
            blips_report,
        );
        std::process::exit(0);
    }

    if args.row == "recover" {
        // Up on the LAN first, then the LAN goes silent long enough for the
        // link to leave it; then it comes back and the clock starts.
        let mut path = connected.path.clone();
        let _ = tokio::time::timeout(Duration::from_secs(10), path.wait_for(|p| is_direct(*p))).await;
        let start_path = *path.borrow();
        LAN_CUT.store(true, Ordering::Relaxed);
        // Typing keeps traffic on the link, as a person in a shell would.
        let typing = tokio::spawn(async move {
            loop {
                if sender.send(Bytes::from_static(b"k")).await.is_err() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
        });
        let drain = tokio::spawn(async move { while receiver.recv().await.is_some() {} });
        let left = tokio::time::timeout(
            Duration::from_secs(args.cut_for.max(1) + 30),
            path.wait_for(|p| !is_direct(*p)),
        )
        .await
        .is_ok();
        tokio::time::sleep(Duration::from_secs(args.cut_for)).await;
        let relay_path = *path.borrow();
        LAN_CUT.store(false, Ordering::Relaxed);
        let restored = Instant::now();
        let back = tokio::time::timeout(Duration::from_secs(args.seconds), path.wait_for(|p| is_direct(*p)))
            .await
            .is_ok();
        let back_ms = back.then(|| restored.elapsed().as_secs_f64() * 1000.0);
        typing.abort();
        drain.abort();
        println!(
            "{{\"row\":\"recover\",\"lan_rtt_ms\":{},\"relay_rtt_ms\":{},\"cut_for_s\":{},\"start_path\":\"{:?}\",\
             \"left_lan\":{},\"path_while_cut\":\"{:?}\",\"back_on_lan_ms\":{},\"gave_up_after_s\":{}}}",
            args.lan_rtt_ms,
            args.relay_rtt_ms,
            args.cut_for,
            start_path,
            left,
            relay_path,
            back_ms.map_or_else(|| "null".to_owned(), |ms| format!("{ms:.0}")),
            args.seconds,
        );
        std::process::exit(0);
    }

    // Settle: the first echoes ride the dial's warm-up.
    for _ in 0..5 {
        sender.send(Bytes::from_static(b"w")).await.expect("send");
        let _ = tokio::time::timeout(Duration::from_secs(5), receiver.recv()).await;
    }
    let mut echo_us = Vec::with_capacity(args.keys as usize);
    let mut lost = 0u32;
    for _ in 0..args.keys {
        let sent = Instant::now();
        if sender.send(Bytes::from_static(b"a")).await.is_err() {
            break;
        }
        match tokio::time::timeout(Duration::from_secs(5), receiver.recv()).await {
            Ok(Some(ChannelEvent::Data(_))) => {
                echo_us.push(u64::try_from(sent.elapsed().as_micros()).unwrap_or(u64::MAX));
            }
            _ => lost += 1,
        }
        tokio::time::sleep(Duration::from_millis(args.gap_ms)).await;
    }
    let path = *connected.path.borrow();
    println!(
        "{{\"row\":\"{}\",\"lan_rtt_ms\":{},\"relay_rtt_ms\":{},\"gap_ms\":{},\"dial_ms\":{:.0},\
         \"echo_ms\":{},\"lost\":{},\"path\":\"{:?}\"}}",
        args.row,
        args.lan_rtt_ms,
        args.relay_rtt_ms,
        args.gap_ms,
        dial_ms,
        percentiles(&mut echo_us),
        lost,
        path,
    );
    std::process::exit(0);
}
