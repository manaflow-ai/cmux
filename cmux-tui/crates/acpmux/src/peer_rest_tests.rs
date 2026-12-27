//! A peer whose machine said it is pausing (`far_rest.rs`): a paused Cloud machine is resumed by
//! any packet, so its link, its redial and its path probes send nothing until something here uses
//! the peer. All in ticked time.
//!
//! Before, an open link pinged a machine a person had paused every 0.5 to 2 s, and a link that
//! ended was redialed: each woke the machine, and the platform paused it again.

use super::*;
use crate::far_rest::FarRest;
use crate::peer_link::{Backoff, PeerState};
use crate::peer_paths::Via;
use std::sync::atomic::AtomicUsize;
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::{Message as Frame, protocol::Role};

const PAUSE: Duration = Duration::from_secs(10 * 60);

struct Linked {
    peer: Arc<Peer>,
    rest: Arc<FarRest>,
    /// Every frame the machine got, and the requests among them.
    frames: Arc<AtomicUsize>,
    asked: Arc<StdMutex<Vec<String>>>,
    serving: tokio::task::JoinHandle<Result<LinkEnd, String>>,
    _tasks: [tokio::task::JoinHandle<()>; 2],
}

/// A ready link to a machine that answers every ping and request.
async fn linked() -> Linked {
    let (tx, mut notices) = mpsc::channel(64);
    let mut peer = Peer::new("p", "ws://127.0.0.1:9", None, None, tx);
    Arc::get_mut(&mut peer).expect("only this test holds it").timings.handshake =
        Duration::from_secs(3_600);
    let rest = Arc::new(FarRest::default());
    peer.far_rest_override.set(rest.clone()).unwrap();
    let (ours, theirs) = tokio::io::duplex(1 << 16);
    let client = WebSocketStream::from_raw_socket(ours, Role::Client, None).await;
    let mut server = WebSocketStream::from_raw_socket(theirs, Role::Server, None).await;
    let (frames, asked) = (Arc::new(AtomicUsize::new(0)), Arc::<StdMutex<Vec<String>>>::default());
    let (seen, requests) = (frames.clone(), asked.clone());
    let machine = tokio::spawn(async move {
        while let Some(Ok(frame)) = server.next().await {
            seen.fetch_add(1, Ordering::SeqCst);
            let Frame::Text(text) = frame else { continue };
            let msg: Value = serde_json::from_str(&text).unwrap();
            let Some(id) = msg.get("id").cloned() else { continue };
            requests.lock_or_recover().push(msg["method"].as_str().unwrap_or("").to_owned());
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
    });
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
    Linked { peer, rest, frames, asked, serving, _tasks: [machine, notices] }
}

#[tokio::test(start_paused = true)]
async fn an_open_link_to_a_paused_machine_sends_nothing_until_a_request_wakes_it_once() {
    let link = linked().await;
    let frames = || link.frames.load(Ordering::SeqCst);
    let before = frames();
    tokio::time::sleep(PAUSE).await;
    let awake = frames() - before;
    println!("frames on an idle link in 10 min, no pause heard: {awake}");
    assert!(awake >= 200, "a machine that runs is pinged as before: {awake}");

    link.rest.pausing();
    tokio::time::sleep(Duration::from_millis(1)).await;
    let (before, asked) = (frames(), link.asked.lock_or_recover().len());
    tokio::time::sleep(PAUSE).await;
    assert_eq!(frames() - before, 0, "packets to a paused machine in 10 min");
    assert!(!link.serving.is_finished(), "its silence is not a dead link");
    assert_eq!(link.peer.state(), PeerState::Paused);
    assert_eq!(link.peer.summary()["link"], "paused");

    let started = tokio::time::Instant::now();
    link.peer.request(method::MUX_BRIEFS, json!({})).await.unwrap();
    assert!(started.elapsed() < Duration::from_millis(50), "{:?}", started.elapsed());
    let sent = link.asked.lock_or_recover()[asked..].to_vec();
    // The request goes first. Behind it, on the machine it woke, the link reads the health it
    // left out while it rested (`peer_health.rs`, once a minute).
    assert_eq!(sent[0], method::MUX_BRIEFS, "{sent:?}");
    assert!(sent.len() <= 2, "one request, one wake: {sent:?}");
    assert!(sent[1..].iter().all(|m| m == "_acpmux/host_health"), "{sent:?}");
    assert_eq!(link.peer.state(), PeerState::Connected);
    let before = frames();
    tokio::time::sleep(Duration::from_secs(60)).await;
    assert!(frames() > before, "it is pinged again once used");
    assert!(!link.serving.is_finished());
}

/// A machine that wakes from its request slowly keeps its link: the rest was no silence.
#[tokio::test(start_paused = true)]
async fn a_machine_that_says_it_is_back_is_pinged_again_on_the_same_link() {
    let link = linked().await;
    link.rest.pausing();
    tokio::time::sleep(PAUSE).await;
    link.rest.end();
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert_eq!(link.peer.state(), PeerState::Connected);
    assert!(!link.serving.is_finished(), "the pause does not count as silence");
}

fn undialed() -> (Arc<Peer>, Arc<FarRest>) {
    let (tx, rx) = mpsc::channel(1);
    drop(rx);
    let peer = Peer::new("p", "ws://127.0.0.1:9", None, None, tx);
    let rest = Arc::new(FarRest::default());
    peer.far_rest_override.set(rest.clone()).unwrap();
    (peer, rest)
}

/// A link that ends during the pause (the relay closed the circuit) is not redialed; the next ask
/// dials at once.
#[tokio::test(start_paused = true)]
async fn a_link_that_ends_during_the_pause_is_redialed_only_by_the_next_ask() {
    test_dial::refuse_all();
    let (peer, rest) = undialed();
    rest.pausing();
    let ended = peer.finish_link(Err("the circuit closed".into()), &mut Backoff::default());
    assert!(matches!(ended, Some(PeerNotice::Idle)), "a pause is no outage: {ended:?}");
    let run = tokio::spawn(peer.clone().run());
    tokio::time::sleep(PAUSE).await;
    assert_eq!(test_dial::attempts().len(), 0, "dials to a paused machine in 10 min");
    assert_eq!(peer.state(), PeerState::Paused);
    assert!(peer.idle_parked(), "a list is answered from its last-known rows");

    peer.want();
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(test_dial::attempts().len(), 1, "one ask, one dial, at once");
    assert!(!rest.resting() && !peer.idle_parked());
    peer.stop();
    run.await.unwrap();
    test_dial::clear();
}

/// A person asks for a machine whose link is down, and its note arrives before the dial: the ask is
/// still owed, and it is one dial. An ask a link served is not owed one.
#[tokio::test(start_paused = true)]
async fn an_ask_just_before_the_note_is_still_dialed() {
    test_dial::refuse_all();
    let (peer, rest) = undialed();
    peer.want();
    tokio::time::sleep(Duration::from_millis(1)).await;
    rest.pausing();
    let run = tokio::spawn(peer.clone().run());
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(test_dial::attempts().len(), 1, "the ask goes through");
    peer.stop();
    run.await.unwrap();
    test_dial::clear();

    let link = linked().await;
    link.peer.want();
    link.rest.pausing();
    assert!(!link.peer.ask_owed(), "its open link served it");
}

/// The machine came back by another device's hand: the peer dials again by itself.
#[tokio::test(start_paused = true)]
async fn a_machine_that_is_back_is_dialed_again() {
    test_dial::refuse_all();
    let (peer, rest) = undialed();
    rest.pausing();
    let run = tokio::spawn(peer.clone().run());
    tokio::time::sleep(PAUSE).await;
    assert_eq!(test_dial::attempts().len(), 0);
    assert!(rest.heard());
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(test_dial::attempts().len(), 1);
    peer.stop();
    run.await.unwrap();
    test_dial::clear();
}

/// The probe of each other path waits the pause out too.
#[tokio::test(start_paused = true)]
async fn no_path_of_a_paused_machine_is_probed() {
    let (peer, rest) = undialed();
    let mut stopped = peer.stop_changed.subscribe();
    let mut changed = peer.paths_changed.subscribe();
    rest.pausing();
    let waits = peer.wait_probe_idle(Via::Hub, crate::store::now_ms(), &mut stopped, &mut changed);
    tokio::pin!(waits);
    assert!(tokio::time::timeout(PAUSE, &mut waits).await.is_err(), "the probe dials");
    rest.end();
    assert_eq!(tokio::time::timeout(Duration::from_secs(1), waits).await.unwrap(), Some(true));
}
