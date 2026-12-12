//! A dial the app gave up ends on both sides (`DialCancel`, `connect_cancellable`).
//!
//! The app dials beside a link it keeps (a probe went unanswered) and beside a dial in flight (the
//! network changed), and drops the dial it no longer wants. A Swift task's cancellation does not
//! reach the Rust future, so the dropped dial ran on: the Mac answered it, logged `link up`, and
//! the phone closed the link the moment it landed. One phone on cellular, 2026-12-11, 44 minutes
//! in the foreground: 11 links closed within a second of `link up`, 9 of them such dials, landing
//! 0.7 to 17.8 s after the phone had dropped them.

use std::sync::Arc;
use std::time::Duration;

use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};
use cmux_mobile_link::{DialCancel, DialOptions, LinkConfig, SignalingClient};
use cmux_mobile_link_ffi::{CmuxMobileError, ConnectRequest, Transport, WarmPool};
use tokio::sync::{Notify, oneshot};

fn request(server: &FakeSignaling, mac_id: &str, transport: Transport) -> ConnectRequest {
    ConnectRequest {
        base_url: server.base_url.clone(),
        token: "user:alice".into(),
        team_id: "team".into(),
        device_id: uuid::Uuid::new_v4().to_string(),
        mac_device_id: mac_id.to_owned(),
        transport,
        include_loopback: true,
        relay_only: false,
        block_udp: false,
        proxy_only: false,
        drop_wireguard: false,
        force_relay: false,
        video_lane: false,
        webrtc_media: false,
        ultra: cmux_mobile_link::UltraSetting::Off,
    }
}

/// A Mac that takes the phone's first signal, says so (`offered`), and answers only once
/// `answer` is notified: a Mac on a slow relay, whose answer is still on its way when the phone
/// gives the dial up. `outcome` is whether its answer brought a link up.
fn spawn_slow_mac(
    mac: SignalingClient,
    offered: oneshot::Sender<()>,
    answer: Arc<Notify>,
    outcome: oneshot::Sender<bool>,
) {
    tokio::spawn(async move {
        let Some(session) = mac.next_session().await else { return };
        let first = session.first;
        let events = SessionEvents {
            backend: mac.events(),
            session_id: first.session_id.clone(),
            session: session.events,
        };
        let _ = offered.send(());
        answer.notified().await;
        let options = DialOptions {
            include_loopback: true,
            // The proof is that the answer ends on the phone's word, long before this.
            timeout: Duration::from_secs(20),
            ..DialOptions::default()
        };
        let connected = dial::answer(&mac, first, events, &options, LinkConfig::default()).await;
        let _ = outcome.send(connected.is_ok());
    });
}

fn cancelled(error: &CmuxMobileError) -> bool {
    matches!(error, CmuxMobileError::Refused { code, .. } if code == cmux_mobile_link_ffi::CANCELLED)
}

/// The phone gives a dial up while the Mac's answer is still to come: the dial ends at once as
/// cancelled, and the Mac's answer, when it runs, brings no link up.
async fn a_dial_given_up_makes_no_link(transport: Transport) {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let mac_id = uuid::Uuid::new_v4().to_string();
    let (offered_tx, offered) = oneshot::channel();
    let (outcome_tx, outcome) = oneshot::channel();
    let answer = Arc::new(Notify::new());
    spawn_slow_mac(
        SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap(),
        offered_tx,
        Arc::clone(&answer),
        outcome_tx,
    );
    let pool = WarmPool::new();
    let cancel = DialCancel::new();
    let dialing = {
        let (request, cancel) = (request(&server, &mac_id, transport), cancel.clone());
        tokio::spawn(async move { pool.connect_cancellable(request, None, cancel).await })
    };
    tokio::time::timeout(Duration::from_secs(10), offered)
        .await
        .expect("the Mac never got the phone's first signal")
        .unwrap();
    cancel.cancel();
    let result = tokio::time::timeout(Duration::from_secs(2), dialing)
        .await
        .expect("the dial the phone gave up is still running 2 s later")
        .unwrap();
    let error = result.err().expect("a dial given up returned a link");
    assert!(cancelled(&error), "{error:?}");
    // The Mac's answer runs now, as it does when it was slower than the phone's patience.
    answer.notify_one();
    let up = tokio::time::timeout(Duration::from_secs(10), outcome)
        .await
        .expect("the Mac's answer to a dial the phone gave up was still running 10 s later")
        .unwrap();
    assert!(!up, "the Mac brought a link up for a dial the phone gave up");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_wireguard_dial_given_up_makes_no_link() {
    a_dial_given_up_makes_no_link(Transport::WireGuard).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_webrtc_dial_given_up_makes_no_link() {
    a_dial_given_up_makes_no_link(Transport::WebRtc).await;
}

/// A dial given up before it started sends the Mac nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_dial_given_up_before_it_starts_sends_no_offer() {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let mac_id = uuid::Uuid::new_v4().to_string();
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap();
    let cancel = DialCancel::new();
    cancel.cancel();
    let result = tokio::time::timeout(
        Duration::from_secs(2),
        WarmPool::new().connect_cancellable(request(&server, &mac_id, Transport::WireGuard), None, cancel),
    )
    .await
    .expect("a dial given up before it started is still running 2 s later");
    let error = result.err().expect("a dial given up returned a link");
    assert!(cancelled(&error), "{error:?}");
    // The service delivers in order: a signal sent before this would be here by now.
    let offer = tokio::time::timeout(Duration::from_millis(500), mac.next_session()).await;
    assert!(offer.is_err(), "the Mac was sent an offer for a dial given up before it started");
}

/// A dial nobody gave up is untouched: the same call brings the link up.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_dial_not_given_up_connects() {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let mac_id = uuid::Uuid::new_v4().to_string();
    let (offered_tx, _offered) = oneshot::channel();
    let (outcome_tx, outcome) = oneshot::channel();
    let answer = Arc::new(Notify::new());
    answer.notify_one();
    spawn_slow_mac(
        SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap(),
        offered_tx,
        answer,
        outcome_tx,
    );
    let cancel = DialCancel::new();
    let handle = tokio::time::timeout(
        Duration::from_secs(20),
        WarmPool::new().connect_cancellable(
            request(&server, &mac_id, Transport::WireGuard),
            None,
            cancel.clone(),
        ),
    )
    .await
    .expect("the dial timed out")
    .expect("connect");
    assert!(tokio::time::timeout(Duration::from_secs(10), outcome).await.unwrap().unwrap());
    // Giving up a dial that already returned its link closes nothing.
    cancel.cancel();
    assert!(handle.ping().await.is_ok());
    handle.close();
}
