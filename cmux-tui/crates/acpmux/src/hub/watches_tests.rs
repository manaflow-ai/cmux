use super::*;
use crate::{
    config::{Config, StoreMode},
    store,
};
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::time::{Duration, sleep};

/// Leo, 2026-12-17: the alerts need to get fixed so they stop repeating. One peer
/// went offline and the watcher got an offline notice per watch, again at each flap (6 watches,
/// over 15 messages an hour). Now: one notice per watcher per peer per offline episode. There is
/// no "back online" line (`note_online`): a peer that stayed up 60 s only makes its next drop a
/// new episode.
#[tokio::test]
async fn a_peer_offline_notices_once_per_episode_not_per_watch_per_flap() {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let hub =
        Hub::new(config.clone(), store::open(&config.store, Path::new("/nonexistent")).unwrap());
    let ids: Vec<String> = (0..6).map(|i| format!("w{i}")).collect();
    for id in &ids {
        hub.watches
            .add(Watch {
                id: id.clone(),
                to: "sink".into(),
                sessions: vec![format!("peer/{id}")],
                until: vec!["ready".into()],
                once: true,
                active: true,
                ..Default::default()
            })
            .unwrap();
    }
    let count = |needle: &str| {
        let inner = hub.watches.inner.lock().unwrap();
        inner.saved.pending.values().filter(|d| d.request.to_string().contains(needle)).count()
    };
    let go_offline = || {
        for id in &ids {
            let old = snapshot(&hub).into_iter().find(|w| &w.id == id).unwrap();
            let mut next = old.clone();
            assert!(next.offline.insert("peer".into()));
            let key = format!("peer/{id}");
            commit(
                &hub,
                &old,
                &next,
                &key,
                Vec::new(),
                Some("Peer peer is offline; x".into()),
                false,
            )
            .unwrap();
        }
    };
    let go_online = || {
        for id in &ids {
            let old = snapshot(&hub).into_iter().find(|w| &w.id == id).unwrap();
            let mut next = old.clone();
            next.offline.remove("peer");
            note_online(&hub, id, "peer", drops_of(&hub, "peer")).unwrap();
            let key = format!("peer/{id}");
            commit(&hub, &old, &next, &key, Vec::new(), None, false).unwrap();
        }
    };
    go_offline();
    assert_eq!(count("is offline"), 1, "six watches on one peer made one notice each");
    // It flaps twice inside the stable window: still the same episode.
    go_online();
    go_offline();
    go_online();
    go_offline();
    assert_eq!(count("is offline"), 1, "a flap made a second notice");
    // It stays up long enough (no later page: a quiet peer): a later drop is a new episode.
    hub.watches
        .inner
        .lock()
        .unwrap()
        .saved
        .peer_notes
        .get_mut("sink")
        .unwrap()
        .insert("peer".into(), Some(crate::store::now_ms() - PEER_STABLE_MS - 1));
    go_online();
    go_offline();
    assert_eq!(count("is offline"), 2, "a new episode was not told");
    assert_eq!(count("back online"), 0, "no back-online line is sent, by design");
}

/// Review of #86154, F1: a note was kept while the watcher had any active watch, on any peer.
/// After the last watch on peer A resolved, a watch of the same watcher on peer B kept A's note,
/// and a new watch on A was never told A went offline. Notes are kept per watcher and peer.
#[tokio::test]
async fn a_watch_on_another_peer_does_not_keep_a_resolved_peers_note() {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let hub =
        Hub::new(config.clone(), store::open(&config.store, Path::new("/nonexistent")).unwrap());
    let add = |id: &str, peer: &str| {
        hub.watches
            .add(Watch {
                id: id.into(),
                to: "sink".into(),
                sessions: vec![format!("{peer}/{id}")],
                until: vec!["ready".into()],
                once: true,
                active: true,
                ..Default::default()
            })
            .unwrap();
    };
    let offline = |id: &str, peer: &str| {
        let old = snapshot(&hub).into_iter().find(|w| w.id == id).unwrap();
        let mut next = old.clone();
        next.offline.insert(peer.into());
        let key = format!("{peer}/{id}");
        let note = Some(format!("Peer {peer} is offline; x"));
        commit(&hub, &old, &next, &key, Vec::new(), note, false).unwrap();
    };
    let notices = || {
        let inner = hub.watches.inner.lock().unwrap();
        inner
            .saved
            .pending
            .values()
            .filter(|d| d.request.to_string().contains("Peer a is offline"))
            .count()
    };
    let has_note = || {
        let inner = hub.watches.inner.lock().unwrap();
        inner.saved.peer_notes.get("sink").is_some_and(|n| n.contains_key("a"))
    };
    add("wa", "a");
    add("wb", "b");
    offline("wa", "a");
    assert_eq!(notices(), 1);
    // The watch on A resolves by itself (its wake), not by `remove`.
    let old = snapshot(&hub).into_iter().find(|w| w.id == "wa").unwrap();
    commit(&hub, &old, &old, "a/wa", vec!["ready".into()], None, true).unwrap();
    assert!(!has_note(), "a live watch on peer b kept peer a's note");
    add("wa2", "a");
    offline("wa2", "a");
    assert_eq!(notices(), 2, "a new watch on peer a was never told it is offline");
}

