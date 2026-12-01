//! Log bytes and lines a minute under a replay of one laggy laptop's daemon log, with the
//! repeat limiter (`log_repeats.rs`) off and on, through the daemon's own subscriber and sink.
//!
//! The mix is the last 20,000 lines of that `daemon.log` (2026-11-30): a Connect ticket
//! renewal warning 2,773; silence budget lines 2,056 + 545 + 406; a flapping peer's link lines
//! (open 1,117, connected 889, ready 869, disconnected 401, restarting 256); a reader's byte bound
//! 506; an agent launch with no credential 649; a long-held lock 241; the other 9,292 spread
//! over 60 call sites. The peer lines name one of three peers.
//!
//! Time is compressed: `LOG_VOLUME_SPEED` simulated seconds pass each real second, and the
//! limiter's window shrinks by the same factor, so each call site sees the same lines a window
//! as in real time. Lines and bytes are reported per simulated minute.
//!
//! ```text
//! cargo bench -p acpmux --bench log_volume
//! LOG_VOLUME_LINES_PER_MIN=2000 LOG_VOLUME_MINUTES=30 cargo bench -p acpmux --bench log_volume
//! ```

use std::sync::Arc;
use std::time::{Duration, Instant};

use acpmux::log_repeats::{Policy, RepeatLayer, Repeats};
use acpmux::log_sink::Sink;
use tracing_subscriber::layer::SubscriberExt as _;

