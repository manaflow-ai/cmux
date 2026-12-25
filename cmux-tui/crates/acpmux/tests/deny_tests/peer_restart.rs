//! Close 1012 reconnect behavior, using only public APIs present on the unfixed base.

use acpmux::peer::{Peer, PeerNotice};
use acpmux::peer_link::Backoff;
use futures_util::SinkExt;
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::time::{Instant, timeout, timeout_at};
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use tokio_tungstenite::tungstenite::{Message as Frame, protocol::CloseFrame};

/// The reader resets presence before the first incoming frame on each link. That
/// notification may be queued before either the restart or the handshake failure.
async fn link_notice(notices: &mut mpsc::Receiver<(String, u64, PeerNotice)>) -> PeerNotice {
    timeout(Duration::from_secs(5), async {
        loop {
            let (_, _, notice) = notices.recv().await.expect("peer notices ended");
            if !matches!(notice, PeerNotice::PresenceReset { .. }) {
                return notice;
            }
        }
    })
    .await
    .expect("peer did not report the link ending")
}

#[tokio::test]
async fn close_1012_reports_restarting_retries_immediately_then_resumes_failure_backoff() {
    let _ = crate::HERMETIC;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("ws://{}", listener.local_addr().unwrap());
    let (tx, mut notices) = mpsc::channel(64);
    let peer = Peer::new("restart-test", &url, None, None, tx);
    let running = tokio::spawn(peer.clone().run());
    let (first, _) = timeout(Duration::from_secs(5), listener.accept()).await.unwrap().unwrap();
    let mut server =
        timeout(Duration::from_secs(5), acpmux::server::accept_ws(first)).await.unwrap().unwrap();

    // Close before answering initialize: no session-list/ready notices precede this outcome.
    let restarting_at = Instant::now();
    server
        .send(Frame::Close(Some(CloseFrame {
            code: CloseCode::Restart,
            reason: "service restarting".into(),
        })))
        .await
        .unwrap();
    assert!(matches!(link_notice(&mut notices).await, PeerNotice::Restarting));
    let summary = peer.summary();
    assert_eq!(summary["state"], "restarting", "Close 1012 is a deliberate restart: {summary}");
    assert_eq!(summary["connected"], false);
    assert!(summary["error"].is_null(), "restart is not a transport error: {summary}");

    // Sooner than the shortest ordinary backoff step (half of `Backoff::BASE`), so this is the
    // restart's own immediate retry and not a backoff wait.
    let (retry, _) = timeout_at(restarting_at + Backoff::BASE / 2, listener.accept())
        .await
        .expect("Close 1012 must retry at once, without the ordinary backoff wait")
        .unwrap();
    assert!(restarting_at.elapsed() < Backoff::BASE / 2);

    // Reset the immediate retry during its WebSocket handshake. The restart exception is
    // consumed: an actual failure waits its ordinary first backoff step before it tries again
    // (at least half of `Backoff::BASE`, 250 ms since #28646 made the base 0.5 s), and still
    // retries.
    let failed_at = Instant::now();
    drop(retry);
    // The dial sent `initialize` early, so a handshake reset reads as an old listener that
    // refused it, and `open_url` redials once without it (`peer_carriers.rs`): reset that
    // fallback too, so the attempt ends as the ordinary failure this test measures.
    let (fallback, _) = timeout(Duration::from_secs(2), listener.accept()).await.unwrap().unwrap();
    drop(fallback);
    assert!(matches!(link_notice(&mut notices).await, PeerNotice::Disconnected(_)));
    let summary = peer.summary();
    assert_eq!(
        summary["state"], "reconnecting",
        "a failed retry is an ordinary failure: {summary}"
    );
    assert!(summary["error"].is_string());
    let (_next, _) = timeout(Duration::from_secs(3), listener.accept())
        .await
        .expect("ordinary reconnect backoff still retries")
        .unwrap();
    // Measured from before the reset: the backoff wait starts only once the failure is seen.
    let waited = failed_at.elapsed();
    assert!(
        waited >= Backoff::BASE / 2,
        "the failed retry must not inherit the immediate-retry exception: it came after {waited:?}"
    );

    peer.stop();
    // End the unfinished handshake so run observes stop.
    drop(_next);
    timeout(Duration::from_secs(5), running).await.unwrap().unwrap();
}
