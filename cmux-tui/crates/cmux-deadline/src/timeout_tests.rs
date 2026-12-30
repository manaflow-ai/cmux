use std::future::Future;
use std::rc::Rc;
use std::time::Duration;

use tokio::time::{Instant, advance, sleep};

use super::{Timeout, timeout, timeout_at};

fn assert_send<T: Send>(_: &T) {}

#[tokio::test(start_paused = true)]
async fn ready_future_wins_even_with_zero_duration() {
    let res = timeout(Duration::ZERO, async { 42usize }).await;
    assert_eq!(res.ok(), Some(42));
}

#[tokio::test(start_paused = true)]
async fn completes_before_duration_and_preserves_send() {
    let fut = timeout(Duration::from_secs(5), async {
        sleep(Duration::from_secs(2)).await;
        "done"
    });
    assert_send(&fut);
    let res = fut.await;
    assert_eq!(res.ok(), Some("done"));
}

#[tokio::test(start_paused = true)]
async fn elapses_after_duration() {
    let res = timeout(Duration::from_secs(3), std::future::pending::<()>()).await;
    assert!(res.is_err());
}

#[tokio::test(start_paused = true)]
async fn timeout_at_completes_and_elapses() {
    let deadline = Instant::now() + Duration::from_secs(4);
    let ok = timeout_at(deadline, async {
        sleep(Duration::from_secs(1)).await;
        7u32
    })
    .await;
    assert_eq!(ok.ok(), Some(7));

    let late = Instant::now() + Duration::from_secs(2);
    let err = timeout_at(late, std::future::pending::<u32>()).await;
    assert!(err.is_err());
}

#[tokio::test(start_paused = true)]
async fn supports_non_send_futures_and_mid_flight_drop() {
    let shared = Rc::new(99u32);
    let res = timeout(Duration::from_secs(2), async move { *shared }).await;
    assert_eq!(res.ok(), Some(99));

    let mut pending = Box::pin(timeout(Duration::from_secs(10), std::future::pending::<()>()));
    let waker = std::task::Waker::noop();
    let mut cx = std::task::Context::from_waker(waker);
    assert!(pending.as_mut().poll(&mut cx).is_pending());
    drop(pending);
    advance(Duration::from_secs(15)).await;

    let wrapped: Timeout<_> = timeout(Duration::from_secs(1), async { 1u8 });
    let _ = wrapped.get_ref();
    let _ = wrapped.into_inner().await;
}
