//! A QUIC transfer climbs back to full rate once a burst of heavy loss ends.
//!
//! The phone link runs iroh, whose QUIC stack is noq with its default congestion controller
//! (CUBIC; iroh sets none of its own). Bad Wi-Fi or cell gives short bursts of heavy loss, then a
//! clean path. A controller bug at the minimum window (one QUIC stack's "idle" check read a
//! congestion-limited sender as idle and kept the window at 2 packets for seconds after loss
//! stopped) looks like "the link reconnected but is slow", and no throughput dashboard shows it.
//! Only a test that drives the controller into collapse and checks it climbs back out catches it.
//!
//! Shape: 10 MB over a localhost relay with 5 ms each way (10 ms RTT); the relay drops 30% of
//! datagrams both ways for the first 2 s of the transfer, then none. RUNS runs, CONCURRENCY at a
//! time; first a batch of clean runs, at the same concurrency, sets the clean time.
//!
//! Reports per run: total time, and recovery (from the burst's end until a 100 ms window carries
//! 90% of the clean rate, or the transfer ends). Fails when any run stalls: recovery past
//! 4x the clean time + STALL_MARGIN, or no finish within TIMEOUT. A window pinned at 2 packets
//! moves about 240 KB/s here, so 10 MB would take ~40 s: that bound cannot miss it. The tighter
//! number, runs recovered within 2x the clean time, is printed for the record.
//!
//! In practice the transfer ends before any 100 ms window reaches 90% of the clean rate (about 97
//! of 100 runs), so recovery is the time to move the rest after the burst: p50 about 2.0 s, p99
//! 2.4 to 3.2 s, max 3.4 s, over nine runs of 100 on 16- and 32-core Linux builders (this test
//! runs only the QUIC stack, so cmux changes do not move it). A 2 s margin (bound about 2.9 s) sat
//! inside that spread and failed 1 to 2 healthy runs of 100; 4 s (bound about 4.9 s) stays far
//! under a pinned window's 40 s.
//!
//! `CMUX_LOSS_BURST_RUNS` (default 100) and `CMUX_LOSS_BURST_CONCURRENCY` (default 10) tune it.

use std::{
    net::{Ipv4Addr, SocketAddr},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use tokio::{net::UdpSocket, time::Instant};

const BYTES: usize = 10 * 1024 * 1024;
const ONE_WAY: Duration = Duration::from_millis(5);
const LOSS: f64 = 0.30;
const BURST: Duration = Duration::from_secs(2);
const TIMEOUT: Duration = Duration::from_secs(30);
const WINDOW: Duration = Duration::from_millis(100);
/// Added to 4x the clean time to make the stall bound (see the module comment for the spread).
const STALL_MARGIN: Duration = Duration::from_secs(4);

fn env_usize(name: &str, default: usize) -> usize {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).filter(|n| *n > 0).unwrap_or(default)
}

/// When the relay drops datagrams: from `start` (set once the transfer begins) for BURST.
struct LossWindow {
    /// Nanoseconds after `epoch` when loss starts; u64::MAX until the transfer begins.
    start_nanos: AtomicU64,
    epoch: Instant,
    lossy: bool,
}

impl LossWindow {
    fn dropping(&self, now: Instant) -> bool {
        if !self.lossy {
            return false;
        }
        let start = self.start_nanos.load(Ordering::Relaxed);
        if start == u64::MAX {
            return false;
        }
        let t = now.duration_since(self.epoch).as_nanos() as u64;
        t >= start && t < start + BURST.as_nanos() as u64
    }

    fn begin(&self, now: Instant) {
        let t = now.duration_since(self.epoch).as_nanos() as u64;
        self.start_nanos.store(t, Ordering::Relaxed);
    }
}

/// xorshift64*: deterministic per run, so a failing seed replays.
struct Rng(u64);

impl Rng {
    fn next_f64(&mut self) -> f64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        (self.0.wrapping_mul(0x2545_f491_4f6c_dd1d) >> 11) as f64 / (1u64 << 53) as f64
    }
}

