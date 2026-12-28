//! Done chats archived, cold and offloaded on a setting (`hub/session_lifecycle.rs`).

use super::*;
use crate::config::{Config, StoreMode};
use crate::store::MemoryStore;

const HOUR: u64 = 3_600_000;
const IDLE: std::time::Duration = std::time::Duration::from_secs(24 * 3600);

struct Root(PathBuf);

impl Drop for Root {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn memory_hub() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({})).unwrap();
    cfg.store.mode = StoreMode::Memory;
    Hub::new(cfg, Box::new(MemoryStore::default()))
}

/// An agent-made chat named `id`, its last turn ended at `ended`, with `extra` fields merged in.
fn meta(id: &str, status: &str, ended: u64, extra: Value) -> SessionMeta {
    let mut v = json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": "claude",
        "cwd": "/tmp", "status": status, "createdAt": 1, "updatedAt": now_ms(),
        "lastTurn": {"endedAt": ended}, "createdBy": {"kind": "agent", "session": "parent"},
    });
    for (k, x) in extra.as_object().cloned().unwrap_or_default() {
        v[k] = x;
    }
    serde_json::from_value(v).unwrap()
}

fn tags(pairs: &[(&str, &str)]) -> Value {
    Value::Object(pairs.iter().map(|(k, v)| ((*k).to_owned(), json!({"value": v}))).collect())
}

#[test]
fn the_setting_is_off_by_default_and_reads_hours() {
    assert_eq!(idle_after(&json!({})), None);
    assert_eq!(idle_after(&json!({"agents": {"chats": {"lifecycle": false}}})), None);
    let hours = |h: u64| Some(std::time::Duration::from_secs(h * 3600));
    assert_eq!(idle_after(&json!({"agents": {"chats": {"lifecycle": true}}})), hours(24));
    assert_eq!(
        idle_after(&json!({"agents": {"chats": {"lifecycle": true, "lifecycleIdleHours": 6}}})),
        hours(6)
    );
    assert_eq!(
        idle_after(&json!({"agents": {"chats": {"lifecycle": true, "lifecycleIdleHours": "48h"}}})),
        hours(48)
    );
    assert_eq!(
        idle_after(&json!({"agents": {"chats": {"lifecycle": true, "lifecycleIdleHours": 0}}})),
        hours(24)
    );
}

#[test]
fn idle_counts_from_the_last_turn_never_from_updated_at() {
    let m = meta("a", "idle", 5 * HOUR, json!({}));
    assert_eq!(last_active(&m), 5 * HOUR);
    let mut m = meta("b", "idle", 0, json!({"createdAt": 7}));
    m.last_turn = None;
    assert_eq!(last_active(&m), 7, "createdAt, not updatedAt");
}

#[test]
fn a_pull_request_is_open_until_closed_or_past_the_window() {
    let now = 30 * 24 * HOUR;
    let url = "https://github.com/o/r/pull/1";
    let m = meta(
        "pr",
        "idle",
        0,
        json!({"pullRequests": [url], "pullRequestTimes": {url: now - HOUR}}),
    );
    assert!(open_pull_request(&m, now, &|_| false));
    assert!(!open_pull_request(&m, now, &|u| u == url), "another chat's gh closed it");
    let mut closed = m.clone();
    closed.closed_pull_requests = std::collections::VecDeque::from([url.into()]);
    assert!(!open_pull_request(&closed, now, &|_| false));
    assert!(!open_pull_request(&m, now + super::super::review_queue::PR_WINDOW_MS, &|_| false));
}

