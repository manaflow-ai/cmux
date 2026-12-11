//! A signaling socket whose service stops answering is found dead soon
//! (`signaling::PONG_WAIT`), not after the 40 s silence bound.

use std::time::{Duration, Instant};

use cmux_mobile_link::SignalingClient;
use cmux_mobile_link::signaling::{KEEPALIVE_INTERVAL, KEEPALIVE_TIMEOUT, PONG_WAIT};

/// A service that takes the WebSocket and then never reads it: no pong, no
/// frame, the TCP connection open (a stalled hub, a half-open socket).
async fn silent_service() -> String {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move {
        let mut held = Vec::new();
        while let Ok((stream, _)) = listener.accept().await {
            if let Ok(socket) = tokio_tungstenite::accept_async(stream).await {
                held.push(socket);
            }
        }
    });
    format!("http://{address}")
}

/// The socket closes one keepalive interval plus `PONG_WAIT` after it opened
/// (its first ping's pong never came), well before `KEEPALIVE_TIMEOUT`'s
/// third tick. Prints the measured time for the PR's table.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_socket_whose_service_went_silent_closes_after_one_unanswered_ping() {
    let base = silent_service().await;
    let client = SignalingClient::connect(&base, "user:alice", "team", "mac").await.expect("the socket");
    let started = Instant::now();
    let limit = KEEPALIVE_INTERVAL + PONG_WAIT + Duration::from_secs(4);
    while client.closed_reason().is_none() {
        assert!(started.elapsed() < limit, "still open after {:?}", started.elapsed());
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let took = started.elapsed();
    let reason = client.closed_reason().unwrap_or_default();
    println!("silent_service_found_dead_after_ms={:.0} reason={reason:?}", took.as_secs_f64() * 1000.0);
    assert!(reason.starts_with("signaling keepalive timed out"), "{reason}");
    assert!(took >= PONG_WAIT, "closed before a ping could go unanswered: {took:?}");
    assert!(took < KEEPALIVE_TIMEOUT, "{took:?}");
}