/// Review of the fix of #86154 F1: a file saved by the older daemon kept peer a's note while a
/// watch on peer b was live. Loaded as it was, a new watch on a was never told a went offline.
/// Loading prunes it.
#[test]
fn a_loaded_note_no_watch_on_its_peer_keeps_is_dropped() {
    let dir = cmux_unix_socket::short_test_dir("watch-note-load");
    let path = dir.path().join("watches.json");
    let mut saved = Saved::default();
    saved.watches.insert(
        "wb".into(),
        Watch {
            id: "wb".into(),
            to: "sink".into(),
            sessions: vec!["b/wb".into()],
            until: vec!["ready".into()],
            once: true,
            active: true,
            ..Default::default()
        },
    );
    saved
        .peer_notes
        .insert("sink".into(), BTreeMap::from([("a".into(), None), ("b".into(), None)]));
    std::fs::write(&path, serde_json::to_vec(&saved).unwrap()).unwrap();
    let watches = Watches::default();
    watches.open(&path);
    let notes = watches.inner.lock().unwrap().saved.peer_notes.clone();
    assert_eq!(
        notes.get("sink").map(|n| n.keys().cloned().collect::<Vec<_>>()),
        Some(vec!["b".to_string()])
    );
}

/// Review of #86154, F2: a page read the peer as online, then stamped it back in a later save. A
/// drop committed by another watch's page in between was overwritten: the offline episode was
/// marked back, so a reading of it a minute on was told again as a new episode. An online
/// reading older than the last committed drop stamps nothing.
#[tokio::test]
async fn an_online_reading_older_than_a_drop_does_not_mark_the_peer_back() {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let hub =
        Hub::new(config.clone(), store::open(&config.store, Path::new("/nonexistent")).unwrap());
    for id in ["w1", "w2"] {
        hub.watches
            .add(Watch {
                id: id.into(),
                to: "sink".into(),
                sessions: vec![format!("peer/{id}")],
                until: vec!["ready".into()],
                once: true,
                active: true,
                ..Default::default()
            })
            .unwrap();
    }
    let offline = |id: &str| {
        let old = snapshot(&hub).into_iter().find(|w| w.id == id).unwrap();
        let mut next = old.clone();
        next.offline.insert("peer".into());
        let key = format!("peer/{id}");
        let note = Some("Peer peer is offline; x".to_string());
        commit(&hub, &old, &next, &key, Vec::new(), note, false).unwrap();
    };
    let note = || hub.watches.inner.lock().unwrap().saved.peer_notes["sink"]["peer"];
    offline("w1");
    // w1's page asks the peer and hears it online...
    let seen = drops_of(&hub, "peer");
    // ...while w2's page sees it drop again and commits that first.
    offline("w2");
    note_online(&hub, "w1", "peer", seen).unwrap();
    assert_eq!(note(), None, "an online reading older than a drop marked the peer back");
    // A reading taken after the drop still stamps.
    note_online(&hub, "w1", "peer", drops_of(&hub, "peer")).unwrap();
    assert!(note().is_some(), "a fresh online reading did not stamp");
}