#[tokio::test]
async fn the_done_rule_takes_closed_and_idle_chats_and_keeps_the_rest() {
    let hub = memory_hub();
    let now = 100 * HOUR;
    let old = now - 30 * HOUR;
    let none = HashSet::new();
    let done =
        |s: &Session, leaders: &HashSet<String>| hub.lifecycle_done(s, IDLE, now, leaders, &none);
    let closed = hub.insert_test_session(meta("closed", "closed", now - HOUR, json!({})));
    assert_eq!(done(&closed, &none).as_deref(), Ok("closed"));
    let idle = hub.insert_test_session(meta("idle", "idle", old, json!({})));
    assert_eq!(done(&idle, &none).as_deref(), Ok("idle-24h"));
    let recent = hub.insert_test_session(meta("recent", "idle", now - HOUR, json!({})));
    assert_eq!(done(&recent, &none), Err("recent"));
    let running = hub.insert_test_session(meta("running", "running", old, json!({})));
    assert_eq!(done(&running, &none), Err("working"));
    let person = hub.insert_test_session(meta(
        "person",
        "closed",
        old,
        json!({"createdBy": {"kind": "person"}}),
    ));
    assert_eq!(done(&person, &none), Err("person"));
    let forked = hub.insert_test_session(meta("forked", "closed", old, json!({"createdBy": null})));
    assert_eq!(done(&forked, &none), Err("no-creator"));
    let coord = hub.insert_test_session(meta("interim-coord", "idle", old, json!({})));
    assert_eq!(done(&coord, &none), Err("coordinator"));
    let leader = hub.insert_test_session(meta("lead", "idle", old, json!({})));
    let leaders: HashSet<String> = ["lead".to_owned()].into();
    assert_eq!(done(&leader, &leaders), Err("coordinator"));
    for (id, pairs) in [
        ("pinned", vec![("pinned", "1")]),
        ("side", vec![("side", "closed")]),
        ("aside", vec![("aside", "1")]),
    ] {
        let s = hub.insert_test_session(meta(id, "closed", old, json!({"tags": tags(&pairs)})));
        assert_eq!(done(&s, &none), Err("kept"), "{id}");
    }
    for (id, pairs) in [
        ("hold", vec![(super::super::session_hold::TAG, "on")]),
        ("paused", vec![("fleet-pause.held", "1")]),
    ] {
        let s = hub.insert_test_session(meta(id, "closed", old, json!({"tags": tags(&pairs)})));
        assert_eq!(done(&s, &none), Err("held"), "{id}");
    }
    let goal = hub.insert_test_session(meta(
        "goal",
        "idle",
        old,
        json!({"goal": {"objective": "ship", "status": "running"}}),
    ));
    assert_eq!(done(&goal, &none), Err("goal"));
    let goal_done = hub.insert_test_session(meta(
        "goal-done",
        "idle",
        old,
        json!({"goal": {"objective": "ship", "status": "complete"}}),
    ));
    assert_eq!(done(&goal_done, &none).as_deref(), Ok("idle-24h"));
    let url = "https://github.com/o/r/pull/2";
    let pr = hub.insert_test_session(meta(
        "pr",
        "closed",
        old,
        json!({"pullRequests": [url], "pullRequestTimes": {url: now - HOUR}}),
    ));
    assert_eq!(done(&pr, &none), Err("pr"));
    let hosted: HashSet<String> = ["idle".to_owned()].into();
    assert_eq!(hub.lifecycle_done(&idle, IDLE, now, &none, &hosted), Err("agent"));
    hub.shutdown_all().await;
}

fn stored_chat(store: &dyn crate::store::Store, id: &str, ended: u64, status: &str) {
    let m = meta(id, status, ended, json!({"lastSeq": 1, "eventCount": 1}));
    store.save(&m).unwrap();
    let record = EventRecord {
        seq: 1,
        at: ended,
        dir: "mux".into(),
        kind: "user_message".into(),
        msg: json!({"text": "the flaky test question"}),
        host_seq: None,
    };
    store.append(id, &record).unwrap();
    store.close_log(id);
}

