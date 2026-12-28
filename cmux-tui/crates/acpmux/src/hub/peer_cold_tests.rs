use super::*;
use crate::peer::PeerNotice;
use crate::peer_link::COLD_AFTER_MS;

fn hub_at(dir: &std::path::Path) -> Arc<Hub> {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let store = crate::store::open(&cfg.store, dir).unwrap();
    Hub::new(cfg, store)
}

/// A peer that is registered but never runs: its link stays down.
fn add_idle_peer(hub: &Hub, name: &str) -> Arc<crate::peer::Peer> {
    let (tx, _rx) = tokio::sync::mpsc::channel(8);
    let peer = crate::peer::Peer::new(name, "ws://127.0.0.1:9", None, None, tx);
    hub.peers.lock().unwrap().insert(name.to_owned(), peer.clone());
    peer
}

fn row(id: &str, name: &str, status: &str) -> Value {
    json!({"sessionId": id, "name": name, "status": status, "turnCount": 1, "updatedAt": 5})
}

/// Peer `name` listed `rows`, then went down `down_for_ms` ago.
fn down_peer(hub: &Hub, name: &str, rows: Vec<Value>, down_for_ms: u64) -> Arc<crate::peer::Peer> {
    let peer = add_idle_peer(hub, name);
    hub.apply_peer_notice(name, peer.generation, PeerNotice::sessions_from_values(rows));
    let at = now_ms() - down_for_ms;
    peer.seed_cached_link(Some(at), Some(at), None);
    hub.apply_peer_notice(name, peer.generation, PeerNotice::Disconnected("timed out".into()));
    peer
}

fn saved_rows(dir: &std::path::Path, name: &str) -> usize {
    super::peer_cache_disk::load(&dir.join("peers"), name).map_or(0, |s| s.sessions.len())
}

#[test]
fn a_peer_down_past_the_bound_goes_cold_and_a_list_naming_it_reads_it_back() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-cold");
    let hub = hub_at(dir.path());
    let rows = vec![row("m1", "lane", "idle"), row("m2", "old", "closed")];
    let peer = down_peer(&hub, "dead-vm", rows, COLD_AFTER_MS + 1_000);
    assert_eq!(hub.remote_sessions().len(), 2, "last-known until the sweep");

    assert_eq!(hub.sweep_cold_peers(), 2);
    assert!(hub.remote_sessions().is_empty(), "no row of a cold peer in memory");
    assert!(hub.is_cold_peer("dead-vm"));
    assert_eq!(saved_rows(dir.path(), "dead-vm"), 2, "its rows are on disk");

    // A save while cold never writes the empty list over them.
    hub.save_peer_cache("dead-vm", peer.generation, true);
    assert_eq!(saved_rows(dir.path(), "dead-vm"), 2);

    // A request for one of its chats is still the down peer's refusal, not no_session.
    assert!(hub.peer_down_for("dead-vm/lane").is_some());

    // A list that names the peer reads its rows back, last-known.
    assert!(hub.read_cold_peer("dead-vm"));
    let back = hub.remote_sessions();
    assert_eq!(back.len(), 2, "{back:?}");
    assert!(back.iter().all(|r| r["peer"] == "dead-vm"));
    assert!(!hub.is_cold_peer("dead-vm"));

    // Its machine comes back and lists: warm, with what it lists.
    hub.apply_peer_notice(
        "dead-vm",
        peer.generation,
        PeerNotice::sessions_from_values(vec![row("m1", "lane", "idle")]),
    );
    assert!(!hub.is_cold_peer("dead-vm"));
    assert_eq!(hub.remote_sessions().len(), 1);
}

#[test]
fn a_restart_leaves_a_cold_peers_rows_on_disk() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-cold");
    let hub = hub_at(dir.path());
    down_peer(&hub, "dead-vm", vec![row("m1", "lane", "idle")], COLD_AFTER_MS + 1_000);
    assert_eq!(hub.sweep_cold_peers(), 1);
    hub.seal();

    let again = hub_at(dir.path());
    let peer = add_idle_peer(&again, "dead-vm");
    again.load_peer_cache(&peer);
    assert!(again.remote_sessions().is_empty(), "left on disk at start");
    assert!(again.is_cold_peer("dead-vm"));
    assert!(peer.link().down_since.is_some(), "the outage's age is kept");
    assert_eq!(saved_rows(dir.path(), "dead-vm"), 1);
}

#[test]
fn a_lookup_of_a_cold_peers_chat_reads_its_rows_back() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-cold");
    let hub = hub_at(dir.path());
    down_peer(&hub, "dead-vm", vec![row("m1", "lane", "idle")], COLD_AFTER_MS + 1_000);
    assert_eq!(hub.sweep_cold_peers(), 1);
    let (peer, mux, _) = hub.resolve_remote("dead-vm/lane").expect("read back from disk");
    assert_eq!((peer.name.as_str(), mux.as_str()), ("dead-vm", "m1"));
    assert!(!hub.is_cold_peer("dead-vm"));
    // Read back on demand, it stays warm for a while (none in a test) and then goes again.
    assert_eq!(hub.sweep_cold_peers(), 1);
}

#[test]
fn a_peer_down_less_than_the_bound_keeps_its_rows() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-cold");
    let hub = hub_at(dir.path());
    down_peer(&hub, "napping", vec![row("m1", "lane", "idle")], 60_000);
    assert_eq!(hub.sweep_cold_peers(), 0);
    assert_eq!(hub.remote_sessions().len(), 1);
    assert!(!hub.is_cold_peer("napping"));
}