/// Review of #86154: an episode's note outlived its watches, so a watch added after the others
/// were removed, for the same peer, was never told. With no active watch left, the note goes.
#[tokio::test]
async fn a_removed_watch_ends_the_episode_so_a_new_watch_is_told() {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let hub =
        Hub::new(config.clone(), store::open(&config.store, Path::new("/nonexistent")).unwrap());
    let add = |id: &str| {
        hub.watches
            .add(Watch {
                id: id.into(),
                to: "sink".into(),
                sessions: vec![format!("peer/{id}")],
                until: vec!["ready".into()],
                once: true,
                active: true,
                ..Default::default()
            })
            .unwrap();
    };
    let offline = |id: &str| {
        let old = snapshot(&hub).into_iter().find(|w| w.id == id).unwrap();
        let mut next = old.clone();
        next.offline.insert("peer".into());
        let key = format!("peer/{id}");
        let note = Some("Peer peer is offline; x".to_string());
        commit(&hub, &old, &next, &key, Vec::new(), note, false).unwrap();
    };
    let notices = || {
        let inner = hub.watches.inner.lock().unwrap();
        inner
            .saved
            .pending
            .values()
            .filter(|d| d.request.to_string().contains("is offline"))
            .count()
    };
    add("a");
    offline("a");
    assert_eq!(notices(), 1);
    hub.watches.remove("a").unwrap();
    assert!(
        hub.watches.inner.lock().unwrap().saved.peer_notes.is_empty(),
        "note outlived its watch"
    );
    add("b");
    offline("b");
    assert_eq!(notices(), 2, "a new watch after the old ones went was never told");
}

/// A panic in the watch loop ended it for the daemon's whole life: no watch resolved and no
/// owed wake was sent again, with one line in `panics.jsonl` as the only sign. The loop
/// starts again (`crate::supervise`).
#[tokio::test]
async fn the_watch_loop_runs_again_after_a_panic() {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let hub =
        Hub::new(config.clone(), store::open(&config.store, Path::new("/nonexistent")).unwrap());
    Watches::start(&hub);
    let passes = |hub: &Hub| hub.watches.passes.load(Ordering::SeqCst);
    let reaches = |hub: Arc<Hub>, n: usize| async move {
        tokio::time::timeout(Duration::from_secs(10), async {
            while passes(&hub) < n {
                hub.watches.wake.notify_one();
                sleep(Duration::from_millis(10)).await;
            }
        })
        .await
    };
    reaches(hub.clone(), 1).await.expect("the loop runs");
    hub.watches.panic_next.store(true, Ordering::SeqCst);
    let before = passes(&hub);
    reaches(hub.clone(), before + 3).await.expect("the loop came around again after its panic");
    assert!(!hub.watches.panic_next.load(Ordering::SeqCst), "the loop never panicked");
}

/// Codex review of #40885, F1: a watch saved before `match` was capped came back with its
/// multi-megabyte pattern, and every stub of its peer's replies kept that much of each end. At
/// load the match is cut to `MAX_MATCH_BYTES`; the load never fails over it.
#[test]
fn a_persisted_oversized_match_loads_capped_and_its_stubs_stay_bounded() {
    let dir = cmux_unix_socket::short_test_dir("watch-match-cap");
    let path = dir.path().join("watches.json");
    let watch = |id: &str, m: String| Watch {
        id: id.into(),
        to: "sink".into(),
        sessions: vec!["peer/s".into()],
        until: vec!["ready".into()],
        match_text: Some(m),
        once: true,
        caller: None,
        active: true,
        cursors: BTreeMap::new(),
        offline: BTreeSet::new(),
        ..Default::default()
    };
    let mut saved = Saved::default();
    saved.watches.insert("big".into(), watch("big", "\u{e9}".repeat(2 << 20)));
    saved.watches.insert("small".into(), watch("small", "ready".into()));
    std::fs::write(&path, serde_json::to_vec(&saved).unwrap()).unwrap();

    let watches = Watches::default();
    watches.open(&path);
    let loaded = watches.inner.lock().unwrap().saved.watches.clone();
    assert_eq!(loaded.len(), 2, "the load dropped a watch");
    assert_eq!(loaded["small"].match_text.as_deref(), Some("ready"));
    let big = loaded["big"].match_text.clone().expect("the match was dropped, not capped");
    assert!(big.len() <= crate::hub::MAX_MATCH_BYTES, "match kept {} bytes", big.len());
    assert!(path.exists(), "the state file was moved aside as bad");

    // A long reply chunk stubbed with the loaded pattern stays within a page.
    let text = "\u{e9}".repeat(3 << 20);
    let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s",
        "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}});
    let stub = super::super::paging::stub_msg(&msg, text.len(), Some(&big));
    let size = serde_json::to_vec(&stub).unwrap().len();
    assert!(size <= super::super::paging::DEFAULT_PAGE_BYTES / 16, "stub is {size} bytes");
}