#[tokio::test]
async fn a_pass_without_cloud_archives_and_colds_logs_and_deletes_nothing() {
    let root =
        Root(std::env::temp_dir().join(format!("acpmux-lifecycle-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let now = now_ms();
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        stored_chat(&*store, "done-idle", now - 48 * HOUR, "idle");
        stored_chat(&*store, "done-closed", now - HOUR, "closed");
        stored_chat(&*store, "fresh", now - HOUR, "idle");
        store.flush().unwrap();
    }
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root.0).unwrap());
    // One already cold from `coldArchive`, as most of the fleet's idle chats are.
    let pre = hub.resolve("done-idle").unwrap();
    hub.cold_archive_request(pre, true).await.unwrap();

    let dry = tokio::task::spawn_blocking({
        let hub = hub.clone();
        move || hub.lifecycle_pass(IDLE, true, None)
    })
    .await
    .unwrap();
    assert_eq!(dry["archived"], 2, "{dry}");
    assert_eq!(dry["skipped"]["recent"], 1, "{dry}");
    assert_eq!(dry["cloud"], false, "{dry}");
    let fresh = hub.resolve("fresh").unwrap();
    assert!(tag(&fresh, ARCHIVED).is_none());

    let log = root.0.join(LOG);
    let report = tokio::task::spawn_blocking({
        let hub = hub.clone();
        let log = log.clone();
        move || hub.lifecycle_pass(IDLE, false, Some(&log))
    })
    .await
    .unwrap();
    assert_eq!(report["archived"], 2, "{report}");
    assert_eq!(report["offloaded"], 0, "{report}");
    assert!(report["bytesBefore"].as_u64().unwrap() > 0, "{report}");
    for id in ["done-idle", "done-closed"] {
        let s = hub.resolve(id).unwrap();
        assert!(tag(&s, ARCHIVED).is_some(), "{id}");
        assert_eq!(tag(&s, ARCHIVED_BY).as_deref(), Some(ARCHIVED_BY_LIFECYCLE), "{id}");
        assert!(hub.store.is_cold(id), "{id} stays cold, here");
        assert!(!hub.store.offloaded(id), "{id}: nothing leaves without cloud history");
    }
    let lines: Vec<Value> = std::fs::read_to_string(&log)
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(lines.len(), 2);
    for line in &lines {
        assert_eq!(line["offloaded"], false);
        for key in ["id", "name", "reason", "bytesBefore", "bytesAfter", "at"] {
            assert!(line.get(key).is_some(), "{key} in {line}");
        }
    }
    // A second pass finds them done already and takes nothing again.
    let again = tokio::task::spawn_blocking({
        let hub = hub.clone();
        move || hub.lifecycle_pass(IDLE, false, Some(&log))
    })
    .await
    .unwrap();
    assert_eq!(again["archived"], 0, "{again}");
    assert_eq!(again["skipped"]["done"], 2, "{again}");

    // Restore: back in the lists and its log back on the disk.
    let back = hub.resolve("done-idle").unwrap();
    let restored = hub.lifecycle_restore(back.clone()).await.unwrap();
    assert_eq!(restored["unarchived"], true, "{restored}");
    assert_eq!(restored["rehydrated"], true, "{restored}");
    assert!(tag(&back, ARCHIVED).is_none());
    assert!(!hub.store.is_cold("done-idle"));
    hub.shutdown_all().await;
}

#[test]
fn unfinished_takes_count_only_takes_that_left_a_chat_warm() {
    let log = [
        json!({"id": "a", "at": 10, "bytesBefore": 0, "offloaded": false}),
        json!({"id": "a", "at": 20, "bytesBefore": 0, "offloaded": false}),
        json!({"id": "a", "at": 30, "bytesBefore": 500, "offloaded": false}),
        json!({"id": "b", "at": 40, "bytesBefore": 0, "offloaded": true}),
    ]
    .iter()
    .map(Value::to_string)
    .chain(["not json".to_owned()])
    .collect::<Vec<_>>()
    .join("\n");
    let takes = unfinished_takes(&log);
    assert_eq!(takes.get("a"), Some(&vec![10, 20]));
    assert!(!takes.contains_key("b"), "offloaded is finished");
    // UNFINISHED_TAKES_MAX since the chat's last turn: given up; a turn after them starts over.
    let three = vec![10, 20, 30];
    assert!(lifecycle_gave_up(Some(&three), 5));
    assert!(!lifecycle_gave_up(Some(&three), 15), "a turn after the first take");
    assert!(!lifecycle_gave_up(Some(&vec![10, 20]), 0));
    assert!(!lifecycle_gave_up(None, 0));
}

