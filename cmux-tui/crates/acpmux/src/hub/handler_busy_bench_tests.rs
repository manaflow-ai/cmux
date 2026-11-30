//! Handler busy time at scale: 100 chats, 10 peers of 100 rows, 100 watchers following every
//! change, and loops asking `_acpmux/watch`, `_acpmux/sessions`, `_acpmux/peers`,
//! `_acpmux/status` and `_acpmux/attach` meanwhile, as a busy fleet host's clients do. A fleet
//! host's `acpmux daemon stats` (2026-11-30) had each of these handlers hold a worker for
//! seconds, busy (time inside polls) close to wall: synchronous work on a tokio worker.
//!
//! Prints one line per method: requests, the busy and wall time inside its handler
//! (`caller_stats.rs`), each per call, and the client's p50/p95, then the runtime's worker busy.
//! `cargo test -p acpmux --release --lib handler_busy_bench -- --ignored --nocapture`

use super::*;

const WATCHERS: usize = 100;
const CHATS: usize = 100;
const RUN: Duration = Duration::from_secs(5);

fn pct(samples: &mut [Duration], p: f64) -> f64 {
    if samples.is_empty() {
        return 0.0;
    }
    samples.sort_unstable();
    let at = ((samples.len() as f64 - 1.0) * p).round() as usize;
    samples[at.min(samples.len() - 1)].as_secs_f64() * 1e3
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "bench: prints each handler's busy time at 100 chats and 100 watchers"]
async fn handler_busy_bench() {
    let hub = hub_with(CHATS, 10, 100).await;
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let stopped = || stop.load(std::sync::atomic::Ordering::Relaxed);
    let _ = stopped;
    // 100 watchers, each following every change as a notice, drained as a client reads them.
    let mut drains = Vec::new();
    for _ in 0..WATCHERS {
        let mut watcher = Client::new(&hub, Origin::Local).await;
        watcher.call(method::MUX_WATCH, json!({"enabled": true})).await;
        drains.push(tokio::spawn(async move {
            let mut n = 0_u64;
            while watcher.output.recv().await.is_some() {
                n += 1;
            }
            n
        }));
    }
    let metrics = tokio::runtime::Handle::current().metrics();
    let worker_busy =
        || -> Duration { (0..metrics.num_workers()).map(|w| metrics.worker_total_busy_duration(w)).sum() };
    let busy_before = worker_busy();
    let started = Instant::now();
    // Chats changing all the while: every change a notice to each watcher.
    let churn = {
        let (hub, stop) = (hub.clone(), stop.clone());
        tokio::spawn(async move {
            let mut n = 0_usize;
            while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                record(&hub, &format!("chat-{}", n % CHATS), "renamed");
                n += 1;
                tokio::time::sleep(Duration::from_millis(2)).await;
            }
            n
        })
    };
    let asks: [(&str, Value); 6] = [
        (method::MUX_WATCH, json!({"enabled": true})),
        (method::MUX_SESSIONS, json!({})),
        (method::MUX_SESSIONS, json!({"limit": 50})),
        ("_acpmux/peers", json!({})),
        (method::MUX_STATUS, json!({})),
        (
            method::MUX_ATTACH,
            json!({"sessionId": "chat-7", "waitLogs": false, "limit": 400, "maxBytes": 131072,
                "kinds": ["transcript"], "eventStream": false}),
        ),
    ];
    let mut loops = Vec::new();
    for (k, (m, params)) in asks.into_iter().enumerate() {
        for _ in 0..2 {
            let (hub, stop, params) = (hub.clone(), stop.clone(), params.clone());
            loops.push(tokio::spawn(async move {
                let mut client = Client::new(&hub, Origin::Local).await;
                let mut samples = Vec::new();
                while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                    let t = Instant::now();
                    client.call(m, params.clone()).await;
                    samples.push(t.elapsed());
                    // A watch's own notices queue behind its replies: read them off.
                    while client.output.try_recv().is_ok() {}
                }
                (k, m, samples)
            }));
        }
    }
    tokio::time::sleep(RUN).await;
    stop.store(true, std::sync::atomic::Ordering::Relaxed);
    let mut by: std::collections::BTreeMap<usize, (&str, Vec<Duration>)> = Default::default();
    for l in loops {
        let (k, m, samples) = l.await.unwrap();
        by.entry(k).or_insert((m, Vec::new())).1.extend(samples);
    }
    let changes = churn.await.unwrap();
    let wall = started.elapsed();
    let busy = worker_busy().saturating_sub(busy_before);
    let report = crate::caller_stats::global()
        .report(&json!({"sinceSecs": 600, "top": 100, "by": "busy"}));
    for (_, (m, mut samples)) in by {
        eprintln!(
            "PERF handler-busy client {m}: calls={} p50_ms={:.2} p95_ms={:.2}",
            samples.len(),
            pct(&mut samples, 0.5),
            pct(&mut samples, 0.95),
        );
    }
    for row in report["methods"].as_array().into_iter().flatten() {
        let m = row["method"].as_str().unwrap_or_default();
        if ![method::MUX_WATCH, method::MUX_SESSIONS, "_acpmux/peers", method::MUX_STATUS, method::MUX_ATTACH]
            .contains(&m)
        {
            continue;
        }
        let n = row["requests"].as_f64().unwrap_or(0.0).max(1.0);
        let (b, w) = (row["busyMs"].as_f64().unwrap_or(0.0), row["wallMs"].as_f64().unwrap_or(0.0));
        eprintln!(
            "PERF handler-busy server {m}: requests={n} busy_ms={b:.1} wall_ms={w:.1} busy_per_call_ms={:.3} wall_per_call_ms={:.3}",
            b / n,
            w / n
        );
    }
    eprintln!(
        "PERF handler-busy runtime: changes={changes} wall_ms={} worker_busy_ms={} (4 workers)",
        wall.as_millis(),
        busy.as_millis()
    );
    drop(hub);
    for d in drains {
        d.abort();
    }
}