/// Codex review of #40885 at c18b2425, F1: capping a saved match left each cursor's tail and
/// `matched` from the old pattern. After a restart mid-turn the next chunk searched the old
/// 4 MiB tail with the cut pattern and woke on text the watch had already passed, and the old
/// tail stayed in memory. A capped watch's cursors start the turn's match over.
#[test]
fn a_capped_match_resets_its_cursors_so_the_old_tail_never_wakes() {
    let dir = cmux_unix_socket::short_test_dir("watch-match-cursors");
    let path = dir.path().join("watches.json");
    let old = "q".repeat(4 << 20);
    let cursor = watch_events::Cursor {
        seq: 7,
        // One short of the old pattern: it never matched, but holds the cut one many times.
        tail: "q".repeat((4 << 20) - 1),
        ..Default::default()
    };
    let mut saved = Saved::default();
    saved.watches.insert(
        "w".into(),
        Watch {
            id: "w".into(),
            to: "sink".into(),
            sessions: vec!["peer/s".into()],
            until: vec!["ready".into()],
            match_text: Some(old),
            once: true,
            caller: None,
            active: true,
            cursors: BTreeMap::from([("peer/s".to_string(), cursor)]),
            offline: BTreeSet::new(),
            ..Default::default()
        },
    );
    std::fs::write(&path, serde_json::to_vec(&saved).unwrap()).unwrap();

    let watches = Watches::default();
    watches.open(&path);
    let w = watches.inner.lock().unwrap().saved.watches["w"].clone();
    let pattern = w.match_text.clone().unwrap();
    let mut c = w.cursors["peer/s"].clone();
    assert!(c.tail.len() <= crate::hub::MAX_MATCH_BYTES, "tail kept {} bytes", c.tail.len());
    assert!(!c.matched);
    assert_eq!(c.seq, 7, "the cursor's place in the log is kept");
    c.text("z", Some(&pattern));
    assert!(!c.matched, "the next chunk matched the old tail: a false wake");
}

/// huge-blue, 2026-11-27: four watch wakes 16 days old ("oldest waiting 1383760 s") were
/// queued again on every reconcile, failed at once as past their day, bounced, and were
/// queued again: 6,333 bounces. A wake failed past its day settles the watch's debt, as a
/// delivered one does; a failed one still within its day is queued again, as before.
#[tokio::test]
async fn a_wake_failed_past_its_day_is_never_queued_again() {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let hub =
        Hub::new(config.clone(), store::open(&config.store, Path::new("/nonexistent")).unwrap());
    let watch = Watch {
        id: "w".into(),
        to: "gone-session".into(),
        sessions: vec!["peer/s".into()],
        until: vec!["ready".into()],
        once: true,
        active: true,
        ..Default::default()
    };
    let failed = |id: &str, age_ms: u64| {
        let mut d = timers::delivery(&watch, id.into(), "wake".into(), true);
        d.created_at = crate::store::now_ms().saturating_sub(age_ms);
        d.state = State::Failed;
        d.error = Some("not delivered within a day of being sent".into());
        d
    };
    let day = crate::hub::outbox::RETRY_FOR_MS;
    let old = failed("old", day + 60_000);
    let fresh = failed("fresh", 60_000);
    hub.outbox.add(old.clone()).unwrap();
    hub.outbox.add(fresh.clone()).unwrap();
    hub.watches
        .change(|s| {
            s.watches.insert("w".into(), watch.clone());
            s.pending.insert(old.id.clone(), old.clone());
            s.pending.insert(fresh.id.clone(), fresh.clone());
        })
        .unwrap();

    drain(&hub, true);

    let sent = hub.outbox.get("old").expect("the outbox keeps the failed wake");
    assert_eq!(sent.state, State::Failed, "a wake past its day was queued again");
    assert_eq!(sent.attempts, old.attempts, "a wake past its day was sent again");
    let saved = hub.watches.inner.lock().unwrap().saved.clone();
    assert!(!saved.pending.contains_key("old"), "the watch still owes a wake past its day");
    assert!(saved.pending.contains_key("fresh"), "a wake within its day was dropped");
    assert_ne!(
        hub.outbox.get("fresh").map(|d| d.error),
        Some(fresh.error.clone()),
        "a failed wake within its day was not queued again"
    );
    // A second pass (the next reconcile) does not touch it either.
    drain(&hub, true);
    assert_eq!(hub.outbox.get("old").map(|d| d.state), Some(State::Failed));
}