#[tokio::test]
async fn a_chat_taken_the_cap_times_without_going_cold_is_left_until_its_next_turn() {
    // A developer Mac, 2026-12-08..10: one chat taken 22 times, every 10 minutes, never cold.
    // The log is the memory, so a fresh daemon reads the takes of the ones before it.
    let root =
        Root(std::env::temp_dir().join(format!("acpmux-lifecycle-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let now = now_ms();
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        stored_chat(&*store, "stuck", now - 48 * HOUR, "closed");
        stored_chat(&*store, "turned", now - 2 * HOUR, "closed");
        store.flush().unwrap();
    }
    let log = root.0.join(LOG);
    let mut lines = String::new();
    for n in 0..UNFINISHED_TAKES_MAX as u64 {
        // Both taken the cap times; "turned" ran a turn after them (ended 2 h ago).
        for id in ["stuck", "turned"] {
            let at = now - 10 * HOUR + n * HOUR;
            lines.push_str(
                &json!({"id": id, "name": id, "reason": "closed", "bytesBefore": 0,
                "bytesAfter": 0, "offloaded": false, "at": at})
                .to_string(),
            );
            lines.push('\n');
        }
    }
    std::fs::write(&log, lines).unwrap();
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root.0).unwrap());
    let report = tokio::task::spawn_blocking({
        let hub = hub.clone();
        let log = log.clone();
        move || hub.lifecycle_pass(IDLE, false, Some(&log))
    })
    .await
    .unwrap();
    assert_eq!(report["skipped"]["gave up"], 1, "{report}");
    assert_eq!(report["archived"], 1, "{report}");
    assert!(tag(&hub.resolve("stuck").unwrap(), ARCHIVED).is_none(), "left as it was");
    assert!(tag(&hub.resolve("turned").unwrap(), ARCHIVED).is_some(), "a turn since: taken");
    hub.shutdown_all().await;
}

const ARCHIVED: &str = super::super::inactive_archive::ARCHIVED_TAG;
const ARCHIVED_BY: &str = super::super::inactive_archive::ARCHIVED_BY_TAG;

fn tag(session: &Session, key: &str) -> Option<String> {
    session.read_meta(|m| m.tags.get(key).map(|t| t.value.clone()))
}

fn enable_fs_cloud(root: &std::path::Path) -> PathBuf {
    let blobs = root.join("cloud-store");
    std::fs::create_dir_all(&blobs).unwrap();
    std::fs::write(
        root.join(cmux_session_cloud::config::CONFIG_FILE),
        serde_json::to_vec(&json!({"store": format!("fs:{}", blobs.display())})).unwrap(),
    )
    .unwrap();
    blobs
}

