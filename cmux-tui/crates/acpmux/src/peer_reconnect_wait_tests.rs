//! Event-driven wakeup tests for `Peer::await_reconnect` (`peer_runtime.rs`).

use super::*;

fn test_peer(reconnect_wait: Duration) -> Arc<Peer> {
    let (tx, _notices) = mpsc::channel(16);
    let mut peer = Peer::new("fast-box", "ws://127.0.0.1:9", None, None, tx);
    Arc::get_mut(&mut peer).unwrap().timings.reconnect_wait = reconnect_wait;
    peer
}

/// `await_reconnect` must wake via its watch channel the instant the handshake marks the link
/// ready — well under 10ms — instead of sleeping on a 50-500ms polling cadence.
#[tokio::test]
async fn await_reconnect_wakes_immediately_when_link_becomes_ready() {
    let peer = test_peer(Duration::from_secs(5));
    let waiter = peer.clone();
    let handle = tokio::spawn(async move {
        let res = waiter.await_reconnect().await;
        (res, std::time::Instant::now())
    });

    // Let `await_reconnect` enter its watch wait before signaling ready.
    tokio::time::sleep(Duration::from_millis(5)).await;
    let signaled_at = std::time::Instant::now();
    peer.with_link(|link| {
        peer.connected.store(true, Ordering::SeqCst);
        link.ready(crate::store::now_ms());
    });

    let (result, woke_at) = handle.await.unwrap();
    assert!(result.is_ok(), "expected Ok once link became ready, got {result:?}");
    let wakeup_delay = woke_at.saturating_duration_since(signaled_at);
    assert!(
        wakeup_delay < Duration::from_millis(10),
        "await_reconnect took {wakeup_delay:?} to wake after ready signal (expected < 10ms)"
    );
}

/// A failed first attempt makes `coming_back` false; `await_reconnect` must wake and fail in
/// under 10ms instead of sleeping until the next poll tick.
#[tokio::test]
async fn await_reconnect_fails_immediately_when_attempt_fails() {
    let peer = test_peer(Duration::from_secs(5));
    let waiter = peer.clone();
    let handle = tokio::spawn(async move {
        let res = waiter.await_reconnect().await;
        (res, std::time::Instant::now())
    });

    tokio::time::sleep(Duration::from_millis(5)).await;
    let signaled_at = std::time::Instant::now();
    peer.count_failed_attempt();

    let (result, woke_at) = handle.await.unwrap();
    assert!(result.is_err(), "expected Err after failed first attempt");
    let wakeup_delay = woke_at.saturating_duration_since(signaled_at);
    assert!(
        wakeup_delay < Duration::from_millis(10),
        "await_reconnect took {wakeup_delay:?} to fail after down signal (expected < 10ms)"
    );
}

/// Stopping a peer wakes any caller in `await_reconnect` immediately instead of waiting out
/// `reconnect_wait`.
#[tokio::test]
async fn await_reconnect_fails_immediately_when_stopped() {
    let peer = test_peer(Duration::from_secs(5));
    let waiter = peer.clone();
    let handle = tokio::spawn(async move {
        let res = waiter.await_reconnect().await;
        (res, std::time::Instant::now())
    });

    tokio::time::sleep(Duration::from_millis(5)).await;
    let signaled_at = std::time::Instant::now();
    peer.stop();

    let (result, woke_at) = handle.await.unwrap();
    assert!(result.is_err(), "expected Err after peer.stop()");
    let wakeup_delay = woke_at.saturating_duration_since(signaled_at);
    assert!(
        wakeup_delay < Duration::from_millis(10),
        "await_reconnect took {wakeup_delay:?} to fail after stop() (expected < 10ms)"
    );
}

/// When the link stays in `coming_back` without becoming ready, `await_reconnect` fails at
/// `reconnect_wait`.
#[tokio::test(start_paused = true)]
async fn await_reconnect_times_out_at_reconnect_wait() {
    let peer = test_peer(Duration::from_millis(250));
    let started = tokio::time::Instant::now();
    let result = peer.await_reconnect().await;
    assert!(result.is_err(), "expected Err when reconnect_wait expires");
    assert_eq!(started.elapsed(), Duration::from_millis(250));
}