#[tokio::test]
async fn reconcile_uses_a_real_eight_worker_pool_and_dirty_requeues_once() {
    let _hook = HOOK_TEST.lock().await;
    let dir = cmux_unix_socket::short_test_dir("watch-pool");
    #[cfg(unix)]
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut config = Config::default();
    config.store.mode = StoreMode::Local;
    let hub = Hub::new(config.clone(), store::open(&config.store, dir.path()).unwrap());
    let keys: Vec<_> = (0..100).map(|n| format!("peer/session-{n}")).collect();
    let cursors = keys.iter().map(|k| (k.clone(), watch_events::Cursor::default())).collect();
    hub.watches
        .add(Watch {
            id: "w".into(),
            to: "sink".into(),
            sessions: keys.clone(),
            until: vec!["ready".into()],
            match_text: None,
            once: true,
            caller: None,
            active: true,
            cursors,
            offline: BTreeSet::new(),
            ..Default::default()
        })
        .unwrap();
    let before = tokio::runtime::Handle::current().metrics().num_alive_tasks();
    reconcile(&hub).await.unwrap();
    reconcile(&hub).await.unwrap();
    assert_eq!(tokio::runtime::Handle::current().metrics().num_alive_tasks(), before);
    assert_eq!(hub.watches.jobs.lock().unwrap().ready.len(), 100);
    let active = Arc::new(AtomicUsize::new(0));
    let maximum = Arc::new(AtomicUsize::new(0));
    let reads = Arc::new(Mutex::new(Vec::new()));
    let started = Arc::new(Notify::new());
    let hook: ReadHook = {
        let (active, maximum, reads, started) =
            (active.clone(), maximum.clone(), reads.clone(), started.clone());
        Arc::new(move |key| {
            let (active, maximum, reads, started) =
                (active.clone(), maximum.clone(), reads.clone(), started.clone());
            Box::pin(async move {
                let first = {
                    let mut r = reads.lock().unwrap();
                    r.push(key.clone());
                    key.ends_with("session-0") && r.iter().filter(|k| *k == &key).count() == 1
                };
                if first {
                    started.notify_one();
                }
                let n = active.fetch_add(1, Ordering::SeqCst) + 1;
                maximum.fetch_max(n, Ordering::SeqCst);
                sleep(Duration::from_millis(5)).await;
                active.fetch_sub(1, Ordering::SeqCst);
                Ok(false)
            })
        })
    };
    *READ_HOOK.get_or_init(Mutex::default).lock().unwrap() = Some(hook);
    let workers: Vec<_> =
        (0..REMOTE_WORKERS).map(|_| tokio::spawn(remote_worker(hub.clone()))).collect();
    tokio::time::timeout(Duration::from_secs(5), started.notified()).await.unwrap();
    hub.watches.jobs.lock().unwrap().enqueue("peer/session-0".into());
    for _ in 0..5000 {
        if hub.watches.jobs.lock().unwrap().pending.is_empty() && active.load(Ordering::SeqCst) == 0
        {
            break;
        }
        sleep(Duration::from_millis(1)).await;
    }
    for worker in workers {
        worker.abort();
    }
    let mut expected = keys;
    expected.push("peer/session-0".into());
    let mut actual = reads.lock().unwrap().clone();
    actual.sort();
    expected.sort();
    assert_eq!(actual, expected);
    assert!(maximum.load(Ordering::SeqCst) <= REMOTE_WORKERS);
    *READ_HOOK.get_or_init(Mutex::default).lock().unwrap() = None;
    hub.shutdown_all().await;
}

