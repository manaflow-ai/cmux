#![cfg(acpmux_tests_hub)]
//! A delivery a peer took and may have lost with its disk (`Delivery::open_on_peer`) against the
//! outbox's retention (review of #37284 at af36583c, F2).

use super::outbox::*;
use serde_json::json;

const DAY_MS: u64 = 24 * 60 * 60 * 1000;

/// A delivery handed over `age_ms` ago, in `state`, open on its peer or not.
fn delivery(id: &str, age_ms: u64, state: &str, open: bool) -> Delivery {
    let at = crate::store::now_ms() - age_ms;
    serde_json::from_value(json!({
        "id": id,
        "target": "b/moved",
        "request": {"sessionId": "b/moved", "_meta": {"acpmux": {"promptId": format!("p-{id}")}}},
        "state": state,
        "openOnPeer": open,
        "createdAt": at,
        "updatedAt": at,
    }))
    .unwrap()
}

/// Its machine went away and stays offline past a day: the delivery the peer took is kept open
/// for its redelivery, while a settled one of the same age goes as before.
#[test]
fn an_open_delivery_outlives_a_day_with_its_peer_offline() {
    let outbox = Outbox::default();
    outbox.add(delivery("open", DAY_MS + 60 * 60 * 1000, "delivered", true)).unwrap();
    outbox.add(delivery("settled", DAY_MS + 60 * 60 * 1000, "delivered", false)).unwrap();
    // Any change runs the retention.
    outbox.add(delivery("new", 0, "queued", false)).unwrap();
    outbox.update("new", |d| d.attempts += 1);
    let open: Vec<String> = outbox.open_on_peers().into_iter().map(|d| d.id).collect();
    assert_eq!(open, ["open"], "the open delivery was pruned");
    assert!(outbox.get("settled").is_none(), "a settled delivery past its day stays");
}

/// cosmic-gray, 2026-11-22: 3,696 open deliveries had no proof and an answer `duplicate`, each
/// sent again on every link of its peer for up to 30 days (one 1,152 times in 215 h). A prompt
/// that went into an inbox digest or a steered turn has no record of its own prompt id there, so
/// no proof ever comes; its peer answers each resend with the same final outcome. That answer
/// closes it, delivered.
#[test]
fn a_duplicate_answered_with_its_final_outcome_closes_without_a_proof() {
    use super::open_delivery::{Again, after_again, done_on_peer, final_duplicate};
    // The shapes the outbox held, by their count there.
    let inbox = json!({"stopReason": "end_turn", "_meta": {"acpmux": {
        "duplicate": true, "inbox": true, "promptId": "p", "turnId": "t", "turnSeq": 3}}});
    let ledger = json!({"stopReason": "end_turn", "_meta": {"acpmux": {
        "duplicate": true, "promptId": "p", "turnId": "t", "status": "completed"}}});
    let steered = json!({"stopReason": "steered", "_meta": {"acpmux": {
        "duplicate": true, "inbox": true, "promptId": "p", "steer": true, "turnId": "t"}}});
    let withdrawn = json!({"stopReason": "cancelled", "_meta": {"acpmux": {
        "duplicate": true, "promptId": "p", "turnId": "t", "status": "withdrawn"}}});
    for answer in [&inbox, &ledger, &steered, &withdrawn] {
        assert!(final_duplicate(answer), "{answer}");
    }
    // Not final: still running in a turn it joined, cut by a crash, or a first acceptance.
    let joined = json!({"duplicate": true, "promptId": "p", "queued": false, "turnId": "t"});
    let cut = json!({"stopReason": null, "_meta": {"acpmux": {
        "duplicate": true, "promptId": "p", "turnId": "t", "status": "interrupted"}}});
    let fresh =
        json!({"stopReason": "end_turn", "_meta": {"acpmux": {"promptId": "p", "turnId": "t"}}});
    for answer in [&joined, &cut, &fresh] {
        assert!(!final_duplicate(answer), "{answer}");
    }

    let mut d = delivery("dup", 0, "delivered", true);
    d.accepted = Some(joined.clone());
    assert!(!done_on_peer(&d), "a joined turn still running stays open");
    assert!(!after_again(&mut d, Again::Taken(joined)), "answered the same: still open");
    assert!(d.open_on_peer);
    // The next link's resend finds the turn ended.
    assert!(after_again(&mut d, Again::Taken(inbox.clone())), "its final outcome settles it");
    assert!(!d.open_on_peer, "closed");
    assert_eq!(d.state, State::Delivered);

    // Read back from disk already answered so: closed by the next link without a resend.
    let outbox = Outbox::default();
    let mut kept = delivery("kept", 0, "delivered", true);
    kept.accepted = Some(inbox);
    assert!(done_on_peer(&kept));
    outbox.add(kept).unwrap();
    outbox.update("kept", super::open_delivery::release);
    assert!(outbox.open_on_peers().is_empty(), "nothing left open to send again");
}

/// A proven delivery keeps its proof's path: a final duplicate answer does not short it.
#[test]
fn a_proven_delivery_is_not_closed_by_a_duplicate_answer() {
    use super::open_delivery::done_on_peer;
    let mut d = delivery("proven", 0, "delivered", true);
    d.accepted = Some(json!({"stopReason": "end_turn", "_meta": {"acpmux": {
        "duplicate": true, "promptId": "p", "turnId": "t", "status": "completed"}}}));
    d.proof = Some(Proof {
        records: vec![json!({"seq": 1, "kind": "queued"})].into(),
        link: (1, 0),
        incarnation: String::new(),
        since: 0,
    });
    assert!(!done_on_peer(&d));
}

