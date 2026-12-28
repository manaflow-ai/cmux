//! A request that may go only to a peer that listed a feature is sent on the link that listed it
//! (`Peer::lists_on`): after a reconnect to an older build it fails instead of reaching that build
//! (review of #26747: a held prompt checked against a peer that holds it, then sent to a
//! reconnected one that would run it unapproved).

use super::*;
use futures_util::FutureExt;

fn listing(peer: &Peer, features: &[&str]) {
    *peer.features.lock_or_recover() = features.iter().map(|f| (*f).to_owned()).collect();
}

fn open_link() -> (Arc<Peer>, mpsc::Receiver<Outbound>) {
    let (tx, _rx) = mpsc::channel(8);
    let peer = Peer::new("p", "ws://127.0.0.1:9", None, None, tx);
    peer.connected.store(true, Ordering::SeqCst);
    peer.open.store(true, Ordering::SeqCst);
    let out = peer.out_rx.try_lock().unwrap().take().unwrap();
    (peer, out)
}

#[tokio::test]
async fn pinned_requests_never_reach_an_old_peer_or_accept_an_unknown_mode() {
    let (peer, mut out) = open_link();
    listing(&peer, &["trustGate", "sessionForkRetarget"]);
    for method in [
        method::SESSION_NEW,
        method::SESSION_SET_MODEL,
        method::SESSION_FORK,
        method::ACP_SESSION_FORK,
    ] {
        for mode in ["free", "free_zdr", "zdr"] {
            let params = json!({"_meta": {"acpmux": {"inferenceMode": mode}}});
            let error = peer.request(method, params).now_or_never().unwrap().unwrap_err();
            assert_eq!(error.data.unwrap()["reason"], "peerFeature.unsupported", "{method}");
        }
    }
    listing(&peer, &[crate::session_env::inference::FIELD]);
    for mode in [json!("automatic"), Value::Null, json!(true)] {
        let params = json!({"_meta": {"acpmux": {"inferenceMode": mode}}});
        let error = peer.request(method::SESSION_NEW, params).now_or_never().unwrap().unwrap_err();
        assert_eq!(error.code, -32602);
    }
    assert!(out.try_recv().is_err());
    assert_eq!(peer.pending_requests().await, 0);
}

#[tokio::test]
async fn a_pinned_start_cannot_switch_links_during_admission() {
    let (peer, mut out) = open_link();
    listing(&peer, &[crate::session_env::inference::FIELD]);
    let link = peer.link_epoch();
    let params = json!({"_meta": {"acpmux": {"inferenceMode": "free_zdr"}}});
    // Hold registration until the request has checked the first link's handshake.
    let busy = peer.pending.lock().await;
    let start = peer.request(method::SESSION_NEW, params.clone());
    tokio::pin!(start);
    assert!((&mut start).now_or_never().is_none());
    peer.link_ended();
    listing(&peer, &["trustGate"]);
    drop(busy);
    let error = start.await.unwrap_err();
    assert_eq!(error.data.unwrap()["reason"], "peer_unreachable");

    // A caller's earlier trust decision cannot be transferred even to a capable new peer.
    listing(&peer, &[crate::session_env::inference::FIELD]);
    let error = peer.request_on(method::SESSION_NEW, params, Some(link)).await.unwrap_err();
    assert_eq!(error.data.unwrap()["reason"], "peer_unreachable");
    assert!(out.try_recv().is_err());
    assert_eq!(peer.pending_requests().await, 0);
}

#[tokio::test]
async fn the_negotiated_link_keeps_the_choice_and_legacy_starts_need_no_feature() {
    let (peer, mut out) = open_link();
    for mode in [None, Some("free"), Some("free_zdr"), Some("zdr")] {
        let mut params = json!({"_meta": {"acpmux": {"harness": "cmux"}}});
        if let Some(mode) = mode {
            listing(&peer, &[crate::session_env::inference::FIELD]);
            params["_meta"]["acpmux"]["inferenceMode"] = json!(mode);
        }
        let start = peer.request(method::SESSION_NEW, params.clone());
        tokio::pin!(start);
        assert!((&mut start).now_or_never().is_none());
        let sent = out.try_recv().expect("a start on the negotiated link");
        assert_eq!(sent.epoch, peer.link_epoch());
        let message: Value = serde_json::from_str(&sent.line).unwrap();
        assert_eq!(message["params"], params);
        let pending = peer.pending.lock().await.remove(&sent.key.unwrap()).unwrap();
        pending.send(Ok(json!({"sessionId": "new"}))).unwrap();
        assert_eq!(start.await.unwrap()["sessionId"], "new");
    }
}

#[tokio::test]
async fn a_request_bound_to_a_feature_never_goes_to_a_reconnected_link_without_it() {
    let (tx, _rx) = mpsc::channel(8);
    let peer = Peer::new("p", "ws://127.0.0.1:9", None, None, tx);
    peer.connected.store(true, Ordering::SeqCst);
    let feature = crate::author::QUEUE_APPROVAL_FEATURE;
    listing(&peer, &["trustGate", feature]);
    let on = peer.lists_on(feature).expect("link A lists it");

    // Link A ends: the list goes with it, and until the next handshake nothing is listed.
    peer.link_ended();
    assert_eq!(peer.lists_on(feature), None, "a link that ended still lists it");
    // Link B is an older build.
    listing(&peer, &["trustGate"]);
    assert_eq!(peer.lists_on(feature), None);

    let sent = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        peer.request_on(method::SESSION_PROMPT, json!({"sessionId": "far-1"}), Some(on)),
    )
    .await
    .expect("a request on an ended link fails at once");
    assert!(sent.is_err(), "the held prompt went out on the reconnected link: {sent:?}");
    assert_eq!(peer.pending_requests().await, 0, "no entry left behind");
}