/// A failing source waits out its backoff in the queue, not in a worker: when eight sources
/// failed at once, each of the eight workers slept out its source's wait, and a healthy
/// source (another peer's) was not read until one woke, up to minutes later.
#[tokio::test]
async fn failing_sources_never_hold_a_worker_from_a_healthy_one() {
    let _hook = HOOK_TEST.lock().await;
    let dir = cmux_unix_socket::short_test_dir("watch-retry");
    #[cfg(unix)]
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut config = Config::default();
    config.store.mode = StoreMode::Local;
    let hub = Hub::new(config.clone(), store::open(&config.store, dir.path()).unwrap());
    let bad: Vec<_> = (0..REMOTE_WORKERS).map(|n| format!("down/session-{n}")).collect();
    let good = "up/session".to_owned();
    let keys: Vec<_> = bad.iter().cloned().chain([good.clone()]).collect();
    let cursors = keys.iter().map(|k| (k.clone(), watch_events::Cursor::default())).collect();
    hub.watches
        .add(Watch {
            id: "w".into(),
            to: "sink".into(),
            sessions: keys,
            until: vec!["ready".into()],
            match_text: None,
            once: true,
            caller: None,
            active: true,
            cursors,
            offline: BTreeSet::new(),
            ..Default::default()
        })
        .unwrap();
    let reads = Arc::new(Mutex::new(Vec::<(String, tokio::time::Instant)>::new()));
    let failed = Arc::new(Notify::new());
    let hook: ReadHook = {
        let (reads, failed) = (reads.clone(), failed.clone());
        Arc::new(move |key: String| {
            let (reads, failed) = (reads.clone(), failed.clone());
            Box::pin(async move {
                let mut r = reads.lock().unwrap();
                r.push((key.clone(), tokio::time::Instant::now()));
                if !key.starts_with("down/") {
                    return Ok(false);
                }
                if r.iter().filter(|(k, _)| k.starts_with("down/")).count() == REMOTE_WORKERS {
                    failed.notify_one();
                }
                Err(RpcError::internal("peer watch page timed out"))
            })
        })
    };
    *READ_HOOK.get_or_init(Mutex::default).lock().unwrap() = Some(hook);
    let workers: Vec<_> =
        (0..REMOTE_WORKERS).map(|_| tokio::spawn(remote_worker(hub.clone()))).collect();
    {
        let mut jobs = hub.watches.jobs.lock().unwrap();
        for key in &bad {
            jobs.enqueue(key.clone());
        }
    }
    hub.watches.available.notify_one();
    tokio::time::timeout(Duration::from_secs(5), failed.notified()).await.unwrap();
    // Every worker has just seen its source fail. The healthy source comes in now.
    let asked = tokio::time::Instant::now();
    hub.watches.jobs.lock().unwrap().enqueue(good.clone());
    hub.watches.available.notify_one();
    let mut served = None;
    for _ in 0..2000 {
        served = reads.lock().unwrap().iter().find(|(k, _)| *k == good).map(|(_, at)| *at);
        if served.is_some() {
            break;
        }
        sleep(Duration::from_millis(1)).await;
    }
    let served = served.expect("the healthy source was never read");
    assert!(
        served - asked < Duration::from_millis(100),
        "the healthy source waited {:?} behind failing ones",
        served - asked
    );
    // The failing ones are asked again on their own deadlines, backing off: in 1 s at most
    // 250 ms, 500 ms after the first try, each.
    sleep(Duration::from_secs(1)).await;
    for key in &bad {
        let n = reads.lock().unwrap().iter().filter(|(k, _)| k == key).count();
        assert!((2..=3).contains(&n), "{key} was read {n} times in about 1 s");
    }
    for worker in workers {
        worker.abort();
    }
    *READ_HOOK.get_or_init(Mutex::default).lock().unwrap() = None;
    hub.shutdown_all().await;
}

