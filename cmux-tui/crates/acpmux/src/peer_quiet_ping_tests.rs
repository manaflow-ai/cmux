//! A quiet link pings each `quiet_ping_every` (2 s), a link in use each `ping_every` (500 ms),
//! and a dead link in use is found exactly as fast as before (`LinkTimings::quiet_ping_every`,
//! `Peer::link_quiet`). Each ping cost this daemon about 150 us of CPU: 6.2% idle CPU at 200
//! machines nobody used (sessions_scale, cmux#66462). Leo: "we need to improve cmux".

use super::*;
use std::sync::atomic::AtomicUsize;
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::{Message as Frame, protocol::Role};

/// A peer that answers the handshake (every request `{}`, its watch one chat) and each ping,
/// counting the pings, until `mute` is notified: then it reads nothing more and says nothing, its
/// socket still open (a host that died behind a live tunnel).
fn stand_in(
    mut server: WebSocketStream<tokio::io::DuplexStream>,
    pings: Arc<AtomicUsize>,
    mute: Arc<tokio::sync::Notify>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        loop {
            let frame = tokio::select! {
                () = mute.notified() => {
                    std::future::pending::<()>().await;
                    return;
                }
                frame = server.next() => frame,
            };
            let Some(Ok(frame)) = frame else { return };
            let text = match frame {
                Frame::Ping(_) => {
                    pings.fetch_add(1, Ordering::SeqCst);
                    continue;
                }
                Frame::Text(text) => text,
                _ => continue,
            };
            let msg: Value = serde_json::from_str(&text).unwrap();
            let Some(id) = msg.get("id").cloned() else { continue };
            let result = if msg["method"] == method::MUX_WATCH {
                json!({"sessions": [{"sessionId": "m1", "name": "lane", "updatedAt": 5}]})
            } else {
                json!({})
            };
            let line = Message::ok(id, result).to_line();
            if server.send(Frame::Text(line.trim_end().to_owned().into())).await.is_err() {
                return;
            }
        }
    })
}

struct Linked {
    peer: Arc<Peer>,
    pings: Arc<AtomicUsize>,
    mute: Arc<tokio::sync::Notify>,
    serving: tokio::task::JoinHandle<Result<LinkEnd, String>>,
    _stand_in: tokio::task::JoinHandle<()>,
    _notices: tokio::task::JoinHandle<()>,
}

/// A ready link to [`stand_in`] with `quiet` as its quiet pace.
async fn linked(quiet: Option<Duration>) -> Linked {
    let (tx, mut notices) = mpsc::channel(64);
    let mut peer = Peer::new("p", "ws://127.0.0.1:9", None, None, tx);
    let timings = &mut Arc::get_mut(&mut peer).expect("only this test holds it").timings;
    timings.handshake = Duration::from_secs(3_600);
    timings.quiet_ping_every = quiet;
    let (ours, theirs) = tokio::io::duplex(1 << 16);
    let client = WebSocketStream::from_raw_socket(ours, Role::Client, None).await;
    let server = WebSocketStream::from_raw_socket(theirs, Role::Server, None).await;
    let (pings, mute) = (Arc::new(AtomicUsize::new(0)), Arc::new(tokio::sync::Notify::new()));
    let stand_in = stand_in(server, pings.clone(), mute.clone());
    let mut out_rx = peer.out_rx.lock().await.take().unwrap();
    let link = peer.clone();
    let serving = tokio::spawn(async move { link.serve(client, &mut out_rx).await });
    let (connected_tx, connected) = tokio::sync::oneshot::channel();
    let notices = tokio::spawn(async move {
        let mut connected_tx = Some(connected_tx);
        while let Some((_, _, notice)) = notices.recv().await {
            if matches!(notice, PeerNotice::Connected)
                && let Some(tx) = connected_tx.take()
            {
                let _ = tx.send(());
            }
        }
    });
    tokio::time::timeout(Duration::from_secs(10), connected).await.unwrap().unwrap();
    assert!(peer.link().is_ready());
    Linked { peer, pings, mute, serving, _stand_in: stand_in, _notices: notices }
}

/// The pings the stand-in reads over `window`.
async fn pings_over(link: &Linked, window: Duration) -> usize {
    let before = link.pings.load(Ordering::SeqCst);
    tokio::time::sleep(window).await;
    link.pings.load(Ordering::SeqCst) - before
}

/// How long after the stand-in goes mute the link ends, and why.
async fn mute_until_drop(link: Linked) -> (Duration, String) {
    let muted = tokio::time::Instant::now();
    link.mute.notify_one();
    let ended = tokio::time::timeout(Duration::from_secs(30), link.serving)
        .await
        .expect("a dead link ends")
        .unwrap()
        .expect_err("the link ends with why");
    (muted.elapsed(), ended)
}