#[test]
fn a_live_chat_keeps_its_down_peer_warm() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-cold");
    let hub = hub_at(dir.path());
    let mut working = row("m1", "lane", "running");
    working["indicator"] = json!("working");
    down_peer(&hub, "busy-vm", vec![working], COLD_AFTER_MS + 1_000);
    // `mark_stale` may decide the row's indicator again; whatever it reads, a live row stays.
    let live = hub.remote_sessions().iter().any(super::peer_idle::live);
    assert_eq!(hub.sweep_cold_peers(), if live { 0 } else { 1 });
}

#[test]
fn a_link_down_past_the_cold_bound_retries_hourly() {
    let peer = crate::peer::Peer::new(
        "dead-vm",
        "ws://127.0.0.1:9",
        None,
        None,
        tokio::sync::mpsc::channel(8).0,
    );
    let now = now_ms();
    peer.seed_cached_link(Some(now - COLD_AFTER_MS - 1), Some(now - COLD_AFTER_MS - 1), None);
    let mut backoff = crate::peer_link::Backoff::default();
    let link = peer.link();
    assert!(link.cold(now));
    assert_eq!(link.retry_delay(&mut backoff, now, 0.0), std::time::Duration::from_secs(3_600));

    let young = crate::peer::Peer::new(
        "napping",
        "ws://127.0.0.1:9",
        None,
        None,
        tokio::sync::mpsc::channel(8).0,
    );
    young.seed_cached_link(Some(now - 60_000), Some(now - 60_000), None);
    assert!(!young.link().cold(now));
    assert!(young.link().retry_delay(&mut backoff, now, 0.0) < std::time::Duration::from_secs(61));
}

/// This process's resident bytes (`ps`, on Linux and macOS alike).
fn rss_bytes() -> u64 {
    let out = std::process::Command::new("ps")
        .args(["-o", "rss=", "-p", &std::process::id().to_string()])
        .output()
        .ok();
    out.and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse::<u64>().ok())
        .map_or(0, |kb| kb * 1024)
}

/// The cost this bound removes, on one harness before and after: a daemon holding 90 dead
/// machines' last-known rows (70 each, about 4 KB a row: one Mac's shape on 2026-12-04) and
/// 20 live ones, its whole list built 20 times. `ACPMUX_COLD_BENCH=off` measures it as before
/// (no sweep), anything else after; each in its own process, so resident memory compares. Run
/// with `--ignored --nocapture`.
#[test]
#[ignore]
fn duress_dead_peers_rows_cost() {
    let sweep = std::env::var("ACPMUX_COLD_BENCH").as_deref() != Ok("off");
    let dir = cmux_unix_socket::short_test_dir("acpmux-cold");
    let hub = hub_at(dir.path());
    let pad = "x".repeat(4_000);
    let rows = |peer: usize, status: &str| -> Vec<Value> {
        (0..70)
            .map(|n| {
                let mut r = row(&format!("{peer}-{n}"), &format!("chat-{n}"), status);
                r["title"] = json!(pad.clone());
                r
            })
            .collect()
    };
    let base = rss_bytes();
    for p in 0..90 {
        down_peer(&hub, &format!("dead-{p}"), rows(p, "idle"), COLD_AFTER_MS + 1_000);
    }
    let live = add_idle_peer(&hub, "alive");
    let alive = rows(999, "idle")[..20].to_vec();
    hub.apply_peer_notice("alive", live.generation, PeerNotice::sessions_from_values(alive));
    let gone = if sweep { hub.sweep_cold_peers() } else { 0 };
    let started = std::time::Instant::now();
    let mut n = 0;
    for _ in 0..20 {
        n = hub.all_session_summaries().len();
    }
    let ms = started.elapsed().as_secs_f64() * 1000.0 / 20.0;
    let grew = rss_bytes().saturating_sub(base) / 1_000_000;
    println!(
        "cold sweep {}: rows held {n} ({gone} swept), whole list {ms:.1} ms each, rss grew {grew} MB",
        if sweep { "on" } else { "off" }
    );
}

#[test]
fn cold_peer_sweep_releases_writer_on_disk_row_arcs_and_rewarms_cleanly() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-cold-drop");
    let hub = hub_at(dir.path());
    let rows = vec![row("m1", "lane", "idle"), row("m2", "old", "closed")];
    let peer = down_peer(&hub, "dead-vm", rows, COLD_AFTER_MS + 1_000);

    let weak_rows: Vec<std::sync::Weak<RemoteSession>> =
        hub.remote_sessions.read().of_peer("dead-vm").map(|(_, r)| Arc::downgrade(r)).collect();
    assert_eq!(weak_rows.len(), 2);

    assert_eq!(hub.sweep_cold_peers(), 2);
    assert!(hub.is_cold_peer("dead-vm"));
    assert!(
        !hub.peer_cache_writer("dead-vm").lock().unwrap().has_rows(),
        "peer cache writer must drop OnDisk row mirrors once peer goes cold"
    );
    for weak in &weak_rows {
        assert_eq!(
            weak.strong_count(),
            0,
            "cold peer Arc<RemoteSession> must not remain pinned after sweep"
        );
    }
    assert_eq!(saved_rows(dir.path(), "dead-vm"), 2, "disk snapshot remains intact");

    // Re-warming via a fresh notice writes a clean snapshot on the next save.
    hub.apply_peer_notice(
        "dead-vm",
        peer.generation,
        PeerNotice::sessions_from_values(vec![row("m1", "lane", "idle")]),
    );
    assert!(!hub.is_cold_peer("dead-vm"));
    hub.save_peer_cache_now("dead-vm", peer.generation, true);
    assert_eq!(saved_rows(dir.path(), "dead-vm"), 1);
}
