//! The ssh listings' cost follows the peers and the clock, never the callers.

use super::*;
use std::sync::atomic::{AtomicUsize, Ordering};

fn down(name: &str, host: &str) -> Value {
    json!({"name": name, "url": format!("ssh://{host}"), "state": "offline"})
}

fn peers(n: usize) -> Vec<Value> {
    (0..n).map(|i| down(&format!("m{i}"), &format!("user@host{i}"))).collect()
}

/// A reader that counts its calls, fails for destinations in `dead`, and holds `hold` long.
fn reader(calls: Arc<AtomicUsize>, dead: &'static [&'static str], hold: Duration) -> Reader {
    Arc::new(move |destination, _deadline| {
        calls.fetch_add(1, Ordering::SeqCst);
        std::thread::sleep(hold);
        if dead.iter().any(|d| destination.ends_with(d)) {
            return Err("ssh: connect to host: Connection timed out".into());
        }
        Ok(vec![json!({"sessionId": format!("s-{destination}"), "name": "a"})])
    })
}

fn by_name(reply: &Value) -> HashMap<String, Value> {
    reply["peers"]
        .as_array()
        .expect("peers")
        .iter()
        .map(|p| (p["name"].as_str().expect("name").to_owned(), p.clone()))
        .collect()
}

/// 50 peers and 40 callers at once (a script polling `ls` from many sessions): one read per
/// destination, never one per caller. The fan-out this replaced read 40 x 50 = 2000.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn many_callers_read_each_peer_once() {
    let calls = Arc::new(AtomicUsize::new(0));
    let listings = SshListings::new(reader(calls.clone(), &[], Duration::from_millis(20)));
    let peers = Arc::new(peers(50));
    let asks = (0..40).map(|_| {
        let (listings, peers) = (listings.clone(), peers.clone());
        tokio::spawn(async move { listings.answer(&peers, Duration::from_secs(5)).await })
    });
    for reply in futures::future::join_all(asks).await {
        let reply = reply.expect("an answer");
        let peers = by_name(&reply);
        assert_eq!(peers.len(), 50);
        assert!(peers.values().all(|p| p["rows"].as_array().is_some_and(|r| r.len() == 1)));
    }
    assert_eq!(calls.load(Ordering::SeqCst), 50);
    // Asked again while fresh: no read at all.
    for _ in 0..20 {
        listings.answer(&peers, Duration::from_secs(5)).await;
    }
    assert_eq!(calls.load(Ordering::SeqCst), 50);
    assert_eq!(listings.started(), 50);
}

/// At most MAX_READS ssh at once, however many peers are down.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn reads_are_bounded_at_once() {
    let live = Arc::new(AtomicUsize::new(0));
    let most = Arc::new(AtomicUsize::new(0));
    let (l, m) = (live.clone(), most.clone());
    let listings = SshListings::new(Arc::new(move |_d, _deadline| {
        let now = l.fetch_add(1, Ordering::SeqCst) + 1;
        m.fetch_max(now, Ordering::SeqCst);
        std::thread::sleep(Duration::from_millis(15));
        l.fetch_sub(1, Ordering::SeqCst);
        Ok(Vec::new())
    }));
    listings.answer(&peers(24), Duration::from_secs(5)).await;
    assert!(most.load(Ordering::SeqCst) <= MAX_READS, "{} at once", most.load(Ordering::SeqCst));
}

/// An unreachable peer is read once per backoff, not once per call, and answers its last rows
/// marked stale; the reachable ones are not held up by it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn unreachable_peer_backs_off_and_answers_stale() {
    let calls = Arc::new(AtomicUsize::new(0));
    let listings = SshListings::new(reader(calls.clone(), &["host1"], Duration::ZERO));
    let peers = peers(3);
    // A first good read of every peer.
    listings.answer(&peers, Duration::from_secs(5)).await;
    assert_eq!(calls.load(Ordering::SeqCst), 3);
    // Its rows go past fresh: the next ask reads again, and host1 now fails.
    expire(&listings);
    let reply = listings.answer(&peers, Duration::from_secs(5)).await;
    assert_eq!(calls.load(Ordering::SeqCst), 6);
    let by = by_name(&reply);
    assert_eq!(by["m1"]["stale"], json!(true));
    assert!(by["m1"]["error"].as_str().is_some_and(|e| e.contains("timed out")));
    assert_eq!(by["m1"]["rows"][0]["stale"], json!(true));
    assert_eq!(by["m1"]["rows"][0]["via"], json!("ssh"));
    assert!(by["m0"].get("stale").is_none() && by["m0"].get("error").is_none());
    // Polled 30 times within its backoff: not read again.
    for _ in 0..30 {
        listings.answer(&peers, Duration::from_secs(5)).await;
    }
    assert_eq!(calls.load(Ordering::SeqCst), 6);
}

/// A caller is answered by its wait, whatever a hung peer's ssh does; the hung one says so.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hung_peer_does_not_hold_the_rest() {
    let calls = Arc::new(AtomicUsize::new(0));
    let c = calls.clone();
    let listings = SshListings::new(Arc::new(move |d, _deadline| {
        c.fetch_add(1, Ordering::SeqCst);
        if d.ends_with("host0") {
            std::thread::sleep(Duration::from_secs(2));
        }
        Ok(vec![json!({"sessionId": "s", "name": "a"})])
    }));
    let started = std::time::Instant::now();
    let reply = listings.answer(&peers(3), Duration::from_millis(300)).await;
    assert!(started.elapsed() < Duration::from_millis(1500));
    let by = by_name(&reply);
    assert!(by["m0"]["error"].as_str().is_some_and(|e| e.contains("still running")));
    assert!(by["m1"]["rows"].as_array().is_some());
    // A second caller joins the running read; it does not start another.
    listings.answer(&peers(3), Duration::ZERO).await;
    assert_eq!(calls.load(Ordering::SeqCst), 3);
}

/// Two peer names on one ssh login are one read; a connected peer is never read.
#[tokio::test]
async fn one_read_per_destination_and_none_for_connected() {
    let calls = Arc::new(AtomicUsize::new(0));
    let listings = SshListings::new(reader(calls.clone(), &[], Duration::ZERO));
    let peers = vec![
        down("a", "u@same"),
        down("b", "u@same"),
        json!({"name": "c", "url": "ssh://u@up", "state": "connected"}),
    ];
    let by = by_name(&listings.answer(&peers, Duration::from_secs(5)).await);
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(by.len(), 2);
    assert_eq!(by["b"]["rows"][0]["sessionId"], json!("b/s-u@same"));
}

#[test]
fn backoff_doubles_to_its_bound() {
    assert_eq!(backoff_ms(1), FAIL_MIN_MS);
    assert_eq!(backoff_ms(2), FAIL_MIN_MS * 2);
    assert_eq!(backoff_ms(40), FAIL_MAX_MS);
}

fn expire(listings: &SshListings) {
    for entry in listings.lock().values_mut() {
        entry.next_ms = 0;
    }
}