const QUIET: Option<Duration> = Some(Duration::from_secs(2));

/// Unused past `QUIET_AFTER`, a link pings a quarter as often; attached, at once as before.
#[tokio::test(start_paused = true)]
async fn a_quiet_link_pings_each_2_s_and_one_in_use_each_500_ms() {
    let link = linked(QUIET).await;
    tokio::time::sleep(crate::peer::demand::QUIET_AFTER + Duration::from_secs(3)).await;
    let quiet = pings_over(&link, Duration::from_secs(60)).await;
    assert!((28..=32).contains(&quiet), "a quiet link pinged {quiet} times in 60 s, not ~30");
    // A chat of it attached: the link is in use.
    link.peer.mark_attached("m1");
    tokio::time::sleep(Duration::from_secs(3)).await;
    let busy = pings_over(&link, Duration::from_secs(60)).await;
    assert!(busy >= 115, "a link in use pinged {busy} times in 60 s, not ~120");
    link.serving.abort();
}

/// Off (`ACPMUX_PEER_QUIET_PING_MS=0`), every link pings each 500 ms, as before this pace.
#[tokio::test(start_paused = true)]
async fn quiet_pings_off_keeps_every_link_at_500_ms() {
    let link = linked(None).await;
    tokio::time::sleep(crate::peer::demand::QUIET_AFTER + Duration::from_secs(3)).await;
    let pings = pings_over(&link, Duration::from_secs(60)).await;
    assert!(pings >= 115, "{pings}");
    link.serving.abort();
}

/// A dead link in use is found exactly when it was before the quiet pace: the same instant,
/// with the pace on and off (the brief: "keep liveness detection for active links at its
/// current latency").
#[tokio::test(start_paused = true)]
async fn a_dead_link_in_use_is_found_as_fast_as_without_the_quiet_pace() {
    let mut took = vec![];
    for quiet in [None, QUIET] {
        let link = linked(quiet).await;
        link.peer.mark_attached("m1");
        tokio::time::sleep(crate::peer::demand::QUIET_AFTER + Duration::from_millis(3_210)).await;
        let budget = link.peer.timings.silence_budget();
        let (after, why) = mute_until_drop(link).await;
        assert!(why.contains("stopped answering"), "{why}");
        assert!(after <= budget + Duration::from_millis(100), "{after:?}");
        took.push(after);
    }
    assert_eq!(took[0], took[1], "detection moved: off {:?}, on {:?}", took[0], took[1]);
}

/// A quiet link that dies is found within its quiet pace past the budget (2 s + 2 s at the
/// defaults, 1.5 s later than a link in use at worst), never cut while it answers.
#[tokio::test(start_paused = true)]
async fn a_dead_quiet_link_is_found_within_its_pace_past_the_budget() {
    for offset in [0, 700, 1_400, 1_900] {
        let link = linked(QUIET).await;
        tokio::time::sleep(
            crate::peer::demand::QUIET_AFTER + Duration::from_millis(5_000 + offset),
        )
        .await;
        assert!(!link.serving.is_finished(), "a quiet link that answers is kept");
        let budget = link.peer.timings.silence_budget();
        let (after, why) = mute_until_drop(link).await;
        assert!(why.contains("stopped answering"), "{why}");
        assert!(after <= budget + Duration::from_millis(2_100), "offset {offset}: {after:?}");
    }
}

/// A request on a quiet link that died is checked as on a link in use: its ping goes out with
/// it, and the link drops within `NETWORK_PROBE` of the request.
#[tokio::test(start_paused = true)]
async fn a_request_on_a_dead_quiet_link_drops_it_within_2_s() {
    for offset in [0, 700, 1_400, 1_900] {
        let link = linked(QUIET).await;
        tokio::time::sleep(
            crate::peer::demand::QUIET_AFTER + Duration::from_millis(5_000 + offset),
        )
        .await;
        link.mute.notify_one();
        let asked = tokio::time::Instant::now();
        let peer = link.peer.clone();
        peer.out
            .try_send(Outbound { epoch: peer.link_epoch(), key: None, line: "{}".into() })
            .unwrap();
        let ended = tokio::time::timeout(Duration::from_secs(10), link.serving)
            .await
            .expect("the link ends")
            .unwrap()
            .expect_err("the link ends with why");
        assert!(
            ended.contains("stopped answering") || ended.contains("after a request"),
            "{ended}"
        );
        let took = asked.elapsed();
        assert!(
            took <= crate::peer::network::NETWORK_PROBE + Duration::from_millis(100),
            "offset {offset}: {took:?}"
        );
    }
}
