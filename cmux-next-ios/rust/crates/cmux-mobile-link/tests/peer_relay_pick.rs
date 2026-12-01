//! RFD 0142 T-d: the dial's peer relay pick, end to end over hub presence and real loopback
//! legs. One test: the switch is process-wide.
//!
//! Prints `peer_relay_pick:` lines: the pick's cost with the switch off and on, and under
//! concurrent load (the duress number).

use std::time::{Duration, Instant};

use cmux_mobile_link::egress::Egress;
use cmux_mobile_link::peer_relay::{self, PeerRelayBook, PeerRelayOffer, RelayChoice};
use cmux_mobile_link::signaling::{MacPresence, SignalPayload};

const OWNER: &str = "user-1";
const PHONE: &str = "phone";
const MAC: &str = "mac";

fn presence(device: &str, offer: Option<PeerRelayOffer>) -> MacPresence {
    MacPresence {
        device_id: device.into(),
        name: device.into(),
        online: true,
        last_seen_at: None,
        owner_user_id: Some(OWNER.into()),
        peer_relay: offer,
        ..Default::default()
    }
}

fn offer(device: &str, url: &str, user: &str) -> PeerRelayOffer {
    PeerRelayOffer {
        device_id: device.into(),
        user_id: user.into(),
        url: url.into(),
        at_ms: peer_relay::now_ms(),
        ..Default::default()
    }
}

async fn listener() -> (tokio::net::TcpListener, u16) {
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    (l, port)
}

async fn pick(book: &PeerRelayBook, pop: &str) -> (RelayChoice, Duration) {
    let egress = Egress::default();
    let started = Instant::now();
    let choice = peer_relay::pick_for_dial(book, PHONE, MAC, pop, peer_relay::now_ms(), |url| {
        let egress = egress.clone();
        async move { peer_relay::connect_ms(&url, &egress, peer_relay::PROBE_CAP).await }
    })
    .await;
    (choice, started.elapsed())
}

fn median(mut v: Vec<Duration>) -> Duration {
    v.sort();
    v[v.len() / 2]
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_dial_picks_a_settled_same_owner_peer_only_with_the_switch_on() {
    // Keep the listeners alive: a connect to them succeeds at once.
    let (_pop_l, pop_port) = listener().await;
    let (_vm_l, vm_port) = listener().await;
    let pop = format!("http://127.0.0.1:{pop_port}");
    let vm = format!("http://127.0.0.1:{vm_port}");
    // The PoP is far (40 ms), the same-user VM near (loopback).
    peer_relay::shape_leg(Some(("127.0.0.1", pop_port, Duration::from_millis(40))));
    peer_relay::set_settle_ms(Some(0));

    let mut book = PeerRelayBook::default();
    book.presence(&presence(MAC, None));
    book.presence(&presence("vm", Some(offer("vm", &vm, OWNER))));
    book.presence(&presence("stranger", Some(offer("stranger", &vm, "user-2"))));

    // Off: Pop, nothing timed, the cue names nothing.
    peer_relay::set_enabled(Some(false));
    let mut off = Vec::new();
    for _ in 0..20 {
        let (choice, took) = pick(&book, &pop).await;
        assert_eq!(choice, RelayChoice::Pop);
        assert!(peer_relay::named(&choice).is_none());
        off.push(took);
    }
    assert!(median(off.clone()) < Duration::from_millis(1), "off must time nothing: {off:?}");
    assert_eq!(peer_relay::adopt(&book, PHONE, MAC, Some("vm"), peer_relay::now_ms()), RelayChoice::Pop);
    let cue = serde_json::to_value(SignalPayload::WgRelay { peer_relay: None, relay_url: None }).unwrap();
    assert!(cue.get("peerRelay").is_none(), "off: the cue is byte-for-byte the old one: {cue}");

    // On: the near VM, and the Mac adopts the same one from its own book.
    peer_relay::set_enabled(Some(true));
    let mut on = Vec::new();
    for _ in 0..20 {
        let (choice, took) = pick(&book, &pop).await;
        assert_eq!(choice, RelayChoice::Peer { device_id: "vm".into(), url: vm.clone() });
        on.push(took);
    }
    let picked = RelayChoice::Peer { device_id: "vm".into(), url: vm.clone() };
    assert_eq!(peer_relay::named(&picked).as_deref(), Some("vm"));
    assert_eq!(peer_relay::adopt(&book, PHONE, MAC, Some("vm"), peer_relay::now_ms()), picked);
    // A name the Mac never heard, or another user's, is the PoP.
    assert_eq!(peer_relay::adopt(&book, PHONE, MAC, Some("ghost"), peer_relay::now_ms()), RelayChoice::Pop);
    assert_eq!(
        peer_relay::adopt(&book, PHONE, MAC, Some("stranger"), peer_relay::now_ms()),
        RelayChoice::Pop
    );
    assert!(median(on.clone()) < peer_relay::PROBE_CAP, "{on:?}");

    // On, but the PoP is as near as the VM: margins keep the PoP.
    peer_relay::shape_leg(None);
    assert_eq!(pick(&book, &pop).await.0, RelayChoice::Pop);
    // On, offer withdrawn over presence: the PoP, timing nothing.
    peer_relay::shape_leg(Some(("127.0.0.1", pop_port, Duration::from_millis(40))));
    let mut gone = book.clone();
    gone.presence(&presence("vm", None));
    let (choice, took) = pick(&gone, &pop).await;
    assert_eq!(choice, RelayChoice::Pop);
    assert!(took < Duration::from_millis(1));
    // On, offer not yet settled: the PoP.
    peer_relay::set_settle_ms(None);
    let mut fresh = PeerRelayBook::default();
    fresh.presence(&presence(MAC, None));
    fresh.presence(&presence("vm", Some(offer("vm", &vm, OWNER))));
    assert_eq!(pick(&fresh, &pop).await.0, RelayChoice::Pop);
    peer_relay::set_settle_ms(Some(0));

    // Duress: 64 dials pick at once, each its own task. A probe slowed past the PoP by the
    // load keeps the PoP (the safe answer); none may ever pick anything but the VM or the PoP.
    let book = std::sync::Arc::new(book);
    let started = Instant::now();
    let tasks: Vec<_> = (0..64)
        .map(|_| {
            let (book, pop) = (book.clone(), pop.clone());
            tokio::spawn(async move { pick(&book, &pop).await })
        })
        .collect();
    let mut picks = Vec::new();
    for task in tasks {
        picks.push(task.await.unwrap());
    }
    let wall = started.elapsed();
    let peers = picks.iter().filter(|(c, _)| *c == picked).count();
    let pops = picks.iter().filter(|(c, _)| *c == RelayChoice::Pop).count();
    let each = median(picks.iter().map(|(_, d)| *d).collect());
    println!(
        "peer_relay_pick: off median {:?}; on median {:?} (PoP leg shaped +40 ms, VM loopback); duress 64 concurrent: median {:?}, wall {:?}, {peers}/64 peer, {pops}/64 PoP",
        median(off.clone()),
        median(on.clone()),
        each,
        wall
    );
    assert_eq!(peers + pops, 64, "only the VM or the PoP, never another: {picks:?}");
    assert!(peers >= 48, "most dials still pick the VM under load: {peers}/64");
    assert!(wall < Duration::from_secs(2), "{wall:?}");
    peer_relay::set_enabled(None);
    peer_relay::set_settle_ms(None);
    peer_relay::shape_leg(None);
}
