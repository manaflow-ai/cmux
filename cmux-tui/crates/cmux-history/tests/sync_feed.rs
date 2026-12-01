//! RFD 0125 D8 step 3: the visit log's sync change feed and the idempotent apply of other devices' changes, both
//! keyed by the stable visit id.

use cmux_history::{
    ActorFilter, HistoryKind, NewVisit, RemoteVisitChange, SearchFilter, SyncedVisit, VisitActor,
    VisitStore,
};

fn visit(url: &str, at_ms: i64, actor: Option<VisitActor>) -> NewVisit {
    NewVisit { url: url.to_owned(), tab: Some("mac/t1".into()), actor, at_ms, ..Default::default() }
}

fn all(store: &VisitStore) -> Vec<cmux_history::Visit> {
    store
        .visits_matching_with_actor(
            &SearchFilter::<HistoryKind>::words(Vec::new()),
            1000,
            ActorFilter::All,
        )
        .unwrap()
}

#[test]
fn recorded_retitled_and_removed_visits_feed_one_change_per_uid() {
    let store = VisitStore::open_in_memory().unwrap();
    let a = store.record(&visit("https://a.example/", 1, None)).unwrap();
    let b = store.record(&visit("https://b.example/", 2, None)).unwrap();
    let a_uid = store.visit(a).unwrap().unwrap().uid;
    let b_uid = store.visit(b).unwrap().unwrap().uid;
    let feed = store.sync_changes(0, 100).unwrap();
    assert_eq!(
        feed.iter().map(|c| c.uid.clone()).collect::<Vec<_>>(),
        [a_uid.clone(), b_uid.clone()]
    );
    assert!(feed.iter().all(|c| c.visit.is_some()));

    // A retitle replaces a's row with a newer one; the feed still has one row per uid.
    store.update_title("https://a.example/", "A").unwrap();
    let feed = store.sync_changes(0, 100).unwrap();
    assert_eq!(feed.len(), 2);
    assert_eq!(feed[1].uid, a_uid);
    assert_eq!(feed[1].visit.as_ref().unwrap().title.as_deref(), Some("A"));

    // A removal is a tombstone; a restore puts the same uid back live.
    store.remove_visit(b, "backup-1").unwrap();
    let last = store.sync_changes(0, 100).unwrap().pop().unwrap();
    assert_eq!((last.uid.as_str(), last.visit.is_none()), (b_uid.as_str(), true));
    store.restore("backup-1").unwrap();
    let last = store.sync_changes(0, 100).unwrap().pop().unwrap();
    assert_eq!(last.uid, b_uid);
    assert_eq!(last.visit.unwrap().url, "https://b.example/");

    // Acked changes leave the feed.
    let mark = store.sync_change_mark().unwrap();
    store.ack_sync_changes(mark).unwrap();
    assert!(store.sync_changes(0, 100).unwrap().is_empty());
}

#[test]
fn applied_changes_never_echo_and_apply_twice_is_a_no_op() {
    let store = VisitStore::open_in_memory().unwrap();
    let uid = "0123456789abcdef0123456789abcdef".to_owned();
    #[rustfmt::skip] // keeps the struct-literal-ok note on the literal's first line, where the check reads it
    let put = RemoteVisitChange::Put(SyncedVisit { // struct-literal-ok: checks every synced field lands
        uid: uid.clone(),
        url: "https://remote.example/".into(),
        title: Some("Remote".into()),
        at_ms: 5,
        actor: VisitActor::Agent { session_id: Some("s-9".into()) },
    });
    let first = store.apply_synced(std::slice::from_ref(&put)).unwrap();
    assert_eq!(first.added, 1);
    let second = store.apply_synced(std::slice::from_ref(&put)).unwrap();
    assert_eq!((second.added, second.retitled), (0, 0));
    assert_eq!(all(&store).len(), 1);
    let here = store.visit_by_uid(&uid).unwrap().unwrap();
    assert_eq!(here.actor, VisitActor::Agent { session_id: Some("s-9".into()) });
    assert!(store.sync_changes(0, 100).unwrap().is_empty(), "a remote visit is not sent back");

    let tomb = RemoteVisitChange::Tombstone { uid: uid.clone() };
    assert_eq!(store.apply_synced(std::slice::from_ref(&tomb)).unwrap().removed, 1);
    assert_eq!(store.apply_synced(&[tomb]).unwrap().removed, 0);
    assert!(store.visit_by_uid(&uid).unwrap().is_none());
    assert!(store.sync_changes(0, 100).unwrap().is_empty(), "a remote removal is not sent back");
}

#[test]
fn apply_refuses_bad_uids_and_urls() {
    let store = VisitStore::open_in_memory().unwrap();
    let bad = |uid: &str, url: &str| {
        RemoteVisitChange::Put(SyncedVisit {
            uid: uid.into(),
            url: url.into(),
            at_ms: 1,
            ..Default::default()
        })
    };
    let applied = store
        .apply_synced(&[
            bad("0123456789ABCDEF0123456789ABCDEF", "https://x/"),
            bad("short", "https://x/"),
            bad("0123456789abcdef0123456789abcdef", ""),
            bad("0123456789abcdef0123456789abcdef", &format!("https://x/{}", "a".repeat(9000))),
            RemoteVisitChange::Tombstone { uid: "../etc".into() },
        ])
        .unwrap();
    assert_eq!(applied.refused, 5);
    assert_eq!(store.count().unwrap(), 0);
}

#[test]
fn prune_writes_no_tombstone() {
    let store = VisitStore::open_in_memory().unwrap();
    store.record(&visit("https://old.example/", 1, None)).unwrap();
    let mark = store.sync_change_mark().unwrap();
    store.ack_sync_changes(mark).unwrap();
    assert_eq!(store.prune_to(10_000, 100, 1000).unwrap(), 1);
    assert!(store.sync_changes(0, 100).unwrap().is_empty(), "each device prunes its own history");
}

#[test]
fn an_existing_log_seeds_the_feed_on_first_open() {
    let dir = std::env::temp_dir().join(format!("cmux-history-sync-seed-{}", std::process::id()));
    let _ = std::fs::create_dir_all(&dir);
    let path = dir.join("p.sqlite");
    {
        let store = VisitStore::open(&path).unwrap();
        store.record(&visit("https://a.example/", 1, None)).unwrap();
        store.record(&visit("https://b.example/", 2, None)).unwrap();
    }
    // A schema-7 log, from before the feed: no feed table, mute table or triggers, so the next open seeds it.
    {
        let connection = rusqlite_open(&path);
        connection
            .execute_batch(
                "DROP TRIGGER visits_sync_insert; DROP TRIGGER visits_sync_update;
                 DROP TRIGGER visits_sync_remove; DROP TABLE sync_changes; DROP TABLE sync_mute;
                 PRAGMA user_version = 7;",
            )
            .unwrap();
    }
    let store = VisitStore::open(&path).unwrap();
    let feed = store.sync_changes(0, 100).unwrap();
    assert_eq!(feed.len(), 2);
    assert_eq!(feed[0].at_ms, 1, "a seeded change is stamped with its visit time");
    drop(store);
    let _ = std::fs::remove_file(&path);
    let _ = std::fs::remove_file(path.with_extension("sqlite-wal"));
    let _ = std::fs::remove_file(path.with_extension("sqlite-shm"));
    let _ = std::fs::remove_dir(&dir);
}

fn rusqlite_open(path: &std::path::Path) -> rusqlite::Connection {
    rusqlite::Connection::open(path).unwrap()
}