/// A Cloud machine may not read a chat on another machine. Its watch of one asked again about
/// every two minutes for ever, and its owner was never told. Any other failure is still retried.
#[tokio::test]
async fn a_source_refused_for_good_ends_and_tells_its_owner_once() {
    let _hook = HOOK_TEST.lock().await;
    let dir = cmux_unix_socket::short_test_dir("watch-refused");
    #[cfg(unix)]
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut config = Config::default();
    config.store.mode = StoreMode::Local;
    let hub = Hub::new(config.clone(), store::open(&config.store, dir.path()).unwrap());
    for (id, sessions) in [("both", vec!["far/no", "far/down"]), ("only", vec!["far/no"])] {
        hub.watches
            .add(Watch {
                id: id.into(),
                to: "sink".into(),
                sessions: sessions.into_iter().map(str::to_owned).collect(),
                until: vec!["ready".into()],
                once: true,
                active: true,
                ..Default::default()
            })
            .unwrap();
    }
    let reads = Arc::new(Mutex::new(BTreeMap::<String, usize>::new()));
    let hook: ReadHook = {
        let reads = reads.clone();
        Arc::new(move |key: String| {
            let reads = reads.clone();
            Box::pin(async move {
                let reason =
                    if key == "far/no" { "mesh.cloud_machine_scope" } else { "mesh.unavailable" };
                *reads.lock().unwrap().entry(key).or_default() += 1;
                Err(RpcError::new(-32000, "refused").with_data(json!({"reason": reason})))
            })
        })
    };
    *READ_HOOK.get_or_init(Mutex::default).lock().unwrap() = Some(hook);
    let worker = tokio::spawn(remote_worker(hub.clone()));
    for key in ["far/no", "far/down"] {
        hub.watches.jobs.lock().unwrap().enqueue(key.into());
    }
    hub.watches.available.notify_one();
    // Retries come 250 ms and 500 ms after the first failure.
    sleep(Duration::from_secs(1)).await;
    worker.abort();
    *READ_HOOK.get_or_init(Mutex::default).lock().unwrap() = None;
    let (refused, down) = {
        let reads = reads.lock().unwrap();
        (reads["far/no"], reads["far/down"])
    };
    assert_eq!(refused, 2, "one read for each of the two watches");
    assert!(down >= 2, "a hub that is down is asked again: {down}");
    let active: Vec<_> = snapshot(&hub).into_iter().map(|w| (w.id, w.sessions)).collect();
    assert_eq!(active, [("both".to_owned(), vec!["far/down".to_owned()])]);
    let told = |id: &str| -> Vec<(String, Value)> {
        let inner = hub.watches.inner.lock().unwrap();
        let owed = inner.saved.pending.values().filter(|d| watch_of(d) == Some(id));
        owed.map(|d| {
            let text = d.request["prompt"][0]["text"].as_str().unwrap().to_owned();
            (text, d.request["_meta"]["acpmux"]["watchDone"].clone())
        })
        .collect()
    };
    let (both, only) = (told("both"), told("only"));
    assert_eq!((both.len(), only.len()), (1, 1), "each owner is told once");
    assert!(both[0].0.contains("goes on for its other chats") && both[0].1 == json!(false));
    assert!(only[0].0.contains("The watch has ended.") && only[0].1 == json!(true));
    assert!(only[0].0.contains("far/no can't be watched from here"), "{}", only[0].0);
    hub.shutdown_all().await;
}

/// A save holds no lock a reader waits on: under the duress bench's bigchat leg each watch
/// change synced the whole watch file under `inner`, so every read of the watches (a list, the
/// loop's snapshot, a drain) waited out its fsyncs on a core worker. A change still in its
/// save leaves the last saved state readable, and installs its own only once it is saved.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_watch_read_does_not_wait_on_a_save() {
    let dir = tempfile::tempdir().unwrap();
    let watches = Arc::new(Watches::default());
    watches.open(&dir.path().join("watches.json"));
    let (entered, entered_rx) = std::sync::mpsc::channel();
    let (release, release_rx) = std::sync::mpsc::channel::<()>();
    let saver = {
        let watches = watches.clone();
        tokio::spawn(async move {
            watches.change(|s| {
                entered.send(()).unwrap();
                release_rx.recv().unwrap();
                s.watches.insert("w".into(), Watch { id: "w".into(), ..Default::default() });
            })
        })
    };
    entered_rx.recv_timeout(std::time::Duration::from_secs(10)).unwrap();
    let read = {
        let watches = watches.clone();
        std::thread::spawn(move || watches.is_empty())
    };
    let start = std::time::Instant::now();
    while !read.is_finished() {
        assert!(start.elapsed().as_secs() < 10, "a read waited on a change in its save");
        std::thread::yield_now();
    }
    assert!(read.join().unwrap(), "a change showed before it was saved");
    // The runtime still runs other tasks while a worker waits in a save.
    tokio::time::timeout(std::time::Duration::from_secs(10), tokio::spawn(async { 1 }))
        .await
        .expect("a task waited on the save")
        .unwrap();
    release.send(()).unwrap();
    saver.await.unwrap().unwrap();
    assert!(!watches.is_empty());
    let on_disk: Saved =
        serde_json::from_slice(&std::fs::read(dir.path().join("watches.json")).unwrap()).unwrap();
    assert!(on_disk.watches.contains_key("w"));
}