fn env(name: &str, default: u64) -> u64 {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

/// The mix's weights, out of 20,000.
const MIX: &[(u32, u32)] = &[
    (0, 2773),
    (1, 2056),
    (2, 545),
    (3, 406),
    (4, 1117),
    (5, 889),
    (6, 869),
    (7, 401),
    (8, 256),
    (9, 506),
    (10, 649),
    (11, 241),
    (12, 9292),
];

const PEERS: [&str; 3] = ["fs-agent-lane-a", "fs-agent-lane-b", "fs-agent-lane-c"];

macro_rules! others {
    ($n:expr, $($i:literal)*) => {
        match $n % 60 { $( $i => tracing::info!(request = $n, "other call site {} did its work in {} ms", $i, $n % 97), )* _ => {} }
    };
}

fn emit(kind: u32, n: u64) {
    let peer = PEERS[(n % 3) as usize];
    match kind {
        0 => tracing::warn!(
            "hub carrier: Connect ticket renewal failed: the hub answered 503 mesh.authority_unavailable: the mesh authority did not answer"
        ),
        1 => {
            tracing::info!(peer = %peer, "silence budget {}s (was {}s; a link dropped for silence opened again: the peer is slow, not gone)", 12, 6)
        }
        2 => {
            tracing::info!(peer = %peer, "silence budget {}s (was {}s; the redial failed first and no other link heard a frame: the network was gone, not the peer slow)", 6, 12)
        }
        3 => tracing::info!(peer = %peer, "silence budget back to {}s after {}s stable", 6, 300),
        4 => {
            tracing::info!(peer = %peer, "link open to {}; handshaking", "wss://hub.example/peer/fs-agent-lane")
        }
        5 => tracing::info!(peer = %peer, "connected to {} in {} ms", "fs-agent-lane", n % 400),
        6 => tracing::info!(peer = %peer, "peer ready"),
        7 => {
            tracing::info!(peer = %peer, "peer disconnected: peer stopped answering ({}s without a frame)", 12)
        }
        8 => tracing::info!(peer = %peer, "peer restarting in {} ms", n % 2000),
        9 => tracing::warn!(
            conn = n,
            "a connection's reader fell past its byte bound ({} bytes queued); it is dropped",
            1 << 20
        ),
        10 => tracing::warn!(
            agent = n % 40,
            "agent launches with no delivered credential: the agent's login asks again"
        ),
        11 => tracing::warn!(
            lock = "remote_sessions",
            held_ms = n % 300,
            "a std mutex was held long on a runtime worker"
        ),
        _ => {
            others!(n, 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59)
        }
    }
}

/// The kinds of one simulated minute's `lines`, spread the way the mix weighs them.
fn schedule(lines: u64) -> Vec<u32> {
    let total: u32 = MIX.iter().map(|(_, w)| w).sum();
    let mut out = Vec::with_capacity(lines as usize);
    let mut acc = vec![0_f64; MIX.len()];
    for _ in 0..lines {
        for (i, (_, w)) in MIX.iter().enumerate() {
            acc[i] += f64::from(*w) / f64::from(total);
        }
        let (pick, _) =
            acc.iter().enumerate().max_by(|a, b| a.1.total_cmp(b.1)).expect("mix is not empty");
        acc[pick] -= 1.0;
        out.push(MIX[pick].0);
    }
    out
}

struct Result {
    lines: u64,
    bytes: u64,
    log_ns: u128,
}

fn run(limit: bool, speed: u64, minutes: u64, per_min: u64) -> Result {
    let dir =
        std::env::temp_dir().join(format!("acpmux-log-volume-{}-{limit}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("temp dir");
    let path = dir.join("daemon.log");
    let file = std::fs::File::create(&path).expect("log file");
    let sink = Sink::start(file).expect("sink");
    let base =
        tracing_subscriber::fmt().with_target(false).with_ansi(false).with_writer(sink.clone());
    let dispatch = if limit {
        let summaries = sink.clone();
        let policy =
            Policy { window: Policy::default().window / speed as u32, ..Policy::default() };
        let repeats = Repeats::new(policy, Arc::new(move |line| summaries.write_line(line)));
        let d = tracing::Dispatch::new(base.finish().with(RepeatLayer(repeats.clone())));
        (d, Some(repeats))
    } else {
        (tracing::Dispatch::new(base.finish()), None)
    };
    let minute = Duration::from_secs(60) / speed as u32;
    let plan = schedule(per_min);
    let mut log_ns = 0_u128;
    let mut n = 0_u64;
    tracing::dispatcher::with_default(&dispatch.0, || {
        let start = Instant::now();
        for m in 0..minutes {
            for (i, kind) in plan.iter().enumerate() {
                let due = start + minute * m as u32 + minute.mul_f64(i as f64 / plan.len() as f64);
                if let Some(wait) = due.checked_duration_since(Instant::now()) {
                    std::thread::sleep(wait);
                }
                let t = Instant::now();
                emit(*kind, n);
                log_ns += t.elapsed().as_nanos();
                n += 1;
            }
        }
    });
    if let Some(repeats) = &dispatch.1 {
        repeats.say_all();
    }
    drop(dispatch);
    drop(sink);
    // The writer thread ends once every sink handle is gone; wait until the file stops growing.
    let mut last = u64::MAX;
    loop {
        std::thread::sleep(Duration::from_millis(300));
        let now = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
        if now == last {
            break;
        }
        last = now;
    }
    let text = std::fs::read(&path).expect("read log");
    let lines = text.iter().filter(|b| **b == b'\n').count() as u64;
    let _ = std::fs::remove_file(&path);
    let _ = std::fs::remove_dir(&dir);
    Result { lines, bytes: text.len() as u64, log_ns }
}

fn main() {
    let speed = env("LOG_VOLUME_SPEED", 60).max(1);
    let minutes = env("LOG_VOLUME_MINUTES", 30).max(1);
    let per_min = env("LOG_VOLUME_LINES_PER_MIN", 400).max(1);
    println!("replay: {minutes} simulated min at {per_min} lines/min offered, {speed}x speed");
    let offered = per_min * minutes;
    for (name, limit) in [("off (before)", false), ("on (after)", true)] {
        let r = run(limit, speed, minutes, per_min);
        println!(
            "limiter {name:12}: {:>8.1} lines/min {:>10.0} bytes/min ({} of {offered} lines, {} bytes); {:.0} ns per logged call",
            r.lines as f64 / minutes as f64,
            r.bytes as f64 / minutes as f64,
            r.lines,
            r.bytes,
            r.log_ns as f64 / offered as f64,
        );
    }
}