/// Leo's Mac, 2026-11-29: acpmux at 651% CPU, threads waiting on the outbox's book while a
/// restore's `proofs_past` cloned every open delivery, proof records and all, to keep one
/// peer's. Only that peer's proofs of a listed row leave the book now.
#[test]
fn proofs_for_one_peer_clone_only_that_peers_open_deliveries() {
    use super::open_delivery::{Since, proofs_past};
    let outbox = Outbox::default();
    let open = |id: &str, peer: &str| {
        let mut d = delivery(id, 0, "delivered", true);
        d.pin = Some(Pin { peer: peer.into(), session: "s".into(), generation: 7, link: (1, 0) });
        d.proof = Some(Proof {
            records: vec![json!({"seq": 5, "kind": "queued"}), json!({"seq": 6, "kind": "ended"})]
                .into(),
            link: (1, 0),
            incarnation: String::new(),
            since: 0,
        });
        d
    };
    for i in 0..500 {
        outbox.add(open(&format!("other-{i}"), "other-peer")).unwrap();
    }
    outbox.add(open("mine", "peer")).unwrap();
    let rows = vec![("s".to_owned(), 7, 4)];
    let since: Since = [("s".to_owned(), (7, 0))].into();
    OPEN_CLONES.with(|c| c.set(0));
    let proofs = proofs_past(&outbox, "peer", &rows, &since);
    assert_eq!(proofs.get("s").map(Vec::len), Some(1), "the peer's proof still goes back");
    assert_eq!(OPEN_CLONES.with(std::cell::Cell::get), 1, "only the peer's delivery is cloned");
}

/// `take_proof` captures any journal record naming the prompt id, including non-rerunnable `inbox`
/// and `sender_claim` records. `step` rejects non-rerunnable proofs and routes them to
/// `Step::Again`; `done_on_peer` must agree so a final duplicate answer closes them instead of
/// leaving them unclosable until `OPEN_ON_PEER_FOR_MS`.
#[test]
fn an_open_delivery_with_non_rerunnable_inbox_proof_closes_on_final_duplicate() {
    use super::open_delivery::{Again, Step, after_again, done_on_peer, step};
    let inbox_final = json!({"stopReason": "end_turn", "_meta": {"acpmux": {
        "duplicate": true, "inbox": true, "promptId": "p-inbox", "turnId": "t1"}}});
    let steered_final = json!({"stopReason": "steered", "_meta": {"acpmux": {
        "duplicate": true, "inbox": true, "promptId": "p-inbox", "steer": true, "turnId": "t1"}}});
    let interrupted = json!({"stopReason": null, "_meta": {"acpmux": {
        "duplicate": true, "inbox": true, "promptId": "p-inbox", "status": "interrupted"}}});

    let mut d = delivery("inbox", 0, "delivered", true);
    d.pin = Some(Pin { peer: "p".into(), session: "s".into(), generation: 7, link: (1, 0) });
    d.proof = Some(Proof {
        records: vec![
            json!({"seq": 10, "kind": "inbox", "msg": {"promptId": "p-inbox"}}),
            json!({"seq": 11, "kind": "sender_claim", "msg": {"promptId": "p-inbox"}}),
        ]
        .into(),
        link: (1, 0),
        incarnation: String::new(),
        since: 0,
    });
    assert_eq!(step(&d, d.created_at, (1, 1), &Default::default()), Step::Again);

    d.accepted = Some(interrupted);
    assert!(!done_on_peer(&d), "interrupted is still not a final duplicate");

    d.accepted = Some(steered_final);
    assert!(done_on_peer(&d), "non-rerunnable inbox proof must not block done_on_peer");

    d.accepted = None;
    assert!(after_again(&mut d, Again::Taken(inbox_final)), "final duplicate settles it");
    assert!(!d.open_on_peer, "closed");
    assert!(d.proof.is_none(), "non-rerunnable proof cleared on release");
    assert_eq!(d.state, State::Delivered);
}

/// A sweep closes open deliveries that already hold a final duplicate answer (for example, loaded
/// from disk after a peer went away or after a non-rerunnable `inbox` proof previously prevented
/// release) as delivered rather than failing them as `open_lapsed`.
#[test]
fn sweep_closes_already_final_duplicate_open_deliveries_instead_of_lapsing_them() {
    let outbox = Outbox::default();
    let mut done = delivery("done", OPEN_ON_PEER_FOR_MS + 1_000, "delivered", true);
    done.proof = Some(Proof {
        records: vec![json!({"seq": 5, "kind": "inbox", "msg": {"promptId": "p-done"}})].into(),
        link: (1, 0),
        incarnation: String::new(),
        since: 0,
    });
    done.accepted = Some(json!({"stopReason": "end_turn", "_meta": {"acpmux": {
        "duplicate": true, "inbox": true, "promptId": "p-done", "turnId": "t1"}}}));

    let genuinely_lapsed = delivery("lapsed", OPEN_ON_PEER_FOR_MS + 1_000, "delivered", true);

    outbox.add(done).unwrap();
    outbox.add(genuinely_lapsed).unwrap();
    outbox.add(delivery("trigger", 0, "queued", false)).unwrap();
    outbox.update("trigger", |d| d.attempts += 1);

    let closed = outbox.get("done").expect("released delivery stays for retention");
    assert_eq!(closed.state, State::Delivered);
    assert!(!closed.open_on_peer);
    assert!(closed.proof.is_none());
    assert!(closed.error.is_none());

    let lapsed = outbox.get("lapsed").expect("genuinely lapsed delivery is retained as failed");
    assert_eq!(lapsed.state, State::Failed);
    assert!(!lapsed.open_on_peer);
    assert_eq!(lapsed.status()["reason"], "open_lapsed");
}
