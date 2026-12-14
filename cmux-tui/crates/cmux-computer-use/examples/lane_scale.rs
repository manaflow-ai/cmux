//! Scheduler-only Computer Use concurrency benchmark. No desktop, permissions,
//! model, capture, or input calls. Run a release build from cmux-tui:
//!
//! cargo run --release -p cmux-computer-use --example lane_scale
//! cargo run --release -p cmux-computer-use --example lane_scale -- 32
//!
//! Each JSON row aggregates 20 independent bursts. An optional session count
//! isolates a point for external CPU/RSS measurement. Keep the same machine,
//! toolchain and workload for base/head comparisons. GPU is outside this fixture.

#[cfg(feature = "server")]
mod benchmark {
    use cmux_computer_use::server::lanes::Lanes;
    use serde_json::json;
    use std::collections::HashSet;
    use std::error::Error;
    use std::io;
    use std::sync::mpsc;
    use std::thread;
    use std::time::{Duration, Instant};

    const COUNTS: [usize; 6] = [1, 2, 4, 8, 16, 32];
    const TRIALS: usize = 20;
    const WATCHDOG: Duration = Duration::from_secs(10);

    struct Sample {
        session: usize,
        queue: Duration,
        service: Duration,
        total: Duration,
    }

    struct Burst {
        samples: Vec<Sample>,
        wall: Duration,
    }

    fn burst(count: usize, warm: bool, work: Duration) -> Result<Burst, Box<dyn Error>> {
        let lanes = Lanes::new();
        let result = (|| {
            if warm {
                let (ready, received) = mpsc::channel();
                lanes.submit("warmup", move || {
                    let _ = ready.send(());
                });
                received.recv_timeout(WATCHDOG)?;
                // Allow the seeded worker to become idle. This is benchmark
                // preparation, outside the measured interval.
                thread::sleep(Duration::from_millis(20));
            }

            let (tx, rx) = mpsc::channel();
            let started = Instant::now();
            for session in 0..count {
                let tx = tx.clone();
                let submitted = Instant::now();
                lanes.submit(&format!("fixture-{session}"), move || {
                    let entered = Instant::now();
                    if !work.is_zero() {
                        thread::sleep(work);
                    }
                    let finished = Instant::now();
                    let _ = tx.send(Sample {
                        session,
                        queue: entered.duration_since(submitted),
                        service: finished.duration_since(entered),
                        total: finished.duration_since(submitted),
                    });
                });
            }
            drop(tx);

            let mut seen = HashSet::new();
            let mut samples = Vec::with_capacity(count);
            for _ in 0..count {
                let sample = rx.recv_timeout(WATCHDOG)?;
                if sample.session >= count || !seen.insert(sample.session) {
                    return Err(io::Error::other("invalid or duplicate completion").into());
                }
                samples.push(sample);
            }
            Ok(Burst { samples, wall: started.elapsed() })
        })();
        lanes.stop();
        result
    }

    fn millis(value: Duration) -> f64 {
        value.as_secs_f64() * 1000.0
    }

    // Nearest-rank percentile. All raw observations are also emitted.
    fn percentile(values: &[f64], percent: usize) -> Option<f64> {
        if values.is_empty() || !(1..=100).contains(&percent) {
            return None;
        }
        let mut sorted = values.to_vec();
        sorted.sort_by(f64::total_cmp);
        let rank = (sorted.len() * percent).div_ceil(100);
        sorted.get(rank.saturating_sub(1)).copied()
    }

    pub fn run() -> Result<(), Box<dyn Error>> {
        let mut args = std::env::args().skip(1);
        let selected = args.next().map(|s| s.parse::<usize>()).transpose()?;
        if args.next().is_some() || selected.is_some_and(|n| !COUNTS.contains(&n)) {
            return Err(io::Error::other("expected one session count: 1, 2, 4, 8, 16 or 32").into());
        }

        for count in COUNTS.into_iter().filter(|n| selected.is_none_or(|s| s == *n)) {
            for warm in [false, true] {
                for work_ms in [0u64, 10] {
                    let mut queue_ms = Vec::new();
                    let mut service_ms = Vec::new();
                    let mut total_ms = Vec::new();
                    let mut burst_ms = Vec::new();
                    for _ in 0..TRIALS {
                        let result = burst(count, warm, Duration::from_millis(work_ms))?;
                        burst_ms.push(millis(result.wall));
                        for sample in result.samples {
                            queue_ms.push(millis(sample.queue));
                            service_ms.push(millis(sample.service));
                            total_ms.push(millis(sample.total));
                        }
                    }
                    let seconds = burst_ms.iter().sum::<f64>() / 1000.0;
                    println!(
                        "{}",
                        json!({
                            "scope": "scheduler_only",
                            "sessions": count,
                            "initial_pool": if warm { "one_seeded_worker" } else { "cold" },
                            "synthetic_service_ms": work_ms,
                            "trials": TRIALS,
                            "completed": total_ms.len(),
                            "operations_per_second": total_ms.len() as f64 / seconds,
                            "queue_p50_ms": percentile(&queue_ms, 50),
                            "queue_p95_ms": percentile(&queue_ms, 95),
                            "service_p95_ms": percentile(&service_ms, 95),
                            "total_p50_ms": percentile(&total_ms, 50),
                            "total_p95_ms": percentile(&total_ms, 95),
                            "total_p99_ms": percentile(&total_ms, 99),
                            "burst_p95_ms": percentile(&burst_ms, 95),
                            "queue_ms": queue_ms,
                            "service_ms": service_ms,
                            "total_ms": total_ms,
                            "burst_ms": burst_ms,
                        })
                    );
                }
            }
        }
        Ok(())
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn nearest_rank_includes_the_tail() {
            assert_eq!(percentile(&[4.0, 1.0, 3.0, 2.0], 50), Some(2.0));
            assert_eq!(percentile(&[4.0, 1.0, 3.0, 2.0], 95), Some(4.0));
            assert_eq!(percentile(&[], 95), None);
        }

        #[test]
        fn every_fixture_session_completes() -> Result<(), Box<dyn Error>> {
            for count in COUNTS {
                let result = burst(count, false, Duration::ZERO)?;
                assert_eq!(result.samples.len(), count);
            }
            Ok(())
        }
    }
}

#[cfg(feature = "server")]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    benchmark::run()
}

#[cfg(not(feature = "server"))]
fn main() {
    eprintln!("lane_scale requires the server feature");
    std::process::exit(2);
}
