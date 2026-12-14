//! A small dedicated thread pool for the blocking reads that stamp an incoming prompt (the peer's
//! process chain, its program, the sender-token file, the desktop-bridge binding).
//!
//! These ran on tokio's shared blocking pool. After a start that pool is saturated (session
//! restores, file reads, git), so a prompt's few-millisecond stamping queued behind seconds of
//! unrelated work and the request's 5 s "prompt sender and access checks" bound refused every
//! local send. Their own threads cannot be starved by that work.

use std::sync::{Mutex, OnceLock, mpsc};

type Job = Box<dyn FnOnce() + Send + 'static>;

/// Threads that serve stamping; each job is a short file or process-table read.
const THREADS: usize = 4;

fn sender() -> &'static mpsc::Sender<Job> {
    // test-hook-allow: holds no hook; the process's one stamping queue, each job its own prompt's
    // reads, set once and never replaced, so no test replaces or clears another's
    static POOL: OnceLock<mpsc::Sender<Job>> = OnceLock::new();
    POOL.get_or_init(|| {
        let (tx, rx) = mpsc::channel::<Job>();
        let rx = std::sync::Arc::new(Mutex::new(rx));
        for n in 0..THREADS {
            let rx = std::sync::Arc::clone(&rx);
            let spawned = std::thread::Builder::new()
                .name(format!("acpmux-prompt-stamp-{n}"))
                .spawn(move || {
                    loop {
                        let job = {
                            let rx = rx.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                            rx.recv()
                        };
                        match job {
                            Ok(job) => {
                                let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(job));
                            }
                            Err(_) => return,
                        }
                    }
                });
            drop(spawned);
        }
        tx
    })
}

/// Run `work` on the dedicated threads. `None` when it panicked or the pool could not run it.
pub async fn run<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    let (done, answer) = tokio::sync::oneshot::channel();
    let queued = std::time::Instant::now();
    let job: Job = Box::new(move || {
        let waited = queued.elapsed();
        let began = std::time::Instant::now();
        let out = work();
        let ran = began.elapsed();
        if waited.as_millis() > 500 || ran.as_millis() > 500 {
            use std::io::Write as _;
            let _ = writeln!(
                std::io::stderr(),
                "STAMP-PROBE waited_ms={} ran_ms={} type={}",
                waited.as_millis(),
                ran.as_millis(),
                std::any::type_name::<T>()
            );
        }
        let _ = done.send(out);
    });
    if sender().send(job).is_err() {
        return None;
    }
    answer.await.ok()
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    /// A saturated tokio blocking pool does not delay a stamp.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn answers_while_the_shared_blocking_pool_is_full() {
        let (release, hold) = std::sync::mpsc::channel::<()>();
        let hold = std::sync::Arc::new(Mutex::new(hold));
        // Far more than the pool's 512-thread limit would not be needed: fill it.
        let mut parked = Vec::new();
        for _ in 0..600 {
            let hold = std::sync::Arc::clone(&hold);
            parked.push(tokio::task::spawn_blocking(move || {
                let _ = hold.lock().map(|rx| rx.recv_timeout(std::time::Duration::from_secs(20)));
            }));
        }
        let shared = tokio::time::timeout(
            std::time::Duration::from_millis(300),
            tokio::task::spawn_blocking(|| 1),
        )
        .await;
        assert!(
            shared.is_err(),
            "the shared pool must be saturated for this test to mean anything"
        );
        let got = tokio::time::timeout(std::time::Duration::from_secs(2), run(|| 7)).await;
        assert_eq!(got.ok().flatten(), Some(7));
        drop(release);
        for p in parked {
            p.abort();
        }
    }

    #[tokio::test]
    async fn a_panicking_job_is_none_and_the_pool_survives() {
        assert_eq!(run(|| -> u8 { panic!("boom") }).await, None);
        assert_eq!(run(|| 3).await, Some(3));
    }
}
