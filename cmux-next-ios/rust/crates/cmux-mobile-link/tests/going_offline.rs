//! A Mac says why it lets go (PROTOCOL.md "Why a Mac is offline") and waits, bounded, for the
//! backend to keep it, so phones can say "cmux isn't open", "asleep", "iPhone connections are
//! off" or "signed out" instead of "offline".

use std::time::{Duration, Instant};

use cmux_mobile_link::SignalingClient;
use cmux_mobile_link::signaling::OfflineNote;
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};

async fn mac(server: &FakeSignaling) -> (SignalingClient, String) {
    let device = uuid::Uuid::new_v4().to_string();
    let client = SignalingClient::connect(&server.base_url, "user:alice", "team", &device).await.unwrap();
    (client, device)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_backend_keeps_the_reason_before_the_mac_lets_go() {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    for reason in ["quit", "sleep", "connections_off", "signed_out"] {
        let (client, device) = mac(&server).await;
        let note = client.going_offline(reason, Duration::from_secs(5)).await;
        assert_eq!(note, OfflineNote::Noted(reason.to_owned()));
        assert_eq!(server.offline_said(&device), [reason]);
        // The socket stays open: a sleeping Mac's stays half open, a quitting one closes as it exits.
        assert!(client.closed_reason().is_none());
        // Only a Mac going to sleep stops saying it is awake: a quit that waits on the person, or a
        // hostd about to stop, keeps its application ping (the service hides those reasons while open).
        assert_eq!(client.sends_app_ping(), reason != "sleep", "{reason}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_word_the_backend_does_not_know_is_not_kept() {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let (client, _) = mac(&server).await;
    assert_eq!(client.going_offline("lunch", Duration::from_secs(5)).await, OfflineNote::NotKept);
}

/// A Worker that predates `going_offline` refuses the frame type with a session-less
/// `bad_request`: the wait ends at once, and that refusal reaches no dial as an error.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_older_worker_ends_the_wait_at_once_and_fails_no_dial() {
    let server =
        FakeSignaling::start(FakeOptions { refuse_going_offline: true, ..FakeOptions::default() }).await;
    let (client, _) = mac(&server).await;
    let mut events = client.events();
    let started = Instant::now();
    assert_eq!(client.going_offline("quit", Duration::from_secs(5)).await, OfflineNote::NotKept);
    assert!(started.elapsed() < Duration::from_secs(2), "waited {:?}", started.elapsed());
    while let Ok(event) = events.try_recv() {
        assert!(
            !matches!(event, cmux_mobile_link::signaling::SignalingEvent::Error { .. }),
            "the refusal reached the socket's listeners as an error: {event:?}"
        );
    }
}

/// The wait is bounded: a quit has a deadline, so a backend that never answers costs at most the wait.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_backend_that_never_answers_costs_only_the_wait() {
    let server =
        FakeSignaling::start(FakeOptions { ignore_going_offline: true, ..FakeOptions::default() }).await;
    let (client, device) = mac(&server).await;
    let started = Instant::now();
    assert_eq!(client.going_offline("quit", Duration::from_millis(250)).await, OfflineNote::TimedOut);
    let waited = started.elapsed();
    assert!(waited >= Duration::from_millis(250) && waited < Duration::from_secs(2), "waited {waited:?}");
    assert_eq!(server.offline_said(&device), ["quit"]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_closed_socket_says_nothing() {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let (client, device) = mac(&server).await;
    let mut events = client.events();
    server.kick(&device);
    tokio::time::timeout(Duration::from_secs(5), async {
        while !matches!(events.recv().await, Ok(cmux_mobile_link::signaling::SignalingEvent::Disconnected(_)))
        {
        }
    })
    .await
    .expect("the socket closes");
    assert_eq!(client.going_offline("quit", Duration::from_secs(5)).await, OfflineNote::Closed);
}