/// Owns both relay tasks for one transfer. Dropping the JoinSet aborts them on every exit path.
struct Relay {
    addr: SocketAddr,
    _tasks: tokio::task::JoinSet<()>,
}

/// A UDP relay between one client and `server`: ONE_WAY delay each way, LOSS during the window.
async fn spawn_relay(server: SocketAddr, loss: Arc<LossWindow>, seed: u64) -> Relay {
    let sock = Arc::new(UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap());
    let addr = sock.local_addr().unwrap();
    let client: Arc<Mutex<Option<SocketAddr>>> = Arc::new(Mutex::new(None));
    // One FIFO per direction keeps order: every datagram waits the same ONE_WAY.
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<(Instant, SocketAddr, Vec<u8>)>();
    let mut tasks = tokio::task::JoinSet::new();
    {
        let sock = sock.clone();
        tasks.spawn(async move {
            while let Some((due, to, buf)) = rx.recv().await {
                tokio::time::sleep_until(due).await;
                let _ = sock.send_to(&buf, to).await;
            }
        });
    }
    tasks.spawn(async move {
        let mut rng = Rng(seed | 1);
        let mut buf = vec![0u8; 65536];
        loop {
            let Ok((n, from)) = sock.recv_from(&mut buf).await else {
                return;
            };
            let now = Instant::now();
            let to = if from == server {
                match *client.lock().unwrap() {
                    Some(c) => c,
                    None => continue,
                }
            } else {
                *client.lock().unwrap() = Some(from);
                server
            };
            if loss.dropping(now) && rng.next_f64() < LOSS {
                continue;
            }
            if tx.send((now + ONE_WAY, to, buf[..n].to_vec())).is_err() {
                return;
            }
        }
    });
    Relay { addr, _tasks: tasks }
}

