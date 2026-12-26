use super::*;

#[test]
fn only_down_ssh_peers_are_read() {
    let peers = json!([
        {"name": "a", "url": "ssh://a", "state": "reconnecting"},
        {"name": "b", "url": "ssh://me@b:2222", "state": "offline"},
        {"name": "c", "url": "ssh://c", "state": "connected"},
        {"name": "d", "url": "ssh://d", "state": "degraded"},
        {"name": "joined", "url": "ssh://10.0.0.8", "state": "offline", "via": "hub"},
        {"name": "e", "url": "ws://e:1", "state": "offline"},
        {"name": "f", "url": "ssh://-oProxyCommand=x", "state": "offline"},
        {"name": "g", "url": "ssh://g", "state": "idle"},
    ]);
    assert_eq!(
        down_ssh_peers(peers.as_array().unwrap()),
        [("a".to_owned(), "a".to_owned()), ("b".to_owned(), "me@b".to_owned())]
    );
}

#[test]
fn ssh_listing_reads_once_per_destination_and_keeps_aliases_and_users_separate() {
    let peers = json!([
        {"name":"a","url":"ssh://u@host:1"}, {"name":"b","url":"ssh://u@host:2"},
        {"name":"a","url":"ssh://u@host:1"}, {"name":"c","url":"ssh://v@host"},
    ]);
    let groups = destinations(peers.as_array().unwrap());
    assert_eq!(groups.len(), 2);
    assert_eq!(groups["u@host"], ["a".to_owned(), "b".to_owned()].into());
    let socket = Path::new("/daemon/a");
    assert_ne!(cache_path(socket, "u@host"), cache_path(socket, "v@host"));
    assert_ne!(cache_path(socket, "u@host"), cache_path(Path::new("/daemon/b"), "u@host"));
}

#[test]
fn ssh_listing_shares_one_read_across_callers_then_expires_it() {
    use std::sync::Barrier;
    use std::sync::atomic::{AtomicUsize, Ordering};

    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("cache").join("source");
    let deadline = Instant::now() + LS_DEADLINE;
    let readers = Barrier::new(8);
    let reads = AtomicUsize::new(0);
    std::thread::scope(|scope| {
        let tasks: Vec<_> = (0..8)
            .map(|_| {
                scope.spawn(|| {
                    readers.wait();
                    cached_read(&path, deadline, || {
                        reads.fetch_add(1, Ordering::Relaxed);
                        std::thread::sleep(Duration::from_millis(50));
                        Ok(vec![json!({"sessionId":"far"})])
                    })
                })
            })
            .collect();
        for task in tasks {
            assert_eq!(task.join().unwrap().unwrap()[0]["sessionId"], "far");
        }
    });
    assert_eq!(reads.load(Ordering::Relaxed), 1);
    assert!(cached_read(&path, deadline, || panic!("fresh cache")).unwrap()[0]["asOfMs"].is_u64());
    let old = (0_u64, Ok::<_, String>(vec![json!({"sessionId":"expired"})]));
    std::fs::write(&path, serde_json::to_vec(&old).unwrap()).unwrap();
    assert_eq!(cached_read(&path, deadline, || Err("miss".into())), Err("miss".into()));
    assert_eq!(
        cached_read(&path, deadline, || panic!("duplicate failed read")),
        Err("miss".into())
    );
}

#[test]
fn a_peer_that_keeps_failing_is_redialed_less_often_and_at_once_after_it_answers() {
    assert_eq!(fresh_for_ms(0), 10_000);
    assert_eq!(fresh_for_ms(1), 1_000);
    assert_eq!(fresh_for_ms(2), 2_000);
    assert_eq!(fresh_for_ms(5), 16_000);
    assert_eq!(fresh_for_ms(8), 120_000);
    assert_eq!(fresh_for_ms(u32::MAX), 120_000);

    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("cache").join("down");
    let deadline = Instant::now() + LS_DEADLINE;
    // The first read makes the private cache file; the rest overwrite its contents.
    assert_eq!(cached_read(&path, deadline, || Err("first".into())), Err("first".into()));
    let now = crate::store::now_ms();
    // Four failures in a row, the last read 5 s ago: still fresh (8 s), so no new login.
    let failing = (now - 5_000, Err::<Vec<Value>, _>("refused".to_owned()), 4_u32);
    std::fs::write(&path, serde_json::to_vec(&failing).unwrap()).unwrap();
    assert_eq!(
        cached_read(&path, deadline, || panic!("redialed a backed-off peer")),
        Err("refused".into())
    );
    // Expired: one read, and the count goes on to 5.
    let failing = (now - 9_000, Err::<Vec<Value>, _>("refused".to_owned()), 4_u32);
    std::fs::write(&path, serde_json::to_vec(&failing).unwrap()).unwrap();
    assert_eq!(
        cached_read(&path, deadline, || Err("still refused".into())),
        Err("still refused".into())
    );
    let (_, _, failures): (u64, Result<Vec<Value>, String>, u32) =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(failures, 5);
    // An answer resets it.
    std::fs::write(
        &path,
        serde_json::to_vec(&(0_u64, Err::<Vec<Value>, _>("x".to_owned()), 5_u32)).unwrap(),
    )
    .unwrap();
    assert!(cached_read(&path, deadline, || Ok(vec![json!({"sessionId":"back"})])).is_ok());
    let (_, _, failures): (u64, Result<Vec<Value>, String>, u32) =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(failures, 0);
}

