use std::time::Duration;

use tokio::sync::watch;

use super::{BACKOFF_FAST, BACKOFF_MAX, BACKOFF_MIN, FAST_FOR, next_backoff, wait_or_resume};

/// For the first minute of failures in a row the next ask waits 2 s at most, so a machine whose
/// agent or store answers again reads its assignment within the probe's 3 s; after that the
/// backoff grows to a minute, so an agent down for long is asked only once a minute.
#[test]
fn failures_back_off_fast_then_slow() {
    let mut backoff = BACKOFF_MIN;
    let mut failing = Duration::ZERO;
    while failing < FAST_FOR {
        backoff = next_backoff(backoff, failing);
        assert!(backoff <= BACKOFF_FAST && BACKOFF_FAST <= Duration::from_secs(2));
        failing += backoff;
    }
    for _ in 0..10 {
        backoff = next_backoff(backoff, failing);
        failing += backoff;
    }
    assert_eq!(backoff, BACKOFF_MAX);
}

/// A resume ends the wait after a failed ask at once.
#[tokio::test(start_paused = true)]
async fn a_resume_ends_the_wait() {
    let (resumed, mut resumes) = watch::channel(0u64);
    let started = tokio::time::Instant::now();
    let waiting = tokio::spawn(async move {
        let woke = wait_or_resume(Duration::from_secs(60), &mut resumes).await;
        (woke, resumes)
    });
    tokio::time::sleep(Duration::from_millis(100)).await;
    resumed.send_modify(|count| *count += 1);
    let (woke, _resumes) = waiting.await.unwrap();
    assert!(woke);
    assert!(started.elapsed() < Duration::from_secs(1));
}

/// With no resume the wait is the whole wait, and a dropped signal never ends it early.
#[tokio::test(start_paused = true)]
async fn no_resume_waits_the_whole_wait() {
    let (resumed, mut resumes) = watch::channel(0u64);
    let started = tokio::time::Instant::now();
    assert!(!wait_or_resume(Duration::from_secs(2), &mut resumes).await);
    assert!(started.elapsed() >= Duration::from_secs(2));
    drop(resumed);
    let started = tokio::time::Instant::now();
    assert!(!wait_or_resume(Duration::from_secs(2), &mut resumes).await);
    assert!(started.elapsed() >= Duration::from_secs(2));
}