#[tokio::test]
async fn loss_burst_relay_releases_its_state_when_dropped() {
    let weak = {
        let loss = Arc::new(LossWindow {
            start_nanos: AtomicU64::new(u64::MAX),
            epoch: Instant::now(),
            lossy: false,
        });
        let weak = Arc::downgrade(&loss);
        let _relay = spawn_relay((Ipv4Addr::LOCALHOST, 0).into(), loss, 1).await;
        weak
    };
    tokio::time::timeout(Duration::from_secs(5), async {
        while weak.upgrade().is_some() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("dropping the relay releases the receive task's state");
}

struct Run {
    total: Duration,
    /// (time since the transfer began, bytes received so far), one per chunk.
    progress: Vec<(Duration, usize)>,
}

async fn one_transfer(lossy: bool, seed: u64) -> Result<Run, String> {
    let cert =
        rcgen::generate_simple_self_signed(vec!["localhost".into()]).map_err(|e| e.to_string())?;
    let cert_der = rustls::pki_types::CertificateDer::from(cert.cert);
    let key = rustls::pki_types::PrivatePkcs8KeyDer::from(cert.signing_key.serialize_der());
    let server_config = noq::ServerConfig::with_single_cert(vec![cert_der.clone()], key.into())
        .map_err(|e| e.to_string())?;
    let server = noq::Endpoint::server(server_config, (Ipv4Addr::LOCALHOST, 0).into())
        .map_err(|e| e.to_string())?;
    let server_addr = server.local_addr().map_err(|e| e.to_string())?;

    let loss = Arc::new(LossWindow {
        start_nanos: AtomicU64::new(u64::MAX),
        epoch: Instant::now(),
        lossy,
    });
    let relay = spawn_relay(server_addr, loss.clone(), seed).await;

    // Like the relay, the server task belongs to this transfer, including early errors.
    let mut serving = tokio::task::JoinSet::new();
    serving.spawn(async move {
        let conn = server.accept().await.ok_or("no incoming")?.await.map_err(|e| e.to_string())?;
        let (mut send, mut recv) = conn.accept_bi().await.map_err(|e| e.to_string())?;
        let mut ask = [0u8; 1];
        recv.read_exact(&mut ask).await.map_err(|e| e.to_string())?;
        let payload = vec![0x5au8; BYTES];
        send.write_all(&payload).await.map_err(|e| e.to_string())?;
        send.finish().map_err(|e| e.to_string())?;
        let _ = send.stopped().await;
        conn.closed().await;
        Ok::<_, String>(())
    });

    let mut roots = rustls::RootCertStore::empty();
    roots.add(cert_der).map_err(|e| e.to_string())?;
    let client_config =
        noq::ClientConfig::with_root_certificates(Arc::new(roots)).map_err(|e| e.to_string())?;
    let client =
        noq::Endpoint::client((Ipv4Addr::LOCALHOST, 0).into()).map_err(|e| e.to_string())?;
    client.set_default_client_config(client_config);
    let conn = client
        .connect(relay.addr, "localhost")
        .map_err(|e| e.to_string())?
        .await
        .map_err(|e| e.to_string())?;
    let (mut send, mut recv) = conn.open_bi().await.map_err(|e| e.to_string())?;

    let began = Instant::now();
    loss.begin(began);
    send.write_all(&[1]).await.map_err(|e| e.to_string())?;
    let mut progress = Vec::with_capacity(BYTES / 1200);
    let mut got = 0usize;
    let reading = async {
        while let Some(chunk) = recv.read_chunk(usize::MAX).await.map_err(|e| e.to_string())? {
            got += chunk.len();
            progress.push((began.elapsed(), got));
        }
        Ok::<_, String>(())
    };
    tokio::time::timeout(TIMEOUT, reading).await.map_err(|_| {
        format!("stalled: {got} of {BYTES} bytes after {TIMEOUT:?} (seed {seed})")
    })??;
    let total = began.elapsed();
    if got != BYTES {
        return Err(format!("short read: {got} of {BYTES} (seed {seed})"));
    }
    conn.close(0u32.into(), b"done");
    client.wait_idle().await;
    Ok(Run { total, progress })
}

/// From the burst's end until a WINDOW carries `target` bytes/s, or the transfer's end.
fn recovery(run: &Run, target_bps: f64) -> Duration {
    let need = (target_bps * WINDOW.as_secs_f64()) as usize;
    let p = &run.progress;
    let mut j = 0;
    for i in 0..p.len() {
        let (t, _) = p[i];
        if t < BURST {
            continue;
        }
        let base = if i == 0 { 0 } else { p[i - 1].1 };
        while j < p.len() && p[j].0 <= t + WINDOW {
            j += 1;
        }
        if j > 0 && p[j - 1].1 - base >= need {
            return t.saturating_sub(BURST);
        }
        if t + WINDOW > run.total {
            break; // the rest is shorter than a window: count to the end
        }
    }
    run.total.saturating_sub(BURST)
}

async fn batch(lossy: bool, seeds: std::ops::Range<u64>) -> Vec<Result<Run, String>> {
    let tasks: Vec<_> = seeds.map(|s| tokio::spawn(one_transfer(lossy, s))).collect();
    let mut out = Vec::new();
    for t in tasks {
        out.push(t.await.unwrap_or_else(|e| Err(e.to_string())));
    }
    out
}

fn pct(sorted: &[Duration], q: f64) -> Duration {
    sorted[((sorted.len() - 1) as f64 * q).round() as usize]
}

/// Completed samples and failure diagnostics overlap when a transfer stalls.
#[derive(Default)]
struct LossyResults {
    attempted: usize,
    totals: Vec<Duration>,
    recoveries: Vec<Duration>,
    failures: Vec<String>,
}

impl LossyResults {
    fn attempts(&self) -> usize {
        self.attempted
    }

    fn record(
        &mut self,
        seed: u64,
        result: Result<(Duration, Duration), String>,
        stall_bound: Duration,
    ) {
        self.attempted += 1;
        match result {
            Ok((total, rec)) => {
                if rec > stall_bound {
                    self.failures.push(format!(
                        "seed {seed}: recovery {rec:?} > bound {stall_bound:?} (total {total:?})"
                    ));
                }
                self.totals.push(total);
                self.recoveries.push(rec);
            }
            Err(e) => self.failures.push(format!("seed {seed}: {e}")),
        }
    }
}

/// Percentiles of sorted samples, if any.
fn sample_stats(sorted: &[Duration]) -> Option<(Duration, Duration, Duration)> {
    let max = *sorted.last()?;
    Some((pct(sorted, 0.5), pct(sorted, 0.99), max))
}

#[test]
fn loss_burst_attempts_count_each_outcome_once() {
    let bound = Duration::from_secs(3);
    let mut results = LossyResults::default();
    results.record(1_000, Ok((bound, Duration::ZERO)), bound);
    results.record(1_001, Ok((bound * 2, bound * 2)), bound);
    results.record(1_002, Err("transfer failed".into()), bound);

    assert_eq!(results.attempts(), 3);
    assert_eq!(results.totals.len(), 2);
    assert_eq!(results.recoveries.len(), 2);
    assert_eq!(results.failures.len(), 2);
    assert!(results.failures.iter().any(|f| f.contains("seed 1001")));
    assert!(results.failures.iter().any(|f| f.contains("seed 1002")));
}

#[test]
fn loss_burst_all_errors_have_no_sample_percentiles() {
    let mut results = LossyResults::default();
    results.record(1_000, Err("transfer failed".into()), Duration::ZERO);
    assert_eq!(results.attempts(), 1);
    assert_eq!(sample_stats(&results.totals), None);
    assert_eq!(sample_stats(&results.recoveries), None);
    assert_eq!(results.failures, vec!["seed 1000: transfer failed"]);
}

#[test]
fn loss_burst_sample_percentiles_are_unchanged() {
    let a = Duration::from_secs(1);
    let b = Duration::from_secs(2);
    let c = Duration::from_secs(3);
    assert_eq!(sample_stats(&[a, b, c]), Some((b, c, c)));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 8)]
async fn quic_window_climbs_back_after_a_loss_burst() {
    let runs = env_usize("CMUX_LOSS_BURST_RUNS", 100);
    let conc = env_usize("CMUX_LOSS_BURST_CONCURRENCY", 10);

    let mut clean: Vec<Duration> = batch(false, 0..conc as u64)
        .await
        .into_iter()
        .map(|r| r.expect("clean run").total)
        .collect();
    clean.sort();
    let clean_median = pct(&clean, 0.5);
    let clean_bps = BYTES as f64 / clean_median.as_secs_f64();
    let stall_bound = clean_median * 4 + STALL_MARGIN;

    let mut results = LossyResults::default();
    let mut seed = 1_000u64;
    while results.attempts() < runs {
        let n = conc.min(runs - results.attempts()) as u64;
        for (i, r) in batch(true, seed..seed + n).await.into_iter().enumerate() {
            let sample = r.map(|run| (run.total, recovery(&run, clean_bps * 0.9)));
            results.record(seed + i as u64, sample, stall_bound);
        }
        seed += n;
    }
    results.totals.sort();
    results.recoveries.sort();
    let within_2x = results.recoveries.iter().filter(|r| **r <= clean_median * 2).count();
    if let (Some((total_p50, total_p99, total_max)), Some((rec_p50, rec_p99, rec_max))) =
        (sample_stats(&results.totals), sample_stats(&results.recoveries))
    {
        eprintln!(
            "loss-burst recovery: clean median {clean_median:?} ({:.1} MB/s, {conc} at once); {runs} lossy runs \
             ({}% loss for {BURST:?}, {ONE_WAY:?} each way): total p50 {total_p50:?} p99 {total_p99:?} max {total_max:?}; recovery to 90% \
             of clean rate p50 {rec_p50:?} p99 {rec_p99:?} max {rec_max:?}; within 2x clean {within_2x}/{}; failures {}",
            clean_bps / 1e6,
            (LOSS * 100.0) as u32,
            results.recoveries.len(),
            results.failures.len(),
        );
    } else {
        eprintln!(
            "loss-burst recovery: no completed transfers out of {runs}; no sample percentiles"
        );
    }
    assert!(
        results.failures.is_empty(),
        "{} of {runs} runs failed after the loss burst:\n{}",
        results.failures.len(),
        results.failures.join("\n")
    );
}