#[tokio::test]
async fn lifecycle_skips_oversize_cold_archives_and_does_not_loop_or_rearchive_recent_rehydrates() {
    let root = Root(
        std::env::temp_dir().join(format!("acpmux-lifecycle-oversize-{}", uuid::Uuid::now_v7())),
    );
    let _blobs = enable_fs_cloud(&root.0);
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let now = now_ms();
    {
        let store = crate::store::open(&cfg.store, &root.0).unwrap();
        stored_chat(&*store, "normal", now - 48 * HOUR, "closed");
        stored_chat(&*store, "oversize-meta", now - 48 * HOUR, "closed");
        stored_chat(&*store, "oversize-disk", now - 48 * HOUR, "closed");
        stored_chat(&*store, "rehydrated", now - 48 * HOUR, "closed");
        store.flush().unwrap();
    }
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root.0).unwrap());

    // Archive and cold-archive the two oversize chats + the rehydrated chat first.
    let oversize_bytes = cmux_session_cloud::store::MAX_BLOB as u64 + 4096;
    for id in ["oversize-meta", "oversize-disk", "rehydrated"] {
        let s = hub.resolve(id).unwrap();
        let mut set = serde_json::Map::new();
        set.insert(ARCHIVED.into(), Value::String(now.to_string()));
        set.insert(ARCHIVED_BY.into(), Value::String(ARCHIVED_BY_LIFECYCLE.into()));
        hub.set_tags_answered(&s, Some(&set), &[], None).unwrap();
        hub.cold_archive_request(s, true).await.unwrap();
    }

    // `oversize-meta` has bytes_after > 64 MiB in metadata (the normal case after cold-archiving
    // a huge chat): `lifecycle_finished` must skip it immediately without touching disk or offload.
    let s_meta = hub.resolve("oversize-meta").unwrap();
    s_meta.meta.lock().unwrap().cold.as_mut().unwrap().bytes_after = oversize_bytes;
    let meta_archive = root.0.join("sessions").join("oversize-meta").join("cold.zst");
    std::fs::OpenOptions::new()
        .write(true)
        .open(&meta_archive)
        .unwrap()
        .set_len(oversize_bytes)
        .unwrap();

    // `oversize-disk` models the narrow boundary band where metadata `bytes_after <= 64 MiB` yet
    // offload fails with `TooLarge`: pass 1 hits `TooLarge` once (without building `cold-search.zst`
    // or writing a phantom `Taken` line), and pass 2 skips it as `done`.
    let disk_archive = root.0.join("sessions").join("oversize-disk").join("cold.zst");
    std::fs::OpenOptions::new()
        .write(true)
        .open(&disk_archive)
        .unwrap()
        .set_len(oversize_bytes)
        .unwrap();

    // `rehydrated` was already lifecycle-archived and then brought back by a read: it must be held
    // back by `REARCHIVE_HOLD_MS` instead of immediately re-compressing on the next pass.
    let s_rehyd = hub.resolve("rehydrated").unwrap();
    hub.rehydrate_chat(&s_rehyd).unwrap();
    hub.cold_recent.lock().unwrap().note("rehydrated", now_ms());

    let log = root.0.join(LOG);
    let pass1 = tokio::task::spawn_blocking({
        let hub = hub.clone();
        let log = log.clone();
        move || hub.lifecycle_pass(IDLE, false, Some(&log))
    })
    .await
    .unwrap();
    assert_eq!(pass1["archived"], 1, "only `normal` made progress: {pass1}");
    assert_eq!(pass1["offloaded"], 1, "only `normal` offloaded: {pass1}");
    assert_eq!(pass1["skipped"]["done"], 1, "`oversize-meta` already done: {pass1}");
    assert_eq!(pass1["skipped"]["too large"], 1, "`oversize-disk` hit TooLarge once: {pass1}");
    assert_eq!(pass1["skipped"]["rehydrated"], 1, "`rehydrated` held back: {pass1}");
    assert!(hub.store.offloaded("normal"));
    assert!(!hub.store.offloaded("oversize-meta"));
    assert!(!hub.store.offloaded("oversize-disk"));
    assert!(!root.0.join("sessions").join("oversize-meta").join("cold-search.zst").exists());
    assert!(!root.0.join("sessions").join("oversize-disk").join("cold-search.zst").exists());
    assert!(!hub.store.is_cold("rehydrated"), "rehydrated chat stayed warm during hold");

    // Second pass: all three finished chats (`normal`, `oversize-meta`, `oversize-disk`) are
    // immediately skipped as `done`; zero work, zero retries, zero extra `lifecycle.jsonl` lines.
    let pass2 = tokio::task::spawn_blocking({
        let hub = hub.clone();
        let log = log.clone();
        move || hub.lifecycle_pass(IDLE, false, Some(&log))
    })
    .await
    .unwrap();
    assert_eq!(pass2["archived"], 0, "{pass2}");
    assert_eq!(pass2["offloaded"], 0, "{pass2}");
    assert_eq!(pass2["skipped"]["done"], 3, "{pass2}");
    assert_eq!(pass2["skipped"]["rehydrated"], 1, "{pass2}");
    let lines: Vec<String> =
        std::fs::read_to_string(&log).unwrap().lines().map(str::to_owned).collect();
    assert_eq!(lines.len(), 1, "no duplicate lifecycle.jsonl entries on oversize chats: {lines:?}");

    hub.shutdown_all().await;
}
