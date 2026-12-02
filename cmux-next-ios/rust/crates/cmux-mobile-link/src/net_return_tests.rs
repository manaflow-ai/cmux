use super::*;
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};

/// A path dark until `back` (probes hang), then answering in `rtt`.
fn path(
    start: Instant,
    back: Duration,
    rtt: Duration,
    sent: Arc<AtomicU32>,
) -> impl FnMut() -> std::pin::Pin<Box<dyn Future<Output = bool> + Send>> {
    move || {
        sent.fetch_add(1, Ordering::SeqCst);
        let dark = Instant::now() < start + back;
        Box::pin(async move {
            if dark {
                std::future::pending::<()>().await;
            }
            tokio::time::sleep(rtt).await;
            true
        })
    }
}

#[tokio::test(start_paused = true)]
async fn an_up_network_is_never_down_after_one_probe() {
    let sent = Arc::new(AtomicU32::new(0));
    let start = Instant::now();
    let got = watch(
        path(start, Duration::ZERO, Duration::from_millis(80), Arc::clone(&sent)),
        EVERY,
        PROBE_TIMEOUT,
        Duration::from_secs(30),
    )
    .await;
    assert_eq!(got, Return::NeverDown);
    assert_eq!(sent.load(Ordering::SeqCst), 1);
}

/// The elevator: dark 30 s, back with no path event. The watch says so
/// within one beat and one round trip of the network returning, for
/// every phase of the return against the beat.
#[tokio::test(start_paused = true)]
async fn a_return_is_seen_within_one_beat_and_a_round_trip() {
    let rtt = Duration::from_millis(80);
    for offset_ms in (0..1000).step_by(50) {
        let start = Instant::now();
        let back = Duration::from_secs(30) + Duration::from_millis(offset_ms);
        let sent = Arc::new(AtomicU32::new(0));
        let got =
            watch(path(start, back, rtt, Arc::clone(&sent)), EVERY, PROBE_TIMEOUT, Duration::from_secs(120))
                .await;
        let seen = start.elapsed();
        assert!(matches!(got, Return::Back { .. }), "{got:?}");
        assert!(seen >= back, "seen before the network was back: {seen:?} < {back:?}");
        assert!(seen <= back + EVERY + rtt, "seen {:?} after the return", seen - back);
        // One probe a beat, no more: the dark costs one SYN a second.
        let beats = u32::try_from(seen.as_millis() / EVERY.as_millis()).unwrap() + 1;
        assert!(
            sent.load(Ordering::SeqCst) <= beats,
            "{} probes in {beats} beats",
            sent.load(Ordering::SeqCst)
        );
    }
}

#[tokio::test(start_paused = true)]
async fn a_network_still_down_stops_at_the_bound() {
    let sent = Arc::new(AtomicU32::new(0));
    let start = Instant::now();
    let got = watch(
        path(start, Duration::from_secs(3600), Duration::ZERO, Arc::clone(&sent)),
        EVERY,
        PROBE_TIMEOUT,
        Duration::from_secs(10),
    )
    .await;
    assert_eq!(got, Return::StillDown { probes: 11 });
    // A probe at 0, 1, ... 10 s: the last beat inside the bound.
    assert!(start.elapsed() <= Duration::from_secs(11));
}

#[test]
fn the_service_address_comes_from_the_base_url() {
    assert_eq!(service_address("https://api.cmux.dev"), Some(("api.cmux.dev".into(), 443)));
    assert_eq!(service_address("http://127.0.0.1:8787/x"), Some(("127.0.0.1".into(), 8787)));
    assert_eq!(service_address("not a url"), None);
}

/// The real probe on loopback: a listening port is reachable at once,
/// a closed one is not, and a watch on it ends on its bound.
#[tokio::test]
async fn the_tcp_probe_reads_a_real_socket() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    assert!(tcp_reachable("127.0.0.1", port).await);
    assert_eq!(
        wait_for_service(&format!("http://127.0.0.1:{port}"), Duration::from_secs(3)).await,
        Return::NeverDown
    );
    drop(listener);
    assert!(!tcp_reachable("127.0.0.1", port).await);
}