#[test]
fn a_far_row_is_named_on_its_host_and_replaces_the_stale_ones() {
    let far = parse(br#"{"sessions": [{"sessionId": "s1", "name": "lane"}, {"name": "no id"}]}"#)
        .unwrap();
    let far: Vec<Value> = far.into_iter().map(|r| tag("box", r)).collect();
    assert_eq!(far.len(), 1);
    assert_eq!(
        (&far[0]["peer"], &far[0]["name"], &far[0]["via"]),
        (&json!("box"), &json!("box/lane"), &json!("ssh"))
    );
    let mut rows = vec![
        json!({"sessionId": "here", "name": "mine"}),
        json!({"sessionId": "old", "name": "box/stale", "peer": "box"}),
        json!({"sessionId": "o", "name": "other/x", "peer": "other"}),
    ];
    assert_eq!(replace_rows(&mut rows, &["box".to_owned()], far), 1);
    let ids: Vec<&str> = rows.iter().filter_map(|r| r["sessionId"].as_str()).collect();
    assert_eq!(ids, ["here", "o", "s1"]);
    assert!(parse(b"nope").is_err());
}

#[test]
fn a_list_of_idle_saved_peers_logs_in_to_none() {
    // A Mac with ~130 saved ssh peers, every link closed idle (`peer_demand.rs`): before, each
    // `acpmux ls` started one ssh login per peer; listing never dials.
    let peers: Vec<Value> = (0..130)
        .map(|i| json!({"name": format!("m{i}"), "url": format!("ssh://m{i}"), "state": "idle"}))
        .chain([json!({"name": "down", "url": "ssh://down", "state": "reconnecting"})])
        .collect();
    assert_eq!(destinations(&peers).len(), 1);
}

fn hex_key(n: usize) -> String {
    format!("{n:064x}")
}

#[test]
fn prune_cache_dir_removes_expired_and_excess_unlocked_files_only() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().join(CACHE_DIR);
    std::fs::create_dir_all(&dir).unwrap();

    // Two unlocked cache files and one locked cache file, plus a non-cache file.
    let stale_a = dir.join(hex_key(1));
    let stale_b = dir.join(hex_key(2));
    let locked_path = dir.join(hex_key(3));
    let keep_other = dir.join(".prune-stamp");
    for p in [&stale_a, &stale_b, &locked_path, &keep_other] {
        std::fs::write(p, b"cached").unwrap();
    }
    let held = std::fs::OpenOptions::new().read(true).write(true).open(&locked_path).unwrap();
    held.try_lock().unwrap();

    // Advance synthetic `now` past `CACHE_PRUNE_AFTER` so all files look expired.
    let future = SystemTime::now() + CACHE_PRUNE_AFTER + Duration::from_secs(60);

    // Dry run reports stale unlocked files without deleting them.
    let dry = prune_cache_dir(&dir, future, CACHE_PRUNE_AFTER, MAX_CACHE_FILES, 100, false);
    assert_eq!(dry, CachePrune { stale: 2, removed: 0 });
    assert!(stale_a.exists() && stale_b.exists());

    // Apply removes the two unlocked expired files, leaving the locked file and non-hex stamp.
    let applied = prune_cache_dir(&dir, future, CACHE_PRUNE_AFTER, MAX_CACHE_FILES, 100, true);
    assert_eq!(applied, CachePrune { stale: 2, removed: 2 });
    assert!(!stale_a.exists() && !stale_b.exists());
    assert!(locked_path.exists(), "a locked cache file must never be unlinked");
    assert!(keep_other.exists(), "non-hex files are left alone");
    drop(held);

    // Excess fresh unlocked files beyond `max_files` are also pruned.
    for i in 10..15 {
        std::fs::write(dir.join(hex_key(i)), b"fresh").unwrap();
    }
    let now = SystemTime::now();
    // 6 total hex files (locked_path now unlocked + 5 fresh), cap to 2 -> 4 pruned.
    let capped = prune_cache_dir(&dir, now, CACHE_PRUNE_AFTER, 2, 100, true);
    assert_eq!(capped, CachePrune { stale: 4, removed: 4 });
    let remaining = std::fs::read_dir(&dir)
        .unwrap()
        .flatten()
        .filter(|e| is_cache_key_name(&e.file_name()))
        .count();
    assert_eq!(remaining, 2);
}
