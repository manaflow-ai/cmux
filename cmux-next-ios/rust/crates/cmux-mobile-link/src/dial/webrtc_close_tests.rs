//! A session the peer ended must still close its peer connection.
//!
//! webrtc-rs keeps a dropped peer connection's ICE agent and its UDP sockets
//! until `close` has run to its end, and `close` is not safe to cancel: it
//! marks the connection closed first, so a `close` cut short is never
//! finished by a later one. On a pair Mac the host kept 9 UDP sockets for
//! every media session the phone ended with `bye` (verdict T3, 2026-12-13:
//! 46 UDP sockets after five of them, still held with no browser open).

use std::sync::Arc;
use std::time::{Duration, Instant};

use webrtc::ice_transport::ice_transport_state::RTCIceTransportState;
use webrtc::peer_connection::RTCPeerConnection;

use super::*;
use crate::testing::{FakeOptions, FakeSignaling};

fn options() -> crate::DialOptions {
    crate::DialOptions {
        include_loopback: true,
        timeout: Duration::from_secs(20),
        ..crate::DialOptions::default()
    }
}

/// The ICE transport is closed: webrtc-rs sets this only when `close`
/// reaches the step that ends the ICE agent and releases its sockets.
async fn ice_closed(pc: &Arc<RTCPeerConnection>) -> bool {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if pc.sctp().transport().ice_transport().state() == RTCIceTransportState::Closed {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// A connected media session pair over the fake signaling server.
async fn pair(server: &FakeSignaling) -> (MediaSession, MediaSession, SignalingClient, String) {
    let phone_id = uuid::Uuid::new_v4().to_string();
    let mac_id = uuid::Uuid::new_v4().to_string();
    let mac_client = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap();
    let phone_client =
        SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.unwrap();
    let answering = tokio::spawn(async move {
        let session = mac_client.next_session().await.expect("the media offer");
        let first = session.first;
        let events = crate::dial::SessionEvents {
            backend: mac_client.events(),
            session_id: first.session_id.clone(),
            session: session.events,
        };
        answer_media(&mac_client, first, events, &options()).await.expect("the Mac's media session")
    });
    let phone =
        dial_media(&phone_client, &mac_id, "link", &options()).await.expect("the phone's media session");
    let mac = answering.await.unwrap();
    (phone, mac, phone_client, mac_id)
}

/// The phone says `bye`; the Mac sees the session ended and drops it at
/// once, as cmux-mobile-host does at "media session down". Its peer
/// connection must close all the way.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_media_session_the_peer_ended_closes_its_peer_connection() {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    for round in 0..5 {
        let (phone, mac, phone_client, mac_id) = pair(&server).await;
        let pc = Arc::clone(&mac.pc);
        phone_client
            .send_signal(&mac_id, &phone.session_id, SignalPayload::Bye { reason: "closed".into() })
            .unwrap();
        let reason = tokio::time::timeout(Duration::from_secs(10), mac.wait_ended()).await.expect("the bye");
        assert_eq!(reason, "bye: closed");
        drop(mac);
        assert!(
            ice_closed(&pc).await,
            "round {round}: the Mac's peer connection kept its ICE agent (and its UDP sockets) after the session ended"
        );
        drop(phone);
    }
}

/// A session dropped with no `bye` closes too (the link under it closed).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_dropped_media_session_closes_its_peer_connection() {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let (phone, mac, _phone_client, _mac_id) = pair(&server).await;
    let pc = Arc::clone(&mac.pc);
    drop(mac);
    assert!(ice_closed(&pc).await, "a dropped media session kept its ICE agent");
    drop(phone);
}
